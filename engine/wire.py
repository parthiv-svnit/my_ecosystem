"""Framing helpers shared by the host channels and the viewer.

Framed channels (video, cursor, audio) carry packets:
    [type: u8][length: u32 big-endian][payload]
Text channels (control) carry '\\n'-terminated UTF-8 lines.
"""

import socket
import struct

HEADER = struct.Struct(">BI")


class PacketType:
    CONFIG = 0          # JSON: stream geometry / codec / status
    JPEG = 1            # JPEG frame
    CURSOR_SHAPE = 2    # u32 id, u16 hot_x, u16 hot_y, PNG bytes
    CURSOR_POS = 3      # f32 nx, f32 ny (normalised to the streamed monitor)
    H264 = 4            # one H.264 access unit, Annex-B
    CURSOR_CACHED = 5   # u32 id: switch to a shape the client already has
    CURSOR_HIDDEN = 6   # empty: the OS cursor is hidden
    OPUS = 7            # one Opus packet (20 ms of sound, 48 kHz)


def send_packet(sock: socket.socket, ptype: int, payload: bytes = b"") -> None:
    sock.sendall(HEADER.pack(ptype, len(payload)) + payload)


def send_line(sock: socket.socket, text: str) -> None:
    sock.sendall((text + "\n").encode("utf-8"))


def read_line(sock: socket.socket, limit: int = 65536) -> str:
    """Read one '\\n'-terminated line byte by byte (never reads past it)."""
    buf = bytearray()
    while len(buf) < limit:
        b = sock.recv(1)
        if not b:
            raise ConnectionError("connection closed")
        if b == b"\n":
            return buf.decode("utf-8", "replace").rstrip("\r")
        buf += b
    raise ConnectionError("line too long")


def recv_exact(sock: socket.socket, n: int) -> bytes:
    buf = bytearray()
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise ConnectionError("connection closed")
        buf += chunk
    return bytes(buf)


def read_packet(sock: socket.socket) -> tuple[int, bytes]:
    ptype, size = HEADER.unpack(recv_exact(sock, HEADER.size))
    if size > 64 << 20:
        raise ConnectionError(f"bad packet length {size}")
    return ptype, recv_exact(sock, size) if size else b""


def tune(sock: socket.socket, sndbuf: int | None = None, rcvbuf: int | None = None) -> None:
    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    for opt, val in ((socket.SO_SNDBUF, sndbuf), (socket.SO_RCVBUF, rcvbuf)):
        if val:
            try:
                sock.setsockopt(socket.SOL_SOCKET, opt, val)
            except OSError:
                pass
