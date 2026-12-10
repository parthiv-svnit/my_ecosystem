import 'dart:async';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:math' as math;

import 'package:ffi/ffi.dart' show calloc;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../app_state.dart';
import '../../core/constants.dart';
import '../components.dart';
import '../theme.dart';
import 'channels.dart';
import 'desktop_viewer.dart' show keyName;
import 'keyboard.dart';
import 'phone_hints.dart';
import 'pointer_catch.dart';
import 'touch_controller.dart';

/// Controls a device with a trackpad only: no picture comes over, so it's light
/// and works on any link. Its own screen is in front of you (a phone on the desk,
/// a PC on the monitor) and its pointer moves there.
///
/// On a phone this screen is a laptop touchpad (with buttons, scrolling and a
/// keyboard). On a PC the pad catches this mouse and keyboard and sends them
/// over until Ctrl+Alt lets go.
///
/// A PC moves its own pointer; a phone shows one with direct access (its helper
/// plugs in a virtual mouse, see UhidMouse.kt).
class TrackpadScreen extends StatefulWidget {
  const TrackpadScreen({super.key, required this.peer});
  final PeerView peer;

  @override
  State<TrackpadScreen> createState() => _TrackpadScreenState();
}

class _TrackpadScreenState extends State<TrackpadScreen> with WidgetsBindingObserver implements TouchActions {
  AppState get app => AppState.instance;
  UiSettings get s => app.ui;
  PeerView get peer => widget.peer;
  bool get pcHost => peer.platform != 'android';

  ViewerChannel? _ctl;
  StreamSubscription<String>? _lines;
  Timer? _retry, _ping, _moveTimer;
  bool _closing = false;
  int _gen = 0, _attempt = 0;
  String? _status = 'Connecting…';
  String? _problem; // why the pointer won't move, with what fixes it
  String _route = '';
  double _rttMs = -1;
  final Stopwatch _clock = Stopwatch()..start();
  PhoneAbout _about = const PhoneAbout();
  int _screenW = 1920;

  // moves are added up and sent paced: only the sum matters
  double _mx = 0, _my = 0;
  int _movedUs = 0;

  late final TouchController _touch = TouchController(this)
    ..mode = TouchMode.trackpad
    ..passthrough = false;
  bool _held = false; // the Left button below is pressed

  // keyboard (phone): typed text goes over as you type
  static const _sentinel = '​​';
  final TextEditingController _kb = TextEditingController(text: _sentinel);
  final FocusNode _kbFocus = FocusNode();
  String _kbLast = _sentinel;
  bool _pcKeys = false;

