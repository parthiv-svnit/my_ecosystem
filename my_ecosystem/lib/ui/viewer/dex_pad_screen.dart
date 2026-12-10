import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_state.dart';
import '../../platform/android_bridge.dart';
import '../components.dart';
import '../theme.dart';
import 'touch_controller.dart';

/// Android: this phone as the trackpad of its own desktop (DeX), the one a PC shows -
/// like Samsung DeX's touchpad. Slide to move the pointer, tap to click, two fingers
/// to scroll or (a tap) right-click, tap then slide to drag; the phone keyboard types
/// there. The pointer is drawn on the PC.
class DexPadScreen extends StatefulWidget {
  const DexPadScreen({super.key});

  @override
  State<DexPadScreen> createState() => _DexPadScreenState();
}

class _DexPadScreenState extends State<DexPadScreen> implements TouchActions {
  AppState get app => AppState.instance;
  UiSettings get s => app.ui;

  late final TouchController _touch = TouchController(this)
    ..mode = TouchMode.trackpad
    ..passthrough = false;
  bool _open = false;
  String? _problem;
  StreamSubscription<Map<String, dynamic>>? _events;
  bool _touched = false; // hide the hints once the pad is in use

  // moves are added up and sent paced: only the sum matters
  double _mx = 0, _my = 0;
  Timer? _moveTimer;
  final Stopwatch _clock = Stopwatch()..start();
  int _movedUs = -100000;

  // the phone keyboard types into a hidden field (see TrackpadScreen)
  static const _sentinel = '​​';
  final TextEditingController _kb = TextEditingController(text: _sentinel);
  final FocusNode _kbFocus = FocusNode(debugLabel: 'dex-keyboard');
  String _kbLast = _sentinel;

