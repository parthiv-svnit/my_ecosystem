"""Thin ctypes layer over the Win32 APIs the engine needs.

* DPI awareness (so cursor coordinates match captured pixels on scaled displays)
* SendInput: mouse, full keyboard (key down/up with scan codes), unicode text
* Cursor position + cursor image (rendered with real transparency)
* Clipboard text (for clipboard sync)
"""

import ctypes
import io
from ctypes import wintypes

import numpy as np

user32 = ctypes.WinDLL("user32", use_last_error=True)
gdi32 = ctypes.WinDLL("gdi32", use_last_error=True)
kernel32 = ctypes.WinDLL("kernel32", use_last_error=True)

# ---------------------------------------------------------------- DPI ------


def make_dpi_aware() -> None:
    """Per-monitor DPI awareness: all coordinates become physical pixels."""
    try:
        if user32.SetProcessDpiAwarenessContext(ctypes.c_void_p(-4)):
            return
    except AttributeError:
        pass
    try:
        ctypes.windll.shcore.SetProcessDpiAwareness(2)
    except (AttributeError, OSError):
        user32.SetProcessDPIAware()


# ------------------------------------------------------------ Geometry -----

SM_XVIRTUALSCREEN, SM_YVIRTUALSCREEN = 76, 77
SM_CXVIRTUALSCREEN, SM_CYVIRTUALSCREEN = 78, 79


def primary_monitor_rect() -> tuple[int, int, int, int]:
    """(left, top, width, height) of the primary monitor in physical pixels."""
    return 0, 0, user32.GetSystemMetrics(0), user32.GetSystemMetrics(1)


def virtual_screen_rect() -> tuple[int, int, int, int]:
    return (
        user32.GetSystemMetrics(SM_XVIRTUALSCREEN),
        user32.GetSystemMetrics(SM_YVIRTUALSCREEN),
        max(1, user32.GetSystemMetrics(SM_CXVIRTUALSCREEN)),
        max(1, user32.GetSystemMetrics(SM_CYVIRTUALSCREEN)),
    )


def refresh_rate() -> int:
    """Primary display refresh rate in Hz (60 if Windows reports 'hardware default')."""
    hdc = user32.GetDC(None)
    try:
        hz = gdi32.GetDeviceCaps(hdc, 116)  # VREFRESH
    finally:
        user32.ReleaseDC(None, hdc)
    return hz if hz > 1 else 60


def get_cursor_pos() -> tuple[int, int]:
    pt = wintypes.POINT()
    user32.GetCursorPos(ctypes.byref(pt))
    return pt.x, pt.y


# ------------------------------------------------------------ SendInput ----

ULONG_PTR = ctypes.c_size_t

INPUT_MOUSE, INPUT_KEYBOARD = 0, 1
MOUSEEVENTF_MOVE = 0x0001
MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP = 0x0002, 0x0004
MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP = 0x0008, 0x0010
MOUSEEVENTF_MIDDLEDOWN, MOUSEEVENTF_MIDDLEUP = 0x0020, 0x0040
MOUSEEVENTF_XDOWN, MOUSEEVENTF_XUP = 0x0080, 0x0100
MOUSEEVENTF_WHEEL, MOUSEEVENTF_HWHEEL = 0x0800, 0x1000
MOUSEEVENTF_VIRTUALDESK, MOUSEEVENTF_ABSOLUTE = 0x4000, 0x8000
KEYEVENTF_EXTENDEDKEY, KEYEVENTF_KEYUP, KEYEVENTF_UNICODE = 0x1, 0x2, 0x4
WHEEL_DELTA = 120


class MOUSEINPUT(ctypes.Structure):
    _fields_ = [("dx", wintypes.LONG), ("dy", wintypes.LONG), ("mouseData", wintypes.DWORD),
                ("dwFlags", wintypes.DWORD), ("time", wintypes.DWORD), ("dwExtraInfo", ULONG_PTR)]


class KEYBDINPUT(ctypes.Structure):
    _fields_ = [("wVk", wintypes.WORD), ("wScan", wintypes.WORD), ("dwFlags", wintypes.DWORD),
                ("time", wintypes.DWORD), ("dwExtraInfo", ULONG_PTR)]


class HARDWAREINPUT(ctypes.Structure):
    _fields_ = [("uMsg", wintypes.DWORD), ("wParamL", wintypes.WORD), ("wParamH", wintypes.WORD)]


class _INPUTUNION(ctypes.Union):
    _fields_ = [("mi", MOUSEINPUT), ("ki", KEYBDINPUT), ("hi", HARDWAREINPUT)]


