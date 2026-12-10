import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:window_manager/window_manager.dart';

import '../../app_state.dart';
import '../../core/constants.dart';
import '../../platform/native_video.dart';
import '../components.dart';
import '../files_screen.dart';
import '../theme.dart';
import '../widgets.dart';
import 'channels.dart';
import 'phone_hints.dart';
import 'sound.dart';

/// Windows: other devices' screens inside the Ecosystem window - one or many
/// at once (tabs or side by side). Video is decoded on the GPU by the app's
/// runner straight into a texture; input goes over the control channel.
class DesktopViewerScreen extends StatefulWidget {
  const DesktopViewerScreen({super.key, required this.peers, this.dex = false});
  final List<PeerView> peers;

  /// The first one shows its phone's desktop (DeX) instead of its screen.
  final bool dex;

  /// Shows [p]'s screen, or with [dex] the desktop it makes for this PC (Samsung DeX;
  /// Android's own desktop elsewhere): as a tab of the viewer that's open, or in a new one.
  static void show(NavigatorState nav, PeerView p, {bool dex = false}) {
    final open = _DesktopViewerScreenState._current;
    if (open != null && open.mounted) {
      // bring the viewer back to the front (its Files page, say, may be over it)
      final route = ModalRoute.of(open.context);
      if (route != null && !route.isCurrent) nav.popUntil((r) => r == route);
      open._add(p, dex: dex);
    } else {
      nav.push(MaterialPageRoute(builder: (_) => DesktopViewerScreen(peers: [p], dex: dex)));
    }
  }

  @override
  State<DesktopViewerScreen> createState() => _DesktopViewerScreenState();
}

class _DesktopViewerScreenState extends State<DesktopViewerScreen> {
  static _DesktopViewerScreenState? _current; // the viewer on show (see DesktopViewerScreen.show)
  AppState get app => AppState.instance;
  final List<ScreenSession> _sessions = [];
  int _active = 0;
  bool _grid = false;
  bool _fullscreen = false;

  @override
  void initState() {
    super.initState();
    _current = this;
    for (final p in widget.peers) {
      _add(p, dex: widget.dex && p == widget.peers.first);
    }
    _grid = widget.peers.length > 1;
  }

  void _add(PeerView p, {bool dex = false}) {
    final i = _sessions.indexWhere((s) => s.peer.id == p.id && s.dex == dex);
    if (i >= 0) {
      _select(i);
      return;
    }
    final s = ScreenSession(p, dex: dex)..connect();
    s.addListener(_changed);
    setState(() {
      _sessions.add(s);
      _active = _sessions.length - 1;
    });
    _syncSound();
  }

  void _select(int i) {
    setState(() => _active = i);
    _syncSound();
  }

  /// Only the screen on show is heard (several at once would be a jumble).
  void _syncSound() {
    for (var i = 0; i < _sessions.length; i++) {
      _sessions[i].setAudible(app.ui.sound && i == _active);
    }
  }

  Future<void> _toggleSound() async {
    app.ui.sound = !app.ui.sound;
    _syncSound();
    setState(() {});
    await app.saveUi();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  void _close(ScreenSession s) {
    s.removeListener(_changed);
    s.dispose();
    setState(() {
      _sessions.remove(s);
      _active = _active.clamp(0, math.max(0, _sessions.length - 1));
    });
    _syncSound();
    if (_sessions.isEmpty && mounted) Navigator.pop(context);
  }

  @override
  void dispose() {
    if (_current == this) _current = null;
    for (final s in _sessions) {
      s.removeListener(_changed);
      s.dispose();
    }
    if (_fullscreen) windowManager.setFullScreen(false);
    super.dispose();
  }

  Future<void> _toggleFullscreen() async {
    _fullscreen = !_fullscreen;
    await windowManager.setFullScreen(_fullscreen);
    if (mounted) setState(() {});
  }

  Future<void> _addMenu() async {
    final open = _sessions.where((s) => !s.dex).map((s) => s.peer.id).toSet();
    final choices = app.peers.where((p) => !open.contains(p.id)).toList();
    if (choices.isEmpty) {
      showToast(context, 'All paired devices are already open');
      return;
    }
    final picked = await showDialog<PeerView>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Open another screen'),
        content: SizedBox(
          width: 420,
          child: SingleChildScrollView(
            child: SettingsGroup(children: [
              for (final p in choices)
                SettingsTile(
                  icon: platformIcon(p.platform),
                  iconTone: app.available(p.id) ? Tone.accent : Tone.neutral,
                  title: p.name,
                  subtitle: app.available(p.id) ? 'Reachable now' : 'Not reachable on the current connection',
                  trailing: const Icon(Icons.chevron_right, color: AppColors.textFaint),
                  onTap: () => Navigator.pop(ctx, p),
                ),
            ]),
          ),
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel'))],
      ),
    );
    if (picked != null) _add(picked);
  }

