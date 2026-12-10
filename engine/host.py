"""Screen host: lets a paired device see and control this PC.

The engine only listens on 127.0.0.1. Remote devices never talk to it
directly: the Ecosystem app's node authenticates them (TLS + pairing keys)
and then opens a local connection here, starting with

    HELLO {"token": <engine token>, "ch": "control"|"video"|"cursor"|"audio", "peer": <name>, ...}

and the engine answers `OK {json}` or `ERR <reason>`.

control  text lines, client -> host (see CommandHandler); host -> client: PONG, CLIP
video    framed packets host -> client; client -> host lines: KEYFRAME, SET {json}
cursor   framed packets host -> client
audio    framed packets host -> client: this PC's sound as Opus (see audio.py)
"""

import base64
import collections
import hmac
import json
import logging
import logging.handlers
import os
import socket
import struct
import threading
import time

from . import win32
from .capture import Capturer
from .codecs import H264Encoder, JpegEncoder, pick_h264_encoder, scaled_size
from .wire import PacketType, read_line, send_line, send_packet, tune

log = logging.getLogger("host")

_audio_state: list = []


def _audio_ok() -> bool:
    """This PC can share its sound (checked once: it opens the audio device list)."""
    if not _audio_state:
        from .audio import available
        _audio_state.append(available())
    return _audio_state[0]


class HostServer:
    def __init__(self, token: str, emit):
        self.token = token
        self.emit = emit          # emit(dict): event to the app
        self.allow_control = True
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.sock.bind(("127.0.0.1", 0))
        self.sock.listen(32)
        self.port = self.sock.getsockname()[1]
        self._sessions: dict[int, dict] = {}
        self._lock = threading.Lock()
        self._next_id = 0

    def serve_forever(self):
        while True:
            try:
                conn, _ = self.sock.accept()
            except OSError:
                return
            threading.Thread(target=self._handle, args=(conn,), daemon=True).start()

    # --------------------------------------------------------- handshake --

    def _handle(self, conn: socket.socket):
        conn.settimeout(5)
        try:
            line = read_line(conn)
            if not line.startswith("HELLO"):
                send_line(conn, "ERR bad_hello")
                return conn.close()
            req = json.loads(line[5:].strip() or "{}")
            if not isinstance(req, dict) or not hmac.compare_digest(
                    str(req.get("token", "")).encode(), self.token.encode()):
                send_line(conn, "ERR bad_token")
                return conn.close()
        except (OSError, ConnectionError, ValueError):
            return conn.close()
        conn.settimeout(None)
        ch = req.get("ch")
        handler = {"control": self._control, "video": self._video, "cursor": self._cursor,
                   "audio": self._audio}.get(ch)
        if handler is None:
            # e.g. "find": finding a lost device is for phones
            send_line(conn, "ERR unsupported_channel")
            return conn.close()
        with self._lock:
            self._next_id += 1
            sid = self._next_id
            self._sessions[sid] = {"ch": ch, "peer": req.get("peer", "?"), "peer_id": req.get("peer_id")}
        self.emit({"event": "host_session", "state": "open", "id": sid, "ch": ch,
                   "peer": req.get("peer", "?"), "peer_id": req.get("peer_id")})
        try:
            handler(conn, req)
        except (OSError, ConnectionError):
            pass
        except Exception:  # noqa: BLE001
            log.exception("%s channel crashed", ch)
        finally:
            try:
                conn.close()
            except OSError:
                pass
            with self._lock:
                self._sessions.pop(sid, None)
            self.emit({"event": "host_session", "state": "closed", "id": sid, "ch": ch,
                       "peer": req.get("peer", "?"), "peer_id": req.get("peer_id")})

    @staticmethod
    def info() -> dict:
        _, _, w, h = win32.primary_monitor_rect()
        enc = pick_h264_encoder()
        return {"platform": "windows", "screen_w": w, "screen_h": h, "host": socket.gethostname(),
                "h264": enc is not None, "encoder": enc[0] if enc else "jpeg",
                "audio": "direct" if _audio_ok() else "none"}

    # ------------------------------------------------------------- audio --

    def _audio(self, conn: socket.socket, req: dict):
        from .audio import AudioSession
        AudioSession(conn, req).run()

    # ----------------------------------------------------------- control --

    def _control(self, conn: socket.socket, req: dict):
        send_line(conn, "OK " + json.dumps({**self.info(), "ch": "control"}))
        tune(conn)
        CommandHandler(conn, req, self).run()

    # ------------------------------------------------------------- video --

    def _video(self, conn: socket.socket, req: dict):
        VideoSession(conn, req).run()

    # ------------------------------------------------------------ cursor --

    def _cursor(self, conn: socket.socket, req: dict):
        send_line(conn, "OK " + json.dumps({**self.info(), "ch": "cursor"}))
        tune(conn)
        # Viewers draw the pointer themselves; positions only matter for moves they didn't
        # make, and each one is a packet of its own (a load on a slow mobile link).
        hz = max(10, min(120, int(req.get("hz", 120))))
        interval = 1.0 / hz
        sent_shapes: set[int] = set()
        bitmaps: dict[int, tuple[bytes, int, int] | None] = {}
        last_handle = last_pos = last_visible = None
        last_send = 0.0
        while True:
            t0 = time.perf_counter()
            visible, handle, x, y = win32.cursor_info()
            if visible != last_visible:
                if not visible:
                    send_packet(conn, PacketType.CURSOR_HIDDEN)
                last_pos = None  # a position packet tells the client it is visible again
            last_visible = visible
            if visible and handle != last_handle:
                if handle in sent_shapes:
                    send_packet(conn, PacketType.CURSOR_CACHED, struct.pack(">I", handle & 0xFFFFFFFF))
                else:
                    if handle not in bitmaps:
                        bitmaps[handle] = win32.cursor_bitmap(handle)
                    bmp = bitmaps[handle]
                    if bmp:
                        png, hx, hy = bmp
                        send_packet(conn, PacketType.CURSOR_SHAPE,
                                    struct.pack(">IHH", handle & 0xFFFFFFFF, hx, hy) + png)
                        sent_shapes.add(handle)
                last_handle = handle
                last_pos = None
            if visible:
                left, top, w, h = win32.primary_monitor_rect()
                pos = ((x - left) / max(1, w), (y - top) / max(1, h))
                if pos != last_pos or t0 - last_send > 1.0:  # on change + 1 Hz heartbeat
                    send_packet(conn, PacketType.CURSOR_POS, struct.pack(">ff", *pos))
                    last_pos, last_send = pos, t0
            elapsed = time.perf_counter() - t0
            if elapsed < interval:
                time.sleep(interval - elapsed)


