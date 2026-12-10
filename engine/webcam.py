"""A paired phone as this PC's webcam.

"Ecosystem Camera" is a DirectShow virtual camera (third_party/softcam, registered for this
Windows user only, so no administrator is needed) that browsers, Zoom, Teams, Discord and OBS
list with the PC's own cameras. While the app has it turned on, the engine keeps it present;
when an app starts using it, the engine asks the app for the phone's camera channel (`video`,
`source: camera`, H.264) and turns its picture upright into the camera, and it closes the
channel again a few seconds after the last app stops. The phone's camera is on only while
something here really uses it.

  app -> engine:
    {"cmd": "webcam", "id": "<device>", "name": "Pixel 8", "mirror": false, "turn": 0}
                     turn the camera on for this device (one at a time); again to change it
    {"cmd": "webcam_open", "port": P, "hello": {...}}   the answer to `wanted`: open this
    {"cmd": "webcam_failed", "message": "..."}         ... or why it can't
    {"cmd": "webcam_restart"}                           reopen now (another camera of the phone)
    {"cmd": "stop_webcam", "forget": true}              off (forget: also gone from apps' lists)
    {"cmd": "webcam_info"}
  engine -> app:
    {"event": "webcam", "id": "...", "state": "off | ready | wanted | starting | live | error",
     "message": "...", "fps": 30, "in_use": true}
    {"event": "webcam_info", "camera": true, "cable": "CABLE Input (VB-Audio Virtual Cable)" | null}

The phone's microphone goes into a virtual audio cable instead (audio.AudioListener with
`device`): Windows can't add a microphone without a driver.
"""

from __future__ import annotations

import ctypes
import hashlib
import json
import logging
import os
import socket
import sys
import threading
import time

from .wire import PacketType, read_line, read_packet, send_line, tune

log = logging.getLogger("eco.webcam")

W, H = 1280, 720  # what apps get (16:9, the usual webcam picture)
CLSID = "{79D2820C-3DF9-4CCB-8D41-2807AA219C54}"
_VIDEO_INPUT = "{860BB310-5D01-11D0-BD3B-00A0C911CE86}"  # DirectShow's video input category
_CLASSES = "Software\\Classes\\CLSID\\"

IN_USE_AFTER = 0.8   # s an app keeps the camera before the phone's turns on (not a quick probe)
LET_GO_AFTER = 5.0   # s after the last app stops before the phone's turns off
ASK_EVERY = 6.0      # s between asks for the phone's camera while it isn't coming


class Unavailable(Exception):
    """The virtual camera can't be offered on this PC (message says why)."""


# ------------------------------------------------------------ the camera --

def bundled_dll() -> str | None:
    """softcam.dll as shipped: next to the frozen engine, or where build.py builds it."""
    if getattr(sys, "frozen", False):
        here = os.path.dirname(sys.executable)
    else:
        here = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                            "build", "softcam", "x64", "Release")
    p = os.path.join(here, "softcam.dll")
    return p if os.path.isfile(p) else None


def _camera_folder() -> str:
    return os.path.join(os.environ.get("LOCALAPPDATA") or os.path.expanduser("~"), "Ecosystem", "camera")


def _registered_path() -> str | None:
    import winreg
    try:
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, _CLASSES + CLSID + "\\InprocServer32") as k:
            path = winreg.QueryValueEx(k, "")[0]
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, _CLASSES + _VIDEO_INPUT + "\\Instance\\" + CLSID):
            pass
        return path
    except OSError:
        return None


def _delete_tree(path: str):
    import winreg
    try:
        with winreg.OpenKey(winreg.HKEY_CURRENT_USER, path, 0, winreg.KEY_ALL_ACCESS) as k:
            while True:
                try:
                    sub = winreg.EnumKey(k, 0)
                except OSError:
                    break
                _delete_tree(path + "\\" + sub)
        winreg.DeleteKey(winreg.HKEY_CURRENT_USER, path)
    except FileNotFoundError:
        pass


def forget():
    """Takes "Ecosystem Camera" out of apps' camera lists (this user's registration)."""
    try:
        _delete_tree(_CLASSES + _VIDEO_INPUT + "\\Instance\\" + CLSID)
        _delete_tree(_CLASSES + CLSID)
    except OSError as e:
        log.warning("couldn't remove the camera's registration: %s", e)