class INPUT(ctypes.Structure):
    _fields_ = [("type", wintypes.DWORD), ("u", _INPUTUNION)]


user32.SendInput.argtypes = (wintypes.UINT, ctypes.POINTER(INPUT), ctypes.c_int)
user32.SendInput.restype = wintypes.UINT
user32.MapVirtualKeyW.argtypes = (wintypes.UINT, wintypes.UINT)
user32.MapVirtualKeyW.restype = wintypes.UINT


def _send(inputs: list[INPUT]) -> None:
    if not inputs:
        return
    arr = (INPUT * len(inputs))(*inputs)
    user32.SendInput(len(inputs), arr, ctypes.sizeof(INPUT))


def _mouse(flags: int, dx: int = 0, dy: int = 0, data: int = 0) -> INPUT:
    i = INPUT(type=INPUT_MOUSE)
    i.u.mi = MOUSEINPUT(dx, dy, data & 0xFFFFFFFF, flags, 0, 0)
    return i


def _key(vk: int = 0, scan: int = 0, flags: int = 0) -> INPUT:
    i = INPUT(type=INPUT_KEYBOARD)
    i.u.ki = KEYBDINPUT(vk, scan, flags, 0, 0)
    return i


def mouse_move_to(x: float, y: float) -> None:
    """Absolute move in physical virtual-desktop pixels (generates real events)."""
    vx, vy, vw, vh = virtual_screen_rect()
    ax = int(round((x - vx) * 65535 / max(1, vw - 1)))
    ay = int(round((y - vy) * 65535 / max(1, vh - 1)))
    _send([_mouse(MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK, ax, ay)])


_BUTTONS = {
    "left": (MOUSEEVENTF_LEFTDOWN, MOUSEEVENTF_LEFTUP, 0),
    "right": (MOUSEEVENTF_RIGHTDOWN, MOUSEEVENTF_RIGHTUP, 0),
    "middle": (MOUSEEVENTF_MIDDLEDOWN, MOUSEEVENTF_MIDDLEUP, 0),
    "x1": (MOUSEEVENTF_XDOWN, MOUSEEVENTF_XUP, 1),
    "x2": (MOUSEEVENTF_XDOWN, MOUSEEVENTF_XUP, 2),
}


def mouse_button(button: str, down: bool | None = None) -> None:
    """down=True/False presses/releases; None clicks."""
    d, u, data = _BUTTONS.get(button.lower(), _BUTTONS["left"])
    if down is None:
        _send([_mouse(d, data=data), _mouse(u, data=data)])
    else:
        _send([_mouse(d if down else u, data=data)])


def mouse_wheel(delta: int, horizontal: bool = False) -> None:
    if delta:
        _send([_mouse(MOUSEEVENTF_HWHEEL if horizontal else MOUSEEVENTF_WHEEL, data=delta)])


# Key names shared with the apps' virtual keyboards (lower case).
VK: dict[str, int] = {
    "backspace": 0x08, "tab": 0x09, "clear": 0x0C, "enter": 0x0D, "return": 0x0D,
    "shift": 0x10, "ctrl": 0x11, "control": 0x11, "alt": 0x12, "pause": 0x13,
    "capslock": 0x14, "esc": 0x1B, "escape": 0x1B, "space": 0x20,
    "pgup": 0x21, "pageup": 0x21, "pgdn": 0x22, "pagedown": 0x22, "end": 0x23, "home": 0x24,
    "left": 0x25, "up": 0x26, "right": 0x27, "down": 0x28, "printscreen": 0x2C, "prtsc": 0x2C,
    "insert": 0x2D, "ins": 0x2D, "delete": 0x2E, "del": 0x2E,
    "win": 0x5B, "lwin": 0x5B, "meta": 0x5B, "rwin": 0x5C, "menu": 0x5D, "apps": 0x5D,
    "num0": 0x60, "num1": 0x61, "num2": 0x62, "num3": 0x63, "num4": 0x64, "num5": 0x65,
    "num6": 0x66, "num7": 0x67, "num8": 0x68, "num9": 0x69, "nummul": 0x6A, "numadd": 0x6B,
    "numsub": 0x6D, "numdec": 0x6E, "numdiv": 0x6F, "numenter": 0x0D,
    "numlock": 0x90, "scrolllock": 0x91,
    "lshift": 0xA0, "rshift": 0xA1, "lctrl": 0xA2, "rctrl": 0xA3, "lalt": 0xA4, "ralt": 0xA5,
    "browserback": 0xA6, "browserforward": 0xA7, "browserrefresh": 0xA8,
    "volumemute": 0xAD, "volumedown": 0xAE, "volumeup": 0xAF,
    "medianext": 0xB0, "mediaprev": 0xB1, "mediastop": 0xB2, "mediaplaypause": 0xB3,
    ";": 0xBA, "=": 0xBB, ",": 0xBC, "-": 0xBD, ".": 0xBE, "/": 0xBF, "`": 0xC0,
    "[": 0xDB, "\\": 0xDC, "]": 0xDD, "'": 0xDE,
}
VK.update({f"f{n}": 0x6F + n for n in range(1, 25)})
VK.update({chr(c): c - 32 for c in range(ord("a"), ord("z") + 1)})
VK.update({str(n): 0x30 + n for n in range(10)})
_EXTENDED = {0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x27, 0x28, 0x2C, 0x2D, 0x2E, 0x5B, 0x5C, 0x5D,
             0x6F, 0x90, 0xA3, 0xA5, 0xA6, 0xA7, 0xA8, 0xAD, 0xAE, 0xAF, 0xB0, 0xB1, 0xB2, 0xB3}
