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

  /// Raw touch for phone hosts in direct mode: down / move / up at a point.
  void touch(String action, Offset local);
}

enum _Phase { idle, pending, moving, dragging, multiPending, scrolling, zooming, done }

/// Raw-pointer gesture recogniser.
///
/// Uses pointer events directly instead of Flutter's GestureDetector so a tap
/// clicks the moment the finger lifts: no 300 ms wait to rule out a
/// double-tap. Double-clicks still work, because Windows sees two quick clicks.
///
/// Trackpad mode:
///   1 finger drag  -> move cursor        tap        -> left click
///   long-press + drag -> drag & drop (left button held)
///   2 finger tap   -> right click        3 finger tap -> middle click
///   2 finger drag  -> scroll (vertical + horizontal)
///   pinch          -> zoom the view (it then follows the cursor)
/// Direct mode:
///   tap -> click there   drag -> drag there   long-press -> right click there
///   2 fingers: same as trackpad
class TouchController {
  TouchController(this.actions);

  final TouchActions actions;
  TouchMode mode = TouchMode.trackpad;

  /// Direct mode on a phone host: one finger is passed through as a real
  /// touch (the phone itself recognises taps, long-presses and swipes).
  bool passthrough = false;
  bool _touchDown = false;

  static const double slop = 8;
  static const double pinchThreshold = 28;
  static const Duration tapMax = Duration(milliseconds: 280);
  static const Duration multiTapMax = Duration(milliseconds: 350);
  static const Duration longPress = Duration(milliseconds: 450);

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

  bool get isActive => _pts.isNotEmpty;

  void down(int id, Offset pos, Duration t) {
    _pts[id] = pos;
    _start[id] = pos;
    if (_pts.length == 1) {
      _t0 = t;
      _maxPointers = 1;
      _phase = _Phase.pending;
      _longPressTimer?.cancel();
      if (passthrough && mode == TouchMode.direct) {
        _touchDown = true;
        actions.touch('down', pos);
        return;
      }
      _longPressTimer = Timer(longPress, _onLongPress);
      return;
    }
    _maxPointers = math.max(_maxPointers, _pts.length);
    _longPressTimer?.cancel();
    if (_touchDown) {
      // a second finger: end the touch, switch to scroll / zoom handling
      _touchDown = false;
      actions.touch('up', _pts.values.first);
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
    final prev = _pts[id];
    if (prev == null) return;
    _pts[id] = pos;
    final delta = pos - prev;
    if (_touchDown) {
      actions.touch('move', pos);
      return;
    }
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

  void up(int id, Offset pos, Duration t) => _lift(id, t, cancelled: false);

  void cancel(int id, Duration t) => _lift(id, t, cancelled: true);

  void _lift(int id, Duration t, {required bool cancelled}) {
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
    if (_touchDown) {
      _touchDown = false;
      actions.touch('up', last);
      return;
    }
    if (cancelled) {
      if (phase == _Phase.dragging) actions.button('left', false);
      return;
    }
    switch (phase) {
      case _Phase.pending:
        if (elapsed <= tapMax || mode == TouchMode.trackpad) {
          if (mode == TouchMode.direct) actions.moveTo(last);
          actions.click('left');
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

  void dispose() => _longPressTimer?.cancel();
}