  @override
  Widget build(BuildContext context) {
    final active = _sessions.isEmpty ? null : _sessions[_active.clamp(0, _sessions.length - 1)];
    final screens = _sessions.isEmpty
        ? const SizedBox.shrink()
        : _grid && _sessions.length > 1
            ? _gridView()
            : IndexedStack(
                index: _active.clamp(0, _sessions.length - 1),
                children: [
                  for (final s in _sessions) SessionView(key: ValueKey(s), session: s, compact: false),
                ],
              );
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.f11): _toggleFullscreen,
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        // full screen: the picture only; F11 leaves it (never sent to the device)
        body: _fullscreen
            ? screens
            : Column(children: [
                _topBar(active),
                Expanded(child: screens),
              ]),
      ),
    );
  }

  Widget _gridView() => LayoutBuilder(builder: (context, c) {
        final n = _sessions.length;
        final cols = n <= 2 ? n : (n <= 4 ? 2 : 3);
        final rows = (n / cols).ceil();
        final w = c.maxWidth / cols, h = c.maxHeight / rows;
        return Wrap(children: [
          for (var i = 0; i < n; i++)
            GestureDetector(
              behavior: HitTestBehavior.translucent,
              onTapDown: (_) {
                if (_active != i) _select(i);
              },
              child: Container(
                width: w,
                height: h,
                decoration: BoxDecoration(
                  border: Border.all(color: i == _active ? AppColors.accent : AppColors.border, width: 1.5),
                ),
                child: SessionView(key: ValueKey(_sessions[i]), session: _sessions[i], compact: true),
              ),
            ),
        ]);
      });

  Widget _topBar(ScreenSession? active) => Container(
        height: 48,
        decoration: const BoxDecoration(
          color: AppColors.surface,
          border: Border(bottom: BorderSide(color: AppColors.border)),
        ),
        child: Row(children: [
          const SizedBox(width: 4),
          IconButton(
            tooltip: 'Back to devices',
            icon: const Icon(Icons.arrow_back, size: 20),
            onPressed: () => Navigator.pop(context),
          ),
          const SizedBox(width: 2),
          Expanded(
            child: ListView(scrollDirection: Axis.horizontal, children: [
              for (var i = 0; i < _sessions.length; i++) _tab(i),
              Center(
                child: IconButton(tooltip: 'Open another device', icon: const Icon(Icons.add, size: 20), onPressed: _addMenu),
              ),
            ]),
          ),
          if (active != null && active.statsLine.isNotEmpty) ...[
            _StatsChip(session: active),
            const SizedBox(width: 6),
          ],
          if (active != null) _SoundButton(session: active, on: app.ui.sound, onPressed: _toggleSound),
          if (_sessions.length > 1)
            IconButton(
              tooltip: _grid ? 'One at a time' : 'Side by side',
              icon: Icon(_grid ? Icons.crop_square : Icons.grid_view_rounded, size: 20),
              onPressed: () => setState(() => _grid = !_grid),
            ),
          IconButton(
            tooltip: 'Full screen (F11)',
            icon: Icon(_fullscreen ? Icons.fullscreen_exit : Icons.fullscreen, size: 22),
            onPressed: _toggleFullscreen,
          ),
          const SizedBox(width: 6),
        ]),
      );

  Widget _tab(int i) {
    final s = _sessions[i];
    final selected = i == _active;
    final t = Theme.of(context).textTheme;
    final tone = s.error != null ? Tone.danger : (s.status == null ? Tone.success : Tone.warning);
    final fg = selected ? AppColors.text : AppColors.textMuted;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 7),
      child: Material(
        color: selected ? AppColors.raised : Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(Radii.sm),
          side: BorderSide(color: selected ? AppColors.borderStrong : Colors.transparent),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(Radii.sm),
          onTap: () => _select(i),
          child: Padding(
            padding: const EdgeInsets.only(left: 10, right: 2),
            child: Row(children: [
              Icon(s.dex ? Icons.desktop_windows_outlined : platformIcon(s.peer.platform), size: 16, color: fg),
              const SizedBox(width: 8),
              Text(s.dex ? '${s.peer.name} · DeX' : s.peer.name,
                  style: t.labelLarge?.copyWith(color: fg, fontWeight: FontWeight.w500)),
              const SizedBox(width: 8),
              StatusDot(tone, size: 7),
              if (s.direct)
                const Padding(
                  padding: EdgeInsets.only(left: 6),
                  child: Tooltip(
                    message: 'Direct access: no prompt, real touch',
                    child: Icon(Icons.bolt, size: 14, color: AppColors.accentBright),
                  ),
                ),
              IconButton(
                visualDensity: VisualDensity.compact,
                tooltip: 'Close',
                icon: const Icon(Icons.close, size: 15),
                onPressed: () => _close(s),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}

/// Plays the sound of the screen on show, or not; says why when it can't.
class _SoundButton extends StatelessWidget {
  const _SoundButton({required this.session, required this.on, required this.onPressed});
  final ScreenSession session;
  final bool on;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final s = session.sound;
    final name = session.peer.name;
    final problem = on ? session.soundProblem : null;
    final tip = !on
        ? 'Play $name’s sound here'
        : problem ??
            (s.playing
                ? 'Playing $name’s sound here${s.mutesThere ? ' (its own speaker is silent meanwhile)' : ''}. Click to mute.'
                : 'Starting $name’s sound… Click to mute.');
    return IconButton(
      tooltip: tip,
      onPressed: onPressed,
      icon: Icon(
        !on ? Icons.volume_off_outlined : (problem != null ? Icons.volume_mute_outlined : Icons.volume_up_outlined),
        size: 20,
        color: !on ? AppColors.textMuted : (problem != null ? AppColors.warningText : AppColors.text),
      ),
    );
  }
}

/// Route, frame rate, bitrate and round trip of the screen on show, with a dot for how
/// quick it feels.
class _StatsChip extends StatelessWidget {
  const _StatsChip({required this.session});
  final ScreenSession session;

  @override
  Widget build(BuildContext context) {
    final ms = session.videoRttMs >= 0 ? session.videoRttMs : session.rttMs;
    final tone = ms < 0 ? Tone.neutral : (ms < 80 ? Tone.success : (ms < 200 ? Tone.warning : Tone.danger));
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(color: AppColors.field, borderRadius: BorderRadius.circular(999)),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        StatusDot(tone, size: 7),
        const SizedBox(width: 7),
        Text(session.statsLine,
            style: Theme.of(context).textTheme.labelMedium?.copyWith(color: AppColors.textMuted, fontFeatures: tabular)),
      ]),
    );
  }
}

// ======================================================== the session ==

/// One device's screen: control (+ cursor) channels here, video in the native texture.
class ScreenSession extends ChangeNotifier {
  ScreenSession(this.peer, {this.dex = false});
  final PeerView peer;
  AppState get app => AppState.instance;

  /// The phone's desktop (DeX) rather than its screen: a desktop, so it takes this PC's
  /// mouse and keyboard as they are, like a PC does (buttons, hover, right-click menus).
  final bool dex;

  /// A phone's screen: touch input, drawn as a phone.
  bool get phone => peer.isPhone && !dex;

  /// The size the desktop is made at: this PC's screen, up to 1920 x 1080 (each pixel more
  /// is the phone's to encode), as a desktop at its usual density.
  static Size dexSize() {
    final displays = WidgetsBinding.instance.platformDispatcher.displays;
    var sz = displays.isEmpty ? const Size(1920, 1080) : displays.first.size;
    if (sz.width < sz.height) sz = Size(sz.height, sz.width);
    if (sz.isEmpty) sz = const Size(1920, 1080);
    final k = math.min(1.0, math.min(1920 / sz.width, 1080 / sz.height));
    final w = math.max(1280, (sz.width * k / 16).round() * 16), h = math.max(720, (sz.height * k / 16).round() * 16);
    return Size(w.toDouble(), h.toDouble());
  }

  /// Where the phone's own trackpad put the desktop's pointer (drawn here: nothing else
  /// draws it), until this PC's mouse moves in the picture again.
  Offset? padPointer;

  ViewerChannel? _ctl;
  ViewerChannel? _cur;
  NativeVideo? _video;
  final List<StreamSubscription<dynamic>> _subs = [];
  Timer? _retry;
  Timer? _ping;
  final Stopwatch _clock = Stopwatch()..start();
  bool _disposed = false;
  int _attempt = 0;
  int _gen = 0; // bumped by each connect and each teardown: a connect() overtaken stops at its next step

  int? textureId;
  Size videoSize = Size.zero;
  String? status = 'Connecting…';
  String? error;
  bool direct = false;
  bool screenDark = false;

