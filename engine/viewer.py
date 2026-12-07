"""Remote-screen viewer windows (SDL2): view and control a paired phone or PC.

Video arrives as H.264 access units (or JPEG) through a local proxy port the
Ecosystem app opens for this device; the app's node does the secure
connection. Decoding is PyAV (FFmpeg) in low-delay mode, display is an SDL
YUV texture (colour conversion on the GPU), so a frame is on screen a few
milliseconds after it arrives.

Phone controls:  left mouse = touch, right click = Back, middle click = Home,
                 wheel = scroll, keyboard types into the focused field,
                 Alt+H Home, Alt+B/Esc Back, Alt+S Recents, Alt+N Notifications,
                 Alt+Up/Down volume, Alt+P power, F11 fullscreen.
PC controls:     mouse and the full physical keyboard (key down/up), F11
                 fullscreen (Ctrl+Alt+F for PCs, where F11 goes to the PC).
Drop files on the window to send them to the device.
"""

import base64
import ctypes
import io
import json
import logging
import os
import queue
import socket
import struct
import threading
import time

log = logging.getLogger("viewer")

try:
    try:  # SDL2 DLLs ship in the pysdl2-dll package (also inside the frozen engine)
        import sdl2dll  # type: ignore
        os.environ.setdefault("PYSDL2_DLL_PATH", sdl2dll.get_dllpath())
    except Exception:  # noqa: BLE001
        pass
    import sdl2  # type: ignore
    try:
        import sdl2.sdlttf as ttf  # type: ignore
    except Exception:  # noqa: BLE001
        ttf = None
except Exception as _e:  # noqa: BLE001
    sdl2 = None
    ttf = None
    log.warning("SDL2 not available: viewer disabled (%s)", _e)

from .wire import PacketType, read_line, read_packet, send_line, tune

# ------------------------------------------------------------ key names ----

def _scancode_names() -> dict[int, str]:
    if sdl2 is None:
        return {}
    s = sdl2
    m = {}
    for i, ch in enumerate("abcdefghijklmnopqrstuvwxyz"):
        m[s.SDL_SCANCODE_A + i] = ch
    for i, ch in enumerate("1234567890"):
        m[s.SDL_SCANCODE_1 + i] = ch
    for i in range(12):
        m[s.SDL_SCANCODE_F1 + i] = f"f{i + 1}"
    for i in range(12):
        m[s.SDL_SCANCODE_F13 + i] = f"f{i + 13}"
    m.update({
        s.SDL_SCANCODE_RETURN: "enter", s.SDL_SCANCODE_ESCAPE: "esc", s.SDL_SCANCODE_BACKSPACE: "backspace",
        s.SDL_SCANCODE_TAB: "tab", s.SDL_SCANCODE_SPACE: "space", s.SDL_SCANCODE_MINUS: "-",
        s.SDL_SCANCODE_EQUALS: "=", s.SDL_SCANCODE_LEFTBRACKET: "[", s.SDL_SCANCODE_RIGHTBRACKET: "]",
        s.SDL_SCANCODE_BACKSLASH: "\\", s.SDL_SCANCODE_SEMICOLON: ";", s.SDL_SCANCODE_APOSTROPHE: "'",
        s.SDL_SCANCODE_GRAVE: "`", s.SDL_SCANCODE_COMMA: ",", s.SDL_SCANCODE_PERIOD: ".",
        s.SDL_SCANCODE_SLASH: "/", s.SDL_SCANCODE_CAPSLOCK: "capslock",
        s.SDL_SCANCODE_PRINTSCREEN: "printscreen", s.SDL_SCANCODE_SCROLLLOCK: "scrolllock",
        s.SDL_SCANCODE_PAUSE: "pause", s.SDL_SCANCODE_INSERT: "insert", s.SDL_SCANCODE_HOME: "home",
        s.SDL_SCANCODE_PAGEUP: "pgup", s.SDL_SCANCODE_DELETE: "delete", s.SDL_SCANCODE_END: "end",
        s.SDL_SCANCODE_PAGEDOWN: "pgdn", s.SDL_SCANCODE_RIGHT: "right", s.SDL_SCANCODE_LEFT: "left",
        s.SDL_SCANCODE_DOWN: "down", s.SDL_SCANCODE_UP: "up", s.SDL_SCANCODE_NUMLOCKCLEAR: "numlock",
        s.SDL_SCANCODE_KP_DIVIDE: "numdiv", s.SDL_SCANCODE_KP_MULTIPLY: "nummul",
        s.SDL_SCANCODE_KP_MINUS: "numsub", s.SDL_SCANCODE_KP_PLUS: "numadd",
        s.SDL_SCANCODE_KP_ENTER: "numenter", s.SDL_SCANCODE_KP_PERIOD: "numdec",
        s.SDL_SCANCODE_KP_0: "num0", s.SDL_SCANCODE_APPLICATION: "menu",
        s.SDL_SCANCODE_LCTRL: "ctrl", s.SDL_SCANCODE_LSHIFT: "shift", s.SDL_SCANCODE_LALT: "alt",
        s.SDL_SCANCODE_LGUI: "win", s.SDL_SCANCODE_RCTRL: "rctrl", s.SDL_SCANCODE_RSHIFT: "rshift",
        s.SDL_SCANCODE_RALT: "ralt", s.SDL_SCANCODE_RGUI: "rwin",
        s.SDL_SCANCODE_AUDIONEXT: "medianext", s.SDL_SCANCODE_AUDIOPREV: "mediaprev",
        s.SDL_SCANCODE_AUDIOSTOP: "mediastop", s.SDL_SCANCODE_AUDIOPLAY: "mediaplaypause",
        s.SDL_SCANCODE_AUDIOMUTE: "volumemute", s.SDL_SCANCODE_VOLUMEUP: "volumeup",
        s.SDL_SCANCODE_VOLUMEDOWN: "volumedown",
    })
    for i in range(9):
        m[s.SDL_SCANCODE_KP_1 + i] = f"num{i + 1}"
    return m


