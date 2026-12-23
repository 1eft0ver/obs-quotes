"""在真的 OBS 裡跑一遍。分成兩半同時跑，約 1 分鐘：
    recording  跟著 OBS 啟動、設定頁、連結、記名言、掉不掉格、切換場景群組、關閉
    choosing   選 CSV、寫不進去時複製到別的地方、授權失效、英文版

    python tests\\real_obs.py [放截圖的資料夾]

各用一份可攜式的 OBS 副本，設定全新、開在隱藏的桌面，不會動到正在用的 OBS。
副本放在 %LOCALAPPDATA%\\Temp\\qtc-obs 和 qtc-obs-2（各約 590 MB），用完可以刪。
要用別的版本跑，就把它的 zip 解開，環境變數 OBS_BIN 給它的 bin\\64bit，QTC_OBS 給另一個放副本的資料夾。
"""
import ctypes
import glob
import json
import os
import shutil
import struct
import subprocess
import sys
import threading
import time
import zlib
from concurrent.futures import ThreadPoolExecutor
from ctypes import c_int, c_uint32, c_void_p

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from mock_twitch import Twitch
from run import (CANCEL, HERE, NO, OBS_BIN, SCRIPT, YES, children, class_of, deny, dialog, dialogs, excel, on_hidden_desktop, press, read,
                 set_text, text_of, user32, wait, windows)

INSTALLED = os.path.dirname(os.path.dirname(OBS_BIN))
BEGAN = time.monotonic()


def use_copy(folder):
    global COPY, CONFIG, DATA, CSV
    COPY, CONFIG, DATA = folder, os.path.join(folder, "config", "obs-studio"), os.path.join(folder, "qtc-data")
    CSV = os.path.join(DATA, "名言.csv")


use_copy(os.environ.get("QTC_OBS") or os.path.join(os.environ["LOCALAPPDATA"], "Temp", "qtc-obs"))  # 要同時跑兩個就各給一個資料夾
# 量畫面用的腳本。也讓 OBS 啟動得像場景很多時一樣慢：腳本已經在跑，主視窗還沒出現
PROBE = '''
local obs, ffi = obslua, require("ffi")
ffi.cdef("void Sleep(uint32_t);")
function script_load()
  if os.clock() < 10 then ffi.C.Sleep(1500) end
  obs.timer_add(function()
    local f = io.open(os.getenv("QTC_PROBE"), "w")
    f:write(obs.obs_get_total_frames(), " ", obs.obs_get_lagged_frames(), " ", obs.obs_get_average_frame_time_ns() / 1e6)
    f:close()
  end, 200)
end
'''

gdi32 = ctypes.WinDLL("gdi32")
for function in ("GetDC",):
    getattr(user32, function).argtypes, getattr(user32, function).restype = [c_void_p], c_void_p
user32.PrintWindow.argtypes = [c_void_p, c_void_p, c_uint32]
user32.GetWindowRect.argtypes = [c_void_p, c_void_p]
user32.IsWindowEnabled.argtypes = [c_void_p]
user32.SendMessageTimeoutW.argtypes = [c_void_p, c_uint32, c_void_p, c_void_p, c_uint32, c_uint32, c_void_p]
user32.GetParent.argtypes, user32.GetParent.restype = [c_void_p], c_void_p
kernel32 = ctypes.WinDLL("kernel32")
kernel32.CreateMutexW.argtypes, kernel32.CreateMutexW.restype = [c_void_p, c_int, ctypes.c_wchar_p], c_void_p
kernel32.WaitForSingleObject.argtypes = [c_void_p, c_uint32]
kernel32.ReleaseMutex.argtypes = kernel32.CloseHandle.argtypes = [c_void_p]
gdi32.CreateCompatibleDC.argtypes, gdi32.CreateCompatibleDC.restype = [c_void_p], c_void_p
gdi32.CreateCompatibleBitmap.argtypes, gdi32.CreateCompatibleBitmap.restype = [c_void_p, c_int, c_int], c_void_p
gdi32.SelectObject.argtypes = [c_void_p, c_void_p]
gdi32.GetDIBits.argtypes = [c_void_p, c_void_p, c_uint32, c_uint32, c_void_p, c_void_p, c_uint32]


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)


