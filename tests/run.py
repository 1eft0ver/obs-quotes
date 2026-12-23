"""用 OBS 自帶的 LuaJIT 跑整支腳本，對著假的 Twitch 走過各種情境。

在 Windows 的 Python 3 上執行，標準函式庫就夠：
    python tests\\run.py              全部，平行執行，約 20 秒
    python tests\\run.py login excel  只跑這幾個

對話框是真的，所以整組測試在隱藏的桌面上跑，不會出現在畫面上。
OBS 裝在別的地方時，用環境變數 OBS_BIN 指定 bin\\64bit 資料夾。
"""
import contextlib
import csv
import ctypes
import glob
import hashlib
import json
import os
import re
import secrets
import stat
import subprocess
import sys
import tempfile
import threading
import time
from ctypes import c_char_p, c_int, c_size_t, c_uint32, c_void_p, c_wchar_p

HERE = os.path.dirname(os.path.abspath(__file__))
SCRIPT = os.path.join(os.path.dirname(HERE), "quotes-to-csv.lua").replace("\\", "/")
OBS_BIN = os.environ.get("OBS_BIN", r"C:\Program Files\obs-studio\bin\64bit")

user32, kernel32, ntdll = ctypes.WinDLL("user32", use_last_error=True), ctypes.WinDLL("kernel32", use_last_error=True), ctypes.WinDLL("ntdll")
user32.FindWindowExW.argtypes, user32.FindWindowExW.restype = [c_void_p, c_void_p, c_wchar_p, c_wchar_p], c_void_p
user32.GetWindowThreadProcessId.argtypes = [c_void_p, c_void_p]
user32.SendMessageW.argtypes = [c_void_p, c_uint32, c_size_t, c_void_p]
user32.PostMessageW.argtypes = [c_void_p, c_uint32, c_void_p, c_void_p]
user32.IsWindow.argtypes = user32.IsWindowVisible.argtypes = [c_void_p]
ON_CHILD = ctypes.WINFUNCTYPE(c_int, c_void_p, c_void_p)
user32.EnumChildWindows.argtypes = [c_void_p, ON_CHILD, c_void_p]
user32.GetClassNameW.argtypes = [c_void_p, c_wchar_p, c_int]
user32.CreateDesktopW.argtypes, user32.CreateDesktopW.restype = [c_wchar_p, c_void_p, c_void_p, c_uint32, c_uint32, c_void_p], c_void_p
kernel32.CreateFileW.argtypes = [c_wchar_p, c_uint32, c_uint32, c_void_p, c_uint32, c_uint32, c_void_p]
kernel32.CreateFileW.restype = c_void_p
kernel32.CloseHandle.argtypes = [c_void_p]
user32.CreateWindowStationW.argtypes, user32.CreateWindowStationW.restype = [c_wchar_p, c_uint32, c_uint32, c_void_p], c_void_p
user32.SetProcessWindowStation.argtypes = user32.SetThreadDesktop.argtypes = user32.OpenClipboard.argtypes = [c_void_p]
user32.GetClipboardData.restype = kernel32.GlobalLock.restype = c_void_p
kernel32.GlobalLock.argtypes = [c_void_p]
ntdll.LdrLockLoaderLock.argtypes, ntdll.LdrUnlockLoaderLock.argtypes = [c_uint32, c_void_p, c_void_p], [c_uint32, c_size_t]

OK, CANCEL, RETRY, YES, NO = 1, 2, 4, 6, 7


def wait(check, what, seconds=15):
    end = time.monotonic() + seconds
    while True:
        result = check()
        if result:
            return result
        if time.monotonic() > end:
            raise AssertionError("等不到：" + (what() if callable(what) else what))
        time.sleep(0.03)


# ---- 在 OBS 外面跑腳本 ----

lua = curl = None


def load_dlls():
    global lua, curl
    os.add_dll_directory(OBS_BIN)
    curl = ctypes.WinDLL(os.path.join(OBS_BIN, "libcurl.dll"))
    lua = ctypes.CDLL(os.path.join(OBS_BIN, "lua51.dll"))
    lua.luaL_newstate.restype = c_void_p
    lua.luaL_openlibs.argtypes = lua.lua_close.argtypes = [c_void_p]
    lua.luaL_loadbuffer.argtypes = [c_void_p, c_char_p, c_size_t, c_char_p]
    lua.lua_pcall.argtypes = [c_void_p, c_int, c_int, c_int]
    lua.lua_pushlstring.argtypes = [c_void_p, c_char_p, c_size_t]
    lua.lua_pushboolean.argtypes, lua.lua_pushinteger.argtypes = [c_void_p, c_int], [c_void_p, ctypes.c_ssize_t]
    lua.lua_getfield.argtypes = [c_void_p, c_int, c_char_p]
    lua.lua_tolstring.argtypes, lua.lua_tolstring.restype = [c_void_p, c_int, c_void_p], c_char_p
    lua.lua_settop.argtypes = [c_void_p, c_int]


def read(path, encoding="utf-8"):
    with open(path, encoding=encoding, newline="") as f:
        return f.read()