_EXT_NAMES = {"numenter"}  # same VK as enter, but the extended key


def vk_for(name: str) -> int | None:
    return VK.get(name.strip().lower())


def key_event(name: str, down: bool) -> bool:
    """Press or release one key by name, with its real scan code (games need it)."""
    name = name.strip().lower()
    vk = VK.get(name)
    if vk is None:
        return False
    scan = user32.MapVirtualKeyW(vk, 0)  # MAPVK_VK_TO_VSC
    flags = 0 if down else KEYEVENTF_KEYUP
    if vk in _EXTENDED or name in _EXT_NAMES:
        flags |= KEYEVENTF_EXTENDEDKEY
    _send([_key(vk, scan, flags)])
    return True


def key_combo(combo: str) -> bool:
    """Press a combo like 'ctrl+shift+esc' or 'enter'. Returns False if unknown."""
    names = [p.strip().lower() for p in combo.split("+") if p.strip()]
    if not names or any(n not in VK for n in names):
        return False
    for n in names:
        key_event(n, True)
    for n in reversed(names):
        key_event(n, False)
    return True


def type_text(text: str) -> None:
    """Type arbitrary unicode text (emoji, non-latin scripts) via KEYEVENTF_UNICODE."""
    inputs: list[INPUT] = []
    for ch in text:
        if ch == "\n":
            inputs += [_key(0x0D), _key(0x0D, flags=KEYEVENTF_KEYUP)]
            continue
        if ch == "\t":
            inputs += [_key(0x09), _key(0x09, flags=KEYEVENTF_KEYUP)]
            continue
        data = ch.encode("utf-16-le")
        for k in range(0, len(data), 2):
            unit = int.from_bytes(data[k:k + 2], "little")
            inputs += [_key(0, unit, KEYEVENTF_UNICODE),
                       _key(0, unit, KEYEVENTF_UNICODE | KEYEVENTF_KEYUP)]
    _send(inputs)


# --------------------------------------------------------------- Cursor ----

class CURSORINFO(ctypes.Structure):
    _fields_ = [("cbSize", wintypes.DWORD), ("flags", wintypes.DWORD),
                ("hCursor", wintypes.HANDLE), ("ptScreenPos", wintypes.POINT)]


class ICONINFO(ctypes.Structure):
    _fields_ = [("fIcon", wintypes.BOOL), ("xHotspot", wintypes.DWORD), ("yHotspot", wintypes.DWORD),
                ("hbmMask", wintypes.HBITMAP), ("hbmColor", wintypes.HBITMAP)]


class BITMAP(ctypes.Structure):
    _fields_ = [("bmType", wintypes.LONG), ("bmWidth", wintypes.LONG), ("bmHeight", wintypes.LONG),
                ("bmWidthBytes", wintypes.LONG), ("bmPlanes", wintypes.WORD),
                ("bmBitsPixel", wintypes.WORD), ("bmBits", ctypes.c_void_p)]


class BITMAPINFOHEADER(ctypes.Structure):
    _fields_ = [("biSize", wintypes.DWORD), ("biWidth", wintypes.LONG), ("biHeight", wintypes.LONG),
                ("biPlanes", wintypes.WORD), ("biBitCount", wintypes.WORD),
                ("biCompression", wintypes.DWORD), ("biSizeImage", wintypes.DWORD),
                ("biXPelsPerMeter", wintypes.LONG), ("biYPelsPerMeter", wintypes.LONG),
                ("biClrUsed", wintypes.DWORD), ("biClrImportant", wintypes.DWORD)]