# ================================================================ CONTROL ==

_PC_ACTIONS = {
    "volup": "volumeup", "voldown": "volumedown", "mute": "volumemute",
    "playpause": "mediaplaypause", "next": "medianext", "prev": "mediaprev",
    "start": "win", "desktop": "win+d", "taskview": "win+tab", "screenshot": "win+shift+s",
    "explorer": "win+e", "settings": "win+i", "run": "win+r", "taskmgr": "ctrl+shift+esc",
    "switchapp": "alt+tab", "close": "alt+f4", "back": "browserback", "home": "win+d",
    "recents": "win+tab", "notifications": "win+n", "quicksettings": "win+a",
}


class CommandHandler:
    """Input protocol (client -> host), one command per line:

    MOVE:dx,dy              relative move in PC pixels (the client applies speed/acceleration)
    MOVETO:nx,ny            absolute move, normalised 0..1 on the streamed monitor
    CLICK:LEFT|RIGHT|MIDDLE|X1|X2
    DOWN:<button> / UP:<button>
    SCROLL:notches          vertical wheel, fractional notches (+ = up)
    HSCROLL:notches         horizontal wheel (+ = right)
    ZOOM:notches            ctrl + wheel
    TYPE:text               unicode text
    KEY:ctrl+c              tap a key / combo
    KEYDOWN:name / KEYUP:name   hold / release a single key (physical keyboard)
    ACTION:name             system action (volup, playpause, start, lock, ...)
    CLIP:<base64 utf-8>     set this PC's clipboard
    PING:token              -> PONG:token
    RELEASE                 release every held key / button
    """

    def __init__(self, sock: socket.socket, req: dict, server: HostServer):
        self.sock = sock
        self.server = server
        self.sens = float(req.get("sensitivity", 1.0))
        self._acc = [0.0, 0.0]
        self._wheel = [0.0, 0.0]
        self._buttons: set[str] = set()
        self._keys: set[str] = set()
        self._send_lock = threading.Lock()
        self._clip_sync = bool(req.get("clip", False))
        self._last_clip_set = None
        self._alive = True
        # A one-off line from a paired device's card (its clipboard): no input, as the node
        # doesn't show it as a session. Other sessions follow allow_control.
        self._input = not req.get("quick")

    def _reply(self, text: str):
        with self._send_lock:
            send_line(self.sock, text)

    def run(self):
        if self._clip_sync:
            threading.Thread(target=self._watch_clipboard, daemon=True).start()
        buf = b""
        try:
            while True:
                data = self.sock.recv(65536)
                if not data:
                    break
                buf += data
                *lines, buf = buf.split(b"\n")
                for raw in lines:
                    line = raw.decode("utf-8", "replace").rstrip("\r")
                    if line:
                        try:
                            self.handle(line)
                        except Exception as e:  # noqa: BLE001 - one bad command must not kill the session
                            log.debug("bad command %r: %s", line, e)
        except OSError:
            pass
        finally:
            self._alive = False
            self.release_all()

    def release_all(self):
        for b in list(self._buttons):  # never leave a button or key stuck down
            win32.mouse_button(b, down=False)
        for k in list(self._keys):
            win32.key_event(k, False)
        self._buttons.clear()
        self._keys.clear()

    def _watch_clipboard(self):
        seq = win32.clipboard_seq()
        while self._alive:
            time.sleep(0.4)
            s = win32.clipboard_seq()
            if s == seq:
                continue
            seq = s
            text = win32.get_clipboard_text()
            if text and text != self._last_clip_set and len(text) < 1_000_000:
                try:
                    self._reply("CLIP:" + base64.b64encode(text.encode("utf-8")).decode())
                except OSError:
                    return

    def _wheel_ticks(self, idx: int, notches: float) -> int:
        self._wheel[idx] += notches * win32.WHEEL_DELTA
        ticks = int(self._wheel[idx])
        self._wheel[idx] -= ticks
        return ticks

    def handle(self, line: str):
        action, _, val = line.partition(":")
        action = action.upper()
        allowed = self.server.allow_control and self._input
        if action == "PING":
            self._reply("PONG:" + val)
        elif action == "CLIP":
            text = base64.b64decode(val).decode("utf-8", "replace")
            self._last_clip_set = text
            win32.set_clipboard_text(text)
        elif not allowed:
            return
        elif action == "MOVE":
            dx, dy = (float(v) for v in val.split(","))
            self._acc[0] += dx * self.sens
            self._acc[1] += dy * self.sens
            ix, iy = int(self._acc[0]), int(self._acc[1])
            if ix or iy:
                self._acc[0] -= ix
                self._acc[1] -= iy
                x, y = win32.get_cursor_pos()
                win32.mouse_move_to(x + ix, y + iy)
        elif action == "MOVETO":
            nx, ny = (min(1.0, max(0.0, float(v))) for v in val.split(","))
            left, top, w, h = win32.primary_monitor_rect()
            win32.mouse_move_to(left + nx * (w - 1), top + ny * (h - 1))
        elif action == "CLICK":
            win32.mouse_button(val or "left")
        elif action in ("DOWN", "UP"):
            b = (val or "left").lower()
            win32.mouse_button(b, down=action == "DOWN")
            (self._buttons.add if action == "DOWN" else self._buttons.discard)(b)
        elif action == "TOUCH":
            # TOUCH:down|move|up,id,nx,ny - a touchscreen client in direct mode
            kind, _pid, nx, ny = val.split(",")[:4]
            self.handle(f"MOVETO:{nx},{ny}")
            if kind in ("down", "up"):
                self.handle(f"{kind.upper()}:LEFT")
        elif action == "SCROLL":  # SCROLL:notches[,nx,ny]
            win32.mouse_wheel(self._wheel_ticks(0, float(val.split(",")[0])))
        elif action == "HSCROLL":
            win32.mouse_wheel(self._wheel_ticks(1, float(val.split(",")[0])), horizontal=True)
        elif action == "ZOOM":
            ticks = self._wheel_ticks(0, float(val.split(",")[0]))
            if ticks:
                win32.key_event("ctrl", True)
                win32.mouse_wheel(ticks)
                win32.key_event("ctrl", False)
        elif action == "TYPE":
            win32.type_text(val)
        elif action == "KEY":
            win32.key_combo(val)
        elif action in ("KEYDOWN", "KEYUP"):
            name = val.strip().lower()
            if win32.key_event(name, action == "KEYDOWN"):
                (self._keys.add if action == "KEYDOWN" else self._keys.discard)(name)
        elif action == "ACTION":
            name = val.strip().lower()
            if name == "lock":
                win32.user32.LockWorkStation()
            elif name in _PC_ACTIONS:
                win32.key_combo(_PC_ACTIONS[name])
        elif action == "RELEASE":
            self.release_all()