  /// What a phone says about itself: how it takes input, its direct access, its sound.
  PhoneAbout about = const PhoneAbout();

  /// How the device injects input: direct | accessibility | none | off (null = a PC).
  String? get input => about.input;

  /// Its sound, played here while this screen is the one on show.
  late final DeviceSound sound = DeviceSound(peer)..addListener(_notify);
  bool _audible = false;
  String route = '';
  String decoder = '';
  double fps = 0, kbps = 0;
  int rttMs = -1, videoRttMs = -1, bitrateKbps = 0, skipped = 0;
  bool _gotVideo = false;

  /// Why input won't work right now, and what fixes it, or null.
  String? get inputProblem => inputHint(
        about,
        peer.name,
        pluggedHere: app.isWired(peer.id),
        setupProblem: app.directProblem(peer.id),
      );

  /// How this session is named: its device, or the device's desktop.
  String get title => dex ? '${peer.name} · DeX' : peer.name;

  /// Why the sound that was asked for doesn't play, or null.
  String? get soundProblem => sound.wanted ? sound.problem : null;

  /// Plays this device's sound here or not: only the screen on show is heard.
  /// While it does, a "Listen" of the same device (its card) waits.
  void setAudible(bool on) {
    if (_audible == on || _disposed) return;
    _audible = on;
    if (on) {
      Listening.instance.claim(peer.id);
    } else {
      Listening.instance.release(peer.id);
    }
    _applySound();
  }

  void _applySound() {
    if (_disposed) return;
    if (!_audible) {
      if (sound.wanted) unawaited(sound.stop());
    } else if (_gotVideo && !sound.playing) {
      // after the picture: a phone without direct access shares its sound with its screen
      unawaited(sound.start());
    }
  }

