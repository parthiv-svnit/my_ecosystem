"""Video encoders (host side) and the H.264 decoder (viewer side).

Encoders (best first):
  * H.264 via PyAV/FFmpeg: h264_nvenc (NVIDIA), h264_amf (AMD), h264_qsv (Intel),
    libx264 (CPU), h264_mf (Media Foundation). Zero B-frames, zero lookahead,
    zero encoder delay: every captured frame comes out as one access unit.
  * JPEG via Pillow (libjpeg-turbo) for the compatibility mode.

Scaling + colour conversion happen in one swscale pass inside PyAV.
"""

import fractions
import io
import logging
import threading
import time

import numpy as np

log = logging.getLogger("codecs")


def scaled_size(w: int, h: int, max_h: int) -> tuple[int, int]:
    if max_h and h > max_h:
        w, h = round(w * max_h / h), max_h
    return max(2, w - (w % 2)), max(2, h - (h % 2))  # H.264 needs even dimensions


# name, pix_fmt when not scaling, pix_fmt when scaling, options.
# NVENC runs VBR capped at the bitrate: as sharp as CBR, but CBR pads every frame
# to its full share of the bitrate (filler data), so a still screen would still
# cost the whole bitrate on the link.
_H264_CANDIDATES = [
    ("h264_nvenc", "bgra", "nv12",
     {"preset": "p1", "tune": "ull", "zerolatency": "1", "delay": "0", "rc": "vbr", "bf": "0",
      "forced-idr": "1", "profile": "high"}),
    ("h264_amf", "nv12", "nv12", {"usage": "ultralowlatency", "quality": "speed", "rc": "cbr",
                                  "bf": "0"}),
    ("h264_qsv", "nv12", "nv12", {"preset": "veryfast", "async_depth": "1", "bf": "0",
                                  "low_power": "1"}),
    ("libx264", "yuv420p", "yuv420p", {"preset": "ultrafast", "tune": "zerolatency", "bf": "0",
                                       "profile": "high"}),
    ("h264_mf", "nv12", "nv12", {"scenario": "display_remoting", "hw_encoding": "1"}),
]

# Over the internet every bit counts more than a few milliseconds: NVENC's
# slower preset with a second (full resolution) pass gives a 1.5-4 dB sharper
# picture at the same bitrate for ~3-4 ms more per 1080p frame.
_REMOTE_OPTS = {"h264_nvenc": {"preset": "p6", "multipass": "fullres"}}

# Largest frame the rate control may produce, in seconds of bitrate. Encoders
# default to ~1-2 s, so a keyframe could take a second or two to cross a slow
# (mobile) link; 0.15 s keeps every frame quick to deliver - the picture
# sharpens over the next frames instead.
VBV_SECONDS = 0.15

# Keyframes only when a viewer asks for one (it starts, or its decoder lost
# track): the stream is reliable, and every keyframe briefly blurs the picture.
NO_GOP = 1 << 30


def _vbv(bitrate: float) -> int:
    return max(16_000, int(bitrate * VBV_SECONDS))


_working: tuple | None = None
_probed = False
_probe_lock = threading.Lock()


def _open_codec(name, pix_fmt, opts, w, h, fps, bitrate, gop=None):
    import av  # type: ignore
    gop = int(gop or int(fps) * 10)
    ctx = av.CodecContext.create(name, "w")
    ctx.width, ctx.height, ctx.pix_fmt = w, h, pix_fmt
    ctx.time_base = fractions.Fraction(1, 1000)
    ctx.framerate = fractions.Fraction(int(fps), 1)
    ctx.bit_rate = int(bitrate)
    if opts.get("rc") == "vbr":
        ctx.max_bit_rate = int(bitrate)
    ctx.gop_size = min(gop, 1 << 30)
    ctx.max_b_frames = 0
    ctx.options = {**opts, "g": str(gop), "bufsize": str(_vbv(bitrate))}
    ctx.open()
    return ctx


def pick_h264_encoder():
    """Find (once) the fastest H.264 encoder that actually opens on this PC."""
    global _working, _probed
    with _probe_lock:
        if _probed:
            return _working
        _probed = True
        try:
            import av  # noqa: F401  type: ignore
        except ImportError:
            log.warning("PyAV not installed: H.264 disabled, using JPEG")
            return None
        for cand in _H264_CANDIDATES:
            name, pix, _, opts = cand
            try:
                ctx = _open_codec(name, pix, opts, 1280, 720, 60, 4_000_000)
                del ctx
                _working = cand
                log.info("H.264 encoder: %s", name)
                return _working
            except Exception as e:  # noqa: BLE001
                log.debug("encoder %s unavailable: %s", name, e)
        return None


