"""Engine process entry point.

The Ecosystem app starts this process and talks to it with JSON lines:

  app -> engine (stdin):
    {"cmd": "view", "id": "...", "port": P, "token": "...", "name": "...", "platform": "android",
     "settings": {...}}                                   open a viewer window
    {"cmd": "close_view", "id": "..."}
    {"cmd": "allow_control", "value": true|false}
    {"cmd": "quit"}

  engine -> app (stdout):
    {"event": "ready", "host_port": P, "encoder": "...", "screen": [w, h], "version": "..."}
    {"event": "host_session", "state": "open"|"closed", "ch": "...", "peer": "...", ...}
    {"event": "viewer_closed", "id": "...", "reason": "..."}
    {"event": "files_dropped", "id": "...", "paths": [...]}
    {"event": "log", "level": "...", "msg": "..."}

Everything else (logging) goes to stderr. If stdin closes, the engine exits:
it never outlives the app.
"""

import argparse
import json
import logging
import os
import secrets
import sys
import threading

from . import VERSION, win32


class _Out:
    def __init__(self):
        self._lock = threading.Lock()
        self._stream = sys.stdout

    def emit(self, obj: dict):
        line = json.dumps(obj, separators=(",", ":"))
        with self._lock:
            try:
                self._stream.write(line + "\n")
                self._stream.flush()
            except (OSError, ValueError):
                pass


def _boost_priority():
    try:
        import psutil  # type: ignore
        psutil.Process(os.getpid()).nice(psutil.HIGH_PRIORITY_CLASS)
    except Exception:  # noqa: BLE001
        pass


def main(argv=None):
    ap = argparse.ArgumentParser(description="Ecosystem PC engine (started by the Ecosystem app)")
    ap.add_argument("--token", help="secret the app uses for local connections (default: random)")
    ap.add_argument("-v", "--verbose", action="store_true")
    args = ap.parse_args(argv)

    logging.basicConfig(stream=sys.stderr, level=logging.DEBUG if args.verbose else logging.INFO,
                        format="%(asctime)s %(levelname).1s %(name)s: %(message)s", datefmt="%H:%M:%S")
    win32.make_dpi_aware()
    _boost_priority()

    out = _Out()
    token = args.token or secrets.token_hex(16)

    from .codecs import pick_h264_encoder
    from .host import HostServer
    from .viewer import ViewerManager

    host = HostServer(token, out.emit)
    threading.Thread(target=host.serve_forever, daemon=True, name="host").start()
    viewers = ViewerManager(out.emit)
    enc = pick_h264_encoder()
    _, _, w, h = win32.primary_monitor_rect()
    out.emit({"event": "ready", "host_port": host.port, "token": token if not args.token else None,
              "encoder": enc[0] if enc else "jpeg", "screen": [w, h], "version": VERSION,
              "pid": os.getpid()})

    def stdin_loop():
        for raw in sys.stdin:
            raw = raw.strip()
            if not raw:
                continue
            try:
                msg = json.loads(raw)
            except ValueError:
                continue
            cmd = msg.get("cmd")
            vid = str(msg.get("id"))
            if cmd == "view":
                viewers.open(msg)
            elif cmd == "close_view":
                viewers.close(vid)
            elif cmd == "allow_control":
                host.allow_control = bool(msg.get("value", True))
            elif cmd == "quit":
                break
        viewers.quit()

    threading.Thread(target=stdin_loop, daemon=True, name="stdin").start()
    viewers.run()  # SDL event loop on the main thread; returns on quit
    os._exit(0)


if __name__ == "__main__":
    main()