def set_ini(before, after):
    """改 OBS 的設定。31 版起分成兩個檔，兩個都放一樣的內容，新舊版就都讀得到"""
    for name in ("global.ini", "user.ini"):
        path = os.path.join(CONFIG, name)
        write(path, read(path).replace(before, after))


def prepare():
    own = ["/XD", INSTALLED + r"\obs-plugins"] if os.path.isdir(INSTALLED + r"\core") else []  # 33 版起，這裡只有自己裝的外掛，不帶
    subprocess.run(["robocopy", INSTALLED, COPY, "/E", "/MT:16", "/XF", "*.pdb", "uninstall.exe", *own], stdout=subprocess.DEVNULL)  # 已經有的會略過
    for folder in (CONFIG, DATA):
        shutil.rmtree(folder, ignore_errors=True)
    os.makedirs(DATA)
    for name in ("global.ini", "user.ini"):
        write(os.path.join(CONFIG, name), "[General]\nPre19Defaults=false\nPre31Migrated=true\nEnableAutoUpdates=false\nLastVersion=553648131\n"
              "InfoIncrement=999999\nFirstRun=true\nLanguage=zh-TW\n[Basic]\nProfile=測試\nProfileDir=test\nSceneCollection=主要\nSceneCollectionFile=main\n")
    write(CONFIG + r"\basic\profiles\test\basic.ini", "[General]\nName=測試\n[Video]\nBaseCX=1280\nBaseCY=720\nOutputCX=1280\nOutputCY=720\nFPSCommon=60\n")
    script = os.path.join(DATA, "OBS 腳本", "quotes-to-csv.lua").replace("\\", "/")  # 路徑有中文和空格是常態
    write(script, read(SCRIPT))
    probe = os.path.join(DATA, "zz-probe.lua").replace("\\", "/")
    write(probe, PROBE)
    scene = {"id": "scene", "name": "場景", "settings": {"items": []}}
    for file, name, scripts in (
            ("main", "主要", [{"path": script, "settings": {"csv_path": CSV.replace("\\", "/")}}, {"path": probe, "settings": {}}]),
            ("other", "還沒加腳本的群組", [])):
        write(CONFIG + r"\basic\scenes\%s.json" % file, json.dumps({
            "name": name, "current_scene": "場景", "current_program_scene": "場景", "scene_order": [{"name": "場景"}],
            "sources": [scene], "modules": {"scripts-tool": scripts}}, ensure_ascii=False, indent=4))