def load() -> ctypes.WinDLL:
    """The camera DLL, registered for this user. It runs from a copy under LOCALAPPDATA named
    by its contents: apps that used the camera keep that file loaded, which would otherwise
    stop the next update from replacing it."""
    src = bundled_dll()
    if not src:
        raise Unavailable("this build of Ecosystem has no virtual camera")
    with open(src, "rb") as f:
        data = f.read()
    folder = _camera_folder()
    os.makedirs(folder, exist_ok=True)
    dst = os.path.join(folder, f"softcam-{hashlib.sha256(data).hexdigest()[:12]}.dll")
    if not os.path.isfile(dst):
        tmp = dst + ".part"
        with open(tmp, "wb") as f:
            f.write(data)
        os.replace(tmp, dst)
    dll = ctypes.WinDLL(dst)
    dll.scCreateCamera.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_float]
    dll.scCreateCamera.restype = ctypes.c_void_p
    dll.scDeleteCamera.argtypes = [ctypes.c_void_p]
    dll.scDeleteCamera.restype = None
    dll.scSendFrame.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
    dll.scSendFrame.restype = None
    dll.scIsConnected.argtypes = [ctypes.c_void_p]
    dll.scIsConnected.restype = ctypes.c_bool
    dll.DllInstall.argtypes = [ctypes.c_int, ctypes.c_wchar_p]
    dll.DllInstall.restype = ctypes.c_long
    reg = _registered_path()
    if not reg or os.path.normcase(os.path.abspath(reg)) != os.path.normcase(os.path.abspath(dst)):
        hr = dll.DllInstall(1, "user") & 0xFFFFFFFF
        if hr:
            raise Unavailable(f"Windows didn't take the camera (0x{hr:08X})")
        log.info("Ecosystem Camera registered for this user: %s", dst)
    for name in os.listdir(folder):  # older copies, once no app holds them any more
        p = os.path.join(folder, name)
        if name.startswith("softcam-") and p != dst:
            try:
                os.remove(p)
            except OSError:
                pass
    return dll


# ------------------------------------------------------------- pictures --

def _bgr(img) -> "np.ndarray":  # noqa: F821
    import numpy as np
    return np.ascontiguousarray(np.asarray(img.convert("RGB"))[:, :, ::-1])


def placeholder(title: str, line: str = ""):
    """What apps show while the phone's picture isn't there (yet)."""
    from PIL import Image, ImageDraw, ImageFont

    img = Image.new("RGB", (W, H), (17, 19, 24))
    d = ImageDraw.Draw(img)

    def font(size: int, bold: bool = False):
        for name in (("segoeuib.ttf" if bold else "segoeui.ttf"), "arial.ttf"):
            try:
                return ImageFont.truetype(name, size)
            except OSError:
                pass
        try:
            return ImageFont.load_default(size)
        except TypeError:  # old Pillow
            return ImageFont.load_default()

    cx, cy = W // 2, H // 2 - 60
    grey = (118, 128, 148)
    d.rounded_rectangle((cx - 62, cy - 42, cx + 62, cy + 42), radius=16, outline=grey, width=5)
    d.rounded_rectangle((cx - 30, cy - 56, cx + 4, cy - 42), radius=4, fill=grey)
    d.ellipse((cx - 22, cy - 22, cx + 22, cy + 22), outline=grey, width=5)
    for text, f, y, colour in ((title, font(44, True), cy + 100, (232, 234, 240)),
                               (line, font(28), cy + 154, (150, 157, 172))):
        if not text:
            continue
        try:
            d.text((cx, y), text, font=f, fill=colour, anchor="mm")
        except (ValueError, TypeError):  # a bitmap font: no anchors
            d.text((cx - len(text) * 4, y), text, font=f, fill=colour)
    return _bgr(img)