  String get statsLine {
    if (status != null || error != null) return '';
    final parts = <String>[
      if (route.isNotEmpty) NetRoute.values.where((r) => r.name == route).map((r) => r.title).firstOrNull ?? route,
      '${fps.round()} fps',
      '${(kbps / 1000).toStringAsFixed(1)} Mbps',
      if (videoRttMs >= 0) '$videoRttMs ms' else if (rttMs >= 0) '$rttMs ms',
    ];
    return parts.join(' · ');
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  // ------------------------------------------------------------ connect --

  Future<void> connect() async {
    _retry?.cancel();
    if (_disposed) return;
    final gen = ++_gen;
    bool stale() => _disposed || gen != _gen;
    error = null;
    status = _attempt == 0 ? 'Connecting to ${peer.name}…' : 'Reconnecting to ${peer.name}…';
    _notify();
    try {
      await app.prepare(peer.id);
      if (stale()) return;
      final target = ProxyTarget(
        port: app.proxyPort,
        token: app.proxyToken,
        device: peer.id,
        route: app.routeFor(peer.id),
      );
      final ctl = await ViewerChannel.open(target, Ch.control, {'clip': true, if (dex) 'display': 'dex'});
      if (stale()) return ctl.close();
      _ctl = ctl;
      route = ctl.info['route'] as String? ?? '';
      direct = ctl.info['direct'] == true;
      about = about.merge(ctl.info);
      _subs.add(lines(ctl.stream).listen(_onControlLine,
          onDone: () => _lost('Connection closed'), onError: (Object _) => _lost('Connection lost')));
      if (!peer.isPhone) {
        final cur = await ViewerChannel.open(target, Ch.cursor, {'hz': 240});
        if (stale()) return cur.close();
        _cur = cur;
        _subs.add(cur.stream.listen(PacketParser(_onCursorPacket).add, onError: (_) {}));
      }
      final opts = <String, dynamic>{
        ...app.ui.videoOptions(),
        'codec': 'h264',
        'ack': true,
        if (phone) 'max_height': _maxSide,
        if (phone) 'screen_off': app.ui.phoneScreenOff,
        if (dex) ...() {
          final sz = dexSize();
          return {'display': 'dex', 'dex_w': sz.width.round(), 'dex_h': sz.height.round(), 'max_height': sz.width.round()};
        }(),
        // over the internet, start modestly and let the host climb to what the link carries
        if (route == 'remote') ...{'remote': true, 'start_mbps': 3},
      };
      final v = NativeVideo();
      _video = v;
      final tid = await v.open(
        port: app.proxyPort,
        hello: jsonEncode(target.hello(Ch.video, opts)),
        bt709: peer.isPhone,
        onEvent: _onVideoEvent,
      );
      if (stale()) return; // whatever overtook this closed v
      textureId = tid;
      screenDark = phone && direct && app.ui.phoneScreenOff;
      padPointer = null;
      _attempt = 0;
      status = 'Waiting for the picture…';
      _ping?.cancel();
      _ping = Timer.periodic(const Duration(seconds: 2), (_) => send('PING:${_clock.elapsedMicroseconds}'));
      _notify();
      unawaited(pushClipboard());
    } on ChannelError catch (e) {
      if (!stale()) _lost(e.friendly, retry: !e.permanent);
    } catch (e) {
      if (!stale()) _lost(_explain(e));
    }
  }

  String _explain(Object e) => switch (e) {
        TimeoutException() => '${peer.name} didn’t answer in time.',
        SocketException() => 'The connection to ${peer.name} failed.',
        _ => e.toString().replaceFirst('Exception: ', ''),
      };

  void _closeChannels() {
    _gen++;
    _ping?.cancel();
    for (final s in _subs) {
      s.cancel();
    }
    _subs.clear();
    _ctl?.close();
    _cur?.close();
    _ctl = null;
    _cur = null;
    final v = _video;
    _video = null;
    textureId = null;
    unawaited(v?.close());
    if (_hovering) unawaited(NativeCursor.reset());
  }

  void _lost(String message, {bool retry = true}) {
    if (_disposed || error != null) return;
    _closeChannels();
    _gotVideo = false;
    _attempt++;
    error = message;
    status = null;
    _notify();
    if (retry && _attempt <= 60) {
      _retry = Timer(Duration(milliseconds: math.min(5000, 500 * _attempt)), connect);
    }
  }

  void retryNow() {
    _attempt = 0;
    error = null;
    _closeChannels();
    connect();
  }

  // --------------------------------------------------------- picture size --
  //
  // "Sharpest" (phoneMaxSide 0): the phone sends as many pixels as this view shows, and no
  // more. It scales its own screen (sharp), instead of this PC shrinking a bigger picture
  // (text shimmers), and both ends have less to encode, carry and decode.

  int _fitSide = 0; // the stream's longer side this view needs (0: not measured yet)
  Timer? _fitTimer;

  int get _maxSide => app.ui.phoneMaxSide != 0 ? app.ui.phoneMaxSide : _fitSide;

  /// The view shows the phone's screen [side] physical pixels long (its longer side).
  void fitTo(double side) {
    if (!phone || side <= 0 || _disposed) return;
    final want = math.max(480, (side / 32).ceil() * 32);
    if (_fitSide == 0) {
      _fitSide = want;
      if (app.ui.phoneMaxSide == 0 && _video != null) unawaited(setQuality({'max_height': want}));
      return;
    }
    // bigger at once when it would blur, smaller only when it's much smaller (each change
    // restarts the phone's encoder)
    final change = want > _fitSide * 1.1 || want < _fitSide * 0.7;
    _fitTimer?.cancel();
    _fitTimer = !change
        ? null
        : Timer(const Duration(milliseconds: 700), () {
            _fitSide = want;
            if (app.ui.phoneMaxSide == 0 && _video != null && !_disposed) {
              unawaited(setQuality({'max_height': want}));
            }
          });
  }

  @override
  void dispose() {
    _disposed = true;
    _retry?.cancel();
    _fitTimer?.cancel();
    _moveTimer?.cancel(); // a coalesced pointer move would go out after the channels close
    releaseAll();
    _closeChannels();
    sound.dispose();
    if (_audible) Listening.instance.release(peer.id);
    super.dispose();
  }

  // ----------------------------------------------------------- channels --

  void send(String line) => _ctl?.send(line);

  void _onControlLine(String line) {
    if (line.startsWith('INFO ')) {
      try {
        final j = decodeJsonObject(line.substring(5));
        about = about.merge(j);
        if (j['direct'] is bool) direct = j['direct'] as bool;
        _notify();
      } catch (_) {}
      return;
    }
    if (line.startsWith('POS:')) {
      final p = line.substring(4).split(',');
      final x = p.isNotEmpty ? double.tryParse(p[0]) : null, y = p.length > 1 ? double.tryParse(p[1]) : null;
      if (x != null && y != null) {
        padPointer = Offset(x, y);
        _notify();
      }
      return;
    }
    if (line.startsWith('PONG:')) {
      final t = int.tryParse(line.substring(5));
      if (t != null) rttMs = ((_clock.elapsedMicroseconds - t) / 1000).round();
    } else if (line.startsWith('CLIP:')) {
      try {
        final text = utf8.decode(base64Decode(line.substring(5)));
        _lastClip = text;
        Clipboard.setData(ClipboardData(text: text));
      } catch (_) {}
    }
  }

  void _onVideoEvent(Map<String, dynamic> e) {
    switch (e['event']) {
      case 'hello':
        _applyInfo(_json(e['info']));
      case 'config':
        _applyInfo(_json(e['json']));
      case 'decoder':
        decoder = e['name'] as String? ?? '';
      case 'stats':
        fps = (e['fps'] as num?)?.toDouble() ?? 0;
        kbps = (e['kbps'] as num?)?.toDouble() ?? 0;
        if (fps > 0 && !_gotVideo) {
          _gotVideo = true;
          status = null;
          _applySound();
        }
        _notify();
      case 'error':
        final msg = e['message']?.toString() ?? 'error';
        if (msg.startsWith('ERR')) {
          final err = ChannelError(msg);
          _lost(err.friendly, retry: !err.permanent);
        } else {
          _lost('Video: $msg');
        }
      case 'closed':
        _lost('Video stream closed');
    }
  }

  Map<String, dynamic> _json(Object? s) {
    try {
      return decodeJsonObject(s as String);
    } catch (_) {
      return {};
    }
  }

  void _applyInfo(Map<String, dynamic> j) {
    final w = (j['width'] as num?)?.toDouble(), h = (j['height'] as num?)?.toDouble();
    if (w != null && h != null && w > 0 && h > 0) videoSize = Size(w, h);
    if (j['direct'] == true) direct = true;
    if (peer.isPhone) about = about.merge(j);
    final st = j['stats'];
    if (st is Map) {
      videoRttMs = (st['rtt_ms'] as num?)?.toInt() ?? videoRttMs;
      bitrateKbps = (st['bitrate_kbps'] as num?)?.toInt() ?? bitrateKbps;
      skipped = (st['skipped'] as num?)?.toInt() ?? 0;
    }
    final s = j['status'];
    if (s is String && !_gotVideo) {
      status = switch (s) {
        'waiting_consent' || 'waiting_tap' => consentHint(s, about, peer.name),
        'starting' => 'Starting ${peer.name}’s screen…',
        'denied' => 'Screen sharing was declined on ${peer.name}',
        'no_frames' => 'Switching to another capture method…',
        'encoder_failed' => '${peer.name} could not start its video encoder',
        'capture_failed' => '${peer.name} could not capture its screen',
        'dex_failed' => '${peer.name} could not make a desktop (this Android has no desktop mode for apps like this one)',
        _ => status,
      };
    }
    _notify();
  }

  // ----------------------------------------------------------- clipboard --

  String? _lastClip;

  Future<void> pushClipboard({bool force = false}) async {
    try {
      final d = await Clipboard.getData(Clipboard.kTextPlain);
      final t = d?.text;
      if (t == null || t.isEmpty || (!force && t == _lastClip)) return;
      _lastClip = t;
      send('CLIP:${base64Encode(utf8.encode(t))}');
    } catch (_) {}
  }

  // ------------------------------------------------------------- cursor --

  final Set<int> _shapes = {};
  int? _cursorId;
  bool _cursorHidden = false;
  bool _hovering = false;

  void _onCursorPacket(int type, Uint8List p) {
    final bd = ByteData.sublistView(p);
    switch (type) {
      case PacketType.cursorShape:
        if (p.length < 8) return;
        final id = bd.getUint32(0);
        final hx = bd.getUint16(4), hy = bd.getUint16(6);
        _shapes.add(id);
        _cursorId = id;
        _cursorHidden = false;
        NativeCursor.set(id, Uint8List.fromList(p.sublist(8)), hx, hy).then((_) => _applyCursor());
      case PacketType.cursorCached:
        if (p.length < 4) return;
        _cursorId = bd.getUint32(0);
        _cursorHidden = false;
        _applyCursor();
      case PacketType.cursorHidden:
        _cursorHidden = true;
        _applyCursor();
      case PacketType.cursorPos:
        if (_cursorHidden) {
          _cursorHidden = false;
          _applyCursor();
        }
    }
  }

  void _applyCursor() {
    if (!_hovering || phone) return;
    if (_cursorHidden) {
      NativeCursor.use(-1);
    } else if (_cursorId != null && _shapes.contains(_cursorId)) {
      NativeCursor.use(_cursorId!);
    }
  }

  void hover(bool inside) {
    if (_hovering == inside) return;
    _hovering = inside;
    if (phone) return;
    if (inside) {
      _applyCursor();
    } else {
      NativeCursor.reset();
    }
  }

  // -------------------------------------------------------------- input --

  int _buttons = 0;
  bool _touching = false;
  Offset? _pendingMove;
  Timer? _moveTimer;
  DateTime _lastMove = DateTime.fromMillisecondsSinceEpoch(0);

  String _xy(Offset n) => '${n.dx.toStringAsFixed(5)},${n.dy.toStringAsFixed(5)}';

  /// Moves are coalesced to <= 250 per second (plenty for 240 Hz screens).
  void _move(Offset n) {
    _pendingMove = n;
    final since = DateTime.now().difference(_lastMove).inMicroseconds;
    if (since >= 4000) {
      _flushMove();
    } else {
      _moveTimer ??= Timer(Duration(microseconds: 4000 - since), _flushMove);
    }
  }

  void _flushMove() {
    _moveTimer?.cancel();
    _moveTimer = null;
    final n = _pendingMove;
    _pendingMove = null;
    if (n == null) return;
    _lastMove = DateTime.now();
    if (phone) {
      if (_touching) send('TOUCH:move,0,${_xy(n)}');
    } else {
      send('MOVETO:${_xy(n)}');
      if (padPointer != null) {
        padPointer = null; // this mouse has the pointer again
        _notify();
      }
    }
  }

  static String? _buttonName(int b) => switch (b) {
        kPrimaryMouseButton => 'LEFT',
        kSecondaryMouseButton => 'RIGHT',
        kMiddleMouseButton => 'MIDDLE',
        kBackMouseButton => 'X1',
        kForwardMouseButton => 'X2',
        _ => null,
      };

  void pointerDown(Offset n, int buttons) {
    final pressed = buttons & ~_buttons;
    _buttons = buttons;
    _flushMove();
    if (phone) {
      pinchEnd(); // a click while pinching on the touchpad: the pinch is over
      if (pressed & kPrimaryMouseButton != 0) {
        _touching = true;
        send('TOUCH:down,0,${_xy(n)}');
      } else if (pressed & kSecondaryMouseButton != 0) {
        send('ACTION:back');
      } else if (pressed & kMiddleMouseButton != 0) {
        send('ACTION:home');
      } else if (pressed & kBackMouseButton != 0) {
        send('ACTION:back');
      }
      return;
    }
    send('MOVETO:${_xy(n)}');
    for (final b in [kPrimaryMouseButton, kSecondaryMouseButton, kMiddleMouseButton, kBackMouseButton, kForwardMouseButton]) {
      if (pressed & b != 0) send('DOWN:${_buttonName(b)}');
    }
  }

  void pointerMove(Offset n) => _move(n);

  void pointerUp(Offset n, int buttons) {
    final released = _buttons & ~buttons;
    _buttons = buttons;
    _pendingMove = n;
    _flushMove();
    if (phone) {
      if (released & kPrimaryMouseButton != 0 && _touching) {
        _touching = false;
        send('TOUCH:up,0,${_xy(n)}');
      }
      return;
    }
    for (final b in [kPrimaryMouseButton, kSecondaryMouseButton, kMiddleMouseButton, kBackMouseButton, kForwardMouseButton]) {
      if (released & b != 0) send('UP:${_buttonName(b)}');
    }
  }

  void pointerCancel() {
    pinchEnd();
    if (_touching) {
      _touching = false;
      send('TOUCH:cancel,0,0,0');
    }
    if (!phone && _buttons != 0) send('RELEASE');
    _buttons = 0;
  }

  // A touchpad pinch on a phone with direct access: two real fingers spreading or closing
  // round the pointer (maps, photos, pages zoom as they do in the hand).
  (Offset, Offset)? _pinchAt; // where the two fingers are
  static const _pinchBase = 0.22; // the fingers' distance at the start, in phone widths

  bool get canPinch => phone && input == 'direct';
  bool get pinching => _pinchAt != null;

  /// [n]: the pinch's centre; [scale]: its size against the start.
  void pinch(Offset n, double scale) {
    if (_touching) return; // the mouse button is a finger already
    final span = (_pinchBase * scale).clamp(0.02, 0.95);
    final a = Offset((n.dx - span / 2).clamp(0.0, 1.0), n.dy);
    final b = Offset((n.dx + span / 2).clamp(0.0, 1.0), n.dy);
    final first = _pinchAt == null;
    _pinchAt = (a, b);
    send('TOUCH:${first ? 'down' : 'move'},0,${_xy(a)}');
    send('TOUCH:${first ? 'down' : 'move'},1,${_xy(b)}');
  }

  void pinchEnd() {
    final at = _pinchAt;
    if (at == null) return;
    _pinchAt = null;
    send('TOUCH:up,1,${_xy(at.$2)}');
    send('TOUCH:up,0,${_xy(at.$1)}');
  }

  /// [dy] > 0 scrolls up (content moves down), in wheel notches.
  void scroll(Offset n, double dx, double dy) {
    final speed = app.ui.scrollSpeed;
    if (dy != 0) send('SCROLL:${(dy * speed).toStringAsFixed(3)},${_xy(n)}');
    if (dx != 0) send('HSCROLL:${(dx * speed).toStringAsFixed(3)},${_xy(n)}');
  }

  final Set<String> _keysDown = {};

  KeyEventResult key(KeyEvent e) {
    // F11 is this viewer's full screen, never the device's: else full screen couldn't be left
    if (e.logicalKey == LogicalKeyboardKey.f11) return KeyEventResult.ignored;
    final name = keyName(e.physicalKey);
    final ctrl = HardwareKeyboard.instance.isControlPressed;
    final alt = HardwareKeyboard.instance.isAltPressed;
    final shift = HardwareKeyboard.instance.isShiftPressed;
    if (!phone) {
      if (name == null) return KeyEventResult.ignored;
      if (e is KeyDownEvent || e is KeyRepeatEvent) {
        if (e is KeyDownEvent && name == 'v' && ctrl) unawaited(pushClipboard());
        _keysDown.add(name);
        send('KEYDOWN:$name');
      } else if (e is KeyUpEvent) {
        _keysDown.remove(name);
        send('KEYUP:$name');
      }
      return KeyEventResult.handled;
    }
    // phone: keys a phone understands as keys, everything printable as text
    if (e is KeyUpEvent) return KeyEventResult.handled;
    if (name == 'esc') {
      send('ACTION:back');
      return KeyEventResult.handled;
    }
    if ((ctrl || alt) && name != null && name.length == 1) {
      if (name == 'v' && ctrl) unawaited(pushClipboard(force: true));
      send('KEY:${ctrl ? 'ctrl+' : ''}${alt ? 'alt+' : ''}${shift ? 'shift+' : ''}$name');
      return KeyEventResult.handled;
    }
    const special = {
      'enter', 'numenter', 'backspace', 'delete', 'tab', 'left', 'right', 'up', 'down', 'home', 'end', 'pgup', 'pgdn',
    };
    if (name != null && special.contains(name)) {
      send('KEY:${shift ? 'shift+' : ''}${ctrl ? 'ctrl+' : ''}$name');
      return KeyEventResult.handled;
    }
    final ch = e.character;
    if (ch != null && ch.isNotEmpty && ch.codeUnitAt(0) >= 32 && ch.codeUnitAt(0) != 127) {
      send('TYPE:$ch');
      return KeyEventResult.handled;
    }
    return name == null ? KeyEventResult.ignored : KeyEventResult.handled;
  }

  void releaseAll() {
    for (final k in _keysDown) {
      send('KEYUP:$k');
    }
    _keysDown.clear();
    pointerCancel();
  }

  // --------------------------------------------------------- quick actions --

  void action(String a) => send('ACTION:$a');

  void toggleDark() {
    screenDark = !screenDark;
    send('SCREEN:${screenDark ? 'off' : 'on'}');
    _notify();
  }

  Future<void> setQuality(Map<String, dynamic> opts) async {
    await _video?.send('SET ${jsonEncode(opts)}');
  }
}

/// An arrow pointer like the system's (white, dark outline), its tip at the top left.
class _PointerPainter extends CustomPainter {
  const _PointerPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()
      ..moveTo(1, 1)
      ..lineTo(1, 18.5)
      ..lineTo(5.2, 14.6)
      ..lineTo(8.1, 21.4)
      ..lineTo(11, 20.2)
      ..lineTo(8.2, 13.6)
      ..lineTo(13.8, 13.6)
      ..close();
    canvas.drawShadow(path, Colors.black, 2, false);
    canvas.drawPath(path, Paint()..color = Colors.white);
    canvas.drawPath(
      path,
      Paint()
        ..color = Colors.black
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.2
        ..strokeJoin = StrokeJoin.round,
    );
  }