class Obs:
    every = []

    def __init__(self, twitch):
        self.every.append(self)
        test = {**twitch.endpoints(), "data_dir": os.path.join(DATA, "設定"), "documents": os.path.join(DATA, "文件"), "no_browser": True,
                "instance": "real-%d" % os.getpid()}
        env = {**os.environ, "QTC_TEST": json.dumps(test), "QTC_PROBE": os.path.join(DATA, "probe.txt")}
        folder = os.path.join(COPY, "bin", "64bit")
        self.began = time.monotonic()
        self.process = subprocess.Popen(
            [os.path.join(folder, "obs64.exe"), "--portable", "--multi", "--disable-updater",
             "--disable-missing-files-check", "--only-bundled-plugins"], cwd=folder, env=env)
        self.pid = self.process.pid
        threading.Thread(target=self.watch, args=(CONFIG + r"\crashes",), daemon=True).start()
        self.shell = subprocess.Popen(["powershell", "-NoProfile", "-ExecutionPolicy", "Bypass", "-File", os.path.join(HERE, "uia.ps1")],
                                      stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, encoding="utf-8", errors="replace")

    def watch(self, crashes):
        """當掉的 OBS 會停在錯誤視窗，問它的視窗什麼都不會回。把它關掉，測試才會馬上失敗"""
        while self.process.poll() is None:
            if glob.glob(crashes + r"\*"):
                print("OBS 當掉了，記錄在", crashes, flush=True)
                self.process.kill()
            time.sleep(0.5)

    def window(self, title, seconds=20):
        return wait(lambda: next((h for h in windows(self.pid) if user32.IsWindowVisible(h) and text_of(h).startswith(title)
                                  and not text_of(h).startswith("OBS Quotes")), None),  # 那是腳本的對話框
                    lambda: "視窗「%s」，現在有：%s" % (title, [text_of(h) for h in windows(self.pid) if user32.IsWindowVisible(h)]), seconds)

    def start(self, hwnd, *args):
        """只送出去，之後要用 finish 收結果"""
        self.shell.stdin.write("\t".join([str(hwnd), *args]) + "\n")
        self.shell.stdin.flush()

    def finish(self):
        timer, lines = threading.Timer(30, self.shell.kill), []
        timer.start()
        for line in self.shell.stdout:
            if line.startswith("=== "):
                break
            lines.append(line)
        else:
            line = "uia.ps1 沒有回應"
        timer.cancel()
        assert line == "=== ok\n", "".join(lines) + line
        return "".join(lines)

    def uia(self, hwnd, *args):
        self.start(hwnd, *args)
        return self.finish()

    def open_menu(self, main, title):
        wait(lambda: ": " + title in self.uia(main, "list"), "選單「%s」" % title)  # 主視窗剛出現時還沒有選單
        before = {h for h in windows(self.pid) if user32.IsWindowVisible(h)}
        for _ in range(5):  # 還沒初始化完時，按了不會有反應
            self.uia(main, "press", title)
            time.sleep(0.5)
            popup = next((h for h in windows(self.pid) if h not in before and user32.IsWindowVisible(h)), None)
            if popup:
                return popup
        raise AssertionError("選單「%s」打不開" % title)

    def menu(self, main, title, item):
        self.uia(self.open_menu(main, title), "press", item)

    def close(self, main):
        began = time.monotonic()
        user32.PostMessageW(main, 0x0010, None, None)  # WM_CLOSE
        code = self.process.wait(timeout=30)
        self.shell.stdin.close()
        assert code == 0, "OBS 的結束碼是 %s" % code
        return time.monotonic() - began


# ---- 按「瀏覽」開的存檔視窗 ----

def file_name(box):
    """存檔視窗裡填檔名的格子"""
    return next((c for c in children(box) if class_of(c) == "Edit" and class_of(user32.GetParent(c)) == "ComboBox"), None)


def browse(obs, page, button="瀏覽"):
    obs.start(page, "press", button)  # 視窗關掉才會返回
    box = wait(lambda: next((h for h in windows(obs.pid) if user32.IsWindowVisible(h) and file_name(h)), None), "存檔視窗")
    time.sleep(1)
    return box


def choose(obs, box, path):
    """選一個已經有的檔案，Windows 問要不要取代時按「是」。回傳按下去的時間"""
    set_text(file_name(box), path)
    before = {h for h in windows(obs.pid) if user32.IsWindowVisible(h)}
    user32.PostMessageW(box, 0x0111, 1, None)  # 存檔
    question = wait(lambda: next((h for h in windows(obs.pid) if user32.IsWindowVisible(h) and h not in before), None), "要不要取代")
    yes = wait(lambda: next((c for c in children(question) if class_of(c) == "Button" and text_of(c).startswith("是")), None), "「是」")
    user32.PostMessageW(yes, 0x00F5, None, None)  # BM_CLICK
    began = time.monotonic()
    obs.finish()
    return began


