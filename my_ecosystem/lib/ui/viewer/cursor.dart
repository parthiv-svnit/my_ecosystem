import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

class CursorShape {
  CursorShape(this.image, this.hotspot);
  final ui.Image image;
  final Offset hotspot;
}

/// The remote PC's pointer, owned by this device (like Chrome Remote Desktop).
///
/// The pointer drawn here moves the instant the finger does. Every move is
/// sent as an *absolute* position, so a dropped or late message can never
/// leave the two pointers apart: whatever arrives last puts the PC's pointer
/// exactly where this one is. While the network is down this pointer keeps
/// working, and the PC catches up as soon as it's back.
///
/// Positions reported by the PC (cursor channel) are only used for moves we
/// didn't make - an app moving the mouse, someone at the PC - i.e. once the
/// PC has confirmed our last position and the user has let go of it.
class CursorModel extends ChangeNotifier {
  final Stopwatch _clock = Stopwatch()..start();
  Offset pos = const Offset(0.5, 0.5);
  bool visible = false;
  CursorShape? shape;
  int? _currentId;
  final Map<int, CursorShape> _cache = {};
  bool _disposed = false;

  Offset _sent = const Offset(0.5, 0.5);
  bool _unconfirmed = false; // the PC hasn't reported our last position yet
  int _lastLocalUs = -1 << 40;

  /// Round trip to the PC (from the control channel's PING/PONG).
  double rttMs = 30;

  /// Tolerance when comparing our position with the PC's (pixel rounding).
  double epsilon = 0.002;

  /// A position the PC reported.
  void server(Offset p) {
    final now = _clock.elapsedMicroseconds;
    if (_unconfirmed) {
      if ((p - _sent).distance <= epsilon) {
        _unconfirmed = false; // the PC is where we put it
      } else if (now - _lastLocalUs < _patienceUs) {
        return; // older report, our move hasn't landed yet
      } else {
        _unconfirmed = false; // the PC refused or overrode our position: follow it
      }
    }
    if (p != pos || !visible) {
      pos = p;
      visible = true;
      _notify();
    }
  }

  int get _patienceUs => (math.max(1500, rttMs * 4) * 1000).round();

  /// The user moved the pointer by [d] (normalised to the remote screen).
  /// Returns the new absolute position to send.
  Offset moveBy(Offset d) => moveTo(pos + d);

  /// The user put the pointer at [p]. Returns the clamped position to send.
  Offset moveTo(Offset p) {
    p = Offset(p.dx.clamp(0.0, 1.0), p.dy.clamp(0.0, 1.0));
    _sent = p;
    _unconfirmed = true;
    _lastLocalUs = _clock.elapsedMicroseconds;
    pos = p;
    visible = true;
    _notify();
    return p;
  }

  void hide() {
    if (!visible) return;
    visible = false;
    _notify();
  }

  void _notify() {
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
    final p = model.pos;
    if (!model.visible) return;
    final x = videoRect.left + p.dx * videoRect.width;
    final y = videoRect.top + p.dy * videoRect.height;
    final shape = model.shape;
    if (shape == null) {
      _arrow(canvas, Offset(x, y)); // until the PC sends its cursor image
      return;
    }
    // Same scale as the video, but never so small it becomes hard to see.
    final scale = math.max(videoRect.width / math.max(1, videoSize.width), 0.6);
    final img = shape.image;
    final dst = Rect.fromLTWH(
      x - shape.hotspot.dx * scale,
      y - shape.hotspot.dy * scale,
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

  static void _arrow(Canvas canvas, Offset tip) {
    final path = Path()
      ..moveTo(tip.dx, tip.dy)
      ..lineTo(tip.dx, tip.dy + 17)
      ..lineTo(tip.dx + 4.5, tip.dy + 13)
      ..lineTo(tip.dx + 8, tip.dy + 20)
      ..lineTo(tip.dx + 10.5, tip.dy + 19)
      ..lineTo(tip.dx + 7, tip.dy + 12)
      ..lineTo(tip.dx + 12.5, tip.dy + 12)
      ..close();
    canvas.drawPath(path, Paint()..color = Colors.white);
    canvas.drawPath(
      path,
      Paint()
        ..color = Colors.black
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2,
    );
  }

  @override
  bool shouldRepaint(covariant CursorPainter old) =>
      old.videoRect != videoRect || old.videoSize != videoSize || old.model != model;
}