class H264Encoder:
    codec = "h264"

    def __init__(self, src_w: int, src_h: int, w: int, h: int, fps: int, bitrate: float, remote: bool = False):
        import av  # type: ignore
        self._av = av
        picked = pick_h264_encoder()
        if picked is None:
            raise RuntimeError("no H.264 encoder available")
        self.name, pix_native, pix_scaled, opts = picked
        self.size = (w, h)
        self._scale = (src_w, src_h) != (w, h)
        self._pix = pix_scaled if self._scale else pix_native
        self._gop = None
        if remote and self.name in _REMOTE_OPTS:
            opts = {**opts, **_REMOTE_OPTS[self.name]}
            self._gop = NO_GOP
        self._ctx = _open_codec(self.name, self._pix, opts, w, h, fps, bitrate, self._gop)
        self._opts = opts
        self._fps = fps
        self.bitrate = bitrate
        self._t0 = time.perf_counter()
        self._force_key = True
        self.keyframe_out = False  # the last encode() made a keyframe

    def set_bitrate(self, bitrate: float):
        """Live bitrate change. Every change starts over with a keyframe (NVENC
        reconfigures with one, the others are reopened), so change it rarely."""
        bitrate = int(bitrate)
        if bitrate == int(self.bitrate):
            return
        self.bitrate = bitrate
        if self.name == "h264_nvenc":
            self._ctx.bit_rate = bitrate
            for attr, val in (("max_bit_rate", bitrate), ("rc_buffer_size", _vbv(bitrate))):
                try:
                    setattr(self._ctx, attr, val)
                except (AttributeError, ValueError):
                    pass
            return
        try:
            self._ctx.close()
        except Exception:  # noqa: BLE001
            pass
        self._ctx = _open_codec(self.name, self._pix, self._opts, self.size[0], self.size[1], self._fps, bitrate,
                                self._gop)
        self._force_key = True

    def request_keyframe(self):
        self._force_key = True

    def _wrap(self, bgra: np.ndarray):
        """Copies a capture into a reused AVFrame (~3 ms at 1080p; from_ndarray takes ~17 ms)."""
        h, w = bgra.shape[:2]
        pool = getattr(self, "_pool", None)
        if not pool or (pool[0].width, pool[0].height) != (w, h):
            pool = self._pool = [self._av.VideoFrame(w, h, "bgra") for _ in range(3)]
            self._pool_i = 0
        self._pool_i = (self._pool_i + 1) % len(pool)
        frame = pool[self._pool_i]
        plane = frame.planes[0]
        try:
            dst = np.frombuffer(plane, np.uint8).reshape(h, plane.line_size)
            dst[:, :w * 4] = bgra.reshape(h, w * 4)
            return frame
        except (ValueError, TypeError):
            return self._av.VideoFrame.from_ndarray(np.ascontiguousarray(bgra), format="bgra")

    def encode(self, bgra: np.ndarray) -> list[bytes]:
        frame = self._wrap(bgra)
        if self._scale or self._pix != "bgra":
            frame = frame.reformat(width=self.size[0], height=self.size[1], format=self._pix,
                                   interpolation="BILINEAR")
        frame.pts = int((time.perf_counter() - self._t0) * 1000)
        # Set either way: the frames are reused, and one still marked I from an earlier
        # keyframe would make every third frame a keyframe (a blurred, oversized picture).
        types = self._av.video.frame.PictureType
        frame.pict_type = types.I if self._force_key else types.NONE
        self._force_key = False
        pkts = self._ctx.encode(frame)
        self.keyframe_out = any(p.is_keyframe for p in pkts)
        return [bytes(p) for p in pkts]

    def close(self):
        try:
            self._ctx.close()
        except Exception:  # noqa: BLE001
            pass


class JpegEncoder:
    """Every frame is a whole picture, so its size is what a slow link has to
    carry for each update: the host picks `scale` (of `size`) and `quality`
    per frame to fit the link. Viewers stretch each picture over the screen."""

    codec = "jpeg"
    name = "jpeg"

    def __init__(self, src_w: int, src_h: int, w: int, h: int, quality: int = 80):
        self.size = (w, h)
        self.quality = quality
        self.scale = 1.0

    def request_keyframe(self):
        pass

    def encode(self, bgra: np.ndarray) -> list[bytes]:
        from PIL import Image
        h, w = bgra.shape[:2]
        img = Image.frombuffer("RGB", (w, h), np.ascontiguousarray(bgra), "raw", "BGRX", 0, 1)
        size = (max(2, round(self.size[0] * self.scale)), max(2, round(self.size[1] * self.scale)))
        if size == (w // 2, h // 2):
            img = img.reduce(2)  # ~3 ms; a filtered resize costs 10-30 ms at 1080p
        elif size != (w, h):
            img = img.resize(size, Image.BOX)
        out = io.BytesIO()
        img.save(out, format="JPEG", quality=int(self.quality))
        return [out.getvalue()]

    def close(self):
        pass


class H264Decoder:
    """Low-latency software decoder for the viewer: one access unit in, frames out."""

    def __init__(self):
        import av  # type: ignore
        self._av = av
        self._ctx = av.CodecContext.create("h264", "r")
        try:
            self._ctx.flags |= av.codec.context.Flags.low_delay
        except AttributeError:
            pass
        self._ctx.thread_type = "SLICE"  # frame threading would delay output by a frame per thread
        self._ctx.thread_count = 0
        try:
            self._ctx.flags2 |= av.codec.context.Flags2.fast
        except AttributeError:
            pass

    def decode(self, data: bytes):
        """Returns the newest decoded yuv frame (or None)."""
        out = None
        try:
            for frame in self._ctx.decode(self._av.Packet(data)):
                out = frame
        except self._av.error.InvalidDataError:
            return None
        return out
