import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show Offset;

/// Trackpad: the phone is a laptop touchpad (relative moves, cursor follows).
/// Direct: the phone is a touchscreen (you touch where you want to click).
enum TouchMode { trackpad, direct }

/// What the gesture recogniser asks the remote session to do.
abstract class TouchActions {
  void move(double dx, double dy); // relative, in logical px of finger travel
  void moveTo(Offset local); // absolute, in widget coordinates
  void click(String button);
  void button(String button, bool down);
  void scroll(double dx, double dy); // two-finger travel in logical px
  void zoom(double factor, Offset focal); // incremental pinch factor
  void panView(Offset delta); // move the zoomed viewport
  void feedback();

  /// Raw touch for phone hosts in direct mode: down / move / up / cancel at a point, for
  /// [finger] (0 = the first one down; each finger keeps its number until it lifts).
  void touch(String action, Offset local, [int finger = 0]);
}

enum _Phase { idle, pending, afterTap, moving, dragging, multiPending, scrolling, zooming, done }

/// Raw-pointer gesture recogniser.
///
/// Uses pointer events directly instead of Flutter's GestureDetector, so every
/// gesture starts the moment it's recognised.
///
/// Trackpad mode (a laptop touchpad):
///   1 finger drag  -> move cursor        tap        -> left click
///   tap, then touch again and slide -> drag & drop (left button held until it lifts)
///   tap twice      -> double click
///   long-press + drag -> drag & drop too
///   2 finger tap   -> right click        3 finger tap -> middle click
///   2 finger drag  -> scroll (vertical + horizontal)
///   pinch          -> zoom the view (it then follows the cursor)
///   As on a laptop, a tap's click waits [tapDragWindow] for the finger to come
///   back. It can't go out at once: a click just before the drag's press would
///   make that press a double-click (opening the file, maximising the window).
/// Direct mode:
///   tap -> click there   drag -> drag there   long-press -> right click there
///   2 fingers: same as trackpad
/// Phone hosts (passthrough): every finger is a real finger on that phone, so it
/// recognises taps, swipes, long-presses, pinches and rotations itself.
class TouchController {
  TouchController(this.actions);

  final TouchActions actions;
  TouchMode mode = TouchMode.trackpad;

  /// Direct mode on a phone host: fingers are passed through as real touches.
  bool passthrough = false;
  final Map<int, int> _fingers = {}; // pointer -> finger number, while passed through
  final Map<int, Offset> _fingerAt = {};

  static const double slop = 8;
  static const double pinchThreshold = 28;
  static const Duration tapMax = Duration(milliseconds: 280);
  static const Duration multiTapMax = Duration(milliseconds: 350);
  static const Duration longPress = Duration(milliseconds: 450);

  /// After a tap in trackpad mode: how long the finger has to come back and slide (drag) or
  /// tap again (double click). The tap's click goes out after it, as one message, so a slow
  /// network can't stretch it into a long press.
  static const Duration tapDragWindow = Duration(milliseconds: 250);

  /// Between the clicks of a double tap: Android takes clicks under 40 ms apart for two single ones.
  static const Duration doubleClickGap = Duration(milliseconds: 100);

  Timer? _tapTimer; // a tap's click, sent when it fires unless the finger comes back first
  Timer? _secondClick; // a double tap's second click

  final Map<int, Offset> _pts = {};
  final Map<int, Offset> _start = {};
  _Phase _phase = _Phase.idle;
  Duration _t0 = Duration.zero;
  int _maxPointers = 0;
  Timer? _longPressTimer;
  Offset _lastCentroid = Offset.zero;
  Offset _startCentroid = Offset.zero;
  double _lastSpan = 0;
  double _startSpan = 0;

  bool get isActive => _pts.isNotEmpty || _fingers.isNotEmpty;

  void down(int id, Offset pos, Duration t) {
    if (passthrough && mode == TouchMode.direct && _pts.isEmpty) {
      var f = 0;
      while (_fingers.containsValue(f)) {
        f++;
      }
      if (f >= 10) return; // what a touchscreen tracks
      _fingers[id] = f;
      _fingerAt[id] = pos;
      actions.touch('down', pos, f);
      return;
    }
    _pts[id] = pos;
    _start[id] = pos;
    if (_pts.length == 1) {
      _t0 = t;
      _maxPointers = 1;
      _longPressTimer?.cancel();
      _flushSecondClick();
      final tapped = _tapTimer;
      _tapTimer = null;
      if (tapped != null && tapped.isActive) {
        tapped.cancel();
        if (mode == TouchMode.trackpad) {
          // back right after a tap: sliding now drags, lifting at once double-clicks
          _phase = _Phase.afterTap;
          return;
        }
        actions.click('left');
      }
      _phase = _Phase.pending;
      _longPressTimer = Timer(longPress, _onLongPress);
      return;
    }
    _maxPointers = math.max(_maxPointers, _pts.length);
    _longPressTimer?.cancel();
    if (_phase == _Phase.afterTap) {
      actions.click('left'); // the tap's click after all: these fingers start something else
      _phase = _Phase.pending;
    }
    if (_phase == _Phase.pending || _phase == _Phase.moving) {
      _phase = _Phase.multiPending;
      _resetMultiBaseline(start: true);
    } else if (_phase == _Phase.multiPending ||
        _phase == _Phase.scrolling ||
        _phase == _Phase.zooming) {
      _resetMultiBaseline(start: _phase == _Phase.multiPending);
    }
  }