# ================================================================== VIDEO ==


class _LatestFrame:
    """Single-slot mailbox: the encoder always takes the newest capture."""

    def __init__(self):
        self._cv = threading.Condition()
        self._frame = None
        self._seq = 0
        self.puts = 0  # pictures put here since the stats last read it (a frozen picture: was it the capture?)

    def put(self, frame):
        with self._cv:
            self._frame = frame
            self._seq += 1
            self.puts += 1
            self._cv.notify()

    def take(self, last_seq: int, timeout: float):
        with self._cv:
            if self._seq == last_seq:
                self._cv.wait(timeout)
            return self._frame, self._seq

    def peek(self):
        with self._cv:
            return self._frame, self._seq

    def repeat(self):
        """Re-offer the current frame (e.g. so a keyframe goes out on a static screen)."""
        with self._cv:
            if self._frame is not None:
                self._seq += 1
                self._cv.notify()


class _SharedCapture:
    """One screen capture for every viewer of this PC.

    Starting a Windows Graphics Capture session while another one is still
    shutting down crashes the capture library, which used to happen on every
    reconnect. All viewers share one session; it stays open for a few seconds
    after the last viewer leaves, so a reconnect also gets frames instantly.
    """

    LINGER = 10.0

    def __init__(self):
        self._lock = threading.RLock()
        self._cap: Capturer | None = None
        self._sinks: list = []
        self._interval = None
        self._close_timer: threading.Timer | None = None

    def _sink(self, frame):
        for s in list(self._sinks):
            try:
                s(frame)
            except Exception:  # noqa: BLE001
                pass

    def acquire(self, sink, wgc_interval_ms) -> Capturer:
        with self._lock:
            if self._close_timer:
                self._close_timer.cancel()
                self._close_timer = None
            if sink not in self._sinks:
                self._sinks.append(sink)
            if self._cap is None or self._cap.closed:
                self._open(wgc_interval_ms)
            elif self._cap.last_frame is not None:
                sink(self._cap.last_frame)  # a joining viewer gets the current picture at once
            return self._cap

    def _open(self, interval):
        if self._cap is not None:
            self._cap.close()
            time.sleep(0.3)  # let the old session finish tearing down
        self._interval = interval
        self._cap = Capturer(sink=self._sink, wgc_interval_ms=interval)

    def check(self) -> Capturer | None:
        """Reopens a push session that Windows ended (display change, ...)."""
        with self._lock:
            if self._cap is not None and self._cap.closed and self._sinks:
                self._open(self._interval)
            return self._cap

    def grab(self):
        with self._lock:
            if self._cap is None:
                return None, False
            return self._cap.grab()

    def describe(self) -> str:
        """Backend and how long ago it last delivered a new picture (for the stats log)."""
        cap = self._cap
        if cap is None:
            return "none"
        if not cap.push:
            return cap.backend or "?"
        age = time.perf_counter() - cap.last_push if cap.last_push else -1.0
        return "%s/%.1fs%s" % (cap.backend, age, "/closed" if cap.closed else "")

    def release(self, sink):
        with self._lock:
            if sink in self._sinks:
                self._sinks.remove(sink)
            if not self._sinks and self._close_timer is None:
                self._close_timer = threading.Timer(self.LINGER, self._close_idle)
                self._close_timer.daemon = True
                self._close_timer.start()

    def _close_idle(self):
        with self._lock:
            self._close_timer = None
            if not self._sinks and self._cap is not None:
                self._cap.close()
                self._cap = None


SHARED_CAPTURE = _SharedCapture()


_stats_log: logging.Logger | None = None


def stats_log() -> logging.Logger:
    """Per-second stream stats in the app's data folder (engine.log, ~1 MB): how
    a remote session really behaved, for diagnosing lag after the fact."""
    global _stats_log
    if _stats_log is None:
        lg = logging.getLogger("eco.stream")
        lg.setLevel(logging.INFO)
        try:
            folder = os.path.join(os.environ.get("APPDATA", "."), "Ecosystem", "Ecosystem")
            os.makedirs(folder, exist_ok=True)
            h = logging.handlers.RotatingFileHandler(os.path.join(folder, "engine.log"), maxBytes=1 << 20,
                                                     backupCount=1, encoding="utf-8")
            h.setFormatter(logging.Formatter("%(asctime)s.%(msecs)03d %(message)s", "%Y-%m-%d %H:%M:%S"))
            lg.addHandler(h)
        except OSError:
            pass
        _stats_log = lg
    return _stats_log


# JPEG (compatibility mode) sends every frame as a whole picture, so on a slow
# link a frame's size is its delay. Frames are sized to cross the link in about
# JPEG_FRAME_S by walking down this ladder of (scale, quality); level 0 uses the
# viewer's quality. JPEG_RATIO is each level's size relative to level 0
# (measured on desktop pictures; the host learns the real level-0 size as it goes).
# A picture that stops changing is sent once more, sharper, while the link is
# idle: up to JPEG_STILL_S worth of link time.
# The ladder stays at full resolution down to low qualities: for the same bytes,
# text stays far crisper than in a smaller picture stretched back up (e.g. 1.0/q25
# ~31 dB against 27 dB for 0.75/q50 of the same size), and it encodes faster, as
# there's nothing to resize. Only below that does it give up pixels.
JPEG_LEVELS = ((1.0, 80), (1.0, 60), (1.0, 45), (1.0, 35), (1.0, 25), (1.0, 18), (1.0, 12), (0.6667, 30),
               (0.5, 40), (0.5, 25), (0.375, 35), (0.25, 40))
JPEG_RATIO = (1.0, 0.67, 0.56, 0.49, 0.40, 0.34, 0.29, 0.21, 0.153, 0.121, 0.088, 0.045)
JPEG_FRAME_S = 0.1
JPEG_STILL_S = 0.3
JPEG_UP = 0.85  # step to a sharper level once its frames fit in this share of JPEG_FRAME_S


