"""Screen capture of the primary monitor as BGRA numpy arrays.

Backends (best first):
  * dxcam - DXGI Desktop Duplication: GPU-side, 144+ FPS, only returns changed frames
  * wgc   - Windows Graphics Capture (pip: windows-capture): push-based, ~90-144 FPS,
            works on hybrid-GPU laptops where DXGI duplication is refused
  * mss   - GDI BitBlt fallback: works everywhere but ~25-40 FPS at 1080p

The cursor is never captured: viewers draw it from the cursor channel so it
moves at 240 Hz independent of the video frame rate.
"""

import logging
import threading
import time

import numpy as np

log = logging.getLogger("capture")
logging.getLogger("dxcam").setLevel(logging.CRITICAL)
logging.getLogger("comtypes").setLevel(logging.WARNING)

# backend -> when it last failed. A failure is retried after a while: one at a bad moment
# (sleep, resume, a display change) used to leave every later session on slow GDI capture
# until the engine restarted.
_failed_backends: dict[str, float] = {}
_RETRY_AFTER = {"dxcam": 600.0, "wgc": 30.0}
_mss_warned = False


def _usable(backend: str) -> bool:
    t = _failed_backends.get(backend)
    return t is None or time.monotonic() - t > _RETRY_AFTER.get(backend, 60.0)


def _windows_capture():
    """windows-capture's WindowsCapture class. The package imports OpenCV when it loads, only
    to save frames to image files (never done here); the app's build leaves OpenCV out (it is
    huge), so an empty stand-in takes its place - else every session fell back to GDI."""
    import sys

    if sys.modules.get("cv2") is None:
        try:
            import cv2  # type: ignore # noqa: F401
        except ImportError:
            import types

            sys.modules["cv2"] = types.ModuleType("cv2")
    from windows_capture import WindowsCapture  # type: ignore

    return WindowsCapture


class _NoFrames(RuntimeError):
    """Backend works but delivered nothing yet (e.g. PC locked): fall back, retry next time."""


class Capturer:
    """Poll backends (dxcam, mss): call grab() at the target rate.
    Push backend (wgc): every new frame goes to `sink` the moment Windows
    composes it, from the capture thread; `push` is True and grab() is unused.
    """

    def __init__(self, sink=None, wgc_interval_ms: int | None = None):
        self.backend = None
        self.push = False
        self.last_frame: np.ndarray | None = None
        self.last_push = 0.0
        self._sink = sink
        self._cam = None
        self._mss = None
        self._wgc_control = None
        self._closed = threading.Event()
        self._first = threading.Event()
        global _mss_warned
        if _usable("dxcam"):
            try:
                self._open_dxcam()
                self.backend = "dxcam"
                _failed_backends.pop("dxcam", None)
            except Exception as e:  # noqa: BLE001 - any failure means "fall back"
                _failed_backends["dxcam"] = time.monotonic()
                log.info("DXGI duplication unavailable (%s)", e)
        if self.backend is None and sink is not None and _usable("wgc"):
            try:
                self._open_wgc(wgc_interval_ms)
                self.backend = "wgc"
                self.push = True
                _failed_backends.pop("wgc", None)
            except Exception as e:  # noqa: BLE001
                if not isinstance(e, _NoFrames):
                    _failed_backends["wgc"] = time.monotonic()
                log.info("Windows Graphics Capture unavailable (%s)", e)
                # into engine.log too (host.stats_log), where a slow session is looked into
                logging.getLogger("eco.stream").info("capture: Windows Graphics Capture unavailable (%s)", e)
        if self.backend is None:
            import mss
            self._mss = mss.mss()
            mons = self._mss.monitors[1:]
            self._monitor = next((m for m in mons if m["left"] == 0 and m["top"] == 0), mons[0])
            self.backend = "mss"
            if not _mss_warned:
                _mss_warned = True
                log.warning("using slow GDI capture (mss, ~30 FPS)")

    def _open_dxcam(self):
        import dxcam  # type: ignore
        self._cam = dxcam.create(output_idx=0, output_color="BGRA")
        if self._cam is None:
            raise RuntimeError("dxcam.create returned None")

    def _open_wgc(self, interval_ms: int | None):
        WindowsCapture = _windows_capture()  # noqa: N806

        def start(min_interval_ms):
            cap = WindowsCapture(cursor_capture=False, draw_border=False, monitor_index=None,
                                 minimum_update_interval=min_interval_ms)

            @cap.event
            def on_frame_arrived(frame, control):
                if self._closed.is_set():
                    control.stop()
                    return
                # The buffer is only valid inside this callback: copy it out (~1.5 ms).
                f = np.array(frame.frame_buffer, copy=True)
                self.last_frame = f
                self.last_push = time.perf_counter()
                self._first.set()
                self._sink(f)

            @cap.event
            def on_closed():
                self._closed.set()

            return cap.start_free_threaded()

        try:
            self._wgc_control = start(interval_ms)
        except Exception:  # noqa: BLE001 - Windows without MinUpdateInterval support
            if interval_ms is None:
                raise
            self._wgc_control = start(None)
        # WGC always delivers an initial frame; no frame means it doesn't work here.
        if not self._first.wait(2.0):
            self.close()
            raise _NoFrames("no frames from Windows Graphics Capture")

    @property
    def closed(self) -> bool:
        """Push session ended by Windows (e.g. display mode change): reopen it."""
        return self.push and self._closed.is_set()

    def grab(self) -> tuple[np.ndarray | None, bool]:
        """Poll backends only. Returns (frame, changed)."""
        if self._cam is not None:
            try:
                f = self._cam.grab()
            except Exception as e:  # noqa: BLE001 - e.g. desktop switch / UAC prompt
                log.debug("dxcam grab failed: %s", e)
                f = None
            if f is None:
                return self.last_frame, False
            self.last_frame = f
            return f, True
        if self._mss is not None:
            self.last_frame = np.asarray(self._mss.grab(self._monitor))
            return self.last_frame, True
        return self.last_frame, False

    def close(self):
        self._closed.set()
        for closer in (lambda: self._wgc_control and self._wgc_control.stop(),
                       lambda: self._cam and self._cam.release(),
                       lambda: self._mss and self._mss.close()):
            try:
                closer()
            except Exception:  # noqa: BLE001
                pass