  void move(int id, Offset pos, Duration t) {
    final f = _fingers[id];
    if (f != null) {
      _fingerAt[id] = pos;
      actions.touch('move', pos, f);
      return;
    }
    final prev = _pts[id];
    if (prev == null) return;
    _pts[id] = pos;
    final delta = pos - prev;
    switch (_phase) {
      case _Phase.pending:
        final start = _start[id]!;
        if ((pos - start).distance <= slop) return;
        _longPressTimer?.cancel();
        if (mode == TouchMode.trackpad) {
          _phase = _Phase.moving;
          final d = pos - start; // don't lose the travel inside the slop
          actions.move(d.dx, d.dy);
        } else {
          _phase = _Phase.dragging;
          actions.moveTo(start);
          actions.button('left', true);
          actions.moveTo(pos);
        }
      case _Phase.afterTap:
        final start = _start[id]!;
        if ((pos - start).distance <= slop) return;
        // tapped, then back and sliding: drag & drop, as on a laptop touchpad
        _phase = _Phase.dragging;
        actions.button('left', true);
        final d = pos - start;
        actions.move(d.dx, d.dy);
      case _Phase.moving:
        actions.move(delta.dx, delta.dy);
      case _Phase.dragging:
        if (mode == TouchMode.trackpad) {
          actions.move(delta.dx, delta.dy);
        } else {
          actions.moveTo(pos);
        }
      case _Phase.multiPending:
      case _Phase.scrolling:
      case _Phase.zooming:
        _multiMove();
      case _Phase.idle:
      case _Phase.done:
        break;
    }
  }

  void up(int id, Offset pos, Duration t) {
    _fingerAt[id] = pos;
    _lift(id, t, cancelled: false);
  }

  void cancel(int id, Duration t) => _lift(id, t, cancelled: true);

  void _lift(int id, Duration t, {required bool cancelled}) {
    final f = _fingers.remove(id);
    final at = _fingerAt.remove(id);
    if (f != null) {
      actions.touch(cancelled ? 'cancel' : 'up', at ?? Offset.zero, f);
      return;
    }
    final last = _pts.remove(id);
    _start.remove(id);
    if (last == null) return;
    final elapsed = t - _t0;
    if (_pts.isNotEmpty) {
      if (_pts.length < 2 && (_phase == _Phase.scrolling || _phase == _Phase.zooming)) {
        _phase = _Phase.done; // ignore the finger left behind
      } else if (_pts.length >= 2) {
        _resetMultiBaseline(start: false);
      }
      return;
    }
    _longPressTimer?.cancel();
    final phase = _phase;
    _phase = _Phase.idle;
    if (cancelled) {
      if (phase == _Phase.dragging) actions.button('left', false);
      return; // (and a tap's click still waiting in afterTap is dropped)
    }
    switch (phase) {
      case _Phase.pending:
        if (mode == TouchMode.trackpad) {
          _tapTimer = Timer(tapDragWindow, () {
            _tapTimer = null;
            actions.click('left');
          });
        } else if (elapsed <= tapMax) {
          actions.moveTo(last);
          actions.click('left');
        }
      case _Phase.afterTap:
        actions.click('left'); // the first tap's
        if (elapsed <= tapMax) {
          _secondClick = Timer(doubleClickGap, () {
            _secondClick = null;
            actions.click('left');
          });
        }
      case _Phase.dragging:
        actions.button('left', false);
      case _Phase.multiPending:
        if (elapsed <= multiTapMax) {
          if (mode == TouchMode.direct) actions.moveTo(_startCentroid);
          if (_maxPointers == 2) actions.click('right');
          if (_maxPointers >= 3) actions.click('middle');
        }
      default:
        break;
    }
  }

  void _onLongPress() {
    if (_phase != _Phase.pending || _pts.length != 1) return;
    final pos = _pts.values.first;
    actions.feedback();
    if (mode == TouchMode.trackpad) {
      _phase = _Phase.dragging;
      actions.button('left', true);
    } else {
      _phase = _Phase.done;
      actions.moveTo(pos);
      actions.click('right');
    }
  }

  (Offset, double) _centroidSpan() {
    final pts = _pts.values.take(2).toList();
    if (pts.length < 2) return (pts.first, 0);
    return ((pts[0] + pts[1]) / 2, (pts[0] - pts[1]).distance);
  }

  void _resetMultiBaseline({required bool start}) {
    final (c, s) = _centroidSpan();
    _lastCentroid = c;
    _lastSpan = s;
    if (start) {
      _startCentroid = c;
      _startSpan = s;
    }
  }

  void _multiMove() {
    if (_pts.length < 2) return;
    final (c, s) = _centroidSpan();
    final dc = c - _lastCentroid;
    switch (_phase) {
      case _Phase.multiPending:
        if (_maxPointers == 2 && (s - _startSpan).abs() > pinchThreshold) {
          _phase = _Phase.zooming;
        } else if ((c - _startCentroid).distance > slop * 1.5) {
          _phase = _Phase.scrolling;
          final d = c - _startCentroid;
          actions.scroll(d.dx, d.dy);
        }
      case _Phase.scrolling:
        actions.scroll(dc.dx, dc.dy);
      case _Phase.zooming:
        if (_lastSpan > 0 && s > 0) actions.zoom(s / _lastSpan, c);
        actions.panView(dc);
      default:
        break;
    }
    _lastCentroid = c;
    _lastSpan = s;
  }

  /// Sends a double tap's second click now, if it's still waiting.
  void _flushSecondClick() {
    final waiting = _secondClick;
    _secondClick = null;
    if (waiting == null || !waiting.isActive) return;
    waiting.cancel();
    actions.click('left');
  }

  void dispose() {
    _longPressTimer?.cancel();
    // a click still waiting is dropped (the screen is going away); a held button is let go
    _tapTimer?.cancel();
    _secondClick?.cancel();
    if (_phase == _Phase.dragging) actions.button('left', false);
  }
}