class OtherObs:
    """假裝另一個 OBS 正在記錄：排隊等記錄的權利，腳本一放手就拿走，close() 才還"""
    def __init__(self):
        self.done = threading.Event()
        self.thread = threading.Thread(target=self.hold, daemon=True)
        self.thread.start()
        time.sleep(0.3)  # 等它排進去

    def hold(self):
        mutex = kernel32.CreateMutexW(None, 0, "Local\\obs-quotes-to-csvreal-%d" % os.getpid())
        kernel32.WaitForSingleObject(mutex, 0xFFFFFFFF)
        self.done.wait()
        kernel32.ReleaseMutex(mutex)
        kernel32.CloseHandle(mutex)

    def close(self):
        self.done.set()
        self.thread.join()


def longest_freeze(hwnd, seconds):
    """接下來這段時間，介面最久停住幾秒"""
    worst, end = 0, time.monotonic() + seconds
    while time.monotonic() < end:
        began = time.monotonic()
        user32.SendMessageTimeoutW(hwnd, 0, None, None, 0, 20000, None)
        worst = max(worst, time.monotonic() - began)
        time.sleep(0.02)
    return worst


def shot(hwnd, path):
    """把視窗畫成 PNG。隱藏的桌面上也可以"""
    time.sleep(0.7)  # 等它畫完
    rect = (c_int * 4)()
    user32.GetWindowRect(hwnd, rect)
    width, height = rect[2] - rect[0], rect[3] - rect[1]
    screen = user32.GetDC(None)
    dc, bitmap = gdi32.CreateCompatibleDC(screen), gdi32.CreateCompatibleBitmap(screen, width, height)
    gdi32.SelectObject(dc, bitmap)
    user32.PrintWindow(hwnd, dc, 2)
    header = struct.pack("<IiiHHIIiiII", 40, width, -height, 1, 32, 0, 0, 0, 0, 0, 0)
    pixels = ctypes.create_string_buffer(width * height * 4)
    gdi32.GetDIBits(dc, bitmap, 0, height, pixels, ctypes.create_string_buffer(header, 64), 0)
    raw = bytearray()
    for y in range(height):
        row = pixels.raw[y * width * 4:(y + 1) * width * 4]
        line = bytearray(width * 3)
        line[0::3], line[1::3], line[2::3] = row[2::4], row[1::4], row[0::4]
        raw += b"\0" + line
    chunk = lambda kind, data: struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    with open(path, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
                + chunk(b"IDAT", zlib.compress(bytes(raw))) + chunk(b"IEND", b""))


def frames():
    def get():
        try:
            return [float(v) for v in read(os.path.join(DATA, "probe.txt")).split()]
        except (OSError, ValueError):
            return []
    return wait(lambda: len(get()) == 3 and get(), "畫面統計")


def say(text):
    print("%-9s %3d 秒　%s" % (PART, time.monotonic() - BEGAN, text), flush=True)


def set_script(**settings):
    path = CONFIG + r"\basic\scenes\main.json"
    collection = json.loads(read(path))
    collection["modules"]["scripts-tool"][0]["settings"].update(settings)
    write(path, json.dumps(collection, ensure_ascii=False, indent=4))


def finished(twitch):
    """OBS 都關掉之後：有沒有當過機、token 有沒有外流"""
    assert not glob.glob(CONFIG + r"\crashes\*"), "有當機記錄"
    logs = sorted(glob.glob(CONFIG + r"\logs\*.txt"))
    leaks = [line for log in logs for line in read(log).splitlines() if "memory leaks" in line]
    secrets = [*twitch.access, *twitch.refresh, *twitch.revoked]
    everything = "".join(read(f) for f in [*logs, *glob.glob(CONFIG + r"\basic\scenes\*.json*")])
    assert secrets and not any(token in everything for token in secrets), "token 出現在記錄檔或場景檔裡"
    say("沒有當機，記錄檔與場景檔裡沒有 token。記憶體：%s" % leaks)