  @override
  bool shouldRepaint(_PointerPainter oldDelegate) => false;
}

/// Engine key names (see engine/win32.py and ShellMain.Keys) for a physical key.
String? keyName(PhysicalKeyboardKey k) {
  final usb = k.usbHidUsage & 0xFFFF;
  final page = k.usbHidUsage >> 16;
  if (page != 0x07) {
    return switch (k) {
      PhysicalKeyboardKey.mediaPlayPause => 'mediaplaypause',
      PhysicalKeyboardKey.mediaTrackNext => 'medianext',
      PhysicalKeyboardKey.mediaTrackPrevious => 'mediaprev',
      PhysicalKeyboardKey.mediaStop => 'mediastop',
      PhysicalKeyboardKey.audioVolumeMute => 'volumemute',
      PhysicalKeyboardKey.audioVolumeUp => 'volumeup',
      PhysicalKeyboardKey.audioVolumeDown => 'volumedown',
      _ => null,
    };
  }
  if (usb >= 0x04 && usb <= 0x1d) return String.fromCharCode(0x61 + usb - 0x04); // a-z
  if (usb >= 0x1e && usb <= 0x26) return String.fromCharCode(0x31 + usb - 0x1e); // 1-9
  if (usb == 0x27) return '0';
  if (usb >= 0x3a && usb <= 0x45) return 'f${usb - 0x3a + 1}';
  if (usb >= 0x68 && usb <= 0x73) return 'f${usb - 0x68 + 13}';
  if (usb >= 0x59 && usb <= 0x61) return 'num${usb - 0x59 + 1}';
  return const {
    0x28: 'enter', 0x29: 'esc', 0x2a: 'backspace', 0x2b: 'tab', 0x2c: 'space', 0x2d: '-', 0x2e: '=',
    0x2f: '[', 0x30: ']', 0x31: '\\', 0x33: ';', 0x34: "'", 0x35: '`', 0x36: ',', 0x37: '.', 0x38: '/',
    0x39: 'capslock', 0x46: 'printscreen', 0x47: 'scrolllock', 0x48: 'pause', 0x49: 'insert', 0x4a: 'home',
    0x4b: 'pgup', 0x4c: 'delete', 0x4d: 'end', 0x4e: 'pgdn', 0x4f: 'right', 0x50: 'left', 0x51: 'down', 0x52: 'up',
    0x53: 'numlock', 0x54: 'numdiv', 0x55: 'nummul', 0x56: 'numsub', 0x57: 'numadd', 0x58: 'numenter',
    0x62: 'num0', 0x63: 'numdec', 0x65: 'menu', 0xe0: 'ctrl', 0xe1: 'shift', 0xe2: 'alt', 0xe3: 'win',
    0xe4: 'rctrl', 0xe5: 'rshift', 0xe6: 'ralt', 0xe7: 'rwin',
  }[usb];
}

