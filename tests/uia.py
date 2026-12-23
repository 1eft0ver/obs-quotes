"""透過 Windows 的無障礙介面（UI Automation）操作 OBS 的視窗，不會把視窗叫到最前面。給 real_obs.py 和 tools/screenshots.py 用。
也可以直接對正在用的 OBS 用：

    python tests\\uia.py <視窗代碼>           列出看得到的文字，欄位後面加上裡面填的內容，和游標是不是在那裡
    python tests\\uia.py <視窗代碼> <名稱>    按下名稱開頭是這段字的按鈕、選單或勾選框
"""
import ctypes
import sys
import time
import uuid
from collections import namedtuple
from ctypes import POINTER, WINFUNCTYPE, c_int, c_uint16, c_void_p

ole32, oleaut32 = ctypes.WinDLL("ole32"), ctypes.WinDLL("oleaut32")
oleaut32.SysFreeString.argtypes = [c_void_p]
SUBTREE, VALUE = 7, 30045
TYPES = {50000: "Button", 50002: "CheckBox", 50004: "Edit", 50011: "MenuItem", 50015: "Slider", 50016: "Spinner", 50020: "Text", 50032: "Window"}
PATTERNS = {"Expand": 10005, "Invoke": 10000, "Toggle": 10015}  # 三種的第一個函式就是我們要的
Item = namedtuple("Item", "element type name value focused rect")


class Guid(ctypes.Structure):
    _fields_ = [("bytes", ctypes.c_ubyte * 16)]


class Variant(ctypes.Structure):
    _fields_ = [("type", c_uint16), ("reserved", c_uint16 * 3), ("value", c_void_p), ("more", c_void_p)]


class Rect(ctypes.Structure):
    _fields_ = [(side, c_int) for side in ("left", "top", "right", "bottom")]


class Gone(Exception):
    """OBS 正在重畫，要找的東西剛好不見了"""


class Com:
    """一個 COM 物件，用完自己釋放"""
    def __init__(self, pointer):
        self.pointer = pointer

    def __del__(self):
        self.call(2)

    def call(self, slot, *args):
        """呼叫介面的第幾個函式，回傳結果碼"""
        table = ctypes.cast(self.pointer, POINTER(POINTER(c_void_p)))[0]
        return WINFUNCTYPE(c_int, c_void_p, *map(type, args))(table[slot])(self.pointer, *args)

    def get(self, slot, *args, kind=c_void_p):
        """一樣，但是結果放在最後一個參數。kind 是 Com 就包起來"""
        out = c_void_p() if kind is Com else kind()
        if self.call(slot, *args, ctypes.pointer(out)) or kind is Com and not out:
            raise Gone
        return Com(out) if kind is Com else out

    def text(self, slot):
        string = self.get(slot)
        text = ctypes.wstring_at(string) if string else ""
        oleaut32.SysFreeString(string)
        return text


def guid(text):
    return Guid.from_buffer_copy(uuid.UUID(text).bytes_le)


ole32.CoInitializeEx(None, 0)
_pointer = c_void_p()
assert ole32.CoCreateInstance(ctypes.byref(guid("e22ad333-b25f-460c-83d0-0581107395c9")), None, 1,
                              ctypes.byref(guid("34723aff-0c9d-49d0-9896-7ab52df8cd8a")), ctypes.byref(_pointer)) == 0
automation = Com(_pointer)
automation.call(59, c_int(0))  # 按之前不要先把視窗叫到最前面。叫不動時還會白等 2 秒


def _read(hwnd):
    window = automation.get(6, c_void_p(hwnd), kind=Com)
    found = window.get(6, c_int(SUBTREE), automation.get(21, kind=Com).pointer, kind=Com)
    items = []
    for i in range(found.get(3, kind=c_int).value):
        element = found.get(4, c_int(i), kind=Com)
        type_, value = element.get(21, kind=c_int).value, None
        if type_ == 50004:
            variant = element.get(10, c_int(VALUE), kind=Variant)
            value = ctypes.wstring_at(variant.value) if variant.type == 8 and variant.value else ""
            oleaut32.VariantClear(ctypes.byref(variant))
        items.append(Item(element, TYPES.get(type_, str(type_)), element.text(23).replace("\n", " / "), value,
                          element.get(26, kind=c_int).value == 1, element.get(43, kind=Rect)))
    return items


def _again(action):
    """剛好碰到重畫就再試一次"""
    for _ in range(20):
        try:
            return action()
        except Gone:
            time.sleep(0.1)
    raise AssertionError("視窗一直在變，讀不到")


def read(hwnd):
    """視窗裡所有的東西"""
    return _again(lambda: _read(hwnd))


def texts(hwnd):
    return "\n".join("%s: %s" % (i.type, i.name) + ("" if i.value is None else " = " + i.value + ("（游標）" if i.focused else "")) for i in read(hwnd))


def click(hwnd, name):
    """按下名稱開頭是 name 的東西。馬上就返回，OBS 0.1 秒後才會做"""
    def action():
        items = _read(hwnd)
        for item in items:
            for pattern in PATTERNS.values() if item.name.startswith(name) else ():
                found = c_void_p()
                item.element.call(16, c_int(pattern), ctypes.pointer(found))
                if found:
                    if Com(found).call(3):
                        raise Gone
                    return
        raise AssertionError("找不到「%s」。有：%s" % (name, "｜".join(i.name for i in items)))
    _again(action)


def first_field(hwnd):
    return next(i.element for i in read(hwnd) if i.type == "Edit")


def is_there(element):
    """還在不在。設定頁重畫過，原本的東西就都不在了"""
    try:
        element.get(21, kind=c_int)
        return True
    except Gone:
        return False


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8")
    window = int(sys.argv[1])
    click(window, sys.argv[2]) if sys.argv[2:] else print(texts(window))