user32.GetCursorInfo.argtypes = (ctypes.POINTER(CURSORINFO),)
user32.GetIconInfo.argtypes = (wintypes.HANDLE, ctypes.POINTER(ICONINFO))
user32.GetDC.restype = wintypes.HDC
user32.GetDC.argtypes = (wintypes.HWND,)
user32.ReleaseDC.argtypes = (wintypes.HWND, wintypes.HDC)
user32.DrawIconEx.argtypes = (wintypes.HDC, ctypes.c_int, ctypes.c_int, wintypes.HANDLE, ctypes.c_int,
                              ctypes.c_int, wintypes.UINT, wintypes.HBRUSH, wintypes.UINT)
gdi32.GetObjectW.argtypes = (wintypes.HANDLE, ctypes.c_int, ctypes.c_void_p)
gdi32.DeleteObject.argtypes = (wintypes.HANDLE,)
gdi32.GetDeviceCaps.argtypes = (wintypes.HDC, ctypes.c_int)
gdi32.CreateCompatibleDC.argtypes = (wintypes.HDC,)
gdi32.CreateCompatibleDC.restype = wintypes.HDC
gdi32.DeleteDC.argtypes = (wintypes.HDC,)
gdi32.CreateDIBSection.argtypes = (wintypes.HDC, ctypes.c_void_p, wintypes.UINT,
                                   ctypes.POINTER(ctypes.c_void_p), wintypes.HANDLE, wintypes.DWORD)
gdi32.CreateDIBSection.restype = wintypes.HBITMAP
gdi32.SelectObject.argtypes = (wintypes.HDC, wintypes.HANDLE)
gdi32.SelectObject.restype = wintypes.HANDLE

CURSOR_SHOWING = 0x1
DI_NORMAL = 0x0003


def cursor_info() -> tuple[bool, int, int, int]:
    """(visible, handle, x, y)."""
    ci = CURSORINFO(cbSize=ctypes.sizeof(CURSORINFO))
    if not user32.GetCursorInfo(ctypes.byref(ci)):
        return False, 0, 0, 0
    return bool(ci.flags & CURSOR_SHOWING), int(ci.hCursor or 0), ci.ptScreenPos.x, ci.ptScreenPos.y


def _cursor_size(ii: ICONINFO) -> tuple[int, int]:
    bm = BITMAP()
    if ii.hbmColor and gdi32.GetObjectW(ii.hbmColor, ctypes.sizeof(BITMAP), ctypes.byref(bm)):
        return bm.bmWidth, bm.bmHeight
    if ii.hbmMask and gdi32.GetObjectW(ii.hbmMask, ctypes.sizeof(BITMAP), ctypes.byref(bm)):
        return bm.bmWidth, bm.bmHeight // 2  # monochrome: AND mask on top of XOR mask
    return 0, 0


def _draw_on(handle: int, w: int, h: int, background: int) -> np.ndarray | None:
    """Draw the cursor exactly as Windows would onto a solid background."""
    screen = user32.GetDC(None)
    dc = gdi32.CreateCompatibleDC(screen)
    hdr = BITMAPINFOHEADER(biSize=ctypes.sizeof(BITMAPINFOHEADER), biWidth=w, biHeight=-h,
                           biPlanes=1, biBitCount=32, biCompression=0)
    bits = ctypes.c_void_p()
    dib = gdi32.CreateDIBSection(dc, ctypes.byref(hdr), 0, ctypes.byref(bits), None, 0)
    try:
        if not dib or not bits.value:
            return None
        old = gdi32.SelectObject(dc, dib)
        buf = (ctypes.c_ubyte * (w * h * 4)).from_address(bits.value)
        ctypes.memset(bits.value, background, w * h * 4)
        ok = user32.DrawIconEx(dc, 0, 0, wintypes.HANDLE(handle), w, h, 0, None, DI_NORMAL)
        gdi32.SelectObject(dc, old)
        if not ok:
            return None
        return np.frombuffer(buf, dtype=np.uint8).reshape(h, w, 4)[:, :, :3].astype(np.int32)  # (x*255 must not overflow)
    finally:
        if dib:
            gdi32.DeleteObject(dib)
        gdi32.DeleteDC(dc)
        user32.ReleaseDC(None, screen)


def _png(rgba: np.ndarray) -> bytes:
    from PIL import Image
    out = io.BytesIO()
    Image.fromarray(rgba, "RGBA").save(out, format="PNG", optimize=False, compress_level=3)
    return out.getvalue()