// ========================================================== the widget ==

class SessionView extends StatefulWidget {
  const SessionView({super.key, required this.session, required this.compact});
  final ScreenSession session;
  final bool compact;

  @override
  State<SessionView> createState() => _SessionViewState();
}

class _SessionViewState extends State<SessionView> {
  ScreenSession get s => widget.session;
  final FocusNode _focus = FocusNode(debugLabel: 'remote-screen');
  Rect _video = Rect.zero;
  double _fitAsked = 0; // the picture size last passed to the session (see ScreenSession.fitTo)
  double _corner = 0; // a phone's screen corners (it's drawn as a phone)
  bool _drag = false;

  @override
  void initState() {
    super.initState();
    _focus.addListener(() {
      if (!_focus.hasFocus) s.releaseAll();
      if (_focus.hasFocus) s.pushClipboard();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !widget.compact) _focus.requestFocus();
    });
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  Offset? _norm(Offset local, {bool clamp = false}) {
    if (_video.isEmpty) return null;
    var x = (local.dx - _video.left) / _video.width;
    var y = (local.dy - _video.top) / _video.height;
    if (!clamp && (x < 0 || x > 1 || y < 0 || y > 1)) return null;
    x = x.clamp(0.0, 1.0);
    y = y.clamp(0.0, 1.0);
    return Offset(x, y);
  }

  Future<void> _openFiles() =>
      Navigator.push(context, MaterialPageRoute(builder: (_) => FilesScreen(peer: s.peer)));