SCANCODES = _scancode_names()

# Keys a phone understands as keys (everything printable goes through TYPE).
_PHONE_KEYS = {"enter", "backspace", "delete", "tab", "left", "right", "up", "down", "home", "end",
               "pgup", "pgdn", "esc", "numenter"}


def _fit(win_w, win_h, vid_w, vid_h, right_pad=0):
    avail_w = max(1, win_w - right_pad)
    if vid_w <= 0 or vid_h <= 0:
        return 0, 0, avail_w, win_h
    s = min(avail_w / vid_w, win_h / vid_h)
    w, h = int(vid_w * s), int(vid_h * s)
    return (avail_w - w) // 2, (win_h - h) // 2, w, h


# ================================================================ Viewer ==


class Viewer:
    TOOLBAR_W = 56

    def __init__(self, mgr: "ViewerManager", msg: dict):
        self.mgr = mgr
        self.id = str(msg.get("id"))
        self.name = str(msg.get("name", "Device"))
        self.platform = str(msg.get("platform", "android"))
        self.port = int(msg["port"])
        self.token = str(msg.get("token", ""))
        # The app's node proxies us to the device; it needs to know which one and how.
        self.route = {"device": msg.get("device"), **({"route": msg["route"]} if msg.get("route") else {})}
        st = msg.get("settings") or {}
        self.settings = {
            "codec": "h264", "fps": int(st.get("fps", 60)), "bitrate_mbps": float(st.get("bitrate_mbps", 8)),
            "max_height": int(st.get("max_height", 1920 if self.platform == "android" else 1080)),
        }
        self.phone = self.platform == "android"
        self.hwnd = None
        self.rect = None
        self.window = None
        self.renderer = None
        self.texture = None
        self.tex_size = (0, 0)
        self.tex_fmt = None
        self.video_size = (0, 0)
        self.status = f"Connecting to {self.name}…"
        self.frame_lock = threading.Lock()
        self.frame = None            # (kind, w, h, data)
        self.new_frame = False
        self.alive = True
        self.ctl_sock: socket.socket | None = None
        self.vid_sock: socket.socket | None = None
        self.ctl_lock = threading.Lock()
        self.buttons_down: set[int] = set()
        self.touching = False
        self.fullscreen = False
        self.fps = 0.0
        self._frames = 0
        self._fps_t = time.perf_counter()
        self.cursors: dict[int, object] = {}
        self.cursor_ids: dict[int, object] = {}
        self.last_motion = 0.0
        self.pending_move = None
        self.pressed_keys: set[str] = set()

    # ----------------------------------------------------- window (SDL) --

    def create_window(self):
        title = f"{self.name} — Ecosystem".encode()
        if self.phone:
            w, h = 420, 860
        else:
            w, h = 1280, 760
        flags = sdl2.SDL_WINDOW_RESIZABLE | sdl2.SDL_WINDOW_ALLOW_HIGHDPI
        self.window = sdl2.SDL_CreateWindow(title, sdl2.SDL_WINDOWPOS_CENTERED, sdl2.SDL_WINDOWPOS_CENTERED,
                                            w + (self.TOOLBAR_W if self.phone else 0), h, flags)
        self.renderer = sdl2.SDL_CreateRenderer(self.window, -1, sdl2.SDL_RENDERER_ACCELERATED)
        if not self.renderer:
            self.renderer = sdl2.SDL_CreateRenderer(self.window, -1, 0)
        self.window_id = sdl2.SDL_GetWindowID(self.window)
        sdl2.SDL_StartTextInput()
        threading.Thread(target=self._video_loop, daemon=True, name=f"vid-{self.id}").start()
        threading.Thread(target=self._control_loop, daemon=True, name=f"ctl-{self.id}").start()
        if not self.phone:
            threading.Thread(target=self._cursor_loop, daemon=True, name=f"cur-{self.id}").start()

    def destroy(self):
        self.alive = False
        for s in (self.ctl_sock, self.vid_sock):
            try:
                if s:
                    s.close()
            except OSError:
                pass
        if self.texture:
            sdl2.SDL_DestroyTexture(self.texture)
        if self.renderer:
            sdl2.SDL_DestroyRenderer(self.renderer)
        if self.window:
            sdl2.SDL_DestroyWindow(self.window)
        for c in self.cursors.values():
            sdl2.SDL_FreeCursor(c)

    # ------------------------------------------------------------ network --

    def _open(self, ch: str, extra: dict | None = None) -> socket.socket:
        s = socket.create_connection(("127.0.0.1", self.port), timeout=15)
        tune(s, rcvbuf=1 << 20)
        hello = {"token": self.token, "ch": ch, **self.route, **(extra or {})}
        send_line(s, "HELLO " + json.dumps(hello))
        line = read_line(s)
        if not line.startswith("OK"):
            s.close()
            raise ConnectionError(line)
        s.settimeout(None)
        return s

    def _video_loop(self):
        from .codecs import H264Decoder
        attempts = 0
        while self.alive:
            try:
                self.status = f"Connecting to {self.name}…" if attempts == 0 else "Reconnecting…"
                self.mgr.wake()
                s = self._open("video", {**self.settings, "ack": True, "ack_jpeg": True})
                self.vid_sock = s
                attempts = 0
                dec = H264Decoder()
                frames = 0
                self.status = "Waiting for video…"
                self.mgr.wake()
                got = False
                while self.alive:
                    ptype, payload = read_packet(s)
                    if ptype == PacketType.CONFIG:
                        cfg = json.loads(payload)
                        st = cfg.get("status")
                        if st == "waiting_consent":
                            self.status = "Allow screen sharing on the phone…"
                        elif st == "denied":
                            self.status = "Screen sharing was denied on the phone"
                        elif st == "no_projection":
                            self.status = "Screen sharing unavailable on the phone"
                        if cfg.get("width"):
                            self.video_size = (int(cfg["width"]), int(cfg["height"]))
                            dec = H264Decoder()  # new stream geometry: fresh decoder
                        self.mgr.wake()
                    elif ptype == PacketType.H264:
                        frame = dec.decode(payload)
                        frames += 1
                        try:  # flow control: the host keeps only a few frames in flight
                            s.sendall(b"ACK %d\n" % frames)
                        except OSError:
                            pass
                        if frame is None:
                            continue
                        arr = frame.to_ndarray(format="yuv420p")
                        self._set_frame(("yuv", frame.width, frame.height, arr))
                        if not got:
                            got = True
                            self.status = None
                    elif ptype == PacketType.JPEG:
                        from PIL import Image
                        frames += 1
                        try:
                            s.sendall(b"ACK %d\n" % frames)
                        except OSError:
                            pass
                        img = Image.open(io.BytesIO(payload)).convert("RGB")
                        self._set_frame(("rgb", img.width, img.height, img.tobytes()))
                        self.status = None
            except (OSError, ConnectionError, ValueError, struct.error) as e:
                if not self.alive:
                    return
                msg = str(e)
                if msg.startswith("ERR"):
                    self.status = _friendly(msg)
                else:
                    self.status = "Connection lost — reconnecting…"
                self.mgr.wake()
                attempts += 1
                time.sleep(min(5.0, 0.5 * attempts))

    def _set_frame(self, frame):
        with self.frame_lock:
            self.frame = frame
            self.new_frame = True
        self._frames += 1
        now = time.perf_counter()
        if now - self._fps_t >= 1.0:
            self.fps = self._frames / (now - self._fps_t)
            self._frames = 0
            self._fps_t = now
        self.mgr.wake()

    def _control_loop(self):
        while self.alive:
            try:
                s = self._open("control", {"clip": True})
                self.ctl_sock = s
                buf = b""
                while self.alive:
                    data = s.recv(65536)
                    if not data:
                        raise ConnectionError("closed")
                    buf += data
                    *lines, buf = buf.split(b"\n")
                    for raw in lines:
                        line = raw.decode("utf-8", "replace").strip()
                        if line.startswith("CLIP:"):
                            try:
                                from . import win32
                                text = base64.b64decode(line[5:]).decode("utf-8", "replace")
                                win32.set_clipboard_text(text)
                            except Exception:  # noqa: BLE001
                                pass
            except (OSError, ConnectionError):
                self.ctl_sock = None
                if not self.alive:
                    return
                time.sleep(1.0)

    def _cursor_loop(self):
        while self.alive:
            try:
                s = self._open("cursor")
                while self.alive:
                    ptype, p = read_packet(s)
                    if ptype == PacketType.CURSOR_SHAPE:
                        cid, hx, hy = struct.unpack(">IHH", p[:8])
                        self.mgr.post(lambda c=cid, x=hx, y=hy, png=p[8:]: self._set_cursor_shape(c, x, y, png))
                    elif ptype == PacketType.CURSOR_CACHED:
                        cid = struct.unpack(">I", p[:4])[0]
                        self.mgr.post(lambda c=cid: self._use_cursor(c))
            except (OSError, ConnectionError, struct.error):
                if not self.alive:
                    return
                time.sleep(1.0)

    def _set_cursor_shape(self, cid, hx, hy, png):
        try:
            from PIL import Image
            img = Image.open(io.BytesIO(png)).convert("RGBA")
            data = img.tobytes()
            buf = ctypes.create_string_buffer(data)
            surf = sdl2.SDL_CreateRGBSurfaceWithFormatFrom(buf, img.width, img.height, 32, img.width * 4,
                                                           sdl2.SDL_PIXELFORMAT_ABGR8888)
            cur = sdl2.SDL_CreateColorCursor(surf, hx, hy)
            sdl2.SDL_FreeSurface(surf)
            if cur:
                old = self.cursors.pop(cid, None)
                self.cursors[cid] = cur
                sdl2.SDL_SetCursor(cur)
                if old:
                    sdl2.SDL_FreeCursor(old)
        except Exception:  # noqa: BLE001
            pass

    def _use_cursor(self, cid):
        cur = self.cursors.get(cid)
        if cur:
            sdl2.SDL_SetCursor(cur)

    def send(self, line: str):
        s = self.ctl_sock
        if s is None:
            return
        try:
            with self.ctl_lock:
                s.sendall((line + "\n").encode("utf-8"))
        except OSError:
            pass

    def request_keyframe(self):
        s = self.vid_sock
        if s:
            try:
                s.sendall(b"KEYFRAME\n")
            except OSError:
                pass

    # ------------------------------------------------------------- render --

    def _video_rect(self):
        w, h = ctypes.c_int(), ctypes.c_int()
        sdl2.SDL_GetRendererOutputSize(self.renderer, ctypes.byref(w), ctypes.byref(h))
        pad = self.TOOLBAR_W if self.phone and not self.fullscreen else 0
        vw, vh = self.video_size if self.video_size[0] else (self.tex_size or (16, 9))
        return _fit(w.value, h.value, vw, vh, pad), (w.value, h.value)

    def render(self):
        with self.frame_lock:
            frame = self.frame if self.new_frame else None
            self.new_frame = False
        if frame is not None:
            kind, fw, fh, data = frame
            fmt = sdl2.SDL_PIXELFORMAT_IYUV if kind == "yuv" else sdl2.SDL_PIXELFORMAT_RGB24
            if self.texture is None or self.tex_size != (fw, fh) or self.tex_fmt != fmt:
                if self.texture:
                    sdl2.SDL_DestroyTexture(self.texture)
                self.texture = sdl2.SDL_CreateTexture(self.renderer, fmt, sdl2.SDL_TEXTUREACCESS_STREAMING, fw, fh)
                self.tex_size, self.tex_fmt = (fw, fh), fmt
                if not self.video_size[0]:
                    self.video_size = (fw, fh)
            if kind == "yuv":
                y_size = fw * fh
                c_w, c_h = (fw + 1) // 2, (fh + 1) // 2
                flat = data.reshape(-1)
                base = flat.ctypes.data
                sdl2.SDL_UpdateYUVTexture(self.texture, None,
                                          ctypes.cast(base, ctypes.POINTER(ctypes.c_ubyte)), fw,
                                          ctypes.cast(base + y_size, ctypes.POINTER(ctypes.c_ubyte)), c_w,
                                          ctypes.cast(base + y_size + c_w * c_h, ctypes.POINTER(ctypes.c_ubyte)), c_w)
            else:
                sdl2.SDL_UpdateTexture(self.texture, None, data, fw * 3)
        sdl2.SDL_SetRenderDrawColor(self.renderer, 12, 12, 14, 255)
        sdl2.SDL_RenderClear(self.renderer)
        (x, y, w, h), (ww, wh) = self._video_rect()
        if self.texture:
            sdl2.SDL_RenderCopy(self.renderer, self.texture, None, sdl2.SDL_Rect(x, y, w, h))
        if self.phone and not self.fullscreen:
            self.mgr.draw_toolbar(self, ww - self.TOOLBAR_W, wh)
        if self.status:
            self.mgr.draw_status(self, self.status, ww, wh)
        sdl2.SDL_RenderPresent(self.renderer)
        title = f"{self.name} — Ecosystem" + (f"  ·  {self.fps:.0f} fps" if self.fps and not self.status else "")
        sdl2.SDL_SetWindowTitle(self.window, title.encode())

    # -------------------------------------------------------------- input --

    def _norm(self, px, py):
        """Window point -> normalised video coordinates (None if outside the video)."""
        (x, y, w, h), _ = self._video_rect()
        if w <= 0 or h <= 0:
            return None
        nx, ny = (px - x) / w, (py - y) / h
        inside = 0 <= nx <= 1 and 0 <= ny <= 1
        return max(0.0, min(1.0, nx)), max(0.0, min(1.0, ny)), inside

    def _scale_point(self, px, py):
        """Event coordinates (window units) -> renderer pixels (high-DPI)."""
        ww, wh = ctypes.c_int(), ctypes.c_int()
        sdl2.SDL_GetWindowSize(self.window, ctypes.byref(ww), ctypes.byref(wh))
        (_, _, _, _), (rw, rh) = self._video_rect()
        sx = rw / max(1, ww.value)
        sy = rh / max(1, wh.value)
        return px * sx, py * sy

    def on_event(self, ev):
        t = ev.type
        if t == sdl2.SDL_MOUSEMOTION:
            px, py = self._scale_point(ev.motion.x, ev.motion.y)
            n = self._norm(px, py)
            if n is None:
                return
            nx, ny, inside = n
            if self.phone:
                if self.touching:
                    self.send(f"TOUCH:move,0,{nx:.5f},{ny:.5f}")
            elif inside or self.buttons_down:
                self.send(f"MOVETO:{nx:.5f},{ny:.5f}")
        elif t in (sdl2.SDL_MOUSEBUTTONDOWN, sdl2.SDL_MOUSEBUTTONUP):
            down = t == sdl2.SDL_MOUSEBUTTONDOWN
            px, py = self._scale_point(ev.button.x, ev.button.y)
            if self.phone and not self.fullscreen and down:
                (_, _), (ww, wh) = (0, 0), self._video_rect()[1]
                if px >= ww - self.TOOLBAR_W:
                    self.mgr.toolbar_click(self, py, wh)
                    return
            n = self._norm(px, py)
            if n is None:
                return
            nx, ny, inside = n
            b = ev.button.button
            if self.phone:
                if b == sdl2.SDL_BUTTON_LEFT:
                    if down and inside:
                        self.touching = True
                        self.send(f"TOUCH:down,0,{nx:.5f},{ny:.5f}")
                    elif not down and self.touching:
                        self.touching = False
                        self.send(f"TOUCH:up,0,{nx:.5f},{ny:.5f}")
                elif down and b == sdl2.SDL_BUTTON_RIGHT:
                    self.send("ACTION:back")
                elif down and b == sdl2.SDL_BUTTON_MIDDLE:
                    self.send("ACTION:home")
                return
            name = {sdl2.SDL_BUTTON_LEFT: "LEFT", sdl2.SDL_BUTTON_RIGHT: "RIGHT",
                    sdl2.SDL_BUTTON_MIDDLE: "MIDDLE", sdl2.SDL_BUTTON_X1: "X1",
                    sdl2.SDL_BUTTON_X2: "X2"}.get(b)
            if not name:
                return
            if down and not inside:
                return
            self.send(f"MOVETO:{nx:.5f},{ny:.5f}")
            self.send(f"{'DOWN' if down else 'UP'}:{name}")
            (self.buttons_down.add if down else self.buttons_down.discard)(b)
            if down:
                sdl2.SDL_CaptureMouse(sdl2.SDL_TRUE)
            elif not self.buttons_down:
                sdl2.SDL_CaptureMouse(sdl2.SDL_FALSE)
        elif t == sdl2.SDL_MOUSEWHEEL:
            vy = getattr(ev.wheel, "preciseY", ev.wheel.y) or ev.wheel.y
            vx = getattr(ev.wheel, "preciseX", ev.wheel.x) or ev.wheel.x
            if ev.wheel.direction == sdl2.SDL_MOUSEWHEEL_FLIPPED:
                vx, vy = -vx, -vy
            mx, my = ctypes.c_int(), ctypes.c_int()
            sdl2.SDL_GetMouseState(ctypes.byref(mx), ctypes.byref(my))
            px, py = self._scale_point(mx.value, my.value)
            n = self._norm(px, py)
            pos = f",{n[0]:.4f},{n[1]:.4f}" if n else ""
            if vy:
                self.send(f"SCROLL:{vy:.3f}{pos}")
            if vx:
                self.send(f"HSCROLL:{vx:.3f}{pos}")
        elif t in (sdl2.SDL_KEYDOWN, sdl2.SDL_KEYUP):
            self._on_key(ev, t == sdl2.SDL_KEYDOWN)
        elif t == sdl2.SDL_TEXTINPUT:
            if self.phone:
                text = ev.text.text.decode("utf-8", "replace")
                mods = sdl2.SDL_GetModState()
                if text and not (mods & (sdl2.KMOD_CTRL | sdl2.KMOD_ALT)):
                    self.send("TYPE:" + text)
        elif t == sdl2.SDL_DROPFILE:
            path = ctypes.cast(ev.drop.file, ctypes.c_char_p).value.decode("utf-8", "replace")
            sdl2.SDL_free(ev.drop.file)
            self.mgr.dropped(self, path)
        elif t == sdl2.SDL_WINDOWEVENT:
            we = ev.window.event
            if we == sdl2.SDL_WINDOWEVENT_CLOSE:
                self.mgr.close(self.id, reason="closed")
            elif we == sdl2.SDL_WINDOWEVENT_FOCUS_LOST:
                self._release_keys()
            elif we == sdl2.SDL_WINDOWEVENT_FOCUS_GAINED:
                self._push_clipboard()

    def _push_clipboard(self):
        """PC clipboard -> device when the window gets focus (so Ctrl+V on the phone works)."""
        try:
            from . import win32
            text = win32.get_clipboard_text()
            if text and len(text) < 1_000_000 and text != getattr(self, "_last_clip", None):
                self._last_clip = text
                self.send("CLIP:" + base64.b64encode(text.encode("utf-8")).decode())
        except Exception:  # noqa: BLE001
            pass

    def _release_keys(self):
        if not self.phone:
            for k in list(self.pressed_keys):
                self.send(f"KEYUP:{k}")
            self.pressed_keys.clear()
            self.send("RELEASE")

    def _toggle_fullscreen(self):
        self.fullscreen = not self.fullscreen
        sdl2.SDL_SetWindowFullscreen(self.window, sdl2.SDL_WINDOW_FULLSCREEN_DESKTOP if self.fullscreen else 0)
        # Capture Alt+Tab / Win in fullscreen, like remote desktop clients.
        sdl2.SDL_SetWindowKeyboardGrab(self.window, sdl2.SDL_TRUE if (self.fullscreen and not self.phone)
                                       else sdl2.SDL_FALSE)
        self.mgr.wake()

    def _on_key(self, ev, down: bool):
        sc = ev.key.keysym.scancode
        name = SCANCODES.get(sc)
        mods = ev.key.keysym.mod
        ctrl, alt, shift = bool(mods & sdl2.KMOD_CTRL), bool(mods & sdl2.KMOD_ALT), bool(mods & sdl2.KMOD_SHIFT)
        # viewer shortcuts
        if down and ((self.phone and name == "f11") or (ctrl and alt and name == "f")):
            self._toggle_fullscreen()
            return
        if self.phone:
            if not down:
                return
            if alt and name in ("h", "b", "s", "n", "p", "up", "down", "o"):
                act = {"h": "home", "b": "back", "s": "recents", "p": "power", "up": "volup",
                       "down": "voldown", "o": "lock",
                       "n": "quicksettings" if shift else "notifications"}[name]
                self.send(f"ACTION:{act}")
            elif name == "esc":
                self.send("ACTION:back")
            elif ctrl and name in ("a", "c", "v", "x", "z", "y"):
                if name == "v":
                    self._push_clipboard()
                self.send(f"KEY:ctrl+{name}")
            elif name in _PHONE_KEYS:
                self.send(f"KEY:{'shift+' if shift else ''}{name}")
            return
        if name is None:
            return
        if down:
            if ev.key.repeat and name in self.pressed_keys:
                self.send(f"KEYDOWN:{name}")  # auto-repeat
                return
            self.pressed_keys.add(name)
            self.send(f"KEYDOWN:{name}")
        else:
            self.pressed_keys.discard(name)
            self.send(f"KEYUP:{name}")