def save(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8", newline="") as f:
        f.write(text)


class Host:
    """扮演 OBS：一個 Lua 環境，載入腳本、呼叫 script_* 函式。"""

    def __init__(self, settings, script=SCRIPT):
        self.L = lua.luaL_newstate()
        lua.luaL_openlibs(self.L)
        table = ",".join("[%s]=%s" % (json.dumps(k), json.dumps(v, ensure_ascii=False)) for k, v in settings.items())
        self._load(read(os.path.join(HERE, "obs_stub.lua")), "@obs_stub.lua")
        self._call([script, read(script), "return {%s}" % table])
        self.call("start")

    def _load(self, code, name):
        code = code.encode("utf-8")
        if lua.luaL_loadbuffer(self.L, code, len(code), name.encode("utf-8")):
            raise AssertionError(lua.lua_tolstring(self.L, -1, None).decode("utf-8", "replace"))

    def _call(self, args):
        for arg in args:
            if isinstance(arg, int):  # True、False 也是
                (lua.lua_pushboolean if isinstance(arg, bool) else lua.lua_pushinteger)(self.L, arg)
                continue
            data = arg.encode("utf-8")
            lua.lua_pushlstring(self.L, data, len(data))
        failed = lua.lua_pcall(self.L, len(args), 1, 0)
        text = lua.lua_tolstring(self.L, -1, None)
        text = text.decode("utf-8", "replace") if text else None
        lua.lua_settop(self.L, 0)
        assert not failed, text
        return text

    def call(self, function, *args):
        lua.lua_getfield(self.L, -10002, function.encode())
        return self._call(args)

    def close(self):
        self.call("script_unload")
        lua.lua_close(self.L)


class Case:
    def __init__(self, tmp, **test):
        from mock_twitch import Twitch
        self.tmp, self.twitch, self.host, self.script = tmp, Twitch(), None, SCRIPT
        self.csv = os.path.join(tmp, "中文 資料夾", "名言.csv")
        self.data = os.path.join(tmp, "data")
        self.clipboard = os.path.join(tmp, "剪貼簿.txt")  # 測試不能動到使用者的剪貼簿
        self.logs = os.path.join(tmp, "obs", "logs")
        self.auth_file, self.unsaved = os.path.join(self.data, "twitch-auth.bin"), os.path.join(self.data, "unsaved.csv")
        os.environ["QTC_TEST"] = json.dumps(
            {**self.twitch.endpoints(), "data_dir": self.data, "documents": os.path.join(tmp, "文件"), "no_browser": True,
             "clipboard": self.clipboard, "instance": str(os.getpid()), **test})
        os.environ["QTC_PROFILE"] = os.path.join(tmp, "obs", "basic", "profiles", "test")
        load_dlls()

    def start(self, reload=False, **settings):
        """reload：同一個 OBS 裡重新載入（切換場景群組），不是重開 OBS"""
        if not reload:
            kernel32.SetEnvironmentVariableW("QUOTES_TO_CSV_STARTED", None)
        self.host = Host({"csv_path": self.csv.replace("\\", "/"), "allow_offline": True, **settings}, self.script)

    def stop(self):
        began = time.monotonic()
        self.host.close()
        self.host = None
        return time.monotonic() - began

    def page(self):
        return self.host.call("show", "status")

    def see(self, text, seconds=15):
        return wait(lambda: text in self.page(), lambda: "「%s」，設定頁是：%s" % (text, self.page()), seconds)

    def see_csv(self, text):
        """「CSV 檔案」欄位下面那一行"""
        line = lambda: self.host.call("show", "csv_status")
        return wait(lambda: text in line() and "(隱藏)" not in line(), lambda: "「%s」，那一行是：%s" % (text, line()), 5)

    def click(self, button):
        """按設定頁的按鈕，回傳按完之後的狀態文字"""
        return self.host.call("click", button)

    def approve(self):
        """在瀏覽器按下授權"""
        self.dialog("等待 Twitch 授權")
        self.twitch.approve()
        self.press(self.dialog("已經連結 Twitch 帳號：streamer"), CANCEL)
        self.see("Twitch 已連結：streamer")

    def link(self):
        """開 OBS、連結帳號、等到連上聊天室"""
        self.start()
        self.click("connect")
        self.approve()
        self.see("正在記錄 streamer")

    def rows(self, count):
        def get():
            try:
                with open(self.csv, encoding="utf-8-sig", newline="") as f:
                    return list(csv.reader(f))[1:]
            except (FileNotFoundError, PermissionError):  # 還沒建立，或正在複製
                return []
        wait(lambda: len(get()) >= count, lambda: "%d 則名言，現在有：%s；設定頁：%s" % (count, get(), self.page()))
        time.sleep(0.3)
        assert len(get()) == count, get()
        return get()

    def choose(self, path):
        """在設定頁改選別的 CSV"""
        self.csv = path
        self.host.call("change", "csv_path", path.replace("\\", "/"))

    def backups(self):
        """CSV 旁邊的備份，照時間排"""
        return sorted(glob.glob(os.path.join(os.path.dirname(self.csv), "quotes-backup", "*")))

    def dialogs(self):
        return dialogs(os.getpid())

    def dialog(self, text):
        return dialog(os.getpid(), text)

    def press(self, box, button):
        press(box, button)

    def no_dialog(self, seconds=2):
        time.sleep(seconds)
        assert not self.dialogs(), self.dialogs()


# ---- 對話框 ----

def text_of(hwnd):
    buf = ctypes.create_unicode_buffer(2000)
    user32.SendMessageW(hwnd, 0x000D, 2000, buf)  # WM_GETTEXT
    return buf.value


def windows(pid, window_class=None):
    found, hwnd, owner = [], None, c_uint32()
    while True:
        hwnd = user32.FindWindowExW(None, hwnd, window_class, None)
        if not hwnd:
            return found
        user32.GetWindowThreadProcessId(hwnd, ctypes.byref(owner))
        if owner.value == pid:
            found.append(hwnd)


def dialogs(pid):
    """這個行程開著的訊息視窗：(視窗, 標題, 內文)"""
    found = []
    for hwnd in windows(pid, "#32770"):
        child, body = None, ""
        while True:
            child = user32.FindWindowExW(hwnd, child, "Static", None)
            if not child:
                break
            body += text_of(child)
        if body:  # 還在建立的先不算
            found.append((hwnd, text_of(hwnd), body))
    return found


def dialog(pid, text, seconds=15):
    """等訊息視窗出現，標題或內文要有這段字"""
    return wait(lambda: next((d for d in dialogs(pid) if text in d[1] + d[2]), None),
                lambda: "對話框「%s」，現在有：%s" % (text, dialogs(pid)), seconds)


def press(box, button):
    user32.PostMessageW(box[0], 0x0111, button, None)
    wait(lambda: not user32.IsWindow(box[0]), "對話框關掉")


@contextlib.contextmanager
def threads_stay():
    """電腦很忙時，對話框關掉後，它的執行緒要過一下才會結束。這裡讓它們都結束不了：要先拿到 Windows 的載入鎖，所以先占著"""
    cookie = c_size_t()
    assert ntdll.LdrLockLoaderLock(0, None, ctypes.byref(cookie)) == 0
    try:
        yield
        time.sleep(0.5)  # 讓 worker 在這段時間裡處理
    finally:
        ntdll.LdrUnlockLoaderLock(0, cookie)


def class_of(hwnd):
    buf = ctypes.create_unicode_buffer(256)
    user32.GetClassNameW(hwnd, buf, 256)
    return buf.value


def children(hwnd):
    found = []
    user32.EnumChildWindows(hwnd, ON_CHILD(lambda child, _: found.append(child) or 1), None)
    return found


def set_text(hwnd, text):
    user32.SendMessageW(hwnd, 0x000C, 0, ctypes.cast(ctypes.create_unicode_buffer(text), c_void_p))  # WM_SETTEXT


def pick_folder(pid, path):
    """在 Windows 選資料夾的視窗裡選一個"""
    box = dialog(pid, "要複製到哪個資料夾")
    edit = wait(lambda: next((h for h in children(box[0]) if class_of(h) == "Edit" and user32.IsWindowVisible(h)), None), "填資料夾的格子")
    time.sleep(0.5)  # 剛打開時會自己填一次
    set_text(edit, path)
    user32.PostMessageW(box[0], 0x0111, OK, None)  # 填完整路徑時，第一次只是進到那個資料夾
    wait(lambda: text_of(edit) == os.path.basename(path), "進到資料夾")
    press(box, OK)


def deny(path, rights):
    """不准自己對這個檔案或資料夾做某些事。rights 是空的就取消"""
    options = ["/deny", "%s:(%s)" % (os.environ["USERNAME"], rights)] if rights else ["/remove:d", os.environ["USERNAME"]]
    subprocess.run(["icacls", path, *options], check=True, stdout=subprocess.DEVNULL)


def excel(path):
    """像 Excel 一樣開著檔案：別人可以讀，不能寫"""
    def take():
        handle = kernel32.CreateFileW(path, 0xC0000000, 1, None, 3, 0x80, None)
        return handle != c_void_p(-1).value and handle
    return wait(take, lambda: "打開 %s，Windows 錯誤碼 %s" % (path, ctypes.get_last_error()))  # 腳本可能剛好在寫


# ---- 簽章 ----

class Signer:
    """發佈更新的人：ECDSA P-256。正式的簽章由 openssl 做，這裡自己算，才不用另外安裝東西"""
    P, N = 2**256 - 2**224 + 2**192 + 2**96 - 1, 0xFFFFFFFF00000000FFFFFFFFFFFFFFFFBCE6FAADA7179E84F3B9CAC2FC632551
    G = (0x6B17D1F2E12C4247F8BCE6E563A440F277037D812DEB33A0F4A13945D898C296, 0x4FE342E2FE1A7F9B8EE7EB4A7C0F9E162BCE33576B315ECECBB6406837BF51F5)

    def __init__(self):
        self.d = secrets.randbelow(self.N - 1) + 1
        self.key = "%064x%064x" % self.times(self.d)

    def add(self, a, b):
        if not a or not b:
            return a or b
        if a == b:
            m = (3 * a[0] ** 2 - 3) * pow(2 * a[1], -1, self.P)
        elif a[0] == b[0]:
            return None
        else:
            m = (b[1] - a[1]) * pow(b[0] - a[0], -1, self.P)
        x = (m * m - a[0] - b[0]) % self.P
        return x, (m * (a[0] - x) - a[1]) % self.P

    def times(self, k):
        result, point = None, self.G
        while k:
            if k & 1:
                result = self.add(result, point)
            point, k = self.add(point, point), k >> 1
        return result

    def sign(self, text):
        digest, k = int(hashlib.sha256(text.encode("utf-8")).hexdigest(), 16), secrets.randbelow(self.N - 1) + 1
        r = self.times(k)[0] % self.N
        s = pow(k, -1, self.N) * (digest + r * self.d) % self.N
        return text + "-- signature: %064x%064x\n" % (r, s)


# ---- 情境 ----

def case_unit(c):
    host = Host({})
    host._load("return (loadstring(...))('test')", "=x")
    host._load("local unit, script = ... ; return assert(loadstring(unit, '@unit.lua'))(assert(loadstring(script, '=script'))('test'))", "=y")
    host._call([read(os.path.join(HERE, "unit.lua")), read(SCRIPT)])
    host.close()
    # libcurl 的選項編號是手抄的，跟 DLL 自己說的對一次
    class Option(ctypes.Structure):
        _fields_ = [("name", c_char_p), ("id", c_int)]
    curl.curl_easy_option_by_name.restype = ctypes.POINTER(Option)
    table = re.search(r"local O = \{(.*?)\n  \}", read(SCRIPT), re.S).group(1)
    numbers = re.findall(r"([A-Z_]+) = (\d+)", table)
    assert len(numbers) == 16, numbers
    for name, number in numbers:
        assert curl.curl_easy_option_by_name(name.encode()).contents.id == int(number), name


def case_login(c):
    c.start()
    c.see("還不知道要記錄哪個頻道")
    assert "還沒連結 Twitch" in c.page()
    assert c.host.call("show", "connect") == "連結 Twitch 帳號"
    assert c.host.call("show", "disconnect").startswith("(隱藏)")

    began = time.monotonic()
    page = c.click("connect")
    assert time.monotonic() - began < 0.5, "按鈕卡住了 OBS 的介面"
    assert "正在連結 Twitch" in page and "還沒連結" not in page, page
    box = c.dialog("等待 Twitch 授權")
    assert next(iter(c.twitch.devices.values()))["user_code"] in box[2], box
    time.sleep(2.5)
    assert user32.IsWindow(box[0]), "還沒授權，對話框就不見了"
    assert "正在連結 Twitch" in c.page()
    c.approve()
    c.no_dialog(0.5)
    assert c.host.call("show", "connect") == "改用別的 Twitch 帳號"
    assert not c.host.call("show", "disconnect").startswith("(隱藏)")

    c.see("正在記錄 streamer")
    assert not os.path.exists(c.csv), "還沒有名言就建立了檔案"
    quote = '第一則，有逗號, 和"引號" 😀 & <b>'
    c.twitch.say("viewer1", "大家好")
    c.twitch.say("viewer1", "!名言 " + quote)
    clip = "https://www.twitch.tv/streamer/clip/Clip1-abc_DEF"
    row = c.rows(1)[0]
    assert row[1:] == ["viewer1", quote, clip], row
    assert abs(time.mktime(time.strptime(row[0], "%Y-%m-%d %H:%M:%S")) - time.time()) < 10, row
    assert read(c.csv).startswith("\ufeffTimestamp,Username,Quote,Clip\n")
    assert c.twitch.clips == [{"broadcaster_id": "1000", "title": quote, "duration": "60"}], c.twitch.clips
    wait(lambda: c.twitch.messages, "聊天室回覆")
    assert c.twitch.messages[0]["message"] == "「%s」 by 小明台 on %s %s" % (quote, time.strftime("%Y/%m/%d"), clip)
    assert "這次開 OBS 後記了 1 則" in c.page()
    assert "&lt;b&gt;" in c.page() and "<b>" not in c.page(), c.page()

    saved = open(c.auth_file, "rb").read()
    for token in [*c.twitch.access, *c.twitch.refresh]:
        assert token.encode() not in saved, "授權檔沒有加密"

    assert "還沒連結 Twitch" in c.click("disconnect")
    assert c.twitch.revoked and not os.path.exists(c.auth_file)
    c.see("還不知道要記錄哪個頻道")
    assert c.stop() < 2


def case_refresh(c):
    c.link()
    first = set(c.twitch.refresh)
    c.twitch.expire_access()
    c.twitch.say("a", "!名言 token 過期後")
    assert c.rows(1)[0][3].startswith("https://"), "過期後沒有自動續期"
    wait(lambda: c.twitch.messages, "回覆")
    second = set(c.twitch.refresh)
    assert first != second and len(second) == 1

    # 重開 OBS：不用再登入
    c.stop()
    devices = sum(r[1].endswith("/device") for r in c.twitch.requests)
    c.start()
    c.see("Twitch 已連結：streamer")
    c.see("正在記錄 streamer")
    c.twitch.say("a", "!名言 重開後")
    assert c.rows(2)[1][3].startswith("https://")

    # 撐不到下一次檢查的，開 OBS 時就先換
    c.stop()
    c.twitch.access = {k: (login, time.time() + 600) for k, (login, _) in c.twitch.access.items()}
    c.start()
    wait(lambda: set(c.twitch.refresh) != second, "提前續期")
    c.stop()

    # Twitch 暫時故障：不能當成失效
    c.twitch.expire_access()
    c.twitch.down = True
    c.start()
    c.see("正在記錄 streamer")
    c.twitch.say("a", "!名言 故障中")
    assert c.rows(3)[2][3] == ""
    c.no_dialog(0)
    assert "Twitch 已連結：streamer" in c.page()
    c.twitch.down = False
    c.twitch.say("a", "!名言 恢復後")
    assert c.rows(4)[3][3].startswith("https://")
    assert devices == sum(r[1].endswith("/device") for r in c.twitch.requests)
    c.stop()


def case_auth_file_busy(c):
    """續期的當下，授權檔被別的程式開著：之後要補存，不然下次開 OBS 就得重新登入"""
    c.link()
    opened = excel(c.auth_file)
    c.twitch.expire_access()
    c.twitch.say("a", "!名言 續期但存不進去")
    assert c.rows(1)[0][3].startswith("https://")
    time.sleep(1.5)
    kernel32.CloseHandle(opened)
    c.stop()  # 關 OBS 時再存一次
    c.start()
    c.see("正在記錄 streamer")
    c.no_dialog()
    assert "Twitch 已連結：streamer" in c.page()
    # 不關 OBS，等一下也會自己補存
    opened = excel(c.auth_file)
    c.twitch.expire_access()
    before = os.path.getmtime(c.auth_file)
    c.twitch.say("a", "!名言 再一次")
    c.rows(2)
    time.sleep(1.5)
    kernel32.CloseHandle(opened)
    wait(lambda: os.path.getmtime(c.auth_file) != before, "補存授權檔", 20)
    c.stop()


def case_expired(c):
    c.link()
    c.stop()
    c.twitch.revoke_everything()
    c.start()
    box = c.dialog("授權已經失效")
    assert "名言還是會照常存進 CSV" in box[2], box
    c.see("正在記錄 streamer")
    c.twitch.say("a", "!名言 對話框開著")
    assert c.rows(1)[0][3] == ""
    c.press(box, CANCEL)
    c.see("Twitch 授權失效")
    c.stop()

    # 按「取消」：下次再問。這次按「是」
    c.start()
    c.press(c.dialog("授權已經失效"), YES)
    c.approve()
    c.see("正在記錄 streamer")
    c.twitch.say("a", "!名言 重新連結後")
    assert c.rows(2)[1][3].startswith("https://")
    c.stop()

    # 按「否」：以後都不問
    c.twitch.revoke_everything()
    c.start()
    c.press(c.dialog("授權已經失效"), NO)
    c.see("還沒連結 Twitch")
    c.see("正在記錄 streamer")
    c.twitch.say("a", "!名言 按了否，還是要記")
    c.rows(3)
    c.stop()
    c.start()
    c.see("還沒連結 Twitch")
    c.see("正在記錄 streamer")
    c.no_dialog()
    c.twitch.say("a", "!名言 下次開 OBS 也是")
    c.rows(4)
    # 之後想通了，還是可以連結
    c.click("connect")
    c.approve()
    c.stop()


def case_expired_while_live(c):
    c.link()
    c.twitch.revoke_everything()
    c.twitch.say("a", "!名言 一")
    c.twitch.say("a", "!名言 二")
    assert [r[3] for r in c.rows(2)] == ["", ""]
    c.see("Twitch 授權失效")
    c.see("正在記錄 streamer")
    c.no_dialog()  # 直播中不跳視窗
    c.stop()
    c.start(reload=True)
    c.see("Twitch 授權失效")
    c.no_dialog()  # 切換場景群組也不跳
    c.stop()
    c.start()
    c.dialog("授權已經失效")  # 下次開 OBS 才問
    assert c.stop() < 2, "對話框開著時關 OBS 太慢"
    # 授權檔解不開（重灌過 Windows）
    open(c.auth_file, "wb").write(b"garbage")
    c.start()
    assert "照常存進" not in c.dialog("授權已經失效")[2]
    c.stop()


def case_login_trouble(c):
    c.start()
    c.click("connect")
    box = c.dialog("等待 Twitch 授權")
    with threads_stay():  # 剛關掉就再按，不能沒反應
        c.press(box, CANCEL)
        c.see("還沒連結 Twitch")
        c.click("connect")
    # 正在忙的時候取消、馬上再按：兩個動作會一起處理，不能把新的這次也取消
    box = c.dialog("等待 Twitch 授權")
    c.twitch.hang.set()
    count = len(c.twitch.requests)
    wait(lambda: len(c.twitch.requests) > count, "正在問 Twitch 授權了沒")
    c.press(box, CANCEL)
    c.click("connect")
    time.sleep(0.3)
    c.twitch.hang.clear()
    c.press(c.dialog("等待 Twitch 授權"), RETRY)
    box = c.dialog("等待 Twitch 授權")
    c.click("connect")  # 已經開著一個，再按也不會多開
    time.sleep(1.5)
    assert user32.IsWindow(box[0]) and len(c.dialogs()) == 1, c.dialogs()
    c.twitch.devices.clear()  # 代碼過期
    c.press(c.dialog("代碼已經失效"), CANCEL)
    c.see("還沒連結 Twitch")
    c.twitch.down = True
    c.click("connect")
    c.press(c.dialog("這次沒有連結成功"), CANCEL)
    c.see("還沒連結 Twitch")
    c.twitch.down = False
    # 對話框開著、代碼還沒拿到、剛連結成功，這時候關 OBS 或切換場景群組
    c.click("connect")
    c.dialog("等待 Twitch 授權")
    assert c.stop() < 2
    c.no_dialog(0)
    c.start()
    c.twitch.hang.set()
    count = len(c.twitch.requests)
    c.click("connect")
    wait(lambda: len(c.twitch.requests) > count, "正在拿代碼")
    assert c.stop() < 2.5
    c.no_dialog(0)
    c.twitch.hang.clear()
    c.start()
    c.click("connect")
    c.dialog("等待 Twitch 授權")
    c.twitch.approve()
    c.dialog("已經連結 Twitch 帳號：streamer")
    assert c.stop() < 2
    c.no_dialog(0)


def case_clip_errors(c):
    c.link()
    c.twitch.live = False
    c.twitch.say("a", "!名言 沒開台")
    c.see("上一支剪輯建立失敗：現在沒有開台")
    c.twitch.live = True
    c.twitch.bad_titles.add("被擋的標題")
    c.twitch.say("a", "!名言 被擋的標題")
    wait(lambda: c.twitch.clips, "不帶標題再剪一次")
    assert "title" not in c.twitch.clips[0], c.twitch.clips
    c.host.call("streaming", "STARTED")
    c.twitch.say("a", "!名言 剛開播")
    c.see("剛開播不到 15 秒")
    c.host.call("streaming", "STOPPED")
    c.twitch.clips_allowed = False
    c.twitch.say("a", "!名言 不給剪")
    c.see("頻道沒有開放剪輯")
    rows = c.rows(4)
    assert [r[2] for r in rows] == ["沒開台", "被擋的標題", "剛開播", "不給剪"]
    assert [bool(r[3]) for r in rows] == [False, True, False, False], rows
    wait(lambda: len(c.twitch.messages) == 4, "沒有剪輯也要回覆")
    # 關掉剪輯與回覆
    c.stop()
    c.start(clip=False, reply=False)
    c.see("正在記錄 streamer")
    c.twitch.say("a", "!名言 只記錄")
    assert c.rows(5)[4][3] == ""
    time.sleep(1)
    assert len(c.twitch.messages) == 4 and len(c.twitch.clips) == 1
    c.stop()
    c.start(template="")
    c.see("正在記錄 streamer")
    c.twitch.say("a", "!名言 回覆內容留空")
    c.rows(6)
    time.sleep(1)
    assert len(c.twitch.messages) == 4 and "回覆沒有送出" not in c.page()
    c.stop()


def case_excel(c):
    c.start(channel="streamer")
    c.see("正在記錄 streamer")
    c.twitch.say("a", "!名言 一")
    c.rows(1)
    opened = excel(c.csv)
    c.twitch.say("a", "!名言 二")
    c.twitch.say("b", "!名言 三")
    c.see("檔案正被別的程式開著")
    wait(lambda: os.path.exists(c.unsaved) and "三" in read(c.unsaved), "先放旁邊")
    kernel32.CloseHandle(opened)
    assert [r[2] for r in c.rows(3)] == ["一", "二", "三"]
    wait(lambda: not os.path.exists(c.unsaved), "旁邊那份刪掉")
    assert "檔案正被別的程式開著" not in c.page()
    # 開著 Excel 就關 OBS：下次補寫
    opened = excel(c.csv)
    c.twitch.say("a", "!名言 四")
    wait(lambda: os.path.exists(c.unsaved) and "四" in read(c.unsaved), "先放旁邊")
    c.stop()
    kernel32.CloseHandle(opened)
    c.start(channel="streamer")
    assert [r[2] for r in c.rows(4)] == ["一", "二", "三", "四"]
    c.see_csv("裡面有 4 則名言")
    c.stop()


def case_old_csv(c):
    old = 'Timestamp,Username,Quote\r\n2024-05-01 20:00:00,a,"有逗號, 和\r\n換行"\r\n2024-05-02 20:00:00,b,最後一行沒有換行'
    save(c.csv, old)
    opened = excel(c.csv)
    c.start(channel="streamer")
    c.see("檔案正被別的程式開著")
    time.sleep(7)  # 會重試兩次以上
    assert [read(f) for f in c.backups()] == [old], "還不能寫也要先備份，但不能每重試一次就多一份"
    kernel32.CloseHandle(opened)
    c.see("正在記錄 streamer")
    c.twitch.say("c", "!名言 新的")
    rows = c.rows(3)
    assert [len(r) for r in rows] == [4, 4, 4], rows
    assert rows[0][:3] == ["2024-05-01 20:00:00", "a", "有逗號, 和\r\n換行"], rows
    assert rows[1][2] == "最後一行沒有換行" and rows[2][2] == "新的", rows
    assert [read(f) for f in c.backups()] == [old], c.backups()
    c.stop()
    # 有標題列、最後一行沒有換行
    open(c.csv, "a", encoding="utf-8", newline="").write("2024-05-03 20:00:00,d,手動加的,")
    c.start(channel="streamer")
    c.see("正在記錄 streamer")
    c.twitch.say("c", "!名言 再一則")
    assert [r[2] for r in c.rows(5)][3:] == ["手動加的", "再一則"]
    c.stop()


def case_broken_csv(c):
    """舊插件把第一則名言當成標題列，在後面接上 Clip。打開就自動修好，原檔留一份"""
    old = "2026-01-01 17:53:23,a,第一則,Clip\n2026-01-01 18:09:16,b,第二則,\n2026-01-03 20:00:00,c,第三則,https://www.twitch.tv/x/clip/y\n"
    save(c.csv, old)
    c.start(channel="streamer")
    fixed = "Timestamp,Username,Quote,Clip\n" + old.replace("第一則,Clip", "第一則,")
    wait(lambda: read(c.csv) == fixed, "還沒有新的名言，就先修好")
    assert [read(f) for f in c.backups()] == [old]
    c.see("正在記錄 streamer")
    c.twitch.say("d", "!名言 第四則")
    assert [r[2] for r in c.rows(4)] == ["第一則", "第二則", "第三則", "第四則"]
    # 設定頁開過之後，檔案被別的程式改了會自己發現，不用等下一則名言或再打開設定頁
    head, rest = read(c.csv).split("\n", 1)
    save(c.csv, rest)
    wait(lambda: read(c.csv) == head + "\n" + rest, "標題列自己補回去", 5)
    c.stop()


def case_backup(c):
    """每次執行都先備份 CSV。內容和上一份一樣就不重複存；只留最近 30 份和最早的那一份"""
    head, one = "Timestamp,Username,Quote,Clip\n", "2026-01-01 00:00:00,a,第一則,\n"

    def run_once():
        c.start(channel="streamer")
        c.see("正在記錄 streamer")
        c.stop()

    save(c.csv, head + one)
    c.start(channel="streamer")
    c.see("正在記錄 streamer")
    c.twitch.say("a", "!名言 第二則")
    c.rows(2)
    assert [read(f) for f in c.backups()] == [head + one], "要在寫入之前備份"
    assert re.fullmatch(r"名言 \d{4}-\d\d-\d\d \d\d\.\d\d\.\d\d\.csv", os.path.basename(c.backups()[0])), c.backups()
    opened = excel(c.csv)  # 被鎖住之後會重新檢查檔案，但同一次執行不用再備份
    c.twitch.say("a", "!名言 第三則")
    c.see("檔案正被別的程式開著")
    kernel32.CloseHandle(opened)
    c.rows(3)
    assert len(c.backups()) == 1, c.backups()
    c.stop()
    three = read(c.csv)
    for _ in range(2):  # 第二次沒有新的名言
        run_once()
        assert [read(f) for f in c.backups()] == [head + one, three], c.backups()

    # 太多份：刪掉中間的，不是我們的檔案不能動
    folder = os.path.dirname(c.backups()[0])
    others = ["名言 筆記.csv", "名言 2025-01-01 00.00.00 - 複製.csv", "名言2 2025-01-01 00.00.00.csv", "名言 2025-01-01 00.00.00.csv.txt"]
    for name in others:
        save(os.path.join(folder, name), name)
    for i in range(40):
        save(os.path.join(folder, "名言 2025-01-01 00.00.%02d.csv" % i), str(i))
    used = "名言 2025-01-01 00.00.05.csv"  # 使用者直接拿這份備份來記名言，過了一陣子又換回原本的檔案
    save(os.path.join(folder, used), used)
    os.utime(os.path.join(folder, used), (time.time() + 3600,) * 2)
    others.append(used)
    save(c.csv, three + one)
    run_once()
    left = [f for f in c.backups() if os.path.basename(f) not in others]
    assert [read(f) for f in left] == ["0"] + [str(i) for i in range(13, 40)] + [head + one, three, three + one], left
    assert all(read(os.path.join(folder, name)) == name for name in others)

    # 同一秒已經有一份：不能蓋掉
    taken = [os.path.join(folder, time.strftime("名言 %Y-%m-%d %H.%M.%S.csv", time.localtime(time.time() + i))) for i in range(10)]
    for path in taken:
        save(path, "別動我")
    save(c.csv, three)
    run_once()
    assert all(read(path) == "別動我" for path in taken)
    assert read(max(f for f in c.backups() if os.path.basename(f) not in others)) == three


def case_choose_csv(c):
    """中途改選別的檔案：不用等名言進來，就先備份，也先確定寫得進去"""
    c.start(channel="streamer")
    c.see("正在記錄 streamer")
    c.see_csv("還沒有這個檔案")
    assert not c.backups()
    old = "Timestamp,Username,Quote\r\n2024-01-01 10:00:00,a,舊的\r\n"
    ours = os.path.join(c.tmp, "舊插件", "quotes.csv")
    save(ours, old)
    began = time.monotonic()
    c.choose(ours)
    c.see_csv("裡面有 1 則名言")
    assert time.monotonic() - began < 1, "選了檔案要馬上看得到"
    assert read(ours) != old, "修好舊格式"
    assert [read(f) for f in c.backups()] == [old]
    c.twitch.say("a", "!名言 接在後面")
    assert [r[2] for r in c.rows(2)] == ["舊的", "接在後面"]
    c.see_csv("裡面有 2 則名言")
    two = read(ours)
    save(ours, two + "2026-01-01 00:00:00,a,在 Excel 加的,\n")  # 別的程式改過，打開設定頁時要重算
    c.see_csv("裡面有 3 則名言")
    save(ours, two)
    c.see_csv("裡面有 2 則名言")

    # 沒有權限寫，也不要複製：馬上說，不碰它
    locked = os.path.join(c.tmp, "唯讀", "quotes.csv")
    save(locked, two)
    os.chmod(locked, stat.S_IREAD)
    c.choose(locked)
    c.press(c.dialog("沒辦法寫入這個檔案"), CANCEL)
    c.see("CSV：沒有權限寫入這個位置")
    c.see_csv("▲ 沒有權限寫入這個位置")
    c.twitch.say("a", "!名言 先留著")
    c.see("記了 2 則")
    assert read(locked) == two and not c.backups()
    os.chmod(locked, stat.S_IWRITE)
    c.choose(ours)
    assert [r[2] for r in c.rows(3)] == ["舊的", "接在後面", "先留著"]
    c.see_csv("裡面有 3 則名言")
    assert "沒有權限" not in c.page()
    assert [read(f) for f in c.backups()] == [old, two]

    # 備份不了（這裡讓同名的檔案擋住資料夾）：格式舊的不動它，格式對的照樣記
    for content, message in ((old, "CSV：找不到這個資料夾"), (two, "這次沒辦法備份 CSV：找不到這個資料夾")):
        path = os.path.join(c.tmp, "不能備份%d" % len(content), "quotes.csv")
        save(path, content)
        save(os.path.join(os.path.dirname(path), "quotes-backup"), "這是檔案")
        c.choose(path)
        c.see(message)
        assert read(path) == content
    c.twitch.say("a", "!名言 沒有備份也要記")
    assert c.rows(3)[2][2] == "沒有備份也要記"
    os.chmod(locked, stat.S_IREAD)
    c.choose(locked)
    c.press(c.dialog("沒辦法寫入這個檔案"), CANCEL)
    c.see("沒有權限寫入這個位置")
    assert "沒辦法備份" not in c.page(), "上一個檔案的問題還留著"
    c.stop()
    os.chmod(locked, stat.S_IWRITE)


def case_copy_csv(c):
    """選到沒有權限寫的 CSV（舊插件的檔案常常直接放在 C:\\）：問要不要複製到別的資料夾，之後記在那一份"""
    old = "Timestamp,Username,Quote\r\n2024-01-01 10:00:00,a,舊的\r\n"
    locked, documents = os.path.join(c.tmp, "唯讀", "quotes.csv"), os.path.join(c.tmp, "文件")
    ours, setting = c.csv, lambda: c.host.call("setting", "csv_path").replace("/", "\\")
    save(locked, old)
    os.chmod(locked, stat.S_IREAD)
    save(os.path.join(documents, "quotes.csv"), "本來就有的")
    c.start(channel="streamer")
    c.see("正在記錄 streamer")

    # 「是」：複製到「文件」。那裡有同名的檔案，不能蓋掉
    c.choose(locked)
    box = c.dialog("沒辦法寫入這個檔案")
    assert locked in box[2], box
    c.see_csv("▲ 沒有權限寫入這個位置")
    c.twitch.say("a", "!名言 還沒選好")
    c.see("記了 1 則")
    c.choose(locked)  # 已經在問了，再選一次也不會多問
    time.sleep(0.5)
    assert len(c.dialogs()) == 1, c.dialogs()
    c.press(box, YES)
    c.csv = os.path.join(documents, "quotes (2).csv")
    assert [r[2] for r in c.rows(2)] == ["舊的", "還沒選好"]
    c.see_csv("裡面有 2 則名言")
    assert setting() == c.csv, "設定頁要顯示新的位置"
    assert read(os.path.join(documents, "quotes.csv")) == "本來就有的"
    assert read(locked) == old and os.listdir(os.path.dirname(locked)) == ["quotes.csv"], "原本的檔案不能動"
    assert [read(f) for f in c.backups()] == [old], c.backups()
    c.host.call("change", "cooldown", 5)  # 改別的設定，不能換回原本的檔案
    time.sleep(2)
    assert setting() == c.csv
    c.no_dialog(0)

    # 「否」：自己選。選到的地方也寫不進去就說原因，再問一次；選到一半取消也是再問一次
    c.choose(locked)
    denied, chosen = os.path.join(c.tmp, "不能寫"), os.path.join(c.tmp, "自己選的 資料夾")
    os.mkdir(denied)
    os.mkdir(chosen)
    deny(denied, "WD,AD")
    c.press(c.dialog("沒辦法寫入這個檔案"), NO)
    pick_folder(os.getpid(), denied)
    box = c.dialog("沒辦法複製到")
    assert denied in box[2] and "沒有權限寫入這個位置" in box[2] and "沒辦法寫入這個檔案" in box[2], box
    c.press(box, NO)
    c.press(c.dialog("要複製到哪個資料夾"), CANCEL)
    box = c.dialog("沒辦法寫入這個檔案")
    assert "沒辦法複製到" not in box[2], box
    c.press(box, NO)
    pick_folder(os.getpid(), chosen)
    c.csv = os.path.join(chosen, "quotes.csv")
    c.rows(1)
    c.twitch.say("a", "!名言 自己選的")
    assert [r[2] for r in c.rows(2)] == ["舊的", "自己選的"]
    c.host.call("save")  # 設定頁沒有開著：OBS 存檔時才寫進設定
    assert setting() == c.csv
    deny(denied, None)

    # 同一個檔案再選一次也要問，就算對話框才剛關掉。還沒回答就改選別的：不用問了，自己關掉
    c.choose(locked)
    box = c.dialog("沒辦法寫入這個檔案")
    with threads_stay():
        c.press(box, CANCEL)
        c.choose(locked)
    c.press(c.dialog("沒辦法寫入這個檔案"), CANCEL)
    c.see_csv("▲ 沒有權限寫入這個位置")
    c.no_dialog(1)
    c.choose(locked)
    box = c.dialog("沒辦法寫入這個檔案")
    c.choose(ours)
    wait(lambda: not user32.IsWindow(box[0]), "問題自己關掉")
    c.see_csv("還沒有這個檔案")
    c.no_dialog(0.5)

    # 正在連結帳號時也要問，兩個互不影響
    c.click("connect")
    c.dialog("等待 Twitch 授權")
    c.choose(locked)
    c.press(c.dialog("沒辦法寫入這個檔案"), CANCEL)
    c.approve()

    # 連讀都不行的檔案沒辦法複製，只說原因
    secret = os.path.join(c.tmp, "不能讀", "quotes.csv")
    save(secret, old)
    deny(secret, "RD,WD,AD")
    c.choose(secret)
    c.see_csv("▲ 沒有權限寫入這個位置")
    c.no_dialog(1)
    deny(secret, None)

    # 問到一半就關 OBS；下次開 OBS 不會再跳出來，設定頁會說
    c.choose(locked)
    c.dialog("沒辦法寫入這個檔案")
    assert c.stop() < 2
    c.start(channel="streamer")
    c.see_csv("▲ 沒有權限寫入這個位置")
    c.no_dialog(1)
    c.choose(locked)
    c.press(c.dialog("沒辦法寫入這個檔案"), NO)
    c.dialog("要複製到哪個資料夾")
    time.sleep(0.5)
    assert c.stop() < 2
    os.chmod(locked, stat.S_IWRITE)


def case_reconnect(c):
    c.start(channel="https://www.twitch.tv/Streamer")
    c.see("正在記錄 streamer")
    c.twitch.raw("PING :tmi.twitch.tv")
    wait(lambda: c.twitch.pongs == [":tmi.twitch.tv"], "PONG")
    quick = 0
    for _ in range(2):
        c.twitch.drop_chat()
        began = time.monotonic()
        wait(lambda: c.twitch.chatters, "重新連線")
        quick += time.monotonic() - began < 4
    assert quick, "斷線的當下沒有發現"  # 容許一次：Windows 偶爾不會把斷線通知送到，那就靠太久沒聲音來發現
    c.twitch.raw(":tmi.twitch.tv RECONNECT")
    c.twitch.chatters.clear()
    wait(lambda: c.twitch.chatters, "Twitch 要求重連")
    c.see("正在記錄 streamer")
    c.twitch.chat_up = False
    c.twitch.drop_chat()
    c.see("聊天室斷線，會自動重連")
    c.twitch.chat_up = True
    c.see("正在記錄 streamer")
    c.twitch.say("a", "!名言 重連後")
    c.rows(1)
    c.host.call("change", "channel", "小明台")
    c.see("找不到頻道「小明台」")
    c.host.call("change", "channel", "nosuchchannel")
    c.see("找不到頻道「nosuchchannel」", 20)
    c.host.call("change", "channel", "@other")
    c.see("正在記錄 other")
    c.twitch.say("a", "!名言 別台", channel="other")
    c.rows(2)
    assert all(nick.startswith("justinfan") and not password for nick, password in c.twitch.logins), c.twitch.logins
    c.stop()


def case_silent_connection(c):
    """連線死了卻沒有通知（電腦睡醒、換 Wi-Fi）：太久沒聲音就問一聲，沒有回應才重連"""
    c.start(channel="streamer")
    c.see("正在記錄 streamer")
    time.sleep(4)  # 安靜但有回應：不該重連
    assert len(c.twitch.logins) == 1, c.twitch.logins
    c.twitch.mute = True
    c.twitch.chatters.clear()
    c.see("聊天室斷線，會自動重連")
    c.twitch.mute = False
    wait(lambda: c.twitch.chatters, "重新連線", 30)
    c.see("正在記錄 streamer")
    c.twitch.say("a", "!名言 醒來後")
    c.rows(1)
    c.stop()


def case_messages(c):
    c.link()
    c.host.call("change", "template", "!q {quote} {clip_url}")
    c.host.call("change", "command", "!Q")
    time.sleep(2)
    for text in ("!q沒有空格", "!q", "!q   ", "嗨 !q 不算", "!q 句尾看不見的字\U000E0000", "!Q  " + "長" * 480):
        c.twitch.say("a", text)
    c.twitch.say("a", "!q 聯播別台的", source="2000")
    c.twitch.say("a", "!q 聯播自己的", source="1000")
    rows = c.rows(4)
    assert [r[2] for r in rows] == ["沒有空格", "句尾看不見的字", "長" * 480, "聯播自己的"], rows
    wait(lambda: len(c.twitch.messages) == 4, "回覆")
    time.sleep(1)
    assert len(c.rows(4)) == 4, "把自己的回覆又當成名言"
    long = c.twitch.messages[2]["message"]
    assert len(long) <= 500 and long.endswith(rows[2][3]) and "…" in long, long
    c.stop()


def case_stop_while_hanging(c):
    c.link()
    c.twitch.hang.set()
    count = len(c.twitch.requests)
    c.twitch.say("a", "!名言 關 OBS 時正在剪輯")
    wait(lambda: len(c.twitch.requests) > count, "送出剪輯請求")
    took = c.stop()
    assert took < 2.5, "關 OBS 花了 %.1f 秒" % took
    text = read(c.csv, "utf-8-sig")
    assert "關 OBS 時正在剪輯" in text, text
    c.twitch.hang.clear()


def case_two_obs(c):
    c.start(channel="streamer")
    c.see("正在記錄 streamer")
    first = c.host
    c.start(channel="streamer")
    c.see("先待命")
    assert "還沒連結" not in c.page() and c.host.call("show", "connect").startswith("(隱藏)")
    c.click("connect")  # 設定頁在待命之前就打開的話，還是按得到
    c.twitch.say("a", "!名言 只能記一次")
    c.rows(1)
    first.close()
    c.see("正在記錄 streamer")
    c.no_dialog(1)
    c.twitch.say("a", "!名言 接手")
    c.rows(2)
    c.stop()


def case_anonymous_refused(c):
    c.twitch.anonymous_ok = False
    c.link()
    assert c.twitch.logins[-1] == ("streamer", True), c.twitch.logins
    c.twitch.say("a", "!名言 用登入的身分讀")
    c.rows(1)
    c.stop()


def case_switch_account(c):
    """換身分讀聊天室的時候，正好有人一直記名言：一則都不能漏，也不能重複"""
    c.start(channel="streamer", clip=False, reply=False)
    c.see("正在記錄 streamer")
    sent = []

    def talk(until, what):
        end = time.monotonic() + 15
        while not until():
            assert time.monotonic() < end, "等不到：" + what
            sent.append("第%d則" % len(sent))
            c.twitch.say("a", "!名言 " + sent[-1])
            time.sleep(0.01)
        time.sleep(0.5)

    talk(lambda: len(sent) > 20, "先記幾則")
    assert c.twitch.logins[-1][0].startswith("justinfan")
    c.click("connect")
    c.dialog("等待 Twitch 授權")
    c.twitch.approve()
    talk(lambda: c.twitch.logins[-1] == ("streamer", True) and len(c.twitch.chatters) == 1, "改用登入的帳號讀，關掉匿名的")
    c.press(c.dialog("已經連結 Twitch 帳號"), CANCEL)
    c.click("disconnect")
    talk(lambda: c.twitch.logins[-1][0].startswith("justinfan") and len(c.twitch.chatters) == 1, "中斷連結後改回匿名")
    assert [r[2] for r in c.rows(len(sent))] == sent
    c.stop()


def case_banned_account(c):
    c.twitch.banned.add("streamer")
    c.link()  # 帳號進不了聊天室，改用匿名
    assert c.twitch.logins[-1][0].startswith("justinfan"), c.twitch.logins
    c.twitch.say("a", "!名言 照樣記得到")
    c.rows(1)
    c.stop()


def case_update(c):
    """只換掉檔案，正在跑的不動；下次開 OBS 才用新的"""
    current = read(SCRIPT)
    old = re.search(r'local VERSION = "(.+?)"', current).group(1)
    plain = lambda v: current.replace('local VERSION = "%s"' % old, 'local VERSION = "%s"' % v)
    author, stranger = Signer(), Signer()
    test = json.loads(os.environ["QTC_TEST"])
    os.environ["QTC_TEST"] = json.dumps({**test, "update_key": author.key})
    version = lambda v: author.sign(plain(v))
    c.script = os.path.join(c.tmp, "腳本 資料夾", "quotes-to-csv.lua").replace("\\", "/")
    os.makedirs(os.path.dirname(c.script))
    open(c.script, "w", encoding="utf-8", newline="").write(current)
    tried = lambda: sum(r[1] == "/update.lua" for r in c.twitch.requests)

    c.twitch.update = version("99.0.0")
    c.start(channel="streamer", auto_update=False)
    c.see("正在記錄 streamer")
    time.sleep(2)
    assert not tried(), "關掉自動更新還是去問了"
    c.stop()
    good = version("99.0.0")
    tampered = good.replace("local MAX_MESSAGE = 500", "local MAX_MESSAGE = 501")
    assert tampered != good
    # 沒有簽章、別人簽的、簽完被改過、拿舊版的簽章、舊版、同一版、下載到一半、後面多了東西
    for bad in (None, plain("99.0.0"), stranger.sign(plain("99.0.0")), tampered, plain("99.0.0") + version("98.0.0").splitlines(True)[-1],
                version("0.0.1"), author.sign(current), good[:20000], good + "os.execute('calc')\n", "<html>"):
        c.twitch.update = bad
        before = tried()
        c.start(channel="streamer")
        wait(lambda: tried() > before, "檢查更新")
        time.sleep(0.3)
        c.stop()
        assert read(c.script) == current, "換成了不該換的內容"

    c.twitch.update = version("99.0.0")
    opened = excel(c.script)
    c.start(channel="streamer")
    c.see("有新版 99.0.0，但是沒辦法自動更新")
    kernel32.CloseHandle(opened)
    c.stop()
    c.start(channel="streamer")
    c.see("已經下載新版 99.0.0")
    assert read(c.script) == c.twitch.update and read(os.path.join(c.data, "previous-version.lua")) == current
    c.twitch.say("a", "!名言 更新後照常記錄")
    c.rows(1)
    c.stop()
    c.start(channel="streamer")
    assert "99.0.0" in c.host.call("script_description")
    c.see("正在記錄 streamer")
    c.stop()


def case_english(c):
    os.environ["QTC_LOCALE"] = "en-US"
    c.start()
    c.see("No channel yet")
    assert c.host.call("show", "connect") == "Connect Twitch account"
    c.click("connect")
    c.dialog("The Twitch authorization page is open")
    c.twitch.approve()
    c.press(c.dialog("Connected to Twitch as streamer"), CANCEL)
    c.see("Recording streamer's chat")
    c.twitch.say("a", "!quote hello")
    assert c.rows(1)[0][2] == "hello"
    wait(lambda: c.twitch.messages, "回覆")
    assert c.twitch.messages[0]["message"].startswith('"hello" by 小明台 on '), c.twitch.messages
    c.twitch.live = False
    c.twitch.say("a", "!quote offline")
    c.see("Couldn't create the last clip: the channel isn't live")
    assert not re.search("[\u3400-\u9fff]", c.page()), c.page()
    assert c.host.call("setting", "command") == "!quote"  # 存下來了，之後換語言也不會變
    c.stop()


def case_cooldown(c):
    c.start(channel="streamer", cooldown=30)
    c.see("正在記錄 streamer")
    t = time.time()
    for text, after in (("第一則", 0), ("太快", 1), ("還是太快", 29.5), ("可以了", 30.5), ("又太快", 59), ("再一則", 61)):
        c.twitch.say("a", "!名言 " + text, sent_at=t + after)
    assert [r[2] for r in c.rows(3)] == ["第一則", "可以了", "再一則"]
    c.stop()


def case_who(c):
    """沒勾的身分用指令：不記、不回覆，也不算進冷卻時間"""
    def everyone(text):
        for role in ("", "subscriber", "vip", "moderator", "broadcaster"):
            c.twitch.say(role or "viewer", "!名言 " + text, role=role)
    c.start(channel="streamer")
    c.see("正在記錄 streamer")
    everyone("預設誰都可以")
    c.rows(5)
    for role in ("viewer", "subscriber", "vip"):
        c.host.call("change", "who_" + role, False)
    time.sleep(0.5)  # 等它套用
    everyone("只剩 MOD 和實況主")
    assert [r[1] for r in c.rows(7)[5:]] == ["moderator", "broadcaster"]
    c.host.call("change", "cooldown", 60)
    c.host.call("change", "who_moderator", False)
    time.sleep(0.5)
    everyone("只剩實況主")
    assert [r[1] for r in c.rows(7)[5:]] == ["moderator", "broadcaster"], "前一則才剛記，還在冷卻"
    c.twitch.say("a", "!名言 冷卻完", role="", sent_at=time.time() + 61)
    c.twitch.say("streamer", "!名言 冷卻完", role="broadcaster", sent_at=time.time() + 62)
    assert c.rows(8)[7][1] == "streamer"
    assert "一個都沒勾" not in c.click("refresh")
    c.host.call("change", "who_broadcaster", False)
    c.see("一個都沒勾")
    c.stop()


def case_offline(c):
    """預設沒開台就不記。這個 OBS 開播中，或 Twitch 說有開台，都算開台；問不到就照記"""
    c.start(channel="streamer", allow_offline=False)
    c.see("但是沒有開台")
    c.twitch.say("a", "!名言 沒連結也沒開播")
    time.sleep(0.5)
    c.host.call("streaming", "STARTED")
    c.see("正在記錄 streamer")
    c.twitch.say("a", "!名言 這個 OBS 開播了")
    c.rows(1)
    c.host.call("streaming", "STOPPED")
    c.see("但是沒有開台")
    c.twitch.say("a", "!名言 停播了")
    c.click("connect")
    c.approve()
    c.see("正在記錄 streamer")  # 剛連結就馬上問。Twitch 說有開台：可能是從別台電腦開播
    c.twitch.say("a", "!名言 別台電腦開播")
    c.rows(2)
    c.stop()
    c.twitch.live = False
    c.start(allow_offline=False)
    c.see("但是沒有開台")
    c.twitch.say("a", "!名言 Twitch 說沒開台")
    time.sleep(6)
    c.twitch.live = True
    c.twitch.say("a", "!名言 剛開台")  # 不用等到下一次檢查
    assert [r[2] for r in c.rows(3)] == ["這個 OBS 開播了", "別台電腦開播", "剛開台"]
    c.stop()
    c.twitch.down = True
    c.start(allow_offline=False)
    c.see("正在記錄 streamer")
    c.twitch.say("a", "!名言 Twitch 故障，問不到")
    c.rows(4)
    c.stop()


def case_elsewhere(c):
    """自己的 OBS 沒在開播（記別人的聊天室、從別台電腦開播），只能問 Twitch：換頻道要馬上重問；授權失效、問不到時要照記"""
    c.link()
    c.stop()
    c.twitch.live = {"1000"}
    c.start(allow_offline=False)
    c.see("正在記錄 streamer")
    c.host.call("change", "channel", "other")
    c.see("已經連上 other 的聊天室，但是沒有開台")
    c.twitch.say("a", "!名言 對方沒開台", channel="other")
    c.host.call("change", "channel", "streamer")
    c.see("正在記錄 streamer")
    c.twitch.revoke_everything()
    c.twitch.say("a", "!名言 失效前")  # 要剪輯時才發現失效
    c.see("Twitch 授權失效")
    c.twitch.say("a", "!名言 失效後")
    c.rows(2)
    c.stop()
    c.start(allow_offline=False)
    c.press(c.dialog("授權已經失效"), CANCEL)
    c.see("正在記錄 streamer")
    c.twitch.say("a", "!名言 下次開 OBS，還沒重新連結")
    assert [r[2] for r in c.rows(3)] == ["失效前", "失效後", "下次開 OBS，還沒重新連結"]
    c.stop()


def case_foreign(c):
    """場景檔可能是別人給的：頻道不是連結的帳號時，按過「允許」才在那裡剪輯、發言"""
    c.start(channel="other")
    c.click("connect")
    c.approve()
    c.see("other 不是你連結的帳號")
    c.twitch.say("a", "!名言 還沒允許", channel="other")
    assert c.rows(1)[0][3] == "" and not c.twitch.messages and not c.twitch.clips
    assert "不是你連結的帳號" not in c.click("allow")
    c.twitch.say("a", "!名言 允許了", channel="other")
    assert c.rows(2)[1][3]
    wait(lambda: len(c.twitch.messages) == 1, "回覆")
    c.stop()
    c.start(channel="other")  # 重開之後記得
    c.see("正在記錄 other")
    assert "不是你連結的帳號" not in c.click("refresh")
    c.stop()


def case_bad_settings(c):
    """壞掉或別人動過手腳的設定：不能寫到別種檔案，太長也要能啟動，也不能換掉設定頁上的說明"""
    target = os.path.join(c.tmp, "x.bat")
    with open(target, "w", newline="\n") as f:
        f.write("echo 1\n")
    c.start(channel="streamer", csv_path=target.replace("\\", "/"), template="長" * 20000)
    c.see("檔名要以 .csv 結尾")
    c.see("正在記錄 streamer")
    c.twitch.say("a", "!名言 x&calc")
    c.see("記了 1 則")
    assert read(target) == "echo 1\n"
    c.stop()
    c.start(channel="streamer")  # 換回 .csv，剛才那則要補進去
    assert c.rows(1)[0][2] == "x&calc"
    names = c.host.call("infos").split()
    assert len(names) > 8 and "status" in names, names
    c.stop()
    c.start(channel="streamer", **{name: '<a href="https://example.com">假的</a>' for name in names})
    fake = [name for name in names if "假的" in c.host.call("show", name)]
    assert not fake, fake
    c.stop()


def case_report(c):
    """「複製診斷資訊」：該有的都有，不該寄出去的都沒有。順便檢查出問題時記錄檔裡看得到原因"""
    save(os.path.join(c.logs, "2026-01-01 20-00-00.txt"), "20:00:00.000: CPU Name: 祕密\r\n20:00:01.000: [quotes-to-csv] 上次開 OBS 的\r\n"
         "20:00:02.000: ==== Streaming Start ====\r\n20:00:03.000: \t- source: '祕密' (window_capture)\r\n")
    save(os.path.join(c.logs, "2026-01-02 20-00-00.txt"), "沒有關係的\r\n")
    c.log = os.path.join(c.logs, "2026-01-03 20-00-00.txt")
    with stderr_to(c.log):  # 假裝是 OBS 正在寫的記錄檔
        report_problems(c)
    c.stop()
    os.remove(c.clipboard)
    os.mkdir(c.clipboard)  # 複製不了
    c.start(channel="streamer")
    c.click("copy_report")
    assert "沒辦法複製" in c.host.call("last", "report_help1")
    c.stop()


@contextlib.contextmanager
def stderr_to(path):
    before = os.dup(2)
    with open(path, "wb") as f:
        os.dup2(f.fileno(), 2)
    try:
        yield
    finally:
        os.dup2(before, 2)


def report_problems(c):
    lines = lambda: [line for line in read(c.log).splitlines() if "[quotes-to-csv]" in line]
    logged = lambda text: wait(lambda: any(text in line for line in lines()), lambda: "記錄「%s」，現在有：%s" % (text, lines()), 20)
    name = os.path.basename(os.path.expanduser("~"))
    c.csv = os.path.join(c.tmp, name, "名言.csv")
    c.link()
    c.twitch.say("secret_viewer", "!名言 祕密的名言")
    c.rows(1)
    c.see("最後一則：祕密的名言")
    opened = excel(c.csv)
    c.twitch.say("secret_viewer", "!名言 祕密的名言")
    c.see("檔案正被別的程式開著")
    time.sleep(3.5)  # 會重試一次，不能又記一次
    kernel32.CloseHandle(opened)
    c.rows(2)
    c.twitch.say("secret_viewer", "!名言 祕密的名言", source="2000")
    c.host.call("change", "who_viewer", False)
    time.sleep(0.5)
    for _ in range(3):
        c.twitch.say("secret_viewer", "!名言 祕密的名言")
    c.host.call("change", "cooldown", 60)
    time.sleep(0.5)
    c.twitch.say("mod", "!名言 祕密的名言", role="moderator")
    logged("still in the cooldown")
    c.twitch.live = False
    c.host.call("change", "cooldown", 0)
    c.host.call("change", "allow_offline", False)
    time.sleep(6)
    c.twitch.say("mod", "!名言 祕密的名言", role="moderator")
    logged("isn't live")
    c.twitch.drop_chat()
    logged("lost the connection")
    c.see("已經連上 streamer 的聊天室")
    page = c.click("copy_report")
    assert "已經複製" in c.host.call("last", "report_help1")
    report, version = read(c.clipboard), re.search(r'local VERSION = "(.*?)"', read(SCRIPT)).group(1)
    for wanted in ("發生了什麼事", "大概幾點", "OBS Quotes " + version, "OBS 33.0.3, Windows 1", ", zh-TW\n", "● Twitch 已連結：streamer", "● 裡面有 2 則名言",
                   "頻道網址或 Twitch ID = \n", "指令 = !名言\n", "/…/名言.csv\n", "[ ] 一般觀眾\n", "[x] 訂閱者\n", "[x] 建立剪輯", "長度（秒） = 60\n",
                   "2026-01-01 20-00-00.txt\n20:00:01.000: [quotes-to-csv] 上次開 OBS 的\n20:00:02.000: ==== Streaming Start ====\n\n2026-01-03 20-00-00.txt\n",
                   "[quotes-to-csv] version " + version, "recording chat #streamer as streamer"):
        assert wanted in report, "少了「%s」：\n%s" % (wanted, report)
    for wanted in ("can't write the CSV file: Windows error 32", "the CSV file can be written now", "ignored a command: sent in another channel",
                   "ignored a command: the viewer's role isn't checked", "ignored a command: still in the cooldown", "ignored a command: the channel isn't live",
                   "lost the connection to chat"):
        assert report.count(wanted) == 1, "要剛好一次「%s」：\n%s" % (wanted, report)
    for secret in ("祕密", "secret_viewer", "/%s/" % name, "\\%s\\" % name, *c.twitch.access, *c.twitch.refresh):
        assert secret.lower() not in report.lower(), "不該有「%s」：\n%s" % (secret, report)
    assert "祕密" in page  # 設定頁上照樣看得到最後一則


def case_clipboard(c):
    """真的剪貼簿。換到自己的 window station，那裡有另一個剪貼簿，不會動到使用者的"""
    station = user32.CreateWindowStationW(None, 0, 0x37F, None)
    assert station and user32.SetProcessWindowStation(station) and user32.SetThreadDesktop(user32.CreateDesktopW("qtc", None, None, 0, 0x10000000, None))
    c.start(channel="streamer")
    c.see("正在記錄 streamer")
    ready, done = threading.Event(), threading.Event()

    def someone_else():
        assert user32.OpenClipboard(None)
        ready.set()
        done.wait()
        user32.CloseClipboard()
    other = threading.Thread(target=someone_else)
    other.start()
    ready.wait()
    c.click("copy_report")
    assert "沒辦法複製" in c.host.call("last", "report_help1")
    done.set()
    other.join()
    c.click("copy_report")
    assert "已經複製" in c.host.call("last", "report_help1")
    assert user32.OpenClipboard(None)
    text = ctypes.wstring_at(kernel32.GlobalLock(user32.GetClipboardData(13)))
    user32.CloseClipboard()
    assert text.startswith("發生了什麼事") and "\r\n● 正在記錄 streamer 的聊天室" in text and text.endswith("no log\r\n"), text
    c.stop()


def case_reload(c):
    c.start(channel="streamer")
    c.see("正在記錄 streamer")
    c.host.call("added")
    time.sleep(1)
    c.see("正在記錄 streamer", 3)
    c.twitch.say("viewer", "!名言 重新載入之後")
    assert c.rows(1)[0][2] == "重新載入之後"
    c.stop()
    slowest = 0
    for i in range(24):
        c.start(channel="streamer")
        if i % 4 == 0:
            c.see("正在記錄 streamer")
        elif i % 4 == 1:
            time.sleep(0.15)
        slowest = max(slowest, c.stop())
    assert slowest < 2, slowest
    print("重新載入 24 次，最慢 %.2f 秒" % slowest)


# ---- 執行 ----

# 太久沒聲音就問一聲的秒數（平常 60）；開 OBS 後多久檢查更新（平常 30）
SPEED_UP = {"silent_connection": {"ping_after": 1}, "reconnect": {"ping_after": 5}, "update": {"update_after": 0.5}, "clipboard": {"clipboard": False}}


def run_case(name):
    sys.path.insert(0, HERE)
    with tempfile.TemporaryDirectory(prefix="qtc-", ignore_cleanup_errors=True) as tmp:
        case = Case(tmp, **SPEED_UP.get(name, {}))
        globals()["case_" + name](case)
        assert not case.dialogs(), "留下了對話框"


def run_all(names):
    failed = 0
    env = {**os.environ, "PYTHONIOENCODING": "utf-8", "PYTHONDONTWRITEBYTECODE": "1"}
    running = {n: subprocess.Popen([sys.executable, __file__, "--case", n], stdout=subprocess.PIPE,
                                   stderr=subprocess.STDOUT, env=env) for n in names}
    for name, process in running.items():
        try:
            output = process.communicate(timeout=120)[0].decode("utf-8", "replace")
        except subprocess.TimeoutExpired:
            process.kill()
            output = "超過 120 秒\n" + process.communicate()[0].decode("utf-8", "replace")
        ok = process.returncode == 0
        failed += not ok
        print(("過　 " if ok else "失敗 ") + name, flush=True)
        if not ok or "-v" in sys.argv:
            print("    " + output.strip().replace("\n", "\n    "), flush=True)
    print("%d 個情境，%d 個失敗" % (len(names), failed), flush=True)
    return 1 if failed else 0


def on_hidden_desktop(script, args):
    class StartupInfo(ctypes.Structure):
        _fields_ = [("cb", c_uint32), ("r1", c_wchar_p), ("desktop", c_wchar_p), ("title", c_wchar_p)] \
            + [(n, c_uint32) for n in ("x", "y", "w", "h", "cx", "cy", "fill", "flags")] \
            + [("show", ctypes.c_uint16), ("r2", ctypes.c_uint16), ("r3", c_void_p)] \
            + [(n, c_void_p) for n in ("stdin", "stdout", "stderr")]

    class ProcessInfo(ctypes.Structure):
        _fields_ = [("process", c_void_p), ("thread", c_void_p), ("pid", c_uint32), ("tid", c_uint32)]

    kernel32.GetStdHandle.restype = c_void_p
    kernel32.SetHandleInformation.argtypes = [c_void_p, c_uint32, c_uint32]
    kernel32.WaitForSingleObject.argtypes = [c_void_p, c_uint32]
    kernel32.GetExitCodeProcess.argtypes = [c_void_p, c_void_p]
    desktop = "qtc-tests-" + secrets.token_hex(4)  # 同時開好幾個時，名稱不能一樣
    handle = user32.CreateDesktopW(desktop, None, None, 0, 0x10000000, None)
    assert handle, ctypes.get_last_error()
    info = StartupInfo(cb=ctypes.sizeof(StartupInfo), desktop=desktop, flags=0x100)
    for field, number in (("stdin", -10), ("stdout", -11), ("stderr", -12)):
        std = kernel32.GetStdHandle(number)
        kernel32.SetHandleInformation(std, 1, 1)
        setattr(info, field, std)
    result, command = ProcessInfo(), subprocess.list2cmdline([sys.executable, os.path.abspath(script), "--hidden", *args])
    assert kernel32.CreateProcessW(None, ctypes.create_unicode_buffer(command), None, None, True, 0, None, None,
                                   ctypes.byref(info), ctypes.byref(result)), ctypes.get_last_error()
    kernel32.WaitForSingleObject(result.process, 0xFFFFFFFF)
    code = c_uint32()
    kernel32.GetExitCodeProcess(result.process, ctypes.byref(code))
    return code.value


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8")
    arguments = sys.argv[1:]
    if arguments[:1] == ["--case"]:
        run_case(arguments[1])
    elif arguments[:1] == ["--hidden"]:
        every = [n[5:] for n in globals() if n.startswith("case_")]
        wanted = [a for a in arguments[1:] if a != "-v"]
        sys.exit(run_all(wanted or every))
    else:
        sys.exit(on_hidden_desktop(__file__, arguments))