  Future<void> _send(List<String> paths) async {
    try {
      await AppState.instance.sendFiles(s.peer.id, paths);
      if (mounted) showToast(context, 'Sending ${paths.length} item(s) to ${s.peer.name}…');
    } catch (e) {
      if (mounted) showToast(context, e.toString().replaceFirst('Exception: ', ''));
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: s,
      builder: (context, _) => Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Expanded(child: _videoArea()),
        if (s.phone && !widget.compact) _phoneBar(),
      ]),
    );
  }

  Widget _videoArea() {
    return DropTarget(
      onDragEntered: (_) => setState(() => _drag = true),
      onDragExited: (_) => setState(() => _drag = false),
      onDragDone: (d) {
        setState(() => _drag = false);
        _send(d.files.map((f) => f.path).toList());
      },
      child: LayoutBuilder(builder: (context, c) {
        final box = Size(c.maxWidth, c.maxHeight);
        final vs = s.videoSize.isEmpty ? (s.phone ? const Size(1080, 2400) : const Size(1920, 1080)) : s.videoSize;
        // a phone is shown as a phone: a bezel round its screen, with room around it
        final phone = s.phone;
        final margin = phone ? (widget.compact ? 10.0 : 24.0) : 0.0;
        final bezel = phone ? (widget.compact ? 6.0 : 11.0) : 0.0;
        final room = margin + bezel;
        final scale = math.max(
            0.0, math.min((box.width - 2 * room) / vs.width, (box.height - 2 * room) / vs.height));
        final w = vs.width * scale, h = vs.height * scale;
        _video = Rect.fromLTWH((box.width - w) / 2, (box.height - h) / 2, w, h);
        final side = math.max(w, h) * MediaQuery.devicePixelRatioOf(context);
        if (phone && (side - _fitAsked).abs() >= 1) {
          _fitAsked = side;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) s.fitTo(side);
          });
        }
        _corner = phone ? (math.min(w, h) * 0.075).clamp(4.0, 34.0) : 0;
        final inPhone = phone && w >= 180 && h >= 180;
        return Focus(
          focusNode: _focus,
          onKeyEvent: (_, e) => s.key(e),
          child: MouseRegion(
            cursor: s.phone ? SystemMouseCursors.basic : SystemMouseCursors.basic,
            onEnter: (_) => s.hover(true),
            onExit: (_) => s.hover(false),
            onHover: (e) {
              if (s.phone) return;
              final n = _norm(e.localPosition);
              s.hover(n != null);
              if (n != null) s.pointerMove(n);
            },
            child: Listener(
              behavior: HitTestBehavior.opaque,
              onPointerDown: (e) {
                _focus.requestFocus();
                final n = _norm(e.localPosition);
                if (n != null) s.pointerDown(n, e.buttons);
              },
              onPointerMove: (e) {
                final n = _norm(e.localPosition, clamp: true);
                if (n != null) s.pointerMove(n);
              },
              onPointerUp: (e) {
                final n = _norm(e.localPosition, clamp: true);
                if (n != null) s.pointerUp(n, e.buttons);
              },
              onPointerCancel: (_) => s.pointerCancel(),
              onPointerSignal: (e) {
                if (e is PointerScrollEvent) {
                  final n = _norm(e.localPosition, clamp: true);
                  if (n != null) s.scroll(n, -e.scrollDelta.dx / 60, -e.scrollDelta.dy / 60);
                }
              },
              onPointerPanZoomUpdate: (e) {
                // a pinch on a phone pinches there (fingers following the pan as well)
                if (s.canPinch && (s.pinching || (e.scale - 1).abs() > 0.03)) {
                  final c = _norm(e.localPosition + e.pan, clamp: true);
                  if (c != null) s.pinch(c, e.scale);
                  return;
                }
                final n = _norm(e.localPosition, clamp: true);
                if (n != null) s.scroll(n, e.panDelta.dx / 60, e.panDelta.dy / 60);
              },
              onPointerPanZoomEnd: (_) => s.pinchEnd(),
              child: Stack(children: [
                Positioned.fill(
                  child: phone
                      ? const DecoratedBox(
                          decoration: BoxDecoration(
                            gradient: RadialGradient(
                              radius: 1.1,
                              colors: [Color(0xFF161A26), Color(0xFF07080B)],
                            ),
                          ),
                        )
                      : const ColoredBox(color: Colors.black),
                ),
                if (phone && !_video.isEmpty)
                  Positioned.fromRect(
                    rect: _video.inflate(bezel),
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: const Color(0xFF050608),
                        borderRadius: BorderRadius.circular(_corner + bezel),
                        border: Border.all(color: const Color(0xFF2C3242), width: 1.5),
                        boxShadow: const [
                          BoxShadow(color: Color(0xA6000000), blurRadius: 40, offset: Offset(0, 18)),
                          BoxShadow(color: Color(0x1F6366F1), blurRadius: 70, spreadRadius: 4),
                        ],
                      ),
                    ),
                  ),
                if (s.textureId != null)
                  Positioned.fromRect(
                    rect: _video,
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(_corner),
                      child: Texture(textureId: s.textureId!, filterQuality: FilterQuality.medium),
                    ),
                  ),
                // the desktop's pointer, moved by the phone's own trackpad
                if (s.dex && s.padPointer != null && s.textureId != null && !_video.isEmpty)
                  Positioned(
                    left: _video.left + s.padPointer!.dx * _video.width - 1,
                    top: _video.top + s.padPointer!.dy * _video.height - 1,
                    child: const IgnorePointer(child: CustomPaint(size: Size(16, 24), painter: _PointerPainter())),
                  ),
                if (s.status != null || s.error != null)
                  if (inPhone)
                    Positioned.fromRect(rect: _video, child: _overlay(inPhone: true))
                  else
                    Positioned.fill(child: _overlay()),
                if (s.inputProblem != null && s.error == null)
                  Positioned(
                    left: Space.md,
                    right: Space.md,
                    top: Space.md,
                    child: IgnorePointer(
                      child: Center(
                        child: Container(
                          constraints: const BoxConstraints(maxWidth: 640),
                          decoration: BoxDecoration(
                            color: AppColors.overlay,
                            borderRadius: BorderRadius.circular(Radii.lg),
                          ),
                          child: Callout(icon: Icons.touch_app_outlined, tone: Tone.warning, title: s.inputProblem!),
                        ),
                      ),
                    ),
                  ),
                if (s.soundProblem != null && s.error == null && s.status == null && !widget.compact)
                  Positioned(
                    left: Space.md,
                    right: Space.md,
                    bottom: Space.md,
                    child: IgnorePointer(
                      child: Center(
                        child: Container(
                          constraints: const BoxConstraints(maxWidth: 560),
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
                          decoration: BoxDecoration(
                            color: AppColors.overlay,
                            borderRadius: BorderRadius.circular(999),
                            border: Border.all(color: AppColors.border),
                          ),
                          child: Row(mainAxisSize: MainAxisSize.min, children: [
                            const Icon(Icons.volume_mute_outlined, size: 16, color: AppColors.warningText),
                            const SizedBox(width: 8),
                            Flexible(
                              child: Text(s.soundProblem!,
                                  style: Theme.of(context).textTheme.bodySmall?.copyWith(color: AppColors.text)),
                            ),
                          ]),
                        ),
                      ),
                    ),
                  ),
                if (_drag)
                  Positioned.fill(
                    child: IgnorePointer(
                      child: Container(
                        margin: const EdgeInsets.all(Space.md),
                        decoration: BoxDecoration(
                          color: const Color(0xD90B0D12),
                          borderRadius: BorderRadius.circular(Radii.lg),
                          border: Border.all(color: AppColors.accent, width: 1.5),
                        ),
                        alignment: Alignment.center,
                        child: Column(mainAxisSize: MainAxisSize.min, children: [
                          const IconTile(Icons.file_download_done_outlined, size: 56),
                          const SizedBox(height: Space.md),
                          Text('Drop to send to ${s.peer.name}', style: Theme.of(context).textTheme.titleMedium),
                        ]),
                      ),
                    ),
                  ),
                if (widget.compact)
                  Positioned(
                    left: Space.sm,
                    top: Space.sm,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(color: AppColors.scrim, borderRadius: BorderRadius.circular(999)),
                      child: Text('${s.title}   ${s.statsLine}',
                          style: Theme.of(context)
                              .textTheme
                              .labelMedium
                              ?.copyWith(color: AppColors.text, fontFeatures: tabular)),
                    ),
                  ),
              ]),
            ),
          ),
        );
      }),
    );
  }

  /// Connecting, waiting or failed: over the whole view, or [inPhone] on the phone's own screen.
  Widget _overlay({bool inPhone = false}) {
    final t = Theme.of(context).textTheme;
    final err = s.error;
    final small = inPhone || widget.compact;
    return Container(
      alignment: Alignment.center,
      decoration: inPhone
          ? BoxDecoration(color: const Color(0xF00A0C12), borderRadius: BorderRadius.circular(_corner))
          : BoxDecoration(color: AppColors.bg.withValues(alpha: 0.92)),
      child: SingleChildScrollView(
        padding: EdgeInsets.all(inPhone ? Space.lg : Space.xl),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 440),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            IconTile(
              err != null ? Icons.link_off : platformIcon(s.peer.platform),
              tone: err != null ? Tone.danger : Tone.accent,
              size: small ? 44 : 56,
            ),
            const SizedBox(height: Space.lg),
            if (inPhone) ...[
              Text(s.peer.name, textAlign: TextAlign.center, style: t.titleSmall),
              const SizedBox(height: Space.xs),
            ],
            Text(err ?? s.status ?? '', textAlign: TextAlign.center, style: inPhone ? t.bodyMedium : t.titleMedium),
            const SizedBox(height: Space.md),
            if (err == null) SizedBox(width: small ? 110 : 160, child: const LinearProgressIndicator(minHeight: 3)),
            if (err != null) ...[
              Text('Retrying automatically…', style: t.bodySmall),
              const SizedBox(height: Space.lg),
              FilledButton.tonal(onPressed: s.retryNow, child: const Text('Retry now')),
            ],
          ]),
        ),
      ),
    );
  }

  Widget _phoneBar() {
    Widget b(IconData icon, String tip, VoidCallback onTap, {bool on = false}) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: ToolbarButton(icon: icon, tooltip: tip, onPressed: onTap, active: on),
        );
    return Container(
      width: 56,
      decoration: const BoxDecoration(
        color: AppColors.surface,
        border: Border(left: BorderSide(color: AppColors.border)),
      ),
      child: SingleChildScrollView(
        padding: const EdgeInsets.symmetric(vertical: Space.sm),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          b(Icons.arrow_back, 'Back (right click / Esc)', () => s.action('back')),
          b(Icons.circle_outlined, 'Home (middle click)', () => s.action('home')),
          b(Icons.crop_square, 'Recent apps', () => s.action('recents')),
          b(Icons.notifications_none, 'Notifications', () => s.action('notifications')),
          b(Icons.tune, 'Quick settings', () => s.action('quicksettings')),
          const ToolbarDivider(axis: Axis.vertical),
          b(Icons.volume_up_outlined, 'Volume up', () => s.action('volup')),
          b(Icons.volume_down_outlined, 'Volume down', () => s.action('voldown')),
          b(Icons.power_settings_new, 'Power button', () => s.action('power')),
          if (s.direct) ...[
            b(s.screenDark ? Icons.visibility_off_outlined : Icons.visibility_outlined,
                s.screenDark ? 'Phone screen is off (tap to turn it on)' : 'Turn the phone’s own screen off',
                s.toggleDark, on: s.screenDark),
            b(Icons.screen_rotation_alt, 'Rotate', () => s.action('rotate')),
          ],
          b(Icons.screenshot_monitor, 'Screenshot (on the phone)', () => s.action('screenshot')),
          b(Icons.notifications_active_outlined, 'Ring it: 20 s at full volume, even on silent', () => s.send('RING:on')),
          const ToolbarDivider(axis: Axis.vertical),
          b(Icons.content_paste_go, 'Send this PC’s clipboard', () => s.pushClipboard(force: true)),
          b(Icons.folder_open, 'Files', _openFiles),
          _qualityMenu(),
        ]),
      ),
    );
  }

  Widget _qualityMenu() {
    final ui = AppState.instance.ui;
    return PopupMenuButton<String>(
      tooltip: 'Picture quality',
      icon: const Icon(Icons.high_quality_outlined, size: 20, color: AppColors.text),
      onSelected: (v) async {
        final app = AppState.instance;
        switch (v) {
          case 'native':
            app.ui.phoneMaxSide = 0;
          case '1920':
            app.ui.phoneMaxSide = 1920;
          case '1280':
            app.ui.phoneMaxSide = 1280;
          case '60':
            app.ui.fps = 60;
          case '90':
            app.ui.fps = 90;
          case '120':
            app.ui.fps = 120;
        }
        await app.saveUi();
        await s.setQuality({'max_height': s._maxSide, 'fps': app.ui.fps, 'bitrate_mbps': app.ui.bitrateMbps});
      },
      itemBuilder: (_) => [
        CheckedPopupMenuItem(
            value: 'native', checked: ui.phoneMaxSide == 0, child: const Text('Sharpest (as big as the window)')),
        CheckedPopupMenuItem(value: '1920', checked: ui.phoneMaxSide == 1920, child: const Text('1920 px')),
        CheckedPopupMenuItem(value: '1280', checked: ui.phoneMaxSide == 1280, child: const Text('1280 px (lighter)')),
        const PopupMenuDivider(),
        CheckedPopupMenuItem(value: '60', checked: ui.fps == 60, child: const Text('60 fps')),
        CheckedPopupMenuItem(value: '90', checked: ui.fps == 90, child: const Text('90 fps')),
        CheckedPopupMenuItem(value: '120', checked: ui.fps == 120, child: const Text('120 fps')),
      ],
    );
  }
}