def _friendly(err: str) -> str:
    code = err.split()[1] if len(err.split()) > 1 else err
    return {
        "unreachable": "Device unreachable — is it on and connected?",
        "unpaired": "This device is no longer paired",
        "no_engine": "Screen sharing isn't running on that device",
        "control_disabled": "Remote control is turned off on that device",
        "busy": "Device is busy",
    }.get(code, err)


# ========================================================= ViewerManager ==


class ViewerManager:
    """Runs the SDL event loop (main thread) for every open viewer window."""

    def __init__(self, emit):
        self.emit = emit
        self.viewers: dict[str, Viewer] = {}
        self.by_window: dict[int, Viewer] = {}
        self.tasks: "queue.Queue" = queue.Queue()
        self._quit = False
        self._wake_type = None
        self.font = None
        self.icon_font = None
        self._text_cache: dict = {}

    # thread-safe API
    def open(self, msg: dict):
        self.post(lambda: self._open(msg))

    def close(self, vid: str, reason: str = "closed"):
        self.post(lambda: self._close(vid, reason))

    def quit(self):
        self._quit = True
        self.wake()

    def post(self, fn):
        self.tasks.put(fn)
        self.wake()

    def wake(self):
        if sdl2 is None or self._wake_type is None:
            return
        ev = sdl2.SDL_Event()
        ev.type = self._wake_type
        sdl2.SDL_PushEvent(ctypes.byref(ev))

    def dropped(self, viewer: Viewer, path: str):
        self.emit({"event": "files_dropped", "id": viewer.id, "paths": [path]})

    # SDL thread
    def _open(self, msg):
        if sdl2 is None:
            self.emit({"event": "viewer_closed", "id": msg.get("id"), "reason": "SDL2 missing"})
            return
        vid = str(msg.get("id"))
        if vid in self.viewers:
            sdl2.SDL_RaiseWindow(self.viewers[vid].window)
            return
        v = Viewer(self, msg)
        v.create_window()
        self.viewers[vid] = v
        self.by_window[v.window_id] = v
        self.emit({"event": "viewer_opened", "id": vid})

    def _close(self, vid, reason):
        v = self.viewers.pop(vid, None)
        if v is None:
            return
        self.by_window.pop(v.window_id, None)
        v.destroy()
        self.emit({"event": "viewer_closed", "id": vid, "reason": reason})

    def _load_fonts(self):
        if ttf is None or self.font is not None:
            return
        try:
            ttf.TTF_Init()
            windir = os.environ.get("WINDIR", r"C:\Windows")
            for f in ("segoeui.ttf", "arial.ttf"):
                p = os.path.join(windir, "Fonts", f)
                if os.path.exists(p):
                    self.font = ttf.TTF_OpenFont(p.encode(), 18)
                    break
            for f in ("seguisym.ttf", "segoeui.ttf"):
                p = os.path.join(windir, "Fonts", f)
                if os.path.exists(p):
                    self.icon_font = ttf.TTF_OpenFont(p.encode(), 22)
                    break
        except Exception:  # noqa: BLE001
            self.font = None

    def _text(self, viewer, text, font, color=(235, 235, 240)):
        if not font:
            return None, 0, 0
        key = (viewer.window_id, text, id(font), color)
        hit = self._text_cache.get(key)
        if hit:
            return hit
        surf = ttf.TTF_RenderUTF8_Blended(font, text.encode("utf-8"), sdl2.SDL_Color(*color, 255))
        if not surf:
            return None, 0, 0
        tex = sdl2.SDL_CreateTextureFromSurface(viewer.renderer, surf)
        w, h = surf.contents.w, surf.contents.h
        sdl2.SDL_FreeSurface(surf)
        if len(self._text_cache) > 200:
            for (wid, *_), (t, _, _) in list(self._text_cache.items()):
                sdl2.SDL_DestroyTexture(t)
            self._text_cache.clear()
        self._text_cache[key] = (tex, w, h)
        return tex, w, h

    def draw_status(self, viewer, text, ww, wh):
        r = viewer.renderer
        sdl2.SDL_SetRenderDrawBlendMode(r, sdl2.SDL_BLENDMODE_BLEND)
        tex, w, h = self._text(viewer, text, self.font)
        bw, bh = max(w + 40, 200), h + 28
        x, y = (ww - bw) // 2, (wh - bh) // 2
        sdl2.SDL_SetRenderDrawColor(r, 30, 30, 36, 230)
        sdl2.SDL_RenderFillRect(r, sdl2.SDL_Rect(x, y, bw, bh))
        if tex:
            sdl2.SDL_RenderCopy(r, tex, None, sdl2.SDL_Rect((ww - w) // 2, y + 14, w, h))

    TOOLBAR = [("◁", "back", "Back"), ("○", "home", "Home"), ("□", "recents", "Recents"),
               ("▼", "notifications", "Notifications"), ("+", "volup", "Volume up"),
               ("−", "voldown", "Volume down"), ("⏻", "power", "Power"), ("⤢", "fullscreen", "Fullscreen")]

    def draw_toolbar(self, viewer, x0, wh):
        r = viewer.renderer
        sdl2.SDL_SetRenderDrawBlendMode(r, sdl2.SDL_BLENDMODE_BLEND)
        sdl2.SDL_SetRenderDrawColor(r, 28, 28, 32, 255)
        sdl2.SDL_RenderFillRect(r, sdl2.SDL_Rect(x0, 0, Viewer.TOOLBAR_W, wh))
        n = len(self.TOOLBAR)
        step = min(64, wh // max(1, n))
        top = (wh - step * n) // 2
        for i, (glyph, _, _) in enumerate(self.TOOLBAR):
            tex, w, h = self._text(viewer, glyph, self.icon_font or self.font)
            cy = top + i * step + step // 2
            if tex:
                sdl2.SDL_RenderCopy(r, tex, None, sdl2.SDL_Rect(x0 + (Viewer.TOOLBAR_W - w) // 2, cy - h // 2, w, h))

    def toolbar_click(self, viewer, py, wh):
        n = len(self.TOOLBAR)
        step = min(64, wh // max(1, n))
        top = (wh - step * n) // 2
        i = int((py - top) // step)
        if 0 <= i < n:
            action = self.TOOLBAR[i][1]
            if action == "fullscreen":
                viewer._toggle_fullscreen()
            else:
                viewer.send(f"ACTION:{action}")

    def run(self):
        if sdl2 is None:
            while not self._quit:
                try:
                    fn = self.tasks.get(timeout=0.5)
                    fn()
                except queue.Empty:
                    pass
            return
        sdl2.SDL_SetHint(sdl2.SDL_HINT_RENDER_SCALE_QUALITY, b"linear")
        sdl2.SDL_SetHint(b"SDL_WINDOWS_DPI_AWARENESS", b"permonitorv2")
        sdl2.SDL_SetHint(sdl2.SDL_HINT_MOUSE_FOCUS_CLICKTHROUGH, b"1")
        sdl2.SDL_SetHint(sdl2.SDL_HINT_GRAB_KEYBOARD, b"1")
        sdl2.SDL_SetHint(b"SDL_VIDEO_MINIMIZE_ON_FOCUS_LOSS", b"0")
        sdl2.SDL_SetHint(b"SDL_WINDOWS_NO_CLOSE_ON_ALT_F4", b"1")
        if sdl2.SDL_Init(sdl2.SDL_INIT_VIDEO | sdl2.SDL_INIT_EVENTS) != 0:
            log.error("SDL init failed: %s", sdl2.SDL_GetError())
        sdl2.SDL_EventState(sdl2.SDL_DROPFILE, sdl2.SDL_ENABLE)
        self._wake_type = sdl2.SDL_RegisterEvents(1)
        self._load_fonts()
        ev = sdl2.SDL_Event()
        while not self._quit:
            timeout = 8 if self.viewers else 200
            if sdl2.SDL_WaitEventTimeout(ctypes.byref(ev), timeout):
                self._dispatch(ev)
                while sdl2.SDL_PollEvent(ctypes.byref(ev)):
                    self._dispatch(ev)
            while True:
                try:
                    fn = self.tasks.get_nowait()
                except queue.Empty:
                    break
                try:
                    fn()
                except Exception:  # noqa: BLE001
                    log.exception("viewer task failed")
            for v in list(self.viewers.values()):
                try:
                    v.render()
                except Exception:  # noqa: BLE001
                    log.exception("render failed")
        for vid in list(self.viewers):
            self._close(vid, "quit")
        sdl2.SDL_Quit()

    def _dispatch(self, ev):
        if ev.type == self._wake_type:
            return
        if ev.type == sdl2.SDL_DROPFILE:
            v = self.by_window.get(ev.drop.windowID)
        elif ev.type in (sdl2.SDL_KEYDOWN, sdl2.SDL_KEYUP):
            v = self.by_window.get(ev.key.windowID)
        elif ev.type == sdl2.SDL_TEXTINPUT:
            v = self.by_window.get(ev.text.windowID)
        elif ev.type == sdl2.SDL_MOUSEMOTION:
            v = self.by_window.get(ev.motion.windowID)
        elif ev.type in (sdl2.SDL_MOUSEBUTTONDOWN, sdl2.SDL_MOUSEBUTTONUP):
            v = self.by_window.get(ev.button.windowID)
        elif ev.type == sdl2.SDL_MOUSEWHEEL:
            v = self.by_window.get(ev.wheel.windowID)
        elif ev.type == sdl2.SDL_WINDOWEVENT:
            v = self.by_window.get(ev.window.windowID)
        else:
            return
        if v is not None:
            try:
                v.on_event(ev)
            except Exception:  # noqa: BLE001
                log.exception("event handling failed")