def cursor_bitmap(handle: int) -> tuple[bytes, int, int] | None:
    """Render a cursor handle to (PNG bytes, hotspot_x, hotspot_y).

    The cursor is drawn twice, on black and on white. Where the two results
    differ the pixel is (partly) transparent, which recovers real per-pixel
    alpha for every cursor type (alpha, colour+mask, monochrome) with no
    added outline or background. Pixels that *invert* the screen (the text
    I-beam) are drawn black with a thin white edge so they show on any colour.
    """
    ii = ICONINFO()
    if not handle or not user32.GetIconInfo(wintypes.HANDLE(handle), ctypes.byref(ii)):
        return None
    try:
        w, h = _cursor_size(ii)
        if w <= 0 or h <= 0 or w > 256 or h > 256:
            return None
        on_black = _draw_on(handle, w, h, 0)
        on_white = _draw_on(handle, w, h, 255)
        if on_black is None or on_white is None:
            return None
        diff = on_white - on_black                       # 255 = transparent, 0 = opaque
        invert = (diff < -128).all(axis=2)               # white on black, black on white
        alpha = np.clip(255 - diff.max(axis=2), 0, 255)
        safe = np.maximum(alpha, 1)[..., None]
        color = np.clip(on_black * 255 // safe, 0, 255)  # un-premultiply
        rgba = np.zeros((h, w, 4), np.uint8)
        rgba[:, :, 0] = color[:, :, 2]
        rgba[:, :, 1] = color[:, :, 1]
        rgba[:, :, 2] = color[:, :, 0]
        rgba[:, :, 3] = alpha
        if invert.any():
            rgba[invert] = (0, 0, 0, 255)
            # thin white edge around inverting pixels (only on transparent neighbours)
            edge = np.zeros_like(invert)
            edge[1:, :] |= invert[:-1, :]
            edge[:-1, :] |= invert[1:, :]
            edge[:, 1:] |= invert[:, :-1]
            edge[:, :-1] |= invert[:, 1:]
            edge &= ~invert & (rgba[:, :, 3] == 0)
            rgba[edge] = (255, 255, 255, 230)
        if not rgba[:, :, 3].any():
            return None
        return _png(rgba), int(ii.xHotspot), int(ii.yHotspot)
    finally:
        if ii.hbmColor:
            gdi32.DeleteObject(ii.hbmColor)
        if ii.hbmMask:
            gdi32.DeleteObject(ii.hbmMask)


# ------------------------------------------------------------ Clipboard ----

CF_UNICODETEXT = 13
GMEM_MOVEABLE = 0x0002
user32.OpenClipboard.argtypes = (wintypes.HWND,)
user32.GetClipboardData.argtypes = (wintypes.UINT,)
user32.GetClipboardData.restype = wintypes.HANDLE
user32.SetClipboardData.argtypes = (wintypes.UINT, wintypes.HANDLE)
user32.SetClipboardData.restype = wintypes.HANDLE
user32.GetClipboardSequenceNumber.restype = wintypes.DWORD
kernel32.GlobalLock.argtypes = (wintypes.HGLOBAL,)
kernel32.GlobalLock.restype = ctypes.c_void_p
kernel32.GlobalUnlock.argtypes = (wintypes.HGLOBAL,)
kernel32.GlobalAlloc.argtypes = (wintypes.UINT, ctypes.c_size_t)
kernel32.GlobalAlloc.restype = wintypes.HGLOBAL


def clipboard_seq() -> int:
    return int(user32.GetClipboardSequenceNumber())


def _open_clipboard() -> bool:
    import time
    for _ in range(10):  # another app may hold it for a moment
        if user32.OpenClipboard(None):
            return True
        time.sleep(0.02)
    return False


def get_clipboard_text() -> str | None:
    if not _open_clipboard():
        return None
    try:
        h = user32.GetClipboardData(CF_UNICODETEXT)
        if not h:
            return None
        p = kernel32.GlobalLock(h)
        if not p:
            return None
        try:
            return ctypes.wstring_at(p)
        finally:
            kernel32.GlobalUnlock(h)
    finally:
        user32.CloseClipboard()


def set_clipboard_text(text: str) -> bool:
    data = text.encode("utf-16-le") + b"\x00\x00"
    if not _open_clipboard():
        return False
    try:
        user32.EmptyClipboard()
        h = kernel32.GlobalAlloc(GMEM_MOVEABLE, len(data))
        if not h:
            return False
        p = kernel32.GlobalLock(h)
        ctypes.memmove(p, data, len(data))
        kernel32.GlobalUnlock(h)
        return bool(user32.SetClipboardData(CF_UNICODETEXT, h))
    finally:
        user32.CloseClipboard()