  @override
  void initState() {
    super.initState();
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky); // edge swipes are the pad's
    unawaited(AndroidBridge.keepScreenOn(true));
    _events = AndroidBridge.events.listen((e) {
      if (e['event'] == 'dex_pad' && e['closed'] == true && mounted) {
        setState(() => _open = false);
        _connect();
      }
    });
    app.addListener(_changed);
    _connect();
  }

  @override
  void dispose() {
    app.removeListener(_changed);
    _events?.cancel();
    _moveTimer?.cancel();
    unawaited(AndroidBridge.dexPadClose());
    unawaited(AndroidBridge.keepScreenOn(false));
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    _kb.dispose();
    _kbFocus.dispose();
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  Future<void> _connect() async {
    final why = await AndroidBridge.dexPadOpen();
    if (!mounted) return;
    setState(() {
      _open = why == null;
      _problem = switch (why) {
        null => null,
        'no_direct' =>
          'The trackpad works through direct access, and it isn’t running on this phone now. '
              'Plug this phone into the PC once (with USB debugging on), then try again.',
        _ => 'The trackpad couldn’t start ($why).',
      };
    });
  }

  // ------------------------------------------------------------ sending --

  void _send(String line) {
    _flushMove();
    unawaited(AndroidBridge.dexPadSend(line));
  }

  void _addMove(double dx, double dy) {
    _mx += dx;
    _my += dy;
    final wait = _movedUs + 8000 - _clock.elapsedMicroseconds;
    if (wait <= 0) {
      _flushMove();
    } else {
      _moveTimer ??= Timer(Duration(microseconds: wait), _flushMove);
    }
  }

  void _flushMove() {
    _moveTimer?.cancel();
    _moveTimer = null;
    if (_mx.abs() < 0.01 && _my.abs() < 0.01) return;
    _movedUs = _clock.elapsedMicroseconds;
    unawaited(AndroidBridge.dexPadSend('MOVE:${_mx.toStringAsFixed(2)},${_my.toStringAsFixed(2)}'));
    _mx = 0;
    _my = 0;
  }

  void _action(String a) {
    if (s.haptics) HapticFeedback.selectionClick();
    _send('ACTION:$a');
  }

  // ------------------------------------------------------------ gestures --

  @override
  void move(double dx, double dy) {
    final speed = math.sqrt(dx * dx + dy * dy);
    final accel = s.pointerAccel ? 1 + ((speed - 2) / 10).clamp(0.0, 1.5) : 1.0;
    // the desktop's pixels: about two slides across the pad cross its screen
    final gain = s.pointerSpeed * accel * 2.2;
    _addMove(dx * gain, dy * gain);
  }

  @override
  void moveTo(Offset local) {}

  @override
  void click(String button) => _send('CLICK:${button.toUpperCase()}');

  @override
  void button(String button, bool down) => _send('${down ? 'DOWN' : 'UP'}:${button.toUpperCase()}');

  @override
  void scroll(double dx, double dy) {
    const pxPerNotch = 40.0;
    final sign = s.naturalScroll ? 1.0 : -1.0;
    final v = sign * dy / pxPerNotch * s.scrollSpeed;
    final h = -sign * dx / pxPerNotch * s.scrollSpeed;
    if (v.abs() > 0.001) _send('SCROLL:${v.toStringAsFixed(3)}');
    if (h.abs() > 0.001) _send('HSCROLL:${h.toStringAsFixed(3)}');
  }

  @override
  void zoom(double factor, Offset focal) {}

  @override
  void panView(Offset delta) {}

  @override
  void feedback() {
    if (s.haptics) HapticFeedback.mediumImpact();
  }

  @override
  void touch(String action, Offset local, [int finger = 0]) {}

  // ------------------------------------------------------------ keyboard --

  void _onKbChanged(String text) {
    var p = 0;
    while (p < _kbLast.length && p < text.length && _kbLast.codeUnitAt(p) == text.codeUnitAt(p)) {
      p++;
    }
    for (var i = 0; i < _kbLast.length - p; i++) {
      _send('KEY:backspace');
    }
    final inserted = text.substring(p);
    if (inserted.isNotEmpty) {
      final parts = inserted.replaceAll('\r', '').split('\n');
      for (var i = 0; i < parts.length; i++) {
        if (parts[i].isNotEmpty) _send('TYPE:${parts[i]}');
        if (i < parts.length - 1) _send('KEY:enter');
      }
    }
    _kbLast = text;
    if (!text.startsWith(_sentinel) || (text.length > 48 && !_kb.value.composing.isValid)) {
      _kbLast = _sentinel;
      _kb.value = const TextEditingValue(
        text: _sentinel,
        selection: TextSelection.collapsed(offset: _sentinel.length),
      );
    }
  }

  void _toggleKeyboard() {
    if (_kbFocus.hasFocus) {
      _kbFocus.unfocus();
    } else {
      _kbFocus.requestFocus();
      SystemChannels.textInput.invokeMethod('TextInput.show');
    }
    setState(() {});
  }

  // ------------------------------------------------------------------ UI --

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final shown = app.dexOn;
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Stack(
          children: [
            // the hidden field the phone keyboard types into
            Positioned(
              left: 0,
              top: 0,
              width: 1,
              height: 1,
              child: IgnorePointer(
                child: Opacity(
                  opacity: 0,
                  child: TextField(
                    controller: _kb,
                    focusNode: _kbFocus,
                    autocorrect: false,
                    enableSuggestions: false,
                    keyboardType: TextInputType.multiline,
                    maxLines: null,
                    onChanged: _onKbChanged,
                  ),
                ),
              ),
            ),
            Positioned.fill(
              child: Column(
                children: [
                  _topBar(t, shown),
                  if (_problem != null || !shown)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(Space.md, 0, Space.md, Space.sm),
                      child: Callout(
                        icon: _problem != null ? Icons.link_off : Icons.desktop_access_disabled_outlined,
                        tone: _problem != null ? Tone.danger : Tone.warning,
                        title:
                            _problem ??
                            'No PC shows this phone’s desktop right now. On the PC, open Desktop (DeX) from the menu next to '
                                'this phone’s Connect button.',
                        action: _problem != null
                            ? TextButton(onPressed: _connect, child: const Text('Try again'))
                            : null,
                      ),
                    ),
                  Expanded(child: _pad(t)),
                  _navBar(),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _topBar(TextTheme t, bool shown) => Padding(
    padding: const EdgeInsets.fromLTRB(Space.xs, Space.xs, Space.sm, Space.xs),
    child: Row(
      children: [
        IconButton(
          tooltip: 'Done',
          icon: const Icon(Icons.close, color: AppColors.textMuted),
          onPressed: () => Navigator.pop(context),
        ),
        const SizedBox(width: Space.xs),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('DeX trackpad', style: t.titleMedium),
              Text(
                !_open
                    ? 'Connecting…'
                    : shown
                    ? 'Moving the pointer on the PC'
                    : 'Waiting for the desktop',
                style: t.bodySmall,
              ),
            ],
          ),
        ),
        StatusDot(_open && shown ? Tone.success : Tone.warning, size: 8),
      ],
    ),
  );

  Widget _pad(TextTheme t) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: Space.md),
    child: DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(Radii.xl),
        border: Border.all(color: AppColors.border),
        gradient: const RadialGradient(
          center: Alignment(0, -0.3),
          radius: 1.2,
          colors: [Color(0xFF11141C), Color(0xFF050608)],
        ),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(Radii.xl),
        child: Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: (e) {
            if (!_touched) setState(() => _touched = true);
            _touch.down(e.pointer, e.localPosition, e.timeStamp);
          },
          onPointerMove: (e) => _touch.move(e.pointer, e.localPosition, e.timeStamp),
          onPointerUp: (e) => _touch.up(e.pointer, e.localPosition, e.timeStamp),
          onPointerCancel: (e) => _touch.cancel(e.pointer, e.timeStamp),
          child: AnimatedOpacity(
            duration: const Duration(milliseconds: 400),
            opacity: _touched ? 0.35 : 1,
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(Space.xl),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.mouse_outlined, size: 40, color: AppColors.textFaint.withValues(alpha: 0.6)),
                    const SizedBox(height: Space.md),
                    Text(
                      'Slide to move · tap to click\n'
                      'Two fingers: scroll, or tap to right-click\n'
                      'Tap, then touch again and slide: drag',
                      textAlign: TextAlign.center,
                      style: t.bodySmall?.copyWith(color: AppColors.textFaint, height: 1.6),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );

  Widget _navBar() {
    Widget b(IconData icon, String tip, VoidCallback? onTap, {bool on = false}) => IconButton(
      tooltip: tip,
      onPressed: _open ? onTap : null,
      isSelected: on,
      icon: Icon(icon, color: on ? AppColors.accentBright : AppColors.textMuted),
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: Space.sm),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          b(Icons.arrow_back, 'Back', () => _action('back')),
          b(Icons.circle_outlined, 'Home', () => _action('home')),
          b(Icons.crop_square, 'Recent apps', () => _action('recents')),
          b(Icons.keyboard_outlined, 'Keyboard', _toggleKeyboard, on: _kbFocus.hasFocus),
        ],
      ),
    );
  }
}
