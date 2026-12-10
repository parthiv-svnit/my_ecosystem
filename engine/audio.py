"""Sound: this PC's audio for viewers, and other devices' sound played here.

Host side, channel `audio`: everything the PC plays, recorded from the default
speaker's loopback (WASAPI) and encoded to Opus, 48 kHz stereo, 20 ms per
packet. After `OK {json}` the host sends framed packets
    [type u8][len u32 BE][payload]
type 0 = JSON config / status, type 7 = one Opus packet. The viewer sends
nothing; closing the connection ends the session.

Viewer side (the app's `listen` command): opens another device's audio
channel through the node's local proxy, decodes it and plays it through SDL,
on the default output or on the one whose name contains `device` (a phone's
microphone into a virtual audio cable: "CABLE Input", whose other end, "CABLE
Output", apps then take as a microphone).

Live sound has to stay live on any link. The host never waits for the
network (packets that can't go out in time are dropped, oldest first), and
the viewer plays what it has queued within 200 ms: a burst that arrives
after a stall is skipped instead of being played late.
"""

import collections
import ctypes
import json
import logging
import os
import socket
import threading
import time
import warnings

from .wire import PacketType, read_line, read_packet, send_line, send_packet, tune

log = logging.getLogger("audio")

RATE = 48000
FRAME = 960          # samples per packet: 20 ms
MAX_QUEUED = 10      # host: packets (200 ms) waiting for the link before the oldest go
START_MS = 60        # viewer: queued before playback starts
MAX_MS = 200         # viewer: more than this queued -> drop

_com = threading.local()


def _soundcard():
    """soundcard, ready for this thread and made to work with NumPy 2 (0.4.5 calls numpy.fromstring).

    soundcard initialises COM only on the thread that imports it; every other
    thread needs its own CoInitializeEx before touching an audio device.
    """
    import numpy as np
    import soundcard  # type: ignore
    from soundcard import mediafoundation as mf  # type: ignore

    if not getattr(_com, "ready", False):
        try:
            ctypes.windll.ole32.CoInitializeEx(None, 0)  # COINIT_MULTITHREADED; S_FALSE if already done
        except Exception:  # noqa: BLE001
            pass
        _com.ready = True
    if not hasattr(mf, "_eco_patched"):
        real = mf.numpy

        class _Np:
            def __getattr__(self, name):
                return getattr(real, name)

            @staticmethod
            def fromstring(buf, dtype=float):  # noqa: ANN001
                return np.frombuffer(buf, dtype=dtype).copy()

        mf.numpy = _Np()
        mf._eco_patched = True
    return soundcard


def available() -> bool:
    try:
        sc = _soundcard()
        return sc.default_speaker() is not None
    except Exception:  # noqa: BLE001
        return False


# ================================================================ host ==


