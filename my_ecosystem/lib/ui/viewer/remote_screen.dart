import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';

import '../../app_state.dart';
import '../../core/constants.dart';
import '../../platform/android_bridge.dart';
import '../components.dart';
import '../files_screen.dart';
import '../theme.dart';
import '../widgets.dart';
import 'channels.dart';
import 'cursor.dart';
import 'keyboard.dart';
import 'phone_hints.dart';
import 'sound.dart';
import 'touch_controller.dart';

Rect fitContain(Size viewport, Size video) {
  if (video.isEmpty || viewport.isEmpty) return Offset.zero & viewport;
  final s = math.min(viewport.width / video.width, viewport.height / video.height);
  final w = video.width * s, h = video.height * s;
  return Rect.fromLTWH((viewport.width - w) / 2, (viewport.height - h) / 2, w, h);
}

/// See and control another device (a PC, or a phone that shares its screen).
class RemoteScreen extends StatefulWidget {
  const RemoteScreen({super.key, required this.peer});
  final PeerView peer;

  @override
  State<RemoteScreen> createState() => _RemoteScreenState();
}

class _RemoteScreenState extends State<RemoteScreen>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver
    implements TouchActions {
  AppState get app => AppState.instance;
  UiSettings get s => app.ui;
  bool get pcHost => !widget.peer.isPhone;

  late ProxyTarget _target;
  ViewerChannel? _ctl;
  ViewerChannel? _cur;
  ViewerChannel? _jpeg;
  H264Decoder? _h264;
  final List<StreamSubscription<dynamic>> _subs = [];
  Timer? _ping;
  Timer? _retry;
  final Stopwatch _clock = Stopwatch()..start();
  bool _closing = false;
  // Bumped by each connect and each teardown: a _connect() overtaken (the screen closed, the
  // link lost) stops at its next step instead of opening streams nobody closes.
  int _gen = 0;
  int _videoGen = 0; // the same for _startVideo(), bumped by _stopVideo()
  int _attempt = 0;

  // video
  String _codec = '';
  int? _textureId;
  final ValueNotifier<ui.Image?> _jpegImage = ValueNotifier(null);
  bool _decoding = false;
  Uint8List? _pendingJpeg;
  int _jpegReceived = 0; // acknowledged to the host: it keeps only what the link carries in flight
  Size _videoSize = const Size(1920, 1080);
  bool _gotVideo = false;
  int _blankSeconds = 0; // H.264 frames arriving without a picture (see _onH264Event)
  String? _videoNote; // e.g. waiting for consent on the phone
  int _screenW = 1920, _screenH = 1080;

  // cursor + view
  final CursorModel _cursor = CursorModel();
  final ValueNotifier<Matrix4> _view = ValueNotifier(Matrix4.identity());
  double _zoom = 1;
  Offset _pan = Offset.zero;
  Size _viewport = Size.zero;
  Rect _videoRect = Rect.zero;
  late final TouchController _touch = TouchController(this);
  Offset _lastPointer = Offset.zero;
  late final Ticker _follow = createTicker(_followTick); // zoomed view gliding after the cursor
  Duration _followLast = Duration.zero;
  int _followUntilUs = 0;
  Offset? _pendingPointer; // newest position not sent yet (sends are paced)
  int _pointerSentUs = -1 << 40;
  Timer? _pointerTimer;

  // status
  String? _status = 'Connecting…';
  bool _failed = false;
  double _fps = 0, _kbps = 0, _rttMs = 0;
  int _videoRttMs = -1, _baseMs = -1, _rateKbps = 0, _skipped = 0; // the host's flow-control view
  String _encoder = '', _decoder = '', _route = '';
  int _jpegFrames = 0, _jpegBytes = 0;
  DateTime _jpegStatT = DateTime.now();
  bool _toolbarOpen = true;

  // keyboards
  bool _pcKeyboard = false;
  static const _sentinel = '​​';
  final TextEditingController _kb = TextEditingController(text: _sentinel);
  final FocusNode _kbFocus = FocusNode();
  String _kbLast = _sentinel;
  String? _lastClip;

  // what the device says about itself (a phone: its input, direct access, sound)
  PhoneAbout _about = const PhoneAbout();
  String? _inputHint;

  // its sound, played on this phone
  late final DeviceSound _sound = DeviceSound(widget.peer)..addListener(_soundChanged);
  String? _soundNote;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _touch.mode = (s.touchMode == 'direct' || !pcHost) ? TouchMode.direct : TouchMode.trackpad;
    _touch.passthrough = !pcHost;
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.immersiveSticky);
    if (pcHost) {
      SystemChrome.setPreferredOrientations([DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]);
    }
    if (s.keepScreenOn) AndroidBridge.keepScreenOn(true);
    AndroidBridge.viewing(true);
    _kbFocus.addListener(() => setState(() {}));
    _connect();
  }

  @override
  void dispose() {
    _closing = true;
    WidgetsBinding.instance.removeObserver(this);
    _retry?.cancel();
    _pointerTimer?.cancel();
    _touchTimer?.cancel();
    _closeAll();
    _sound.dispose();
    _claimSound(false);
    _follow.dispose();
    _touch.dispose();
    _cursor.dispose();
    _jpegImage.value?.dispose();
    _jpegImage.dispose();
    _view.dispose();
    _kb.dispose();
    _kbFocus.dispose();
    AndroidBridge.keepScreenOn(false);
    AndroidBridge.viewing(false);
    SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);
    SystemChrome.setPreferredOrientations([]);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _pushClipboard();
      if (_failed) _connect();
    }
  }

  // ---------------------------------------------------------- connection --

  Future<void> _connect() async {
    _retry?.cancel();
    if (_closing) return;
    final gen = ++_gen;
    bool stale() => _closing || gen != _gen;
    setState(() {
      _status = _attempt == 0 ? 'Connecting to ${widget.peer.name}…' : 'Reconnecting to ${widget.peer.name}…';
      _failed = false;
    });
    try {
      await app.prepare(widget.peer.id);
      if (stale()) return;
      _target = ProxyTarget(
        port: app.proxyPort,
        token: app.proxyToken,
        device: widget.peer.id,
        route: app.routeFor(widget.peer.id),
      );
      final ctl = await ViewerChannel.open(_target, Ch.control, {'clip': true});
      if (stale()) return ctl.close();
      _ctl = ctl;
      _route = ctl.info['route'] as String? ?? '';
      _screenW = (ctl.info['screen_w'] as num?)?.toInt() ?? _screenW;
      _screenH = (ctl.info['screen_h'] as num?)?.toInt() ?? _screenH;
      _cursor.epsilon = 2.5 / math.max(1, math.min(_screenW, _screenH));
      _noteAbout(ctl.info);
      _subs.add(lines(ctl.stream).listen(_onControlLine,
          onDone: () => _lost('Connection closed'), onError: (Object e) => _lost('Connection lost')));
      if (pcHost) {
        // The pointer is drawn here; the PC's reports only matter for moves we didn't make.
        final cur = await ViewerChannel.open(_target, Ch.cursor, {'hz': _route == 'remote' ? 20 : 240});
        if (stale()) return cur.close();
        _cur = cur;
        final parser = PacketParser(_onCursorPacket);
        _subs.add(cur.stream.listen(parser.add, onError: (_) {}));
      }
      await _startVideo(s.codec);
      if (stale()) return;
      _ping?.cancel();
      _ping = Timer.periodic(const Duration(seconds: 1), (_) {
        _send('PING:${_clock.elapsedMicroseconds}');
        _updateJpegStats();
      });
      _attempt = 0;
      _pushClipboard();
      if (mounted) setState(() => _status = null);
    } on ChannelError catch (e) {
      if (stale()) return;
      final permanent = e.permanent;
      _lost(e.friendly, retry: !permanent);
    } on TimeoutException {
      if (!stale()) _lost('${widget.peer.name} didn’t answer in time.');
    } on SocketException {
      if (!stale()) _lost('The connection to ${widget.peer.name} failed.');
    } catch (e) {
      if (!stale()) _lost(e.toString().replaceFirst('Exception: ', ''));
    }
  }

  Future<void> _startVideo(String codec) async {
    final gen = ++_videoGen;
    bool stale() => _closing || gen != _videoGen;
    _gotVideo = false;
    _videoNote = null;
    final opts = {
      ...s.videoOptions(),
      if (!pcHost) 'max_height': s.phoneMaxSide,
      // over the internet, start modestly and let the host climb to what the link carries
      if (_route == 'remote') ...{'remote': true, 'start_mbps': 3},
    };
    _blankSeconds = 0;
    if (codec == 'h264' && Platform.isAndroid) {
      final dec = H264Decoder();
      _h264 = dec;
      final id = await dec.start(_target, opts, _onH264Event);
      // Stopped or restarted meanwhile: that already stopped this decoder (stops and starts
      // reach the one native receiver in order), and stopping it again could stop the next one.
      if (stale()) return;
      if (mounted) {
        setState(() {
          _codec = 'h264';
          _textureId = id;
        });
      }
    } else {
      // 'ack_jpeg': this viewer acknowledges JPEG frames as well, so the host can keep
      // them from piling up on a slow link (older viewers only acknowledged H.264).
      final ch = await ViewerChannel.open(_target, Ch.video, {...opts, 'codec': 'jpeg', 'ack_jpeg': true});
      if (stale()) return ch.close();
      _jpegReceived = 0;
      _jpeg = ch;
      _applyVideoInfo(ch.info);
      final parser = PacketParser(_onJpegPacket);
      _subs.add(ch.stream.listen(parser.add,
          onDone: () => _lost('Video stream closed'), onError: (Object e) => _lost('Video lost')));
      if (mounted) setState(() => _codec = 'jpeg');
    }
  }

  Future<void> _stopVideo() async {
    _videoGen++;
    final h = _h264;
    _h264 = null;
    _textureId = null;
    await h?.stop();
    _jpeg?.close();
    _jpeg = null;
  }

  /// For this session only: the next one tries H.264 again. (A choice saved from one bad
  /// moment - once, a link too slow to bring a frame in seconds - kept every later
  /// session, Local ones too, on JPEG: blurrier and far fewer frames per second.)
  Future<void> _fallbackToJpeg(String why, {bool phone = false}) async {
    await _stopVideo();
    if (!mounted) return;
    _snack(phone
        ? '$why – using compatibility mode for now (More → Picture to keep it)'
        : '$why – using compatibility (JPEG) mode');
    try {
      await _startVideo('jpeg');
    } catch (e) {
      _lost('Video failed: $e');
    }
  }

  void _closeAll() {
    _gen++;
    _ping?.cancel();
    for (final x in _subs) {
      x.cancel();
    }
    _subs.clear();
    _ctl?.close();
    _cur?.close();
    _ctl = null;
    _cur = null;
    _stopVideo();
  }

  void _lost(String message, {bool retry = true}) {
    if (_closing || !mounted || _failed) return;
    _closeAll();
    _attempt++;
    setState(() {
      _status = message;
      _failed = true;
    });
    if (retry && _attempt <= 40) {
      _retry = Timer(Duration(milliseconds: math.min(5000, 600 * _attempt)), _connect);
    }
  }

  /// Anything but a pointer move: the pending move goes first, so clicks land where the pointer is.
  void _send(String cmd) {
    _flushPointer();
    _flushTouches();
    _ctl?.send(cmd);
  }

  void _onControlLine(String line) {
    if (line.startsWith('PONG:')) {
      final sent = int.tryParse(line.substring(5));
      if (sent != null) {
        _rttMs = (_clock.elapsedMicroseconds - sent) / 1000;
        _cursor.rttMs = _rttMs;
        if (s.showStats && mounted) setState(() {});
      }
    } else if (line.startsWith('CLIP:')) {
      try {
        final text = utf8.decode(base64Decode(line.substring(5)));
        _lastClip = text;
        Clipboard.setData(ClipboardData(text: text));
      } catch (_) {}
    } else if (line.startsWith('INFO ')) {
      try {
        final j = jsonDecode(line.substring(5)) as Map<String, dynamic>;
        _screenW = (j['screen_w'] as num?)?.toInt() ?? _screenW;
        _screenH = (j['screen_h'] as num?)?.toInt() ?? _screenH;
        _noteAbout(j);
      } catch (_) {}
    }
  }

  /// Takes in what the device says about itself; says why touches won't reach it, when they don't.
  void _noteAbout(Map<String, dynamic> j) {
    _about = _about.merge(j);
    final hint = pcHost ? null : inputHint(_about, widget.peer.name, viewerIsPc: false);
    if (hint == _inputHint) return;
    _inputHint = hint;
    if (hint != null && mounted) _snack(hint, long: true);
  }

  // --------------------------------------------------------------- sound --

  void _startSound() {
    if (s.sound && !_closing && !_sound.playing) {
      _claimSound(true);
      unawaited(_sound.start());
    }
  }

  // while this screen plays the device's sound, a "Listen" of it (its card) waits
  bool _soundClaimed = false;
  void _claimSound(bool on) {
    if (_soundClaimed == on) return;
    _soundClaimed = on;
    if (on) {
      Listening.instance.claim(widget.peer.id);
    } else {
      Listening.instance.release(widget.peer.id);
    }
  }

  Future<void> _toggleSound() async {
    s.sound = !s.sound;
    if (s.sound) {
      _soundNote = null;
      _claimSound(true);
      unawaited(_sound.start());
    } else {
      unawaited(_sound.stop());
      _claimSound(false);
    }
    _snack(s.sound ? 'Playing ${widget.peer.name}’s sound' : 'Sound off');
    setState(() {});
    await app.saveUi();
  }

  void _soundChanged() {
    if (!mounted) return;
    // each problem is said once (not at every retry), and again once the sound worked in between
    final note = _sound.wanted ? _sound.problem : null;
    if (_sound.playing) _soundNote = null;
    if (note != null && note != _soundNote) {
      _soundNote = note;
      _snack(note, long: true);
    }
    setState(() {});
  }

  /// Phone clipboard -> device (so Ctrl+V there pastes what you copied here).
  Future<void> _pushClipboard({bool force = false}) async {
    try {
      final d = await Clipboard.getData(Clipboard.kTextPlain);
      final t = d?.text;
      if (t == null || t.isEmpty || (!force && t == _lastClip)) return;
      _lastClip = t;
      _send('CLIP:${base64Encode(utf8.encode(t))}');
      if (force) _snack('Clipboard sent to ${widget.peer.name}');
    } catch (_) {}
  }

  // --------------------------------------------------------------- video --

  void _applyVideoInfo(Map<String, dynamic> info) {
    if (!pcHost && info.containsKey('direct_state')) _about = _about.merge(info);
    final w = (info['width'] as num?)?.toDouble();
    final h = (info['height'] as num?)?.toDouble();
    if (w != null && h != null && w > 0 && h > 0 && mounted) setState(() => _videoSize = Size(w, h));
    final enc = info['encoder'];
    if (enc is String && enc.isNotEmpty) _encoder = enc;
    final stats = info['stats'];
    if (stats is Map) {
      _videoRttMs = (stats['rtt_ms'] as num?)?.toInt() ?? -1;
      _baseMs = (stats['base_ms'] as num?)?.toInt() ?? -1;
      _rateKbps = (stats['bitrate_kbps'] as num?)?.toInt() ?? 0;
      _skipped = (stats['skipped'] as num?)?.toInt() ?? 0;
      final picture = stats['picture']; // JPEG: the size and quality the link allows right now
      if (picture is String) _encoder = 'jpeg $picture';
      if (s.showStats && mounted) setState(() {});
      return;
    }
    final st = info['status'];
    if (st is String && !_gotVideo) {
      setState(() => _videoNote = switch (st) {
            'waiting_consent' || 'waiting_tap' => consentHint(st, _about, widget.peer.name, viewerIsPc: false),
            'starting' => 'Starting ${widget.peer.name}’s screen…',
            'denied' => 'Screen sharing was declined on ${widget.peer.name}',
            'no_projection' => 'Screen sharing isn’t available on ${widget.peer.name}',
            'no_frames' => 'Switching to another capture method…',
            _ => null,
          });
    }
  }

  void _onH264Event(Map<String, dynamic> e) {
    switch (e['event']) {
      case 'hello':
        final info = jsonDecode(e['info'] as String) as Map<String, dynamic>;
        _applyVideoInfo(info);
        if (info['codec'] != null && info['codec'] != 'h264') _fallbackToJpeg('That device has no H.264 encoder');
      case 'config':
        _applyVideoInfo(e.cast<String, dynamic>());
      case 'decoder':
        _decoder = '${e['name']}${e['low_latency'] == true ? ' (low-latency)' : ''}';
      case 'stats':
        _fps = (e['fps'] as num).toDouble();
        _kbps = (e['kbps'] as num).toDouble();
        // Frames keep arriving but none is shown: this phone's decoder can't do it. A
        // trickle isn't that - a decoder may hold its first few frames, and on a link
        // that brings one every few seconds that alone takes longer than this wait.
        final rx = ((e['rx_fps'] as num?) ?? 0).toDouble();
        if (_gotVideo || _fps > 0 || rx < 5) _blankSeconds = 0;
        if (!_gotVideo && _fps <= 0 && rx >= 5 && ++_blankSeconds >= 6) {
          _fallbackToJpeg('This phone couldn’t show the H.264 picture', phone: true);
          return;
        }
        final first = !_gotVideo && _fps > 0;
        if (_fps > 0) {
          _gotVideo = true;
          _videoNote = null;
        }
        if (first) _startSound();
        if ((first || s.showStats) && mounted) setState(() {});
      case 'error':
        final msg = e['message']?.toString() ?? 'error';
        if (msg.startsWith('ERR')) {
          _lost(ChannelError(msg).friendly, retry: !ChannelError(msg).permanent);
        } else if (!_gotVideo && msg.startsWith('decoder')) {
          _fallbackToJpeg('Hardware decoding failed', phone: true);
        } else {
          _lost('Video connection lost');
        }
      case 'closed':
        _lost('Video stream closed');
    }
  }

  void _onJpegPacket(int type, Uint8List payload) {
    if (type == PacketType.config) {
      _applyVideoInfo(jsonDecode(utf8.decode(payload)) as Map<String, dynamic>);
      return;
    }
    if (type != PacketType.jpeg) return;
    _jpeg?.send('ACK ${++_jpegReceived}'); // on arrival: the host measures the link, not our decoder
    _jpegFrames++;
    _jpegBytes += payload.length;
    if (_decoding) {
      _pendingJpeg = payload;
      return;
    }
    _decodeJpeg(payload);
  }

  Future<void> _decodeJpeg(Uint8List bytes) async {
    _decoding = true;
    try {
      final codec = await ui.instantiateImageCodec(bytes);
      final frame = await codec.getNextFrame();
      codec.dispose();
      if (!mounted) {
        frame.image.dispose();
        return;
      }
      final old = _jpegImage.value;
      _jpegImage.value = frame.image;
      if (!_gotVideo) {
        setState(() => _gotVideo = true);
        _startSound();
      }
      if (old != null) SchedulerBinding.instance.addPostFrameCallback((_) => old.dispose());
    } catch (_) {
    } finally {
      _decoding = false;
    }
    final next = _pendingJpeg;
    _pendingJpeg = null;
    if (next != null && mounted) _decodeJpeg(next);
  }

  void _updateJpegStats() {
    if (_codec != 'jpeg') return;
    final now = DateTime.now();
    final secs = now.difference(_jpegStatT).inMilliseconds / 1000;
    if (secs <= 0) return;
    _fps = _jpegFrames / secs;
    _kbps = _jpegBytes * 8 / 1000 / secs;
    _jpegFrames = 0;
    _jpegBytes = 0;
    _jpegStatT = now;
  }

  /// Applies new quality settings to the running stream (no reconnect).
  Future<void> _applyQuality({bool codecChanged = false}) async {
    await app.saveUi();
    if (codecChanged) {
      await _stopVideo();
      try {
        await _startVideo(s.codec);
      } catch (e) {
        _lost('Video failed: $e');
      }
      return;
    }
    final line = 'SET ${jsonEncode(s.videoOptions())}';
    if (_h264 != null) {
      await _h264!.send(line);
    } else {
      _jpeg?.send(line);
    }
  }

  // -------------------------------------------------------------- cursor --

  void _onCursorPacket(int type, Uint8List p) {
    final bd = ByteData.sublistView(p);
    switch (type) {
      case PacketType.cursorPos:
        _cursor.server(Offset(bd.getFloat32(0), bd.getFloat32(4)));
        _keepCursorInView();
      case PacketType.cursorShape:
        _cursor.addShape(
          bd.getUint32(0),
          Offset(bd.getUint16(4).toDouble(), bd.getUint16(6).toDouble()),
          Uint8List.sublistView(p, 8),
        );
      case PacketType.cursorCached:
        _cursor.useShape(bd.getUint32(0));
      case PacketType.cursorHidden:
        _cursor.hide();
    }
  }

  // ---------------------------------------------------------------- view --

  void _setView(double zoom, Offset pan) {
    zoom = zoom.clamp(1.0, 5.0);
    final minX = _viewport.width - _viewport.width * zoom;
    final minY = _viewport.height - _viewport.height * zoom;
    pan = Offset(pan.dx.clamp(minX, 0.0), pan.dy.clamp(minY, 0.0));
    if (zoom == _zoom && pan == _pan) return;
    final wasZoomed = _zoom > 1.001;
    _zoom = zoom;
    _pan = pan;
    _view.value = Matrix4.diagonal3Values(zoom, zoom, 1)..setTranslationRaw(pan.dx, pan.dy, 0);
    if (wasZoomed != (_zoom > 1.001)) setState(() {});
  }

  /// The cursor's position on screen (viewport coordinates, zoom applied).
  Offset _cursorOnScreen() {
    final n = _cursor.pos;
    final content = Offset(_videoRect.left + n.dx * _videoRect.width, _videoRect.top + n.dy * _videoRect.height);
    return _pan + content * _zoom;
  }

  /// Zoomed in trackpad mode, the picture glides under the cursor so the
  /// cursor works its way to the middle of the screen while it moves (like
  /// Chrome Remote Desktop) - never a jump - and stops at the remote screen's
  /// edges. Settles shortly after the finger stops.
  void _followCursor() {
    if (_zoom <= 1.001 || _touch.mode != TouchMode.trackpad || _viewport.isEmpty) return;
    _followUntilUs = _clock.elapsedMicroseconds + 450000;
    if (!_follow.isActive) {
      _followLast = Duration.zero;
      _follow.start();
    }
  }

  void _followTick(Duration elapsed) {
    final dt = _followLast == Duration.zero ? 1 / 60 : (elapsed - _followLast).inMicroseconds / 1e6;
    _followLast = elapsed;
    if (_zoom <= 1.001 || _viewport.isEmpty) {
      _follow.stop();
      return;
    }
    final center = Offset(_viewport.width / 2, _viewport.height / 2);
    final off = center - _cursorOnScreen();
    // Exponential approach (time constant ~0.16 s): far from the middle it
    // catches up quickly, close to it gently; frame-rate independent.
    final k = 1 - math.exp(-dt.clamp(0.0, 0.05) / 0.16);
    final before = _pan;
    _setView(_zoom, _pan + off * k);
    final stuck = (_pan - before).distance < 0.05; // centred, or at an edge
    if (stuck && _clock.elapsedMicroseconds > _followUntilUs) _follow.stop();
  }

  /// The PC moved its pointer on its own: if it left the zoomed view, bring it back in.
  void _keepCursorInView() {
    if (_zoom <= 1.001 || _touch.mode != TouchMode.trackpad || _viewport.isEmpty || _touch.isActive) return;
    final screen = _cursorOnScreen();
    final mx = _viewport.width * 0.18, my = _viewport.height * 0.18;
    var dx = 0.0, dy = 0.0;
    if (screen.dx < mx) dx = mx - screen.dx;
    if (screen.dx > _viewport.width - mx) dx = (_viewport.width - mx) - screen.dx;
    if (screen.dy < my) dy = my - screen.dy;
    if (screen.dy > _viewport.height - my) dy = (_viewport.height - my) - screen.dy;
    if (dx != 0 || dy != 0) _setView(_zoom, _pan + Offset(dx, dy));
  }

  Offset _localToNorm(Offset local) {
    final content = (local - _pan) / _zoom;
    return Offset(
      ((content.dx - _videoRect.left) / _videoRect.width).clamp(0.0, 1.0),
      ((content.dy - _videoRect.top) / _videoRect.height).clamp(0.0, 1.0),
    );
  }

  // ------------------------------------------------------- touch actions --

  @override
  void move(double dx, double dy) {
    final speed = math.sqrt(dx * dx + dy * dy);
    final accel = s.pointerAccel ? 1 + ((speed - 2) / 10).clamp(0.0, 1.5) : 1.0;
    // finger px -> PC px; scaled so the feel doesn't depend on the PC resolution
    final gain = s.pointerSpeed * accel * (_screenW / 1920).clamp(0.6, 2.5);
    final p = _cursor.moveBy(Offset(dx * gain / _screenW, dy * gain / _screenH));
    _sendPointer(p);
    _followCursor();
  }

  /// Absolute, so a lost or late message can't put the PC's pointer anywhere
  /// but where ours is. Paced (only the newest position matters): fewer, fuller
  /// messages over the internet, and nothing queues up behind a slow link.
  void _sendPointer(Offset n) {
    _pendingPointer = n;
    final interval = _route == 'remote' ? 16000 : 4000; // µs
    final wait = _pointerSentUs + interval - _clock.elapsedMicroseconds;
    if (wait <= 0) {
      _flushPointer();
    } else {
      _pointerTimer ??= Timer(Duration(microseconds: wait), _flushPointer);
    }
  }

  void _flushPointer() {
    _pointerTimer?.cancel();
    _pointerTimer = null;
    final n = _pendingPointer;
    if (n == null) return;
    _pendingPointer = null;
    _pointerSentUs = _clock.elapsedMicroseconds;
    _ctl?.send('MOVETO:${n.dx.toStringAsFixed(5)},${n.dy.toStringAsFixed(5)}');
  }

  @override
  void moveTo(Offset local) {
    _sendPointer(_cursor.moveTo(_localToNorm(local)));
  }

  @override
  void click(String button) {
    if (!pcHost) {
      if (button == 'right') _send('ACTION:back');
      return;
    }
    _send('CLICK:${button.toUpperCase()}');
  }

  @override
  void button(String button, bool down) => _send('${down ? 'DOWN' : 'UP'}:${button.toUpperCase()}');

  @override
  void scroll(double dx, double dy) {
    const pxPerNotch = 40.0;
    final sign = s.naturalScroll ? 1.0 : -1.0;
    final v = sign * dy / pxPerNotch * s.scrollSpeed;
    final h = -sign * dx / pxPerNotch * s.scrollSpeed;
    final at = pcHost ? '' : () {
      final n = _localToNorm(_lastPointer);
      return ',${n.dx.toStringAsFixed(4)},${n.dy.toStringAsFixed(4)}';
    }();
    if (v.abs() > 0.001) _send('SCROLL:${v.toStringAsFixed(3)}$at');
    if (h.abs() > 0.001) _send('HSCROLL:${h.toStringAsFixed(3)}$at');
  }

  @override
  void zoom(double factor, Offset focal) {
    _follow.stop(); // the fingers drive the view now
    final newZoom = (_zoom * factor).clamp(1.0, 5.0);
    final pan = focal - (focal - _pan) * (newZoom / _zoom);
    _setView(newZoom, pan);
  }

  @override
  void panView(Offset delta) {
    _follow.stop();
    _setView(_zoom, _pan + delta);
  }

  @override
  void feedback() {
    if (s.haptics) HapticFeedback.mediumImpact();
  }

  @override
  void touch(String action, Offset local, [int finger = 0]) {
    final n = _localToNorm(local);
    final line = 'TOUCH:$action,$finger,${n.dx.toStringAsFixed(5)},${n.dy.toStringAsFixed(5)}';
    if (action != 'move') {
      _send(line); // after the moves still waiting, so the phone sees them in order
      return;
    }
    // Moves are paced like the pointer: per finger, only the newest position matters.
    _pendingTouch[finger] = line;
    final interval = _route == 'remote' ? 16000 : 4000; // µs
    final wait = _touchSentUs + interval - _clock.elapsedMicroseconds;
    if (wait <= 0) {
      _flushTouches();
    } else {
      _touchTimer ??= Timer(Duration(microseconds: wait), _flushTouches);
    }
  }

  final Map<int, String> _pendingTouch = {}; // finger -> newest move not sent yet
  Timer? _touchTimer;
  int _touchSentUs = -1 << 40;

  void _flushTouches() {
    _touchTimer?.cancel();
    _touchTimer = null;
    if (_pendingTouch.isEmpty) return;
    _touchSentUs = _clock.elapsedMicroseconds;
    for (final line in _pendingTouch.values) {
      _ctl?.send(line);
    }
    _pendingTouch.clear();
  }

  // ------------------------------------------------------------ keyboard --

  void _onPcKey(String key, bool down) {
    if (pcHost) {
      _send('${down ? 'KEYDOWN' : 'KEYUP'}:$key');
      return;
    }
    if (!down) return;
    if (key.length == 1) {
      _send('TYPE:$key');
    } else if (key == 'space') {
      _send('TYPE: ');
    } else {
      _send('KEY:$key');
    }
  }

  void _toggleTextKeyboard() {
    if (_kbFocus.hasFocus) {
      _kbFocus.unfocus();
    } else {
      setState(() => _pcKeyboard = false);
      _kbFocus.requestFocus();
      SystemChannels.textInput.invokeMethod('TextInput.show');
    }
  }

  /// Diffs the hidden text field to turn IME edits (including autocorrect
  /// rewrites) into backspaces + typed text.
  void _onKbChanged(String text) {
    var p = 0;
    while (p < _kbLast.length && p < text.length && _kbLast.codeUnitAt(p) == text.codeUnitAt(p)) {
      p++;
    }
    final deletes = _kbLast.length - p;
    final inserted = text.substring(p);
    for (var i = 0; i < deletes; i++) {
      _send('KEY:backspace');
    }
    if (inserted.isNotEmpty) {
      final parts = inserted.replaceAll('\r', '').split('\n');
      for (var i = 0; i < parts.length; i++) {
        if (parts[i].isNotEmpty) _send('TYPE:${parts[i]}');
        if (i < parts.length - 1) _send('KEY:enter');
      }
    }
    _kbLast = text;
    final composing = _kb.value.composing;
    if (!text.startsWith(_sentinel) || (text.length > 48 && !composing.isValid)) {
      _kbLast = _sentinel;
      _kb.value = const TextEditingValue(text: _sentinel, selection: TextSelection.collapsed(offset: _sentinel.length));
    }
  }

  void _snack(String msg, {bool long = false}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg), duration: Duration(seconds: long ? 6 : 2)));
  }

  // ---------------------------------------------------------------- build --

  @override
  Widget build(BuildContext context) {
    final insets = MediaQuery.of(context).viewInsets.bottom;
    final kbHeight = math.min(300.0, MediaQuery.of(context).size.height * 0.48);
    return PopScope(
      canPop: true,
      child: Scaffold(
        backgroundColor: Colors.black,
        resizeToAvoidBottomInset: false,
        body: Stack(
          children: [
            Positioned.fill(
              bottom: _pcKeyboard ? kbHeight : 0,
              child: _buildSurface(),
            ),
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
            if (s.showStats && _status == null) Positioned(left: 10, top: 10, child: SafeArea(child: _buildStats())),
            Positioned(right: 10, top: 10, child: SafeArea(child: _buildToolbar())),
            if (!pcHost && _status == null && !_pcKeyboard && !_kbFocus.hasFocus)
              Positioned(left: 0, right: 0, bottom: 12, child: SafeArea(child: Center(child: _phoneNav()))),
            if (_kbFocus.hasFocus) Positioned(left: 0, right: 0, bottom: insets, child: _buildKeyBar()),
            if (_pcKeyboard)
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: SafeArea(
                  top: false,
                  child: PcKeyboard(onKey: _onPcKey, haptics: s.haptics, height: kbHeight),
                ),
              ),
            if (_status == null && !_gotVideo)
              Positioned.fill(
                child: IgnorePointer(
                  child: Center(
                    child: Container(
                      constraints: const BoxConstraints(maxWidth: 360),
                      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
                      decoration: BoxDecoration(
                        color: AppColors.scrim,
                        borderRadius: BorderRadius.circular(Radii.lg),
                        border: Border.all(color: AppColors.border),
                      ),
                      child: Column(mainAxisSize: MainAxisSize.min, children: [
                        const SizedBox(width: 26, height: 26, child: CircularProgressIndicator(strokeWidth: 2.5)),
                        const SizedBox(height: 12),
                        Text(_videoNote ?? 'Waiting for the picture…', textAlign: TextAlign.center),
                      ]),
                    ),
                  ),
                ),
              ),
            if (_status != null) Positioned.fill(child: _buildStatus()),
          ],
        ),
      ),
    );
  }

  Widget _buildSurface() {
    return LayoutBuilder(builder: (context, constraints) {
      final viewport = constraints.biggest;
      if (viewport != _viewport) {
        _viewport = viewport;
        WidgetsBinding.instance.addPostFrameCallback((_) => _setView(_zoom, _pan));
      }
      _videoRect = fitContain(viewport, _videoSize);
      final Widget video;
      if (_codec == 'h264' && _textureId != null) {
        video = Texture(textureId: _textureId!, filterQuality: FilterQuality.medium);
      } else if (_codec == 'jpeg') {
        video = ValueListenableBuilder<ui.Image?>(
          valueListenable: _jpegImage,
          builder: (_, img, _) =>
              img == null ? const SizedBox() : RawImage(image: img, fit: BoxFit.fill, filterQuality: FilterQuality.medium),
        );
      } else {
        video = const SizedBox();
      }
      return Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: (e) {
          _lastPointer = e.localPosition;
          _touch.down(e.pointer, e.localPosition, e.timeStamp);
        },
        onPointerMove: (e) {
          _lastPointer = e.localPosition;
          _touch.move(e.pointer, e.localPosition, e.timeStamp);
        },
        onPointerUp: (e) => _touch.up(e.pointer, e.localPosition, e.timeStamp),
        onPointerCancel: (e) => _touch.cancel(e.pointer, e.timeStamp),
        child: ClipRect(
          child: ValueListenableBuilder<Matrix4>(
            valueListenable: _view,
            builder: (_, m, child) => Transform(transform: m, child: child),
            child: Stack(
              children: [
                Positioned.fromRect(rect: _videoRect, child: RepaintBoundary(child: video)),
                if (pcHost)
                  Positioned.fill(
                    child: RepaintBoundary(child: CustomPaint(painter: CursorPainter(_cursor, _videoRect, _videoSize))),
                  ),
              ],
            ),
          ),
        ),
      );
    });
  }

  String get _routeLabel => NetRoute.values.where((r) => r.name == _route).map((r) => r.title).firstOrNull ?? 'Connected';

  Widget _buildStats() {
    final t = Theme.of(context).textTheme;
    final codec = _codec == 'h264' ? 'H.264' : 'JPEG';
    final lat = _videoRttMs >= 0 ? _videoRttMs : _rttMs.round();
    final tone = lat <= 0 ? Tone.neutral : (lat < 120 ? Tone.success : (lat < 250 ? Tone.warning : Tone.danger));
    final style = t.bodySmall?.copyWith(color: AppColors.text, fontSize: 11.5, height: 1.45, fontFeatures: tabular);
    final faint = style?.copyWith(color: AppColors.textMuted);
    return IgnorePointer(
      child: Container(
        padding: const EdgeInsets.fromLTRB(10, 7, 12, 8),
        decoration: BoxDecoration(
          color: AppColors.scrim,
          borderRadius: BorderRadius.circular(Radii.md),
          border: Border.all(color: AppColors.border),
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
          Row(mainAxisSize: MainAxisSize.min, children: [
            StatusDot(tone, size: 7),
            const SizedBox(width: 6),
            Text('${lat <= 0 ? '–' : lat} ms', style: style?.copyWith(fontWeight: FontWeight.w700)),
            Text('  ·  ${_fps.toStringAsFixed(0)} fps  ·  ${(_kbps / 1000).toStringAsFixed(1)} Mbps  ·  $_routeLabel',
                style: style),
          ]),
          Text(
              '$codec ${_videoSize.width.toInt()}×${_videoSize.height.toInt()} · sending '
              '${(_rateKbps / 1000).toStringAsFixed(1)} Mbps${_skipped > 0 ? ' · $_skipped% held back' : ''}',
              style: faint),
          Text(
              'input ${_rttMs.toStringAsFixed(0)} ms · video ${_videoRttMs < 0 ? '–' : '$_videoRttMs ms'}'
              '${_baseMs < 0 ? '' : ' (base $_baseMs)'}',
              style: faint),
          if (_route == 'remote') Text(app.remote?.pathOf(widget.peer.id) ?? 'finding the network path…', style: faint),
          if (_encoder.isNotEmpty || _decoder.isNotEmpty)
            Text('${_encoder.isEmpty ? '' : 'enc $_encoder  '}${_decoder.isEmpty ? '' : 'dec $_decoder'}', style: faint),
        ]),
      ),
    );
  }

  Widget _buildToolbar() {
    final trackpad = _touch.mode == TouchMode.trackpad;
    return FloatingToolbar(children: [
      if (_toolbarOpen) ...[
        if (pcHost)
          ToolbarButton(
            icon: trackpad ? Icons.mouse_outlined : Icons.touch_app_outlined,
            tooltip: trackpad ? 'Trackpad mode (tap for touch mode)' : 'Touch mode (tap for trackpad mode)',
            onPressed: () {
              setState(() => _touch.mode = trackpad ? TouchMode.direct : TouchMode.trackpad);
              s.touchMode = _touch.mode == TouchMode.trackpad ? 'trackpad' : 'direct';
              app.saveUi();
              _snack(_touch.mode == TouchMode.trackpad
                  ? 'Trackpad: slide = move · tap = click · tap, then slide = drag · 2 fingers = right click / scroll'
                  : 'Touch: tap where you want to click · drag = drag · long-press = right click');
            },
          ),
        ToolbarButton(
          icon: Icons.keyboard_alt_outlined,
          tooltip: 'PC keyboard',
          active: _pcKeyboard,
          onPressed: () {
            _kbFocus.unfocus();
            setState(() => _pcKeyboard = !_pcKeyboard);
          },
        ),
        ToolbarButton(
          icon: Icons.text_fields,
          tooltip: 'Type text (phone keyboard)',
          active: _kbFocus.hasFocus,
          onPressed: _toggleTextKeyboard,
        ),
        ToolbarButton(
          icon: !s.sound
              ? Icons.volume_off_outlined
              : (_sound.problem != null ? Icons.volume_mute_outlined : Icons.volume_up_outlined),
          tooltip: s.sound ? (_sound.problem ?? 'Sound on (tap to mute)') : 'Play ${widget.peer.name}’s sound here',
          active: s.sound && _sound.playing,
          onPressed: _toggleSound,
        ),
        ToolbarButton(icon: Icons.tune, tooltip: 'More', onPressed: _openMenu),
        const ToolbarDivider(),
        ToolbarButton(icon: Icons.close, tooltip: 'Disconnect', onPressed: () => Navigator.pop(context)),
      ],
      ToolbarButton(
        icon: _toolbarOpen ? Icons.chevron_right : Icons.chevron_left,
        tooltip: _toolbarOpen ? 'Hide toolbar' : 'Show toolbar',
        onPressed: () => setState(() => _toolbarOpen = !_toolbarOpen),
      ),
    ]);
  }

  Widget _phoneNav() {
    Widget b(IconData i, String action, String tip) => ToolbarButton(
          icon: i,
          tooltip: tip,
          onPressed: () {
            if (s.haptics) HapticFeedback.selectionClick();
            _send('ACTION:$action');
          },
        );
    return FloatingToolbar(children: [
      b(Icons.arrow_back_ios_new, 'back', 'Back'),
      b(Icons.circle_outlined, 'home', 'Home'),
      b(Icons.crop_square, 'recents', 'Recent apps'),
    ]);
  }

  Widget _buildKeyBar() {
    final t = Theme.of(context).textTheme;
    Widget k(String label, String key) => Padding(
          padding: const EdgeInsets.symmetric(horizontal: 3),
          child: Material(
            color: AppColors.field,
            borderRadius: BorderRadius.circular(Radii.sm),
            child: InkWell(
              borderRadius: BorderRadius.circular(Radii.sm),
              onTap: () {
                if (s.haptics) HapticFeedback.selectionClick();
                _send('KEY:$key');
              },
              child: Container(
                constraints: const BoxConstraints(minWidth: 44),
                height: 34,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                alignment: Alignment.center,
                child: Text(label, style: t.labelMedium?.copyWith(color: AppColors.text, fontWeight: FontWeight.w600)),
              ),
            ),
          ),
        );
    return Container(
      height: 48,
      decoration: const BoxDecoration(
        color: AppColors.surface,
        border: Border(top: BorderSide(color: AppColors.border)),
      ),
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 7),
        children: [
          k('Esc', 'esc'),
          k('Tab', 'tab'),
          k('Ctrl+C', 'ctrl+c'),
          k('Ctrl+V', 'ctrl+v'),
          k('Ctrl+Z', 'ctrl+z'),
          k('Ctrl+A', 'ctrl+a'),
          k('Del', 'delete'),
          k('←', 'left'),
          k('↑', 'up'),
          k('↓', 'down'),
          k('→', 'right'),
          k('Home', 'home'),
          k('End', 'end'),
          k('Enter', 'enter'),
        ],
      ),
    );
  }

  Widget _buildStatus() {
    final t = Theme.of(context).textTheme;
    final retrying = _failed && _retry?.isActive == true;
    return Container(
      color: AppColors.bg.withValues(alpha: 0.96),
      alignment: Alignment.center,
      padding: const EdgeInsets.all(Space.xl),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          IconTile(
            _failed ? Icons.link_off : platformIcon(widget.peer.platform),
            tone: _failed ? Tone.danger : Tone.accent,
            size: 56,
          ),
          const SizedBox(height: Space.lg),
          Text(_status ?? '', textAlign: TextAlign.center, style: t.titleMedium),
          if (!_failed || retrying) ...[
            const SizedBox(height: Space.lg),
            const SizedBox(width: 160, child: LinearProgressIndicator(minHeight: 3)),
          ],
          if (retrying) ...[
            const SizedBox(height: Space.sm),
            Text('Retrying automatically…', style: t.bodySmall),
          ],
          if (_failed) ...[
            const SizedBox(height: Space.xl),
            Row(mainAxisSize: MainAxisSize.min, children: [
              OutlinedButton(onPressed: () => Navigator.pop(context), child: const Text('Back')),
              const SizedBox(width: Space.md),
              FilledButton(
                onPressed: () {
                  _attempt = 0;
                  _connect();
                },
                child: const Text('Reconnect now'),
              ),
            ]),
          ],
        ]),
      ),
    );
  }

  // ----------------------------------------------------------------- menu --

  void _openMenu() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      constraints: const BoxConstraints(maxWidth: 760),
      builder: (ctx) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.7,
        maxChildSize: 0.95,
        builder: (ctx, scroll) => StatefulBuilder(builder: (ctx, set) {
          void upd(VoidCallback f, {bool quality = false, bool codec = false}) {
            set(f);
            setState(() {});
            if (quality || codec) {
              _applyQuality(codecChanged: codec);
            } else {
              app.saveUi();
            }
          }

          final t = Theme.of(ctx).textTheme;
          final actions = pcHost
              ? const [
                  ('Start', Icons.window, 'start'),
                  ('Task view', Icons.view_carousel_outlined, 'taskview'),
                  ('Switch app', Icons.swap_horiz, 'switchapp'),
                  ('Desktop', Icons.desktop_windows_outlined, 'desktop'),
                  ('Close app', Icons.close, 'close'),
                  ('Task Mgr', Icons.monitor_heart_outlined, 'taskmgr'),
                  ('Screenshot', Icons.screenshot_monitor, 'screenshot'),
                  ('Explorer', Icons.folder_open, 'explorer'),
                  ('Lock', Icons.lock_outline, 'lock'),
                  ('Vol −', Icons.volume_down, 'voldown'),
                  ('Vol +', Icons.volume_up, 'volup'),
                  ('Mute', Icons.volume_off, 'mute'),
                  ('Play/Pause', Icons.play_arrow, 'playpause'),
                ]
              : const [
                  ('Back', Icons.arrow_back, 'back'),
                  ('Home', Icons.home_outlined, 'home'),
                  ('Recents', Icons.crop_square, 'recents'),
                  ('Alerts', Icons.notifications_none, 'notifications'),
                  ('Quick set.', Icons.tune, 'quicksettings'),
                  ('Power', Icons.power_settings_new, 'power'),
                  ('Lock', Icons.lock_outline, 'lock'),
                  ('Screenshot', Icons.screenshot, 'screenshot'),
                  ('Vol −', Icons.volume_down, 'voldown'),
                  ('Vol +', Icons.volume_up, 'volup'),
                ];
          Widget tile(String label, IconData icon, VoidCallback onTap) => SizedBox(
                width: 82,
                child: Material(
                  color: AppColors.field,
                  borderRadius: BorderRadius.circular(Radii.md),
                  child: InkWell(
                    borderRadius: BorderRadius.circular(Radii.md),
                    onTap: onTap,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 4),
                      child: Column(mainAxisSize: MainAxisSize.min, children: [
                        Icon(icon, size: 22, color: AppColors.text),
                        const SizedBox(height: 6),
                        Text(label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            textAlign: TextAlign.center,
                            style: t.labelMedium?.copyWith(color: AppColors.textMuted)),
                      ]),
                    ),
                  ),
                ),
              );
          const gap = SizedBox(height: Space.xl);
          return ListView(
            controller: scroll,
            padding: const EdgeInsets.fromLTRB(Space.lg, 0, Space.lg, Space.xl),
            children: [
              Row(children: [
                IconTile(platformIcon(widget.peer.platform), size: 44),
                const SizedBox(width: Space.md),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(widget.peer.name, style: t.titleLarge, maxLines: 1, overflow: TextOverflow.ellipsis),
                    const SizedBox(height: 5),
                    Wrap(spacing: 6, runSpacing: 4, children: [
                      StatusPill(_routeLabel, tone: Tone.success),
                      StatusPill('${_codec == 'h264' ? 'H.264' : 'JPEG'} · ${_fps.round()} fps'),
                    ]),
                  ]),
                ),
              ]),
              gap,
              const SectionLabel('Quick actions'),
              Wrap(spacing: Space.sm, runSpacing: Space.sm, children: [
                for (final (label, icon, action) in actions) tile(label, icon, () => _send('ACTION:$action')),
                // "find my phone": 20 s at full volume, even on silent
                if (!pcHost) tile('Ring', Icons.notifications_active_outlined, () => _send('RING:on')),
              ]),
              const SizedBox(height: Space.md),
              Wrap(spacing: Space.sm, runSpacing: Space.sm, children: [
                OutlinedButton.icon(
                  icon: const Icon(Icons.folder_copy_outlined, size: 18),
                  label: const Text('Files'),
                  onPressed: () {
                    Navigator.pop(ctx);
                    Navigator.push(context, MaterialPageRoute(builder: (_) => FilesScreen(peer: widget.peer)));
                  },
                ),
                OutlinedButton.icon(
                  icon: const Icon(Icons.content_paste_go, size: 18),
                  label: const Text('Send clipboard'),
                  onPressed: () => _pushClipboard(force: true),
                ),
                if (_zoom > 1.001)
                  OutlinedButton.icon(
                    icon: const Icon(Icons.zoom_out_map, size: 18),
                    label: const Text('Reset zoom'),
                    onPressed: () => _setView(1, Offset.zero),
                  ),
              ]),
              gap,
              SettingsGroup(title: 'Picture', children: [
                SettingsTile(
                  title: 'Resolution',
                  below: SizedBox(
                    width: double.infinity,
                    child: SegmentedButton<int>(
                      showSelectedIcon: false,
                      segments: const [
                        ButtonSegment(value: 720, label: Text('720p')),
                        ButtonSegment(value: 1080, label: Text('1080p')),
                        ButtonSegment(value: 1440, label: Text('1440p')),
                        ButtonSegment(value: 4320, label: Text('Native')),
                      ],
                      selected: {s.maxHeight},
                      onSelectionChanged: (v) => upd(() => s.maxHeight = v.first, quality: true),
                    ),
                  ),
                ),
                SettingsSlider(
                  title: 'Frame rate',
                  valueLabel: '${s.fps} fps',
                  value: s.fps.toDouble(),
                  min: 24,
                  max: 144,
                  divisions: 20,
                  onChanged: (v) => upd(() => s.fps = v.round(), quality: true),
                ),
                SettingsSlider(
                  title: 'Quality limit',
                  valueLabel: '${s.bitrateMbps.toStringAsFixed(0)} Mbps',
                  value: s.bitrateMbps,
                  min: 2,
                  max: 50,
                  divisions: 48,
                  onChanged: (v) => upd(() => s.bitrateMbps = v.roundToDouble(), quality: true),
                ),
                SettingsSwitch(
                  title: 'Compatibility mode (JPEG)',
                  subtitle: 'Only if the picture stays black',
                  value: s.codec == 'jpeg',
                  onChanged: (v) => upd(() => s.codec = v ? 'jpeg' : 'h264', codec: true),
                ),
              ]),
              gap,
              SettingsGroup(title: pcHost ? 'Pointer and scrolling' : 'Scrolling', children: [
                if (pcHost) ...[
                  SettingsSlider(
                    title: 'Cursor speed',
                    valueLabel: '${s.pointerSpeed.toStringAsFixed(1)}×',
                    value: s.pointerSpeed,
                    min: 0.3,
                    max: 4,
                    divisions: 37,
                    onChanged: (v) => upd(() => s.pointerSpeed = (v * 10).roundToDouble() / 10),
                  ),
                  SettingsSwitch(
                    title: 'Pointer acceleration',
                    subtitle: 'Fast swipes travel further',
                    value: s.pointerAccel,
                    onChanged: (v) => upd(() => s.pointerAccel = v),
                  ),
                ],
                SettingsSlider(
                  title: 'Scroll speed',
                  valueLabel: '${s.scrollSpeed.toStringAsFixed(1)}×',
                  value: s.scrollSpeed,
                  min: 0.3,
                  max: 3,
                  divisions: 27,
                  onChanged: (v) => upd(() => s.scrollSpeed = (v * 10).roundToDouble() / 10),
                ),
                SettingsSwitch(
                  title: 'Natural scrolling',
                  value: s.naturalScroll,
                  onChanged: (v) => upd(() => s.naturalScroll = v),
                ),
                SettingsSwitch(
                  title: 'Vibrate on keys and long-press',
                  value: s.haptics,
                  onChanged: (v) => upd(() => s.haptics = v),
                ),
              ]),
              gap,
              SettingsGroup(children: [
                SettingsSwitch(
                  title: 'Show connection stats',
                  subtitle: 'Latency, frame rate and bitrate over the picture',
                  value: s.showStats,
                  onChanged: (v) => upd(() => s.showStats = v),
                ),
              ]),
            ],
          );
        }),
      ),
    );
  }
}