  // PC: this mouse and keyboard go to the device while caught
  bool _caught = false;
  final _catcher = PointerCatch(read: _Win.cursor, warp: _Win.setCursor);
  final GlobalKey _padKey = GlobalKey();
  final FocusNode _padFocus = FocusNode();
  final Set<String> _keysDown = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _kbFocus.addListener(() => setState(() {}));
    _connect();
  }

  @override
  void dispose() {
    _closing = true;
    WidgetsBinding.instance.removeObserver(this);
    _letGo();
    _retry?.cancel();
    _ping?.cancel();
    _moveTimer?.cancel();
    _touch.dispose();
    _close();
    _kb.dispose();
    _kbFocus.dispose();
    _padFocus.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _letGo();
    if (state == AppLifecycleState.resumed && _ctl == null && !_closing) _connect();
  }

  // ---------------------------------------------------------- connection --

  void _close() {
    _lines?.cancel();
    _lines = null;
    _ctl?.send('RELEASE');
    _ctl?.close();
    _ctl = null;
  }

  Future<void> _connect() async {
    _retry?.cancel();
    if (_closing) return;
    final gen = ++_gen;
    bool stale() => _closing || gen != _gen;
    setState(() => _status = _attempt == 0 ? 'Connecting to ${peer.name}…' : 'Reconnecting to ${peer.name}…');
    try {
      await app.prepare(peer.id);
      if (stale()) return;
      final target = ProxyTarget(
        port: app.proxyPort,
        token: app.proxyToken,
        device: peer.id,
        route: app.routeFor(peer.id),
      );
      final ctl = await ViewerChannel.open(target, Ch.control, {'trackpad': true});
      if (stale()) return ctl.close();
      _ctl = ctl;
      _route = ctl.info['route'] as String? ?? '';
      _screenW = (ctl.info['screen_w'] as num?)?.toInt() ?? _screenW;
      _about = _about.merge(ctl.info);
      _problem = _inputProblem();
      _lines = lines(ctl.stream).listen(
        _onLine,
        onDone: () => _lost('Connection closed'),
        onError: (Object _) {
          _lost('Connection lost');
        },
      );
      _ping?.cancel();
      _ping = Timer.periodic(const Duration(seconds: 2), (_) => _ctl?.send('PING:${_clock.elapsedMicroseconds}'));
      _attempt = 0;
      if (mounted) setState(() => _status = null);
    } on ChannelError catch (e) {
      if (stale()) return;
      _lost(e.friendly, retry: !e.permanent);
    } catch (e) {
      if (!stale()) _lost('Can’t reach ${peer.name} right now.');
    }
  }

  void _lost(String why, {bool retry = true}) {
    if (_closing || !mounted) return;
    _letGo();
    _close();
    _attempt++;
    setState(() => _status = why);
    if (retry && _attempt <= 60) {
      _retry = Timer(Duration(milliseconds: math.min(5000, 600 * _attempt)), _connect);
    }
  }

  void _onLine(String line) {
    if (line.startsWith('PONG:')) {
      final sent = int.tryParse(line.substring(5));
      if (sent != null) _rttMs = (_clock.elapsedMicroseconds - sent) / 1000;
    } else if (line.startsWith('INFO ')) {
      try {
        _about = _about.merge(decodeJsonObject(line.substring(5)));
      } catch (_) {}
      _problem = _inputProblem();
    } else if (line.startsWith('ERR mouse_unavailable')) {
      _problem =
          '${peer.name} can’t show a mouse pointer (this Android doesn’t let apps add a mouse). '
          'Open its screen instead to control it.';
    } else if (line.startsWith('ERR inject_denied')) {
      _problem = inputHint(_about.merge({'inject_denied': true}), peer.name, viewerIsPc: Plat.windows);
    } else {
      return;
    }
    if (mounted) setState(() {});
  }

  /// A phone takes the trackpad only through its direct-access helper.
  String? _inputProblem() {
    if (pcHost) return null;
    if (_about.input == 'direct') {
      return _about.injectDenied ? inputHint(_about, peer.name, viewerIsPc: Plat.windows) : null;
    }
    if (_about.input == null) return null; // an older app: it says so if the pointer can't move
    final where = Plat.windows ? 'this PC' : 'your PC';
    return 'The trackpad needs direct access on ${peer.name}: plug it into $where once (with USB debugging on). '
        'Until then, open its screen to control it.';
  }

  // -------------------------------------------------------------- sending --

  void _send(String line) {
    _flushMove();
    _ctl?.send(line);
  }

  void _addMove(double dx, double dy) {
    _mx += dx;
    _my += dy;
    final every = _route == 'remote' ? 16000 : 6000; // µs
    final wait = _movedUs + every - _clock.elapsedMicroseconds;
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
    _ctl?.send('MOVE:${_mx.toStringAsFixed(2)},${_my.toStringAsFixed(2)}');
    _mx = 0;
    _my = 0;
  }

  void _action(String a) {
    if (s.haptics) HapticFeedback.selectionClick();
    _send('ACTION:$a');
  }

  // ------------------------------------------------- touch (phone as pad) --

  @override
  void move(double dx, double dy) {
    final speed = math.sqrt(dx * dx + dy * dy);
    final accel = s.pointerAccel ? 1 + ((speed - 2) / 10).clamp(0.0, 1.5) : 1.0;
    // a PC: its pixels, so the feel doesn't depend on its resolution; a phone: mouse
    // counts, and Android adds its own pointer speed on top
    final gain = pcHost ? s.pointerSpeed * accel * (_screenW / 1920).clamp(0.6, 2.5) : s.pointerSpeed * accel * 1.4;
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
  void zoom(double factor, Offset focal) {
    // a PC zooms like Ctrl + wheel; a phone has no pinch for a mouse
    if (pcHost) _send('ZOOM:${(math.log(factor) * 10).toStringAsFixed(3)}');
  }

  @override
  void panView(Offset delta) {}

  @override
  void feedback() {
    if (s.haptics) HapticFeedback.mediumImpact();
  }

  @override
  void touch(String action, Offset local, [int finger = 0]) {}

  // ------------------------------------------------ PC: catch the mouse --

  /// From here on this mouse and keyboard work the device. The pointer (hidden) is held
  /// in the middle of the pad, and kept inside it so its moves keep coming here.
  void _catch(PointerEvent e) {
    if (!Platform.isWindows || _ctl == null) return;
    final box = _padKey.currentContext?.findRenderObject() as RenderBox?;
    final at = _Win.cursor();
    if (box == null || !box.hasSize || at == null) return;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    // where this window's top-left is on the screen, from where the click is in both
    final origin = Offset(at.x.toDouble(), at.y.toDouble()) - e.position * dpr;
    Offset screen(Offset local) => origin + box.localToGlobal(local) * dpr;
    final pad = Rect.fromPoints(screen(Offset.zero), screen(box.size.bottomRight(Offset.zero))).deflate(2);
    _caught = true;
    _Win.clipTo(pad);
    _catcher.start(math.Point(pad.center.dx.round(), pad.center.dy.round()));
    _padFocus.requestFocus();
    setState(() {});
  }

  void _letGo() {
    if (_held) {
      _held = false;
      _ctl?.send('UP:LEFT');
    }
    if (!_caught) return;
    _caught = false;
    for (final k in _keysDown) {
      _ctl?.send('KEYUP:$k');
    }
    _keysDown.clear();
    _ctl?.send('RELEASE');
    _catcher.stop();
    _Win.clipTo(null);
    if (mounted) setState(() {});
  }

  void _onMouseMove(PointerEvent e) {
    if (!_caught) return;
    final d = _catcher.poll(); // screen pixels: as far as this PC's own pointer would have gone
    if (d == Offset.zero) return;
    final k = s.pointerSpeed / 1.5 / MediaQuery.devicePixelRatioOf(context);
    _addMove(d.dx * k, d.dy * k);
  }

  static String? _buttonName(int b) => switch (b) {
    kPrimaryMouseButton => 'LEFT',
    kSecondaryMouseButton => 'RIGHT',
    kMiddleMouseButton => 'MIDDLE',
    kBackMouseButton => 'X1',
    kForwardMouseButton => 'X2',
    _ => null,
  };

  int _buttons = 0;

  void _onMouseButtons(PointerEvent e) {
    if (!_caught) return;
    final changed = _buttons ^ e.buttons;
    for (var b = 1; b <= 16; b <<= 1) {
      if (changed & b == 0) continue;
      final name = _buttonName(b);
      if (name != null) _send('${e.buttons & b != 0 ? 'DOWN' : 'UP'}:$name');
    }
    _buttons = e.buttons;
  }

  KeyEventResult _onKey(FocusNode _, KeyEvent e) {
    if (!_caught) return KeyEventResult.ignored;
    final hw = HardwareKeyboard.instance;
    // Ctrl+Alt lets go (as virtual machines do)
    if (e is KeyDownEvent && hw.isControlPressed && hw.isAltPressed) {
      _letGo();
      return KeyEventResult.handled;
    }
    final name = keyName(e.physicalKey);
    if (name == null) return KeyEventResult.handled;
    if (pcHost) {
      if (e is KeyDownEvent || e is KeyRepeatEvent) {
        _keysDown.add(name);
        _send('KEYDOWN:$name');
      } else if (e is KeyUpEvent) {
        _keysDown.remove(name);
        _send('KEYUP:$name');
      }
      return KeyEventResult.handled;
    }
    // a phone: keys it knows as keys, the rest as text
    if (e is KeyUpEvent) return KeyEventResult.handled;
    const special = {
      'enter',
      'numenter',
      'backspace',
      'delete',
      'tab',
      'left',
      'right',
      'up',
      'down',
      'home',
      'end',
      'pgup',
      'pgdn',
    };
    if (name == 'esc') {
      _send('ACTION:back');
    } else if ((hw.isControlPressed || hw.isAltPressed) && name.length == 1) {
      _send('KEY:${hw.isControlPressed ? 'ctrl+' : ''}${hw.isAltPressed ? 'alt+' : ''}$name');
    } else if (special.contains(name)) {
      _send('KEY:${hw.isShiftPressed ? 'shift+' : ''}$name');
    } else {
      final ch = e.character;
      if (ch != null && ch.isNotEmpty && ch.codeUnitAt(0) >= 32 && ch.codeUnitAt(0) != 127) _send('TYPE:$ch');
    }
    return KeyEventResult.handled;
  }

  // ------------------------------------------------------- phone keyboard --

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

  void _onPcKey(String key, bool down) {
    if (pcHost) {
      _send('${down ? 'KEYDOWN' : 'KEYUP'}:$key');
    } else if (down) {
      _send(key.length == 1 ? 'TYPE:$key' : (key == 'space' ? 'TYPE: ' : 'KEY:$key'));
    }
  }

  void _toggleKeyboard() {
    if (_kbFocus.hasFocus) {
      _kbFocus.unfocus();
    } else {
      setState(() => _pcKeys = false);
      _kbFocus.requestFocus();
    }
  }

  // ---------------------------------------------------------------- build --

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final touch = !Platform.isWindows;
    return Scaffold(
      appBar: AppBar(
        titleSpacing: 0,
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('Trackpad · ${peer.name}', maxLines: 1, overflow: TextOverflow.ellipsis),
            Text(
              _status != null
                  ? 'Not connected'
                  : [
                      'Connected',
                      if (_route.isNotEmpty)
                        NetRoute.values.where((r) => r.name == _route).map((r) => r.title).firstOrNull ?? _route,
                      if (_rttMs >= 0) '${_rttMs.round()} ms',
                    ].join(' · '),
              style: t.bodySmall,
            ),
          ],
        ),
        actions: [
          if (touch) ...[
            IconButton(
              tooltip: 'Keyboard',
              isSelected: _kbFocus.hasFocus,
              onPressed: _ctl == null ? null : _toggleKeyboard,
              icon: const Icon(Icons.keyboard_outlined),
            ),
            IconButton(
              tooltip: pcHost ? 'PC keys (Ctrl, Alt, Win, F1…)' : 'Keys (arrows, Esc, Tab…)',
              isSelected: _pcKeys,
              onPressed: _ctl == null
                  ? null
                  : () {
                      _kbFocus.unfocus();
                      setState(() => _pcKeys = !_pcKeys);
                    },
              icon: const Icon(Icons.keyboard_command_key),
            ),
          ],
          const SizedBox(width: Space.sm),
        ],
      ),
      body: SafeArea(
        top: false,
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
            Positioned.fill(child: _body(t, touch)),
          ],
        ),
      ),
    );
  }

  Widget _body(TextTheme t, bool touch) {
    return Column(
      children: [
        if (_status != null || _problem != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(Space.lg, Space.sm, Space.lg, 0),
            child: Callout(
              icon: _status != null ? Icons.portable_wifi_off : Icons.mouse_outlined,
              tone: Tone.warning,
              title: _status ?? _problem!,
              action: _status != null && _attempt > 0
                  ? TextButton(
                      onPressed: () {
                        _attempt = 0;
                        _connect();
                      },
                      child: const Text('Retry now'),
                    )
                  : null,
            ),
          ),
        Expanded(
          child: Padding(padding: const EdgeInsets.all(Space.lg), child: touch ? _touchPad(t) : _mousePad(t)),
        ),
        if (touch && !_pcKeys) _clickButtons(),
        _quickActions(),
        if (_pcKeys)
          PcKeyboard(
            onKey: _onPcKey,
            haptics: s.haptics,
            height: math.min(280.0, MediaQuery.of(context).size.height * 0.4),
          ),
      ],
    );
  }

  Widget _padFrame({required Widget child, bool lit = false}) => AnimatedContainer(
    duration: const Duration(milliseconds: 150),
    decoration: BoxDecoration(
      color: AppColors.surface,
      borderRadius: BorderRadius.circular(Radii.xl),
      border: Border.all(color: lit ? AppColors.accent : AppColors.border, width: lit ? 2 : 1),
      gradient: const RadialGradient(
        center: Alignment(0, -0.4),
        radius: 1.2,
        colors: [Color(0xFF161A24), AppColors.surface],
      ),
    ),
    child: ClipRRect(borderRadius: BorderRadius.circular(Radii.xl), child: child),
  );

  Widget _touchPad(TextTheme t) {
    return _padFrame(
      child: Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: (e) => _touch.down(e.pointer, e.localPosition, e.timeStamp),
        onPointerMove: (e) => _touch.move(e.pointer, e.localPosition, e.timeStamp),
        onPointerUp: (e) => _touch.up(e.pointer, e.localPosition, e.timeStamp),
        onPointerCancel: (e) => _touch.cancel(e.pointer, e.timeStamp),
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(Space.xl),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.touch_app_outlined, size: 40, color: AppColors.textFaint.withValues(alpha: 0.6)),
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
    );
  }

  Widget _mousePad(TextTheme t) {
    return Focus(
      focusNode: _padFocus,
      onKeyEvent: _onKey,
      onFocusChange: (f) {
        if (!f) _letGo();
      },
      child: MouseRegion(
        cursor: _caught ? SystemMouseCursors.none : SystemMouseCursors.click,
        onHover: _onMouseMove,
        child: Listener(
          key: _padKey,
          behavior: HitTestBehavior.opaque,
          onPointerDown: (e) {
            if (!_caught) {
              if (e.buttons == kPrimaryMouseButton) _catch(e);
              _buttons = e.buttons; // that click only catches
              return;
            }
            _onMouseButtons(e);
          },
          onPointerUp: _onMouseButtons,
          onPointerMove: (e) {
            _onMouseMove(e);
          },
          onPointerSignal: (e) {
            if (!_caught || e is! PointerScrollEvent) return;
            final v = -e.scrollDelta.dy / 60 * s.scrollSpeed, h = -e.scrollDelta.dx / 60 * s.scrollSpeed;
            if (v != 0) _send('SCROLL:${v.toStringAsFixed(3)}');
            if (h != 0) _send('HSCROLL:${(-h).toStringAsFixed(3)}');
          },
          child: _padFrame(
            lit: _caught,
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(Space.xl),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      _caught ? Icons.mouse : Icons.mouse_outlined,
                      size: 44,
                      color: _caught ? AppColors.accentBright : AppColors.textFaint,
                    ),
                    const SizedBox(height: Space.md),
                    Text(
                      _caught ? 'This mouse and keyboard work ${peer.name}' : 'Click here to control ${peer.name}',
                      style: t.titleMedium,
                      textAlign: TextAlign.center,
                    ),
                    const SizedBox(height: Space.xs),
                    Text(
                      _caught
                          ? 'Look at ${peer.name}: its pointer moves there. Press Ctrl + Alt to get this mouse back.'
                          : 'With this PC’s mouse and keyboard, while you look at its own screen. Ctrl + Alt gives them back.',
                      style: t.bodySmall,
                      textAlign: TextAlign.center,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// A laptop touchpad's two buttons: press and hold the left one to drag.
  Widget _clickButtons() {
    Widget half(String label, String button, BorderRadius r) => Expanded(
      child: Listener(
        onPointerDown: (_) {
          if (s.haptics) HapticFeedback.lightImpact();
          if (button == 'left') _held = true;
          _send('DOWN:${button.toUpperCase()}');
        },
        onPointerUp: (_) {
          if (button == 'left') _held = false;
          _send('UP:${button.toUpperCase()}');
        },
        onPointerCancel: (_) {
          if (button == 'left') _held = false;
          _send('UP:${button.toUpperCase()}');
        },
        child: Container(
          height: 64,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: AppColors.raised,
            borderRadius: r,
            border: Border.all(color: AppColors.border),
          ),
          child: Text(label, style: Theme.of(context).textTheme.labelLarge?.copyWith(color: AppColors.textMuted)),
        ),
      ),
    );
    return Padding(
      padding: const EdgeInsets.fromLTRB(Space.lg, 0, Space.lg, Space.sm),
      child: Row(
        children: [
          half('Left', 'left', const BorderRadius.horizontal(left: Radius.circular(Radii.lg))),
          const SizedBox(width: 2),
          half('Right', 'right', const BorderRadius.horizontal(right: Radius.circular(Radii.lg))),
        ],
      ),
    );
  }

  Widget _quickActions() {
    final items = pcHost
        ? const [
            ('start', Icons.window_outlined, 'Start'),
            ('taskview', Icons.view_carousel_outlined, 'Task view'),
            ('desktop', Icons.desktop_windows_outlined, 'Desktop'),
            ('switchapp', Icons.swap_horiz, 'Alt+Tab'),
            ('voldown', Icons.volume_down_outlined, 'Volume down'),
            ('volup', Icons.volume_up_outlined, 'Volume up'),
          ]
        : const [
            ('back', Icons.arrow_back, 'Back'),
            ('home', Icons.circle_outlined, 'Home'),
            ('recents', Icons.crop_square, 'Recent apps'),
            ('notifications', Icons.notifications_none, 'Notifications'),
            ('voldown', Icons.volume_down_outlined, 'Volume down'),
            ('volup', Icons.volume_up_outlined, 'Volume up'),
          ];
    return Padding(
      padding: const EdgeInsets.fromLTRB(Space.md, 0, Space.md, Space.sm),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          for (final (a, icon, tip) in items)
            IconButton(
              tooltip: tip,
              onPressed: _ctl == null ? null : () => _action(a),
              icon: Icon(icon, color: AppColors.textMuted),
            ),
        ],
      ),
    );
  }
}

/// Windows: where the pointer is, and keeping the caught one on the pad (screen pixels).
abstract final class _Win {
  static final _user32 = ffi.DynamicLibrary.open('user32.dll');
  static final _getCursorPos = _user32
      .lookupFunction<ffi.Int32 Function(ffi.Pointer<_Point>), int Function(ffi.Pointer<_Point>)>('GetCursorPos');
  static final _setCursorPos = _user32.lookupFunction<ffi.Int32 Function(ffi.Int32, ffi.Int32), int Function(int, int)>(
    'SetCursorPos',
  );
  static final _clipCursor = _user32
      .lookupFunction<ffi.Int32 Function(ffi.Pointer<_Rect>), int Function(ffi.Pointer<_Rect>)>('ClipCursor');
  static final _at = calloc<_Point>(); // read at every mouse event: allocated once

  static math.Point<int>? cursor() {
    if (!Platform.isWindows) return null;
    try {
      return _getCursorPos(_at) != 0 ? math.Point(_at.ref.x, _at.ref.y) : null;
    } catch (_) {
      return null;
    }
  }

  static void setCursor(math.Point<int> p) {
    if (!Platform.isWindows) return;
    try {
      _setCursorPos(p.x, p.y);
    } catch (_) {}
  }

  /// Keeps the pointer inside [r]; null lets it go anywhere again.
  static void clipTo(Rect? r) {
    if (!Platform.isWindows) return;
    try {
      if (r == null) {
        _clipCursor(ffi.nullptr);
        return;
      }
      final c = calloc<_Rect>()
        ..ref.left = r.left.ceil()
        ..ref.top = r.top.ceil()
        ..ref.right = r.right.floor()
        ..ref.bottom = r.bottom.floor();
      _clipCursor(c);
      calloc.free(c);
    } catch (_) {}
  }
}

final class _Point extends ffi.Struct {
  @ffi.Int32()
  external int x;
  @ffi.Int32()
  external int y;
}

final class _Rect extends ffi.Struct {
  @ffi.Int32()
  external int left;
  @ffi.Int32()
  external int top;
  @ffi.Int32()
  external int right;
  @ffi.Int32()
  external int bottom;
}