class Fitter:
    """A decoded frame, turned upright (clockwise degrees), maybe mirrored, fitted into the
    camera's picture with black bars where its shape differs."""

    def __init__(self, w: int = W, h: int = H):
        import numpy as np
        self.w, self.h = w, h
        self.canvas = np.zeros((h, w, 3), np.uint8)
        self._shape = None

    def put(self, frame, turn: int, mirror: bool):
        import numpy as np
        turn %= 360
        side = turn % 180 != 0
        uw, uh = (frame.height, frame.width) if side else (frame.width, frame.height)
        scale = min(self.w / uw, self.h / uh)
        ow, oh = max(2, int(uw * scale) // 2 * 2), max(2, int(uh * scale) // 2 * 2)
        sw, sh = (oh, ow) if side else (ow, oh)
        if (ow, oh) != self._shape:
            self.canvas[:] = 0  # the bars around the last shape would stay
            self._shape = (ow, oh)
        # phones mark their camera's colours as BT.709 when they mark them at all
        cs = getattr(frame, "colorspace", 2)
        img = frame.reformat(width=sw, height=sh, format="bgr24", interpolation="BILINEAR",
                             src_colorspace="ITU601" if cs in (5, 6) else "ITU709").to_ndarray()
        k = (4 - turn // 90) % 4  # np.rot90 turns counterclockwise
        if k:
            img = np.rot90(img, k)
        if mirror:
            img = img[:, ::-1]
        y, x = (self.h - oh) // 2, (self.w - ow) // 2
        self.canvas[y:y + oh, x:x + ow] = img
        return self.canvas


# --------------------------------------------------------- phone stream --

class _PhoneStream:
    """The phone's camera channel through the node's proxy: decoded frames to [on_frame]."""

    def __init__(self, port: int, hello: dict, on_frame, on_end):
        self.port = port
        self.hello = hello
        self.on_frame = on_frame
        self.on_end = on_end
        self.upright = 0
        self.sock: socket.socket | None = None
        self.running = True
        self.thread = threading.Thread(target=self._run, daemon=True, name="webcam-stream")

    def start(self):
        self.thread.start()

    def stop(self):
        self.running = False
        try:
            if self.sock:
                self.sock.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass

    def _run(self):
        from .codecs import H264Decoder

        why = ""
        try:
            s = socket.create_connection(("127.0.0.1", self.port), timeout=10)
            self.sock = s
            tune(s, rcvbuf=1 << 20)
            send_line(s, "HELLO " + json.dumps(self.hello))
            s.settimeout(40)
            line = read_line(s)
            if not line.startswith("OK"):
                why = line or "no answer"
                return
            try:
                info = json.loads(line[3:] or "{}")
            except ValueError:
                info = {}
            self.upright = int(info.get("upright", info.get("rotation", 0)) or 0)
            s.settimeout(15)  # a phone that went quiet: try again rather than freeze
            dec = H264Decoder()
            frames = bad = 0
            while self.running:
                ptype, payload = read_packet(s)
                if ptype == PacketType.CONFIG:
                    cfg = json.loads(payload or b"{}")
                    if "upright" in cfg:
                        self.upright = int(cfg["upright"]) % 360
                    if cfg.get("status") == "camera_unavailable":
                        why = "ERR camera_unavailable"
                    if cfg.get("width"):
                        dec = H264Decoder()  # new geometry
                elif ptype == PacketType.H264:
                    frame = dec.decode(payload)
                    frames += 1
                    try:
                        s.sendall(b"ACK %d\n" % frames)  # the phone keeps only a few in flight
                    except OSError:
                        pass
                    if frame is None:
                        bad += 1
                        if bad in (15, 60):  # lost the thread: ask for a fresh start
                            try:
                                s.sendall(b"KEYFRAME\n")
                            except OSError:
                                pass
                        continue
                    bad = 0
                    why = ""
                    self.on_frame(frame, self.upright)
        except (OSError, ConnectionError) as e:
            if self.running and not why:
                why = str(e) or "connection lost"
        except Exception as e:  # noqa: BLE001
            log.exception("webcam stream failed")
            why = str(e)
        finally:
            try:
                if self.sock:
                    self.sock.close()
            except OSError:
                pass
            self.on_end(self, why if self.running else "")


# --------------------------------------------------------------- webcam --

class Webcam:
    """The app's `webcam*` commands: one phone's camera as Ecosystem Camera."""

    def __init__(self, emit):
        self.emit = emit
        self._lock = threading.Lock()      # the state below
        self._send_lock = threading.Lock()  # one frame into the camera at a time
        self._dll = None
        self._cam = None
        self._thread: threading.Thread | None = None
        self._running = False
        self.id = ""
        self.name = ""
        self.mirror = False
        self.turn = 0
        self._stream: _PhoneStream | None = None
        self._asked = 0.0
        self._why = ""          # the last reason the phone's picture didn't come
        self._last_frame = 0.0
        self._frames = 0
        self._fitter = Fitter()
        self._state = "off"
        self._fps = 0

    # ---- commands

    def start(self, msg: dict):
        with self._lock:
            self.mirror = bool(msg.get("mirror", self.mirror))
            self.turn = int(msg.get("turn", self.turn) or 0) % 360
            new_device = str(msg.get("id", "")) != self.id
            self.id = str(msg.get("id", ""))
            self.name = str(msg.get("name") or "the phone")
            if new_device:
                self._close_stream()
                self._why = ""
                self._asked = 0.0
            running = self._running
        if running:
            self._event(self._state)
            return
        self._running = True
        self._thread = threading.Thread(target=self._run, daemon=True, name="webcam")
        self._thread.start()

    def open(self, msg: dict):
        """The app's answer to `wanted`: the phone's camera channel to use."""
        with self._lock:
            if not self._running or self._stream is not None:
                return
            st = _PhoneStream(int(msg["port"]), msg["hello"], self._on_frame, self._on_end)
            self._stream = st
            self._frames = 0
        self._event("starting")
        st.start()

    def failed(self, msg: dict):
        with self._lock:
            self._why = str(msg.get("message") or "")
        self._event("error", message=self._why)

    def restart(self):
        with self._lock:
            self._close_stream()
            self._asked = 0.0  # ask again right away

    def stop(self, forget_it: bool = False):
        with self._lock:
            self._running = False
            self._close_stream()
            t = self._thread
        if t and t is not threading.current_thread():
            t.join(timeout=3)
        if forget_it:
            forget()
        self._event("off")

    def info(self) -> dict:
        from .audio import cable_name
        try:
            cable = cable_name()
        except Exception:  # noqa: BLE001
            cable = None
        return {"event": "webcam_info", "camera": bundled_dll() is not None, "cable": cable}

    # ---- the camera

    def _event(self, state: str, **extra):
        self._state = state
        self.emit({"event": "webcam", "id": self.id, "state": state, **extra})

    def _close_stream(self):  # with self._lock
        st = self._stream
        self._stream = None
        if st:
            st.stop()

    def _send(self, img):
        with self._send_lock:
            if self._cam:
                self._dll.scSendFrame(self._cam, img.ctypes.data)

    def _on_frame(self, frame, upright: int):
        with self._lock:
            turn, mirror = (upright + self.turn) % 360, self.mirror
        img = self._fitter.put(frame, turn, mirror)
        self._send(img)
        self._last_frame = time.monotonic()
        self._frames += 1

    def _on_end(self, st: _PhoneStream, why: str):
        with self._lock:
            if self._stream is st:
                self._stream = None
            if why:
                self._why = why
        if why:
            self._event("error", message=why)

    def _run(self):
        try:
            self._dll = load()
        except Exception as e:  # noqa: BLE001
            log.warning("no virtual camera: %s", e)
            self._running = False
            self._event("error", message=str(e), fatal=True)
            return
        cam = None
        for _ in range(10):  # the last engine's may still be going away
            cam = self._dll.scCreateCamera(W, H, 0.0)
            if cam or not self._running:
                break
            time.sleep(0.5)
        if not cam:
            self._running = False
            self._event("error", message="Another program is using Ecosystem Camera", fatal=True)
            return
        self._cam = cam
        log.info("Ecosystem Camera on (%s)", self.name)
        self._event("ready")
        shown = None  # the placeholder on show
        seen = first = 0.0
        fps_at, fps_frames = time.monotonic(), 0
        try:
            while self._running:
                now = time.monotonic()
                using = self._dll.scIsConnected(cam)
                if using:
                    seen = now
                    first = first or now
                else:
                    first = 0.0
                in_use = using and now - first >= IN_USE_AFTER
                with self._lock:
                    st = self._stream
                    if st and not using and now - seen >= LET_GO_AFTER:
                        self._close_stream()  # nobody's watching: the phone's camera off
                        st = None
                        let_go = True
                    else:
                        let_go = False
                    ask = in_use and st is None and now - self._asked >= ASK_EVERY
                    if ask:
                        self._asked = now
                    why, name = self._why, self.name
                if let_go:
                    log.info("no app uses Ecosystem Camera any more: phone camera off")
                    self._event("ready")
                if ask:
                    self._event("wanted")
                live = now - self._last_frame < 1.0
                if using and not live:
                    if st or ask:
                        want = (f"Starting the camera on {name}…", "")
                    elif why:
                        want = (f"Can’t show {name}’s camera", _short(why))
                    else:
                        want = (f"Starting the camera on {name}…", "")
                    if want != shown:
                        img = placeholder(*want)
                        shown = want
                    self._send(img)  # a few a second keep apps from deciding it's dead
                elif live:
                    shown = None
                if now - fps_at >= 2.0:
                    fps = round((self._frames - fps_frames) / (now - fps_at))
                    fps_at, fps_frames = now, self._frames
                    if live and (self._state != "live" or fps != self._fps):
                        self._fps = fps
                        self._event("live", fps=fps, in_use=True)
                time.sleep(0.2 if not live else 0.5)
        finally:
            with self._lock:
                self._close_stream()
            with self._send_lock:
                self._cam = None
                try:
                    self._dll.scDeleteCamera(cam)
                except Exception:  # noqa: BLE001
                    pass
            log.info("Ecosystem Camera off")


def _short(why: str) -> str:
    """A phone's refusal in a few words, for the picture apps show."""
    code = why.split(" ", 1)[1] if why.startswith("ERR ") else why
    return {
        "find_disabled": "Turn on “Find this phone” in Ecosystem on the phone",
        "find_no_camera": "Ecosystem may not use the camera on the phone",
        "camera_unavailable": "The phone’s camera is busy or closed — still trying",
        "unreachable": "The phone can’t be reached — still trying",
    }.get(code.strip(), "Still trying…")