class VideoSession:
    """One viewer's stream.

    Flow control (viewers that send `ACK <frames>`): a frame is only encoded
    while the oldest unacknowledged one is younger than the link's base round
    trip plus a small budget. Otherwise the newest capture waits in the
    mailbox, so nothing queues up in socket buffers and the picture never lags
    behind; the bitrate follows what the link actually delivers.

    Three limits keep anything from queueing up on a slow link (a phone's
    mobile upload, say): what's in flight may not be older than the base round
    trip plus a small budget, never older than MAX_DELAY whatever the link, and
    may not hold more bytes than the link delivered in that time (one big frame
    must not add seconds of queue).

    The base round trip must be the link's, not one inflated by our own
    backlog: a backlog would otherwise "become" the base and be kept for good
    (a stream stuck many seconds behind). A frame sent while nothing else is in
    flight measures it as it is; when none has been for PROBE_EVERY (steady
    motion), the stream drains - waits until everything sent is acknowledged -
    and the next frame measures it. A drain is short (a few round trips at
    most): on a link that stalls now and then, waiting it out would freeze
    the picture for as long as the stall lasts.

    Wi-Fi and mobile links delay single frames by 100+ ms now and then (radio
    power saving, scheduling) without any backlog of ours. The budget allows
    for that jitter (twice its running mean deviation, at most one base round
    trip more) - otherwise every such delay would hold the stream back.

    H.264 bitrate: every change costs NVENC a keyframe (a moment of blur), so
    it changes rarely and only on evidence. What the link carries comes from
    delivery rates and from how long lone big frames take to cross it. Mobile
    links stall for a moment every few seconds whatever the bitrate and then
    catch up in a burst, so waiting for the link alone isn't a reason to step
    down: the bitrate drops when the link held frames back for a couple of
    seconds without ever delivering faster than the encoder. Remote streams run
    at most REMOTE_FPS, NVENC's slower preset with a second pass, and no
    periodic keyframes (viewers ask for one when they need it).

    When the screen stops changing, the last picture is offered to the encoder
    again for a moment (REFINE_*): each pass sharpens it, so text settles crisp
    within a second instead of staying as blurred as it was while moving.

    JPEG viewers acknowledge frames too when they say so (`ack_jpeg`; older
    ones don't, and would otherwise stall the stream). A JPEG frame is a whole
    picture, so its size is sized to the link as well (see JPEG_LEVELS).
    """

    MAX_FPS = 240
    REMOTE_FPS = 30        # over the internet, a sharper picture beats more frames of a blurred one
    MIN_BITRATE = 0.3e6
    MAX_DELAY = 1.0        # s a frame may be in flight, whatever the link
    PROBE_EVERY = 8.0      # s without a frame sent into an empty pipe before a drain
    PROBE_EVERY_REMOTE = 15.0  # ...over the internet, where each drain costs a round trip of picture
    STALL_MIN = 2.0        # s without any acknowledgement before giving up on what's in flight...
    STALL_MAX = 6.0        # ...(4 budgets, within these bounds)
    VIEWER_GONE = 20.0     # s without any acknowledgement at all: the viewer is gone, end the stream
    REFINE_AFTER = 0.08    # s after the screen stops changing: offer it again at the frame rate...
    REFINE_FOR = 1.5       # ...until this long after the change,
    REFINE_INFLIGHT = 1    # ...with at most this many other frames on their way
    RATE_HOLD = 6.0        # s between H.264 bitrate changes up (each costs a keyframe)
    PROBE_HOLD = 12.0      # s before trying a higher bitrate than the link has shown
    RTT_BUCKET = 10.0      # base round trip = minimum over the last 3 such buckets
    BW_BUCKET = 2.0        # link rate = maximum delivery rate over the last 5 such buckets
    DISPERSION_MIN = 16_000  # bytes: a lone frame at least this big shows the link's rate
    SMALL_FRAME = 3_000      # bytes: a frame this small takes the link no noticeable time

    def __init__(self, sock: socket.socket, req: dict):
        self.sock = sock
        self.running = threading.Event()
        self.running.set()
        self.mailbox = _LatestFrame()
        self.keyframe = threading.Event()
        self.restart_capture = threading.Event()
        self.lock = threading.Lock()
        codec = str(req.get("codec", "h264")).lower()
        if codec == "h264" and pick_h264_encoder() is None:
            codec = "jpeg"
        self.codec = codec
        # over the internet (viewers that ask to start low are remote ones as well)
        self.remote = bool(req.get("remote")) or float(req.get("start_mbps", 0) or 0) > 0
        self._apply(req)
        self.enc_fps = self.fps
        self.acks = bool(req.get("ack")) and (codec == "h264" or bool(req.get("ack_jpeg")))
        self.name = "video[%s]" % req.get("peer", "local")
        self.req = {k: req.get(k) for k in ("codec", "fps", "bitrate_mbps", "start_mbps", "max_height", "ack",
                                            "ack_jpeg", "remote")}
        # flow control state
        self.fc = threading.Condition()
        self.sent = 0
        self.acked = 0
        self.send_times: dict[int, float] = {}
        self.send_sizes: dict[int, int] = {}
        self.send_full: dict[int, bool] = {}  # sent the moment the link had room (it was the limit)
        self.send_clean: set[int] = set()  # sent with (next to) nothing in flight (see _sample_frame)
        self.link_limited = False  # the frame being prepared waited for the link
        now = time.perf_counter()
        self.rtt_min = [float("inf")] * 3  # current + two previous RTT_BUCKETs
        self.rtt_small = [float("inf")] * 3  # the same, of frames up to SMALL_FRAME only
        self.small_samples = 0
        self.rtt_bucket = now
        self.last_rtt = 0.0
        self.srtt = 0.0    # smoothed round trip...
        self.rttvar = 0.0  # ...and its mean deviation (jitter), as TCP keeps them
        self.inflight_bytes = 0
        self.acked_bytes = 0
        self.ack_log: collections.deque = collections.deque()  # (time, acked_bytes)
        self.bw_max = [0.0] * 5  # bytes/s per BW_BUCKET
        self.bw_bucket = now
        self.link_measured = False  # link_now holds a sample taken while the link set the pace
        self.link_now = 0.0  # recent delivery rate, bytes/s: follows a slower link within a second
        self.stall_resets = 0
        self.clean_at = time.perf_counter()  # last frame sent with nothing else in flight
        self.probing_since = 0.0
        self.last_ack_at = time.perf_counter()
        self.heard_at = self.last_ack_at  # last real acknowledgement (stall resets don't count)
        self.enc_empty = 0  # pictures in a row the encoder took without giving anything back
        # bitrate in use (<= self.bitrate, the target); remote viewers ask to start low and climb
        start = float(req.get("start_mbps", 0) or 0) * 1e6
        self.rate = min(self.bitrate, max(self.MIN_BITRATE, start)) if start > 0 else self.bitrate
        self.win_start = time.perf_counter()
        self.win_bytes = 0
        self.win_frames = 0
        self.win_skipped = 0.0
        self.rate_at = now          # last bitrate change (see _h264_rate)
        self.blurred_at = 0.0       # last keyframe: a still screen is sharpened again after one
        self.rate_changes = 0
        self.tight = 0              # seconds in a row the link held frames back
        self.demand: collections.deque = collections.deque(maxlen=4)  # recent seconds that used the bitrate
        self.held: collections.deque = collections.deque(maxlen=4)  # share of recent seconds spent waiting
        # JPEG frame sizing (see JPEG_LEVELS)
        self.jpeg_level: int | None = None  # level for changing pictures
        self.jpeg_k = 0.0                   # level-0 frame size of the current content, bytes
        self.jpeg_up_at = 0.0               # no step to a sharper level before this
        self.jpeg_frame = None              # the last picture sent...
        self.jpeg_frame_level = 0           # ...and the level it was sent at

    def _apply(self, opts: dict):
        self.fps = int(min(self.MAX_FPS, max(5, int(opts.get("fps", getattr(self, "fps", 60))))))
        if self.remote:
            self.fps = min(self.fps, self.REMOTE_FPS)
        self.max_h = int(opts.get("max_height", getattr(self, "max_h", 1080)))
        self.bitrate = float(opts.get("bitrate_mbps", getattr(self, "bitrate", 12e6) / 1e6)) * 1e6
        self.quality = int(opts.get("jpeg_quality", getattr(self, "quality", 80)))
        if getattr(self, "rate", None) is not None and self.rate > self.bitrate:
            self.rate = self.bitrate

    def run(self):
        _, _, sw, sh = win32.primary_monitor_rect()
        w, h = scaled_size(sw, sh, self.max_h)
        send_line(self.sock, "OK " + json.dumps({**HostServer.info(), "ch": "video", "codec": self.codec,
                                                 "width": w, "height": h, "fps": self.fps}))
        tune(self.sock, sndbuf=512 * 1024)
        stats_log().info("%s start %dx%d %s", self.name, w, h, json.dumps(self.req))
        threading.Thread(target=self._control_reader, daemon=True).start()
        threading.Thread(target=self._capture_loop, daemon=True).start()
        try:
            self._encode_loop()
        finally:
            self.running.clear()
            with self.fc:
                self.fc.notify_all()
            stats_log().info("%s end", self.name)

    def _control_reader(self):
        """Client -> host requests on the video socket."""
        try:
            while self.running.is_set():
                line = read_line(self.sock).strip()
                up = line.upper()
                if up.startswith("ACK "):
                    try:
                        self._on_ack(int(line[4:].strip()))
                    except ValueError:
                        pass
                elif up == "KEYFRAME":
                    self.keyframe.set()
                    self.mailbox.repeat()  # don't wait for the screen to change
                elif up.startswith("SET "):
                    opts = json.loads(line[4:])
                    with self.lock:
                        old_fps = self.fps
                        self._apply(opts)
                        if self.fps != old_fps:
                            self.restart_capture.set()
                    self.keyframe.set()
                    self.mailbox.repeat()
        except (OSError, ConnectionError, ValueError):
            self.running.clear()
            with self.fc:
                self.fc.notify_all()

    # ------------------------------------------------------- flow control --

    def _on_ack(self, n: int):
        now = time.perf_counter()
        with self.fc:
            # A viewer can't have more than was sent; if its count runs ahead anyway, take it
            # as "everything arrived" rather than ignore it for good (a stream stuck waiting).
            n = min(n, self.sent)
            if n <= self.acked:
                return
            self.last_ack_at = self.heard_at = now
            got = 0
            full = False
            for k in range(self.acked + 1, n + 1):
                size = self.send_sizes.pop(k, 0)
                got += size
                t = self.send_times.pop(k, None)
                full = self.send_full.pop(k, False)
                clean = k in self.send_clean
                self.send_clean.discard(k)
                if k == n and t is not None:
                    rtt = now - t
                    self.last_rtt = rtt
                    if self.srtt:
                        self.rttvar = 0.75 * self.rttvar + 0.25 * abs(rtt - self.srtt)
                        self.srtt = 0.875 * self.srtt + 0.125 * rtt
                    else:
                        self.srtt = rtt
                    if now - self.rtt_bucket > self.RTT_BUCKET:
                        self.rtt_min = [float("inf")] + self.rtt_min[:-1]
                        self.rtt_small = [float("inf")] + self.rtt_small[:-1]
                        self.rtt_bucket = now
                    self.rtt_min[0] = min(self.rtt_min[0], rtt)
                    if size <= self.SMALL_FRAME:
                        self.rtt_small[0] = min(self.rtt_small[0], rtt)
                        self.small_samples += 1
                    elif clean:
                        self._sample_frame(now, size, rtt)
            self.acked = n
            self.win_bytes += got
            self.inflight_bytes = max(0, self.inflight_bytes - got)
            self.acked_bytes += got
            self._sample_link(now, full)
            self.fc.notify_all()

    def _sample_link(self, now: float, full: bool):
        """Delivery rate over about one round trip; its recent maximum is what the link carries.

        JPEG frames are sized by `link_now` instead: it follows a link that slows down
        within a second (a 10 s maximum would keep frames too big for that long), and
        learns only from `full` frames - sent while the link set the pace. Frames from a
        pipe with room to spare (typing, a still screen) arrive as fast as they're made:
        they may raise it, never wear it down."""
        log = self.ack_log
        log.append((now, self.acked_bytes))
        span = max(0.05, self._base_rtt())
        while len(log) > 2 and now - log[1][0] >= span:
            log.popleft()
        t0, b0 = log[0]
        if now - t0 >= span / 2 and self.acked_bytes > b0:
            rate = (self.acked_bytes - b0) / (now - t0)
            if now - self.bw_bucket > self.BW_BUCKET:
                self.bw_max = [0.0] + self.bw_max[:-1]
                self.bw_bucket = now
            self.bw_max[0] = max(self.bw_max[0], rate)
            if full:
                self.link_now = 0.6 * self.link_now + 0.4 * rate if self.link_measured else max(self.link_now, rate)
                self.link_measured = True
            else:
                self.link_now = max(self.link_now, rate)

    def _sample_frame(self, now: float, size: int, rtt: float):
        """A frame sent into an empty pipe crossed the link on its own: whatever its round
        trip took beyond the base is the time the link needed to carry it. The delivery rate
        can't show this for a lone frame (it gets one acknowledgement), so without it the
        link would look only as fast as the encoder - big frames (a keyframe, a still picture
        being sharpened) show what it really carries. Jitter can only make it look slower."""
        # The round trip of frames too small to take the link any time (typing, the pointer):
        # the base of every frame's round trip includes some of its own carrying time.
        # A few of them may all have met some jitter, which would make the link look faster.
        spent = rtt - min(self.rtt_small)
        if size < self.DISPERSION_MIN or spent < 0.004 or self.small_samples < 8:
            return
        if now - self.bw_bucket > self.BW_BUCKET:
            self.bw_max = [0.0] + self.bw_max[:-1]
            self.bw_bucket = now
        self.bw_max[0] = max(self.bw_max[0], size / spent)

    def _base_rtt(self) -> float:
        m = min(self.rtt_min)
        return 0.04 if m == float("inf") else m

    def _budget(self) -> float:
        base = self._base_rtt()
        # Jitter allowance: at most one more base round trip (at least 100 ms), so a
        # backlog of our own can never pass for jitter and grow without end.
        jitter = min(2.0 * self.rttvar, max(0.1, base))
        return min(self.MAX_DELAY, base + max(0.03, 2.0 / max(1, self.enc_fps), jitter))

    def _drain_limit(self) -> float:
        """How long a drain may wait for the pipe to empty: a few round trips. A link
        that stalls longer than that isn't drained - it would only freeze the picture."""
        return min(2.0, max(0.25, 2.0 * self._base_rtt() + 4.0 * self.rttvar))

    def _stall_limit(self) -> float:
        return min(self.STALL_MAX, max(self.STALL_MIN, 4.0 * self._budget()))

    def _link_bytes(self) -> float:
        """Bytes the link delivers within one budget (0 = not measured yet). A few big
        JPEG frames would fill a 10 s maximum on their own, so they go by the recent rate."""
        rate = self._link_rate() if self.codec == "jpeg" else max(self.bw_max)
        return rate * self._budget() * 1.25

    def _congested(self, now: float) -> bool:
        inflight = self.sent - self.acked
        sampled = min(self.rtt_min) != float("inf")
        if self.probing_since:
            # Draining: nothing new until all of it is acknowledged (briefly).
            if inflight > 0 and now - self.probing_since < self._drain_limit():
                return True
            if inflight > 0:
                self.clean_at = now  # it didn't empty in time: try again a while later
            self.probing_since = 0.0
        if inflight <= 0:
            # Into an empty pipe: its round trip has no backlog of ours in it (the base
            # stays honest without a drain), and its delivery says nothing about the link.
            self.clean_at = now
            self.link_limited = False
            return False
        every = self.PROBE_EVERY_REMOTE if self.remote else self.PROBE_EVERY
        if sampled and now - self.clean_at >= every:
            self.probing_since = now
            return True
        if not sampled:
            return inflight >= 3  # no round-trip sample yet: just cap what's in flight
        oldest = self.send_times.get(self.acked + 1)
        cap = self._link_bytes()
        if inflight >= 120 or (oldest is not None and now - oldest > self._budget()) or (
                cap > 0 and self.inflight_bytes > cap):
            self.link_limited = True  # the link, not the source, sets the pace (see _sample_link)
            return True
        return False

    def _wait_for_link(self) -> float:
        """Blocks while the link is behind; returns the time spent waiting."""
        if not self.acks:
            return 0.0
        t0 = time.perf_counter()
        with self.fc:
            self.link_limited = False
            while self.running.is_set() and self._congested(time.perf_counter()):
                self.fc.wait(0.005)
                now = time.perf_counter()
                if now - self.heard_at > self.VIEWER_GONE and self.sent > self.acked:
                    # Not one acknowledgement in all this time: the viewer is gone (an app
                    # that dropped this connection without closing it). It reconnects if not.
                    stats_log().info("%s no acknowledgements for %ds: ending", self.name, self.VIEWER_GONE)
                    self.running.clear()
                    break
                # waiting since the last acknowledgement, or since the oldest frame went out
                since = max(self.last_ack_at, self.send_times.get(self.acked + 1, now))
                if now - since > self._stall_limit() and self.sent > self.acked:
                    # Nothing acknowledged for a while: the link stalled (or the viewer lost
                    # count). Forget what's in flight and go on - the stream is reliable, so
                    # nothing was lost and the viewer needs no keyframe; sending a little now
                    # and then keeps the picture from freezing for as long as the stall lasts.
                    self.acked = self.sent
                    self.send_times.clear()
                    self.send_sizes.clear()
                    self.send_full.clear()
                    self.send_clean.clear()
                    self.inflight_bytes = 0
                    self.probing_since = 0.0
                    self.last_ack_at = now
                    self.stall_resets += 1
                    break
        return time.perf_counter() - t0

    def _sent(self, size: int, full: bool = False):
        with self.fc:
            self.win_frames += 1
            if not self.acks:
                return  # nothing will be acknowledged: keep no books
            # Into an (all but) empty pipe: a little ahead of it - a keystroke, the pointer -
            # barely delays it, so its round trip still shows how fast the link carries it.
            if self.inflight_bytes <= size // 8:
                self.send_clean.add(self.sent + 1)
            self.sent += 1
            self.send_times[self.sent] = time.perf_counter()
            self.send_sizes[self.sent] = size
            self.send_full[self.sent] = full
            self.inflight_bytes += size

    def _adapt(self, enc) -> None:
        """Once a second: fit the bitrate to the link and report stats."""
        now = time.perf_counter()
        span = now - self.win_start
        if span < 1.0:
            return
        with self.fc:
            frac = self.win_skipped / span
            goodput = self.win_bytes * 8 / span
            frames = self.win_frames
            self.win_start, self.win_bytes, self.win_frames, self.win_skipped = now, 0, 0, 0.0
        jpeg = isinstance(enc, JpegEncoder)
        new = self.rate
        if not self.acks:
            new = self.bitrate
        elif jpeg:
            pass  # no bitrate to set: JPEG frames are sized to the link instead (_jpeg_level)
        else:
            new = self._h264_rate(now, frac, goodput)
        if abs(new - self.rate) > self.rate / 25:
            self.rate = new
            self.rate_at = now
            self.rate_changes += 1
            if isinstance(enc, H264Encoder):
                enc.set_bitrate(new)
        rate = self._link_rate() * 8 if jpeg and self.acks else self.rate
        stats = {"rtt_ms": round(self.last_rtt * 1000) if self.last_rtt else -1,
                 "base_ms": round(self._base_rtt() * 1000), "bitrate_kbps": round(rate / 1000),
                 "fps": frames, "skipped": round(frac * 100)}
        if jpeg:
            stats["picture"] = self._jpeg_describe(enc, self.jpeg_frame_level)
        send_packet(self.sock, PacketType.CONFIG, json.dumps({"stats": stats}).encode())
        offered, self.mailbox.puts = self.mailbox.puts, 0
        if self.acks:
            stats_log().info("%s rtt=%dms base=%dms jitter=%dms budget=%dms inflight=%d frames/%dKB link=%dkbps "
                             "rate=%dkbps fps=%d skipped=%d%% resets=%d cap=%s offered=%d%s", self.name,
                             stats["rtt_ms"], stats["base_ms"], round(self.rttvar * 1000),
                             round(self._budget() * 1000), self.sent - self.acked,
                             self.inflight_bytes // 1024, round(max(self.bw_max) * 8 / 1000),
                             stats["bitrate_kbps"], frames, stats["skipped"], self.stall_resets,
                             SHARED_CAPTURE.describe(), offered, " jpeg=" + stats["picture"] if jpeg else "")

    def _h264_rate(self, now: float, frac: float, goodput: float) -> float:
        """The encoder's bitrate. Every change starts over with a keyframe (a blurred
        picture for a moment), so it changes seldom: down once the link has held frames
        back for a couple of seconds without ever delivering faster than the encoder;
        up to most of what the link has shown it delivers (frames cross it in bursts);
        and now and then a step up, to find out whether it carries more.

        Waiting for the link alone says little on a mobile link: it stalls for a moment
        every few seconds whatever the bitrate, and catches up in a burst afterwards."""
        peak = max(self.bw_max[0], self.bw_max[1]) * 8  # fastest delivery in the last 2-4 s, bits/s
        cap = max(self.bw_max) * 8                      # ... in the last 10 s
        rate = self.rate
        self.demand.append(goodput >= 0.6 * rate)
        self.held.append(frac)
        self.tight = self.tight + 1 if frac > 0.25 and peak < 1.15 * rate else 0
        since = now - self.rate_at
        if self.tight >= 2 and since >= 2.0:
            return max(self.MIN_BITRATE, 0.5 * rate, min(0.85 * rate, 0.85 * peak))
        if rate >= self.bitrate or self.tight:
            return min(rate, self.bitrate)
        if since >= (2.0 if not self.rate_changes else self.RATE_HOLD) and cap >= 1.4 * rate:
            # headroom: after a stall the link has to catch up with what piled up meanwhile
            return min(self.bitrate, 0.7 * cap, 2 * rate)
        if (since >= (self.PROBE_HOLD if self.rate_changes >= 3 else 4.0) and self.demand[-1]
                and sum(self.demand) >= 2 and sum(self.held) / len(self.held) < 0.1):
            # The encoder uses its bitrate (right now, so the step is put to the test at
            # once) and the link never held it back: try more.
            return min(self.bitrate, 1.3 * rate)
        return rate

    # ---------------------------------------------------------------- JPEG --

    def _link_rate(self) -> float:
        """What the link carries now, bytes/s. Until the link has held a frame back, samples
        only show how fast frames were made: then at least the rate the viewer asked to start at."""
        return self.link_now if self.link_measured else max(self.link_now, self.rate / 8)

    def _jpeg_fit(self, seconds: float) -> int:
        """The sharpest JPEG level whose frames cross the link in about `seconds`."""
        room = self._link_rate() * seconds
        for i, r in enumerate(JPEG_RATIO):
            if self.jpeg_k * r <= room:
                return i
        return len(JPEG_RATIO) - 1

    def _jpeg_level(self, now: float) -> int:
        """Level for a new picture: down at once when frames outgrow the link, back up a
        step at a time while there's room to spare."""
        if not self.acks:
            return 0  # no acknowledgements, so nothing is known about the link
        fit = self._jpeg_fit(JPEG_FRAME_S)
        roomy = self._jpeg_fit(JPEG_FRAME_S * JPEG_UP)
        level = self.jpeg_level
        if level is None:
            level = fit
        elif level < fit:
            # Down at once, but two levels per picture at most: one slow delivery (jitter)
            # mustn't throw the picture down to a thumbnail and back up a second later.
            level = min(fit, level + 2)
            self.jpeg_up_at = now + 1.0
        elif level > roomy and now >= self.jpeg_up_at:
            level -= 1
            self.jpeg_up_at = now + 0.4
        self.jpeg_level = level
        return level

    def _jpeg_set(self, enc: JpegEncoder, level: int):
        scale, quality = JPEG_LEVELS[level]
        enc.scale = scale
        enc.quality = self.quality if level == 0 else min(quality, self.quality)

    def _jpeg_describe(self, enc: JpegEncoder, level: int) -> str:
        scale, quality = JPEG_LEVELS[level]
        q = self.quality if level == 0 else min(quality, self.quality)
        return "%dx%d q%d" % (round(enc.size[0] * scale), round(enc.size[1] * scale), q)

    # ------------------------------------------------------------ capture --

    def _capture_loop(self):
        while self.running.is_set():
            try:
                self._capture()
            except Exception as e:  # noqa: BLE001 - a dead capture thread would freeze the picture for good
                log.exception("capture")
                stats_log().info("%s capture failed (%r): starting it again", self.name, e)
                time.sleep(0.5)

    def _capture(self):
        """One capture run, until the stream ends or the frame rate changes."""
        self.restart_capture.clear()
        fps = self.fps
        # Windows composes (and WGC delivers) frames on display refreshes, so a push
        # source gets a whole number of refreshes per frame: e.g. 60 fps asked on a
        # 144 Hz panel -> every 2nd refresh = 72 fps. The encoder is told that rate.
        hz = win32.refresh_rate()
        k = max(1, int(hz / fps + 1e-6))
        wgc_interval = max(1, int(k * 1000 / hz) - 1)
        cap = SHARED_CAPTURE.acquire(self.mailbox.put, wgc_interval)
        self.enc_fps = round(hz / k) if cap.push else fps
        log.info("video: capture=%s codec=%s fps=%d (display %d Hz)", cap.backend, self.codec,
                 self.enc_fps, hz)
        try:
            if cap.push:
                self._capture_push()
            else:
                self._capture_poll(fps)
        finally:
            SHARED_CAPTURE.release(self.mailbox.put)

    def _capture_push(self):
        """Frames arrive via the sink as Windows composes them. Once the screen stops
        changing, the last one is offered again (see _still_offer)."""
        offered = 0.0
        step = 0.05
        while self.running.is_set() and not self.restart_capture.is_set():
            time.sleep(step)
            cap = SHARED_CAPTURE.check()
            if cap is None:
                return
            now = time.perf_counter()
            changed_at = max(cap.last_push, self.blurred_at)
            if cap.last_frame is not None and self._still_offer(now, changed_at, offered):
                offered = now
                self.mailbox.put(cap.last_frame)
            # finer steps while the picture is being sharpened at the frame rate
            step = 0.05 if now - changed_at > self.REFINE_FOR else \
                min(0.05, max(0.004, 0.5 / max(1, self.enc_fps)))

    def _capture_poll(self, fps: int):
        interval = 1.0 / fps
        next_t = time.perf_counter()
        idle_resend = changed_at = 0.0
        while self.running.is_set() and not self.restart_capture.is_set():
            frame, changed = SHARED_CAPTURE.grab()
            now = time.perf_counter()
            if changed:
                changed_at = now
            if frame is not None and (changed or self._still_offer(now, max(changed_at, self.blurred_at),
                                                                  idle_resend)):
                idle_resend = now
                self.mailbox.put(frame)
            next_t += interval
            delay = next_t - time.perf_counter()
            if delay > 0:
                time.sleep(delay)
            else:
                next_t = time.perf_counter()

    def _still_offer(self, now: float, changed_at: float, offered: float) -> bool:
        """Offer the unchanged screen again? For a moment after it stops changing, at the
        frame rate: each H.264 frame sharpens the picture further (frames made during motion
        are blurred to fit the link), and JPEG sends it once more, sharper, when the link
        allows. After that every 0.5 s, so a viewer that joins or lost a frame catches up."""
        since_change = now - changed_at
        if self.REFINE_AFTER < since_change < self.REFINE_FOR:
            return now - max(offered, changed_at) >= 0.9 / max(1, self.enc_fps)
        return now - max(changed_at, offered) > 0.5

    def _make_encoder(self, src_w, src_h):
        w, h = scaled_size(src_w, src_h, self.max_h)
        if self.codec == "h264":
            return H264Encoder(src_w, src_h, w, h, self.enc_fps, self.rate, remote=self.remote)
        return JpegEncoder(src_w, src_h, w, h, self.quality)

    def _jpeg_pick(self, frame, now: float) -> int | None:
        """JPEG level for this picture, or None when it isn't worth sending."""
        if frame is not self.jpeg_frame or self.keyframe.is_set():
            return self._jpeg_level(now)
        # The same picture again (the capture re-offers a still screen): only worth
        # sending sharper than last time, and only while nothing else is on its way.
        level = self._jpeg_fit(JPEG_STILL_S) if self.acks else 0
        with self.fc:
            busy = self.sent > self.acked
        return level if level < self.jpeg_frame_level and not busy else None

    def _encode_loop(self):
        enc = None
        enc_key = None
        last = None  # the picture encoded last
        again = False  # ...and it was a repeat, to sharpen it
        seq = 0
        next_ok = 0.0
        try:
            while self.running.is_set():
                ready = self.mailbox.peek()[1] != seq  # a new picture was waiting already
                frame, new_seq = self.mailbox.take(seq, timeout=0.25)
                if enc is not None:
                    self._adapt(enc)
                if frame is None or new_seq == seq:
                    continue
                waited = self._wait_for_link()
                with self.fc:
                    # Held back by the link, or made as fast as possible and queued behind
                    # frames still on their way: either way the link sets the pace, and this
                    # frame's delivery shows what it carries (see _sample_link).
                    full = self.link_limited or (ready and self.sent > self.acked)
                if waited:
                    with self.fc:
                        self.win_skipped += waited
                    frame, new_seq = self.mailbox.peek()  # the newest picture, not a stale one
                wait = next_ok - time.perf_counter()
                if wait > 0 and (frame is last or not again):
                    # Guard against a source running far above the target rate (a new picture
                    # right after a repeat that sharpened the old one goes out at once).
                    time.sleep(wait)
                    frame, new_seq = self.mailbox.peek()
                seq = new_seq
                with self.lock:
                    key = (frame.shape[1], frame.shape[0], self.max_h, self.enc_fps,
                           self.quality if self.codec == "jpeg" else 0)
                    if not self.acks:
                        self.rate = self.bitrate
                if enc is None or key != enc_key:
                    if enc is not None:
                        enc.close()
                    enc = self._make_encoder(frame.shape[1], frame.shape[0])
                    enc_key = key
                    last = None
                    cfg = {"codec": enc.codec, "encoder": enc.name, "width": enc.size[0],
                           "height": enc.size[1], "fps": self.enc_fps, "flow": self.acks}
                    send_packet(self.sock, PacketType.CONFIG, json.dumps(cfg).encode())
                    log.info("video: %s %dx%d via %s", enc.codec, enc.size[0], enc.size[1], enc.name)
                    if isinstance(enc, JpegEncoder):
                        self.jpeg_k = 0.1 * enc.size[0] * enc.size[1]  # a busy desktop, until measured
                elif isinstance(enc, H264Encoder) and not self.acks and enc.bitrate != self.bitrate:
                    enc.set_bitrate(self.bitrate)
                level = 0
                again = False
                if isinstance(enc, JpegEncoder):
                    picked = self._jpeg_pick(frame, time.perf_counter())
                    if picked is None:
                        continue
                    level = picked
                    self._jpeg_set(enc, level)
                elif frame is last and self.acks and not self.keyframe.is_set():
                    # The same picture again, to sharpen it: only while the link is nearly idle,
                    # so a change on screen never has to wait behind more than one of them.
                    with self.fc:
                        if self.sent - self.acked > self.REFINE_INFLIGHT:
                            continue
                    again = True
                last = frame
                next_ok = time.perf_counter() + 0.6 / max(1, self.enc_fps)
                if self.keyframe.is_set():
                    self.keyframe.clear()
                    enc.request_keyframe()
                ptype = PacketType.H264 if enc.codec == "h264" else PacketType.JPEG
                pkts = enc.encode(frame)
                self.enc_empty = 0 if pkts else self.enc_empty + 1
                if self.enc_empty >= 8:
                    # An encoder that takes pictures and gives nothing back would freeze the
                    # picture for good: start a new one (it begins with a keyframe).
                    stats_log().info("%s %s gave no output for %d pictures: restarting it", self.name,
                                     enc.name, self.enc_empty)
                    enc.close()
                    enc = None
                    self.enc_empty = 0
                    self.keyframe.set()
                    self.mailbox.repeat()
                    continue
                for pkt in pkts:
                    send_packet(self.sock, ptype, pkt)
                    self._sent(len(pkt), full)
                    if ptype == PacketType.JPEG:
                        # learn how big this content is at level 0 (frames vary with what's on screen)
                        self.jpeg_k = 0.5 * self.jpeg_k + 0.5 * len(pkt) / JPEG_RATIO[level]
                        self.jpeg_frame, self.jpeg_frame_level = frame, level
                if getattr(enc, "keyframe_out", False):
                    # A keyframe (a new viewer, a lost decoder, a bitrate change) blurs the
                    # picture for a moment: sharpen it again if the screen stays still.
                    self.blurred_at = time.perf_counter()
        finally:
            if enc is not None:
                enc.close()