class AudioSession:
    """One viewer listening to this PC."""

    def __init__(self, sock: socket.socket, req: dict):
        self.sock = sock
        self.req = req
        self.running = True
        self.queue: "collections.deque[tuple[int, bytes]]" = collections.deque()
        self.ready = threading.Condition()
        kbps = int(req.get("bitrate_kbps") or 128)
        self.bitrate = max(32, min(256, kbps)) * 1000

    def run(self):
        try:
            sc = _soundcard()
            speaker = sc.default_speaker()
            import av  # type: ignore
        except Exception as e:  # noqa: BLE001
            log.warning("audio unavailable: %s", e)
            send_line(self.sock, "ERR audio_unavailable")
            return
        send_line(self.sock, "OK " + json.dumps({"ch": "audio", "codec": "opus", "source": "output",
                                                  "platform": "windows", "device": speaker.name}))
        tune(self.sock)
        threading.Thread(target=self._watch_viewer, daemon=True, name="audio-viewer").start()
        sender = threading.Thread(target=self._send_loop, daemon=True, name="audio-send")
        sender.start()
        try:
            while self.running:
                # one recorder per output device: start again when the default one changes
                speaker = sc.default_speaker()
                self._stream(sc, av, speaker)
        except Exception as e:  # noqa: BLE001
            if self.running:
                log.warning("audio: %s", e)
                self._put(PacketType.CONFIG, json.dumps({"status": "audio_failed", "error": str(e)}).encode())
                time.sleep(0.3)
        finally:
            self.running = False
            with self.ready:
                self.ready.notify_all()
            sender.join(1)

    def _stream(self, sc, av, speaker):
        import numpy as np

        enc = av.CodecContext.create("libopus", "w")
        enc.sample_rate = RATE
        enc.layout = "stereo"
        enc.format = "flt"
        enc.bit_rate = self.bitrate
        enc.options = {"application": "audio", "frame_duration": "20", "vbr": "on"}
        enc.open()
        mic = sc.get_microphone(id=str(speaker.id), include_loopback=True)
        self._put(PacketType.CONFIG, json.dumps({"codec": "opus", "rate": RATE, "channels": 2, "source": "output",
                                                 "device": speaker.name, "bitrate_kbps": self.bitrate // 1000}).encode())
        log.info("audio: %s, %d kbps", speaker.name, self.bitrate // 1000)
        pts = 0
        checked = time.monotonic()
        with warnings.catch_warnings():
            warnings.simplefilter("ignore")  # "data discontinuity" after a stall is expected
            with mic.recorder(samplerate=RATE, channels=2, blocksize=FRAME // 2) as rec:
                while self.running:
                    data = rec.record(numframes=FRAME)
                    fr = av.AudioFrame.from_ndarray(np.ascontiguousarray(data, dtype=np.float32).reshape(1, -1),
                                                    format="flt", layout="stereo")
                    fr.sample_rate = RATE
                    fr.pts = pts
                    pts += data.shape[0]
                    for p in enc.encode(fr):
                        self._put(PacketType.OPUS, bytes(p))
                    now = time.monotonic()
                    if now - checked > 2:
                        checked = now
                        if sc.default_speaker().id != speaker.id:
                            log.info("audio: output device changed")
                            return

    def _put(self, ptype: int, payload: bytes):
        with self.ready:
            self.queue.append((ptype, payload))
            while len(self.queue) > MAX_QUEUED:
                self.queue.popleft()  # the link is behind: drop the oldest
            self.ready.notify()

    def _send_loop(self):
        try:
            while True:
                with self.ready:
                    while not self.queue and self.running:
                        self.ready.wait(0.5)
                    if not self.queue:
                        return
                    ptype, payload = self.queue.popleft()
                send_packet(self.sock, ptype, payload)
        except OSError:
            self.running = False

    def _watch_viewer(self):
        try:
            while self.sock.recv(1024):
                pass
        except OSError:
            pass
        self.running = False


# ============================================================== viewer ==


_sdl_lock = threading.Lock()
_sdl_audio = False


def _sdl():
    global _sdl_audio
    try:
        import sdl2dll  # type: ignore
        os.environ.setdefault("PYSDL2_DLL_PATH", sdl2dll.get_dllpath())
    except Exception:  # noqa: BLE001
        pass
    import sdl2  # type: ignore
    with _sdl_lock:
        if not _sdl_audio:
            if sdl2.SDL_InitSubSystem(sdl2.SDL_INIT_AUDIO) != 0:
                raise RuntimeError(sdl2.SDL_GetError().decode(errors="replace"))
            _sdl_audio = True
    return sdl2


# Virtual audio cables' playback ends, by name: what's played into one, apps can record from its
# other end as a microphone. VB-CABLE ("CABLE Input (VB-Audio Virtual Cable)") is free.
CABLES = ("CABLE Input", "VoiceMeeter Input", "VoiceMeeter VAIO3 Input")


def _outputs(sdl2) -> list[bytes]:
    names = []
    for i in range(max(sdl2.SDL_GetNumAudioDevices(0), 0)):
        n = sdl2.SDL_GetAudioDeviceName(i, 0)
        if n:
            names.append(n)
    return names


def _output_named(sdl2, part: str) -> bytes | None:
    part = part.lower()
    return next((n for n in _outputs(sdl2) if part in n.decode("utf-8", "replace").lower()), None)


def cable_name() -> str | None:
    """The first virtual audio cable on this PC (its playback end's name), or None."""
    sdl2 = _sdl()
    for c in CABLES:
        n = _output_named(sdl2, c)
        if n:
            return n.decode("utf-8", "replace")
    return None


class AudioListener:
    """Plays another device's sound (an audio channel through the node's proxy)."""

    def __init__(self, msg: dict, emit):
        self.id = str(msg.get("id"))
        self.port = int(msg["port"])
        self.hello = msg["hello"]
        self.device = str(msg.get("device") or "")  # part of an output's name; "" = the default
        self.emit = emit
        self.sock: socket.socket | None = None
        self.running = True
        self.thread = threading.Thread(target=self._run, daemon=True, name=f"listen-{self.id}")

    def start(self):
        self.thread.start()

    def stop(self):
        self.running = False
        try:
            if self.sock:
                self.sock.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass

    def _event(self, state: str, **extra):
        self.emit({"event": "audio", "id": self.id, "state": state, **extra})

    def _run(self):
        dev = 0
        sdl2 = None
        try:
            import av  # type: ignore
            sdl2 = _sdl()
            out_name = None
            if self.device:
                out_name = _output_named(sdl2, self.device)
                if out_name is None:
                    self._event("error", message="no_device", device=self.device)
                    return
            s = socket.create_connection(("127.0.0.1", self.port), timeout=10)
            self.sock = s
            tune(s, rcvbuf=1 << 16)
            send_line(s, "HELLO " + json.dumps(self.hello))
            s.settimeout(45)
            line = read_line(s)
            if not line.startswith("OK"):
                self._event("error", message=line or "no answer")
                return
            s.settimeout(None)
            self._event("open", info=line[3:] or "{}")
            dec = None
            resampler = av.AudioResampler(format="s16", layout="stereo", rate=RATE)
            bytes_per_ms = RATE // 1000 * 4
            playing = False
            dropped = 0
            while self.running:
                ptype, payload = read_packet(s)
                if ptype == PacketType.CONFIG:
                    cfg = json.loads(payload or b"{}")
                    if "status" in cfg:
                        self._event("status", status=cfg.get("status"), error=cfg.get("error", ""))
                        continue
                    channels = 1 if int(cfg.get("channels", 2)) == 1 else 2
                    dec = av.CodecContext.create("opus", "r")
                    dec.sample_rate = RATE
                    dec.layout = "mono" if channels == 1 else "stereo"
                    if not dev:
                        want = sdl2.SDL_AudioSpec(RATE, sdl2.AUDIO_S16SYS, 2, 480)
                        got = sdl2.SDL_AudioSpec(0, 0, 0, 0)
                        dev = sdl2.SDL_OpenAudioDevice(out_name, 0, want, got, 0)
                        if not dev:
                            raise RuntimeError(sdl2.SDL_GetError().decode(errors="replace"))
                    self._event("playing", channels=channels, source=cfg.get("source", ""))
                    continue
                if ptype != PacketType.OPUS or dec is None:
                    continue
                queued = sdl2.SDL_GetQueuedAudioSize(dev)
                if playing and queued > MAX_MS * bytes_per_ms:
                    dropped += 1  # a burst after a stall: skip it rather than play everything late
                    continue
                for frame in dec.decode(av.Packet(payload)):
                    for out in resampler.resample(frame):
                        pcm = out.to_ndarray().tobytes()
                        sdl2.SDL_QueueAudio(dev, pcm, len(pcm))
                if not playing and sdl2.SDL_GetQueuedAudioSize(dev) >= START_MS * bytes_per_ms:
                    sdl2.SDL_PauseAudioDevice(dev, 0)
                    playing = True
        except (OSError, ConnectionError) as e:
            if self.running:
                self._event("error", message=str(e) or "connection lost")
        except Exception as e:  # noqa: BLE001
            log.exception("listen failed")
            self._event("error", message=str(e))
        finally:
            if dev and sdl2 is not None:
                sdl2.SDL_CloseAudioDevice(dev)
            try:
                if self.sock:
                    self.sock.close()
            except OSError:
                pass
            self._event("closed")


class Listeners:
    """The app's `listen` / `stop_listen` commands."""

    def __init__(self, emit):
        self.emit = emit
        self._all: dict[str, AudioListener] = {}
        self._lock = threading.Lock()

    def listen(self, msg: dict):
        vid = str(msg.get("id"))
        with self._lock:
            old = self._all.pop(vid, None)
            if old:
                old.stop()
            listener = AudioListener(msg, self.emit)
            self._all[vid] = listener
        listener.start()

    def stop(self, vid: str):
        with self._lock:
            listener = self._all.pop(vid, None)
        if listener:
            listener.stop()

    def stop_all(self):
        with self._lock:
            items = list(self._all.values())
            self._all.clear()
        for listener in items:
            listener.stop()