def recording(shots, twitch):
    # 1. 跟著 OBS 啟動。先手動給一個頻道，證明不必開任何視窗就會開始記錄
    set_script(channel="streamer", allow_offline=True)
    obs = Obs(twitch)
    wait(lambda: twitch.chatters, "OBS 啟動後連上聊天室", 60)
    say("OBS 啟動後 %.1f 秒開始記錄，沒有打開任何腳本視窗" % (time.monotonic() - obs.began))
    main_window = obs.window("OBS ")
    twitch.say("viewer", "!名言 還沒連結帳號就能記")
    wait(lambda: os.path.exists(CSV) and "還沒連結帳號就能記" in read(CSV), "CSV")

    # 2. 設定頁與連結
    obs.menu(main_window, "工具", "腳本")
    page = obs.window("腳本")
    listing = obs.uia(page, "list")
    assert "還沒連結 Twitch" in listing and "這些場景群組還沒有加入這個腳本，切過去就不會記錄：還沒加腳本的群組" in listing, listing
    shot(page, os.path.join(shots, "1-還沒連結.png"))
    # 重新載入後，設定頁馬上就畫好，這時候還沒連上。接下來都不按「更新狀態」，它要自己更新
    obs.uia(page, "press", "重新載入腳本")
    obs.start(page, "press", "重新載入腳本")  # 這時候前一次的更新還沒做完，不能因為等它而停住
    freeze = longest_freeze(page, 3)
    assert freeze < 1, "連按兩次重新載入，OBS 的介面停住 %.1f 秒" % freeze
    obs.finish()
    wait(lambda: "正在記錄 streamer" in obs.uia(page, "list"), "重新載入後，設定頁自己從「正在啟動」更新")
    other = OtherObs()
    obs.uia(page, "press", "重新載入腳本")
    wait(lambda: "這個先待命" in obs.uia(page, "list"), "另一個 OBS 在記錄時，設定頁自己更新成待命")
    other.close()
    wait(lambda: "正在記錄 streamer" in obs.uia(page, "list"), "另一個 OBS 關掉後，設定頁自己更新")
    time.sleep(3)  # 更新的當下按按鈕會按空
    say("重新載入、待命、接手之後，設定頁都會自己更新")
    obs.uia(page, "press", "連結 Twitch 帳號")
    box = dialog(obs.pid, "等待 Twitch 授權", 30)
    assert "正在連結 Twitch" in obs.uia(page, "list")
    assert user32.IsWindowEnabled(main_window) and user32.IsWindowEnabled(page), "對話框開著時不能操作 OBS"
    shot(box[0], os.path.join(shots, "2-等待授權.png"))
    before = frames()
    time.sleep(3)
    after = frames()
    say("對話框開著 3 秒：畫了 %d 格，掉 %d 格" % (after[0] - before[0], after[1] - before[1]))
    twitch.approve()
    box = dialog(obs.pid, "已經連結 Twitch 帳號：streamer")
    assert len(dialogs(obs.pid)) == 1, "授權後對話框沒有自己關掉"
    press(box, CANCEL)
    time.sleep(3)  # 連結完、連上聊天室各更新一次。更新的當下按按鈕會按空
    listing = obs.uia(page, "list")  # 沒有按「更新狀態」，設定頁要自己更新
    assert "Twitch 已連結：streamer" in listing and "改用別的 Twitch 帳號" in listing and "正在記錄 streamer" in listing, listing
    obs.uia(page, "press", "改用別的 Twitch 帳號")
    press(dialog(obs.pid, "等待 Twitch 授權"), CANCEL)
    time.sleep(3)
    assert "正在連結 Twitch" not in obs.uia(page, "list"), "取消後設定頁沒有更新"
    shot(page, os.path.join(shots, "3-已連結.png"))
    say("按「連結」→ 授權 → 對話框自己關掉、設定頁顯示已連結。過程中 OBS 可以照常操作")

    # 3. 記名言；Twitch 卡住時不能讓 OBS 掉格
    twitch.say("viewer", "!名言 在真的 OBS 裡")
    wait(lambda: "在真的 OBS 裡" in read(CSV) and "/clip/Clip1-abc_DEF" in read(CSV), "帶剪輯網址的名言")
    wait(lambda: twitch.messages, "聊天室回覆")
    obs.uia(page, "press", "一般觀眾")  # 取消勾選
    time.sleep(2)
    twitch.say("viewer", "!名言 一般觀眾不能用")
    twitch.say("helper", "!名言 MOD 可以用", role="moderator")
    wait(lambda: "MOD 可以用" in read(CSV), "MOD 的名言")
    assert "一般觀眾不能用" not in read(CSV), "取消勾選沒有用"
    obs.uia(page, "press", "一般觀眾")
    time.sleep(2)
    say("取消勾選「一般觀眾」後，只剩 MOD 的指令有效")
    before = frames()
    twitch.hang.set()
    twitch.say("viewer", "!名言 Twitch 卡住")
    time.sleep(6)
    after = frames()
    twitch.hang.clear()
    wait(lambda: "Twitch 卡住" in read(CSV), "卡住的那則")
    say("Twitch 卡住 6 秒：畫了 %d 格，掉 %d 格，平均每格 %.2f 毫秒" % (after[0] - before[0], after[1] - before[1], after[2]))
    assert after[1] == before[1], "掉格了"

    # 4. 切換場景群組。故意讓連結的對話框開著：腳本會在這時候被卸載
    obs.uia(page, "press", "改用別的 Twitch 帳號")
    dialog(obs.pid, "等待 Twitch 授權")
    obs.menu(main_window, "場景群組", "還沒加腳本的群組")
    wait(lambda: not dialogs(obs.pid) and twitch.nobody(), "切到沒有腳本的群組後，對話框關掉、停止記錄")
    user32.PostMessageW(page, 0x0010, None, None)
    obs.menu(main_window, "場景群組", "主要")
    wait(lambda: twitch.chatters, "切回來後重新開始")
    say("連結的對話框開著時，切到沒有腳本的群組：對話框關掉、停止記錄。切回來會自己開始")

    # 5. 關閉
    say("關閉 OBS 花了 %.1f 秒" % obs.close(main_window))
    print(read(CSV))


