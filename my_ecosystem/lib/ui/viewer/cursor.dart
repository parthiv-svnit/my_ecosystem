import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

class CursorShape {
  CursorShape(this.image, this.hotspot);
  final ui.Image image;
  final Offset hotspot;
}

/// The remote PC's cursor, drawn locally on top of the video.
///
/// Positions come from the cursor channel (up to 240 Hz). In trackpad mode we
/// also *predict*: every relative move we send is applied to the drawn cursor
/// at once and kept until the PC's own position report has had time to
/// include it (one round trip). The pointer therefore follows the finger with
/// no network delay, yet always converges on the real position (screen edges,
/// apps that move the mouse, other users...).
class CursorModel extends ChangeNotifier {
  Offset _server = const Offset(0.5, 0.5);
  final List<(int, Offset)> _pending = []; // (time µs, normalised delta)
  final Stopwatch _clock = Stopwatch()..start();
  Offset pos = const Offset(0.5, 0.5);
  bool visible = false;
  bool predict = true;
  CursorShape? shape;
  int? _currentId;
  final Map<int, CursorShape> _cache = {};
  bool _disposed = false;

  /// Round trip to the PC (from the control channel's PING/PONG).
  double rttMs = 30;

  int get _window => ((rttMs + 12) * 1000).round(); // µs a sent move may take to show up

  void server(Offset p) {
    _server = p;
    visible = true;
    _recompute();
  }

  /// A relative move we just sent (normalised to the remote screen).
  void localMove(Offset d) {
    if (!predict) return;
    _pending.add((_clock.elapsedMicroseconds, d));
    _recompute();
  }

  /// Absolute position we just sent (direct mode): show it immediately.
  void localJump(Offset p) {
    _pending.clear();
    _server = p;
    visible = true;
    _recompute();
  }

  /// Called every frame while predictions are pending.
  bool tick() {
    if (_pending.isEmpty) return false;
    _recompute();
    return _pending.isNotEmpty;
  }

  void _recompute() {
    final now = _clock.elapsedMicroseconds;
    _pending.removeWhere((e) => now - e.$1 > _window);
    var p = _server;
    for (final e in _pending) {
      p += e.$2;
    }
    p = Offset(p.dx.clamp(0.0, 1.0), p.dy.clamp(0.0, 1.0));
    if (p != pos || !visible) {
      pos = p;
      if (!_disposed) notifyListeners();
    } else {
      pos = p;
    }
  }

  void hide() {
    if (!visible) return;
    visible = false;
    if (!_disposed) notifyListeners();
  }

  Future<void> addShape(int id, Offset hotspot, Uint8List png) async {
    _currentId = id;
    try {
      final codec = await ui.instantiateImageCodec(png);
      final frame = await codec.getNextFrame();
      codec.dispose();
      if (_disposed) {
        frame.image.dispose();
        return;
      }
      _cache[id]?.image.dispose();
      _cache[id] = CursorShape(frame.image, hotspot);
      if (_currentId == id) {
        shape = _cache[id];
        notifyListeners();
      }
    } catch (_) {
      // undecodable cursor: keep the previous one
    }
  }

  void useShape(int id) {
    _currentId = id;
    final s = _cache[id];
    if (s != null) {
      shape = s;
      notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    for (final s in _cache.values) {
      s.image.dispose();
    }
    _cache.clear();
    super.dispose();
  }
}

class CursorPainter extends CustomPainter {
  CursorPainter(this.model, this.videoRect, this.videoSize) : super(repaint: model);
  final CursorModel model;
  final Rect videoRect;
  final Size videoSize;

  @override
  void paint(Canvas canvas, Size size) {
    final shape = model.shape;
    final p = model.pos;
    if (!model.visible || shape == null) return;
    // Same scale as the video, but never so small it becomes hard to see.
    final scale = math.max(videoRect.width / math.max(1, videoSize.width), 0.6);
    final img = shape.image;
    final dst = Rect.fromLTWH(
      videoRect.left + p.dx * videoRect.width - shape.hotspot.dx * scale,
      videoRect.top + p.dy * videoRect.height - shape.hotspot.dy * scale,
      img.width * scale,
      img.height * scale,
    );
    canvas.drawImageRect(
      img,
      Rect.fromLTWH(0, 0, img.width.toDouble(), img.height.toDouble()),
      dst,
      Paint()..filterQuality = FilterQuality.medium,
    );
  }

  @override
  bool shouldRepaint(covariant CursorPainter old) =>
      old.videoRect != videoRect || old.videoSize != videoSize || old.model != model;
}
