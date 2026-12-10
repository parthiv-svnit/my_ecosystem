import 'dart:math' as math;
import 'dart:ui' show Offset;

/// A caught mouse pointer turned into motion, for a device controlled with this
/// PC's mouse (Trackpad only): the pointer stays near [home] and every move it
/// makes is read off and sent instead.
///
/// It reads where the pointer really is, at each pointer event, rather than the
/// event's position or delta. Events arrive a little after Windows made them, so
/// after the pointer is put back home, the next event's delta still holds that
/// jump back: counted as motion, it snapped the device's pointer back. Reading
/// the position right before putting it back can't mix the two.
class PointerCatch {
  PointerCatch({required this.read, required this.warp, this.leash = 16});

  /// Where the pointer is now, in screen pixels (null if that can't be told).
  final math.Point<int>? Function() read;

  /// Puts the pointer at a point, in screen pixels.
  final void Function(math.Point<int>) warp;

  /// How far it may stray from home before it's put back, in screen pixels.
  final int leash;

  math.Point<int>? _home, _last;

  bool get caught => _home != null;

  /// Catches the pointer: it goes to [home] and stays near it.
  void start(math.Point<int> home) {
    _home = home;
    warp(home);
    _last = home;
  }

  void stop() {
    _home = null;
    _last = null;
  }

  /// The pointer's motion since the last call, in screen pixels.
  Offset poll() {
    final home = _home;
    if (home == null) return Offset.zero;
    final p = read();
    if (p == null) return Offset.zero;
    final last = _last ?? p;
    _last = p;
    if ((p.x - home.x).abs() > leash || (p.y - home.y).abs() > leash) {
      warp(home);
      _last = home;
    }
    return Offset((p.x - last.x).toDouble(), (p.y - last.y).toDouble());
  }
}