def choosing(shots, twitch):
    set_script(channel="streamer", allow_offline=True)
    obs = Obs(twitch)
    main_window = obs.window("OBS ", 60)
    wait(lambda: twitch.chatters, "連上聊天室", 60)
    obs.menu(main_window, "工具", "腳本")
    page = obs.window("腳本")
    see = lambda *texts: wait(lambda: all(t in obs.uia(page, "list") for t in texts), lambda: "設定頁自己顯示 %s，現在是：%s" % (texts, obs.uia(page, "list")))
    see("還沒有這個檔案")

    # 1. 接著用舊插件的檔案。「瀏覽」的視窗還開著時剛好連結完成：設定頁要等視窗關掉才能更新，不然視窗會跟著不見
    old = "Timestamp,Username,Quote\r\n2024-01-01 10:00:00,a,舊的一\r\n2024-01-02 10:00:00,b,舊的二\r\n"
    ours = os.path.join(DATA, "舊插件", "quotes.csv")
    write(ours, old)
    obs.uia(page, "press", "連結 Twitch 帳號")
    dialog(obs.pid, "等待 Twitch 授權", 30)
    box = browse(obs, page)
    twitch.approve()
    press(dialog(obs.pid, "已經連結 Twitch 帳號：streamer"), CANCEL)
    time.sleep(2)
    assert user32.IsWindow(box), "「瀏覽」的視窗不見了"
    began = choose(obs, box, ours)
    see("裡面有 2 則名言", "Twitch 已連結：streamer")
    took = time.monotonic() - began
    assert took < 2, "設定頁過了 %.1f 秒才更新" % took
    say("選了舊插件的 CSV：不到 %.1f 秒，設定頁自己顯示裡面有 2 則" % took)
    assert [read(f) for f in glob.glob(os.path.join(DATA, "舊插件", "quotes-backup", "*"))] == [old], "備份和原本的不一樣"
    assert read(ours) == "Timestamp,Username,Quote,Clip\n2024-01-01 10:00:00,a,舊的一,\n2024-01-02 10:00:00,b,舊的二,\n", read(ours)
    shot(page, os.path.join(shots, "6-選好檔案.png"))
    twitch.say("viewer", "!名言 接在後面")
    wait(lambda: read(ours).count("\n") == 4 and "接在後面,https://" in read(ours), "接在舊的後面")

    # 2. 開在 Excel 裡
    opened = excel(ours)
    twitch.say("viewer", "!名言 Excel 開著")
    see("檔案正被別的程式開著")
    kernel32.CloseHandle(opened)
    see("裡面有 4 則名言")
    say("CSV 開在 Excel 裡：設定頁自己說明原因，關掉 Excel 後補寫，也自己變回則數")

    # 3. 沒有權限寫的舊檔，例如直接放在 C:\\。Windows 的存檔視窗只擋新的檔案，這種照樣選得到
    denied = os.path.join(DATA, "不能寫", "quotes.csv")
    write(denied, old)
    deny(denied, "WD,AD")  # 能讀不能寫
    time.sleep(1)  # 更新的當下按按鈕會按空
    choose(obs, browse(obs, page), denied)
    box = dialog(obs.pid, "沒辦法寫入這個檔案")
    see("CSV：沒有權限寫入這個位置", ": ▲ 沒有權限寫入這個位置")
    shot(box[0], os.path.join(shots, "7-不能寫.png"))
    copy = os.path.join(DATA, "文件", "quotes.csv")
    os.makedirs(os.path.dirname(copy))
    field = lambda path: " = " + path.replace("\\", "/")  # 欄位裡填的內容
    see(field(denied))
    press(box, YES)
    began = time.monotonic()
    see(field(copy), "裡面有 2 則名言")
    say("選了沒有權限寫的檔案：按「是」之後不到 %.1f 秒，設定頁自己換成複製到「文件」的那一份" % (time.monotonic() - began))
    assert read(denied) == old and os.listdir(os.path.dirname(denied)) == ["quotes.csv"], "原本的檔案不能動"
    twitch.say("viewer", "!名言 記在複製的那一份")
    wait(lambda: "記在複製的那一份,https://" in read(copy), "記在複製的那一份")
    shot(page, os.path.join(shots, "8-複製好了.png"))

    # 4. 兩種對話框都開著時關閉 OBS。選資料夾的視窗是 Windows 的，關不掉的話 OBS 會卡住
    time.sleep(1)
    choose(obs, browse(obs, page), denied)
    box = dialog(obs.pid, "沒辦法寫入這個檔案")
    see(field(denied), ": ▲ 沒有權限寫入這個位置")
    time.sleep(1)  # 更新的當下按按鈕會按空
    obs.uia(page, "press", "改用別的 Twitch 帳號")
    dialog(obs.pid, "等待 Twitch 授權")
    press(box, NO)
    shot(dialog(obs.pid, "要複製到哪個資料夾")[0], os.path.join(shots, "9-選資料夾.png"))
    took = obs.close(main_window)
    assert took < 5, "關閉 OBS 花了 %.1f 秒" % took
    say("連結的對話框和選資料夾的視窗都開著時關閉 OBS：正常結束，花了 %.1f 秒" % took)
    saved = json.loads(read(CONFIG + r"\basic\scenes\main.json"))["modules"]["scripts-tool"][0]["settings"]
    assert saved["csv_path"] == denied.replace("\\", "/"), saved  # 問到一半就關掉，還是剛才選的那個
    set_script(csv_path=copy.replace("\\", "/"))

    # 5. 授權失效後開 OBS，CSV 還開在 Excel 裡。主視窗出現前，腳本不能去更新設定頁，不然 OBS 會打不開
    twitch.revoke_everything()
    opened = excel(copy)
    obs = Obs(twitch)
    box = dialog(obs.pid, "授權已經失效", 60)
    took = time.monotonic() - obs.began
    shot(box[0], os.path.join(shots, "4-授權失效.png"))
    main_window = obs.window("OBS ")
    kernel32.CloseHandle(opened)
    say("授權失效、CSV 開在 Excel 裡時開 OBS：打得開，啟動後 %.1f 秒跳出提醒" % took)
    press(box, YES)
    dialog(obs.pid, "等待 Twitch 授權")
    twitch.approve()
    press(dialog(obs.pid, "已經連結 Twitch 帳號：streamer"), CANCEL)
    twitch.say("viewer", "!名言 重新連結後")
    wait(lambda: "重新連結後,https://" in read(copy), "重新連結後的剪輯")
    say("按「是」→ 授權 → 恢復")
    obs.close(main_window)

    # 6. 英文版的 OBS：介面跟著變，已經存下來的指令不變
    set_ini("Language=zh-TW", "Language=en-US")
    obs = Obs(twitch)
    main_window = obs.window("OBS ", 60)
    obs.menu(main_window, "Tools", "Scripts")
    page = obs.window("Scripts")
    wait(lambda: twitch.chatters, "英文版連上聊天室")
    obs.uia(page, "press", "Refresh status")
    listing = obs.uia(page, "list")
    assert all(t in listing for t in ("Twitch connected: streamer", "Use a different Twitch account", "Quotes in this file: 4")), listing
    shot(page, os.path.join(shots, "5-英文.png"))
    twitch.say("viewer", "!名言 換了語言")
    wait(lambda: "換了語言" in read(copy), "換語言後指令不變")
    say("英文版 OBS：介面是英文，原本的指令照樣能用")

    # 7. 複製之後關掉設定頁：OBS 存檔時才寫進設定。順便看英文的視窗
    choose(obs, browse(obs, page, "Browse"), denied)
    box = dialog(obs.pid, "OBS can't save to this file")
    shot(box[0], os.path.join(shots, "10-不能寫，英文.png"))
    user32.PostMessageW(page, 0x0010, None, None)
    wait(lambda: not user32.IsWindowVisible(page), "關掉設定頁")
    press(box, YES)
    second = copy.replace("quotes.csv", "quotes (2).csv")
    wait(lambda: os.path.exists(second) and read(second).startswith("Timestamp,Username,Quote,Clip\n"), "再複製一份，不能蓋掉前一份")
    time.sleep(1)
    obs.close(main_window)
    saved = json.loads(read(CONFIG + r"\basic\scenes\main.json"))["modules"]["scripts-tool"][0]["settings"]
    assert saved["csv_path"] == second.replace("\\", "/"), saved
    say("關掉設定頁之後才按「是」：OBS 存檔時也換成了新的位置")
    print(read(copy))


PARTS = {"recording": recording, "choosing": choosing}


def run(part, shots):
    global PART
    PART = part
    if part != "recording":
        use_copy(COPY + "-2")
    user32.SetProcessDpiAwarenessContext(c_void_p(-4))  # 不然截圖會被裁掉
    prepare()
    os.makedirs(shots or DATA, exist_ok=True)
    twitch = Twitch()
    try:
        PARTS[part](shots or DATA, twitch)
        finished(twitch)
    finally:
        for obs in Obs.every:
            if obs.process.poll() is None:
                print("還開著：", [text_of(h)[:80] for h in windows(obs.pid) if user32.IsWindowVisible(h)])
                obs.process.kill()


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8")
    sys.stderr.reconfigure(encoding="utf-8")
    arguments = sys.argv[1:]
    if arguments[:1] == ["--hidden"]:
        sys.exit(run(*arguments[1:]))
    folder, parts = (arguments or [""])[0], arguments[1:] or PARTS  # 資料夾後面可以只寫其中一半
    with ThreadPoolExecutor() as pool:
        failed = any(list(pool.map(lambda part: on_hidden_desktop(__file__, [part, folder]), parts)))
    print("有失敗" if failed else "全部通過")
    sys.exit(failed)
