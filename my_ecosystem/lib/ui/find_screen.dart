import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:latlong2/latlong.dart';

import '../app_state.dart';
import '../core/constants.dart';
import '../platform/android_bridge.dart';
import '../platform/native_video.dart';
import 'components.dart';
import 'device_actions.dart';
import 'theme.dart';
import 'viewer/channels.dart';
import 'viewer/sound.dart';
import 'widgets.dart';

/// Why finding [name] didn't work, from what it answered (`ERR <code> ...`).
String findProblem(String reply, String name) {
  final parts = reply.split(' ');
  final code = parts.length > 1 ? parts[1] : reply;
  return switch (code) {
    'find_disabled' => 'Find this phone is turned off on $name. It has to be turned on there beforehand: '
        'Ecosystem → Settings → Find this phone.',
    'find_no_camera' => 'Ecosystem isn’t allowed to use the camera on $name.',
    'camera_unavailable' => 'The camera on $name couldn’t be opened: another app may be using it, '
        'or Android keeps it closed until Ecosystem is opened there once.',
    'unknown_channel' || 'unsupported_channel' => 'Update Ecosystem on $name to find it.',
    'unreachable' => 'Can’t reach $name right now: it may be off or offline. Still trying…',
    'no_engine' => 'Ecosystem isn’t fully running on $name. Still trying…',
    'unpaired' => '$name isn’t paired anymore.',
    'bad_auth' => 'Authentication failed: pair $name again.',
    _ => ChannelError(reply).friendly,
  };
}

/// Finding a lost phone: where it is (live), how it's doing, ring it, and see
/// and hear around it. Works while it's locked or idle, when its owner turned
/// "Find this phone" on there; the phone shows a notification and logs it.
class FindScreen extends StatefulWidget {
  const FindScreen({super.key, required this.peer});
  final PeerView peer;

  @override
  State<FindScreen> createState() => _FindScreenState();
}

class _FindScreenState extends State<FindScreen> {
  AppState get app => AppState.instance;
  PeerView get peer => widget.peer;

  // the find channel: location and how the phone is doing
  ViewerChannel? _ch;
  StreamSubscription<String>? _lines;
  Timer? _ping, _retry, _tick;
  bool _closing = false;
  int _gen = 0, _attempt = 0;
  String? _error; // why it isn't connected
  bool _permanent = false; // ... and trying again won't help
  bool _unreachable = false;

  Map<String, dynamic>? _loc; // newest fix, or the one remembered from last time
  bool _live = false; // a fresh fix came in during this visit
  bool _wantLive = true; // live updates asked for (off: a new fix only when refreshed)
  bool _refreshing = false; // a refresh is on its way
  Timer? _refreshTimer;
  String? _noFix; // why no fresh fix came: background | location_off | no_signal
  final List<LatLng> _trail = []; // this visit's live fixes: the path on the map
  final MapController _map = MapController();
  bool _follow = true; // the map follows new fixes until it's moved by hand
  DateTime? _heard; // the phone last said something
  final Map<String, dynamic> _status = {};
  Map<String, dynamic> _can = {};
  String? _locError; // no_permission | location_off | location_failed
  bool _turningOn = false;
  bool _ringing = false;
  Timer? _ringTimer;

  // camera preview
  String? _facing; // back | front, null = off
  int? _camTexture;
  NativeVideo? _camWin;
  H264Decoder? _camAndroid;
  int _camRotation = 0, _extraTurns = 0;
  Size _camSize = Size.zero;
  String? _camNote;
  bool _camLive = false;
  List<String> _cameras = const ['back', 'front'];
  int _camGen = 0;

  late final DeviceSound _mic = DeviceSound(peer, source: 'mic')..addListener(_changed);

  @override
  void initState() {
    super.initState();
    _loc = app.lastLocation(peer.id);
    // "2 min ago" keeps up
    _tick = Timer.periodic(const Duration(seconds: 15), (_) => _changed());
    _connect();
  }

  @override
  void dispose() {
    _closing = true;
    _retry?.cancel();
    _tick?.cancel();
    _ringTimer?.cancel();
    _refreshTimer?.cancel();
    _map.dispose();
    _close();
    unawaited(_stopCamera());
    _mic.dispose();
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  ProxyTarget _target() =>
      ProxyTarget(port: app.proxyPort, token: app.proxyToken, device: peer.id, route: app.routeFor(peer.id));

  // ---------------------------------------------------------- connection --

  Future<void> _connect() async {
    _retry?.cancel();
    if (_closing) return;
    final gen = ++_gen;
    bool stale() => _closing || gen != _gen;
    setState(() {
      _error = null;
      _permanent = false;
      _unreachable = false;
    });
    try {
      await app.prepare(peer.id);
      if (stale()) return;
      final ch = await ViewerChannel.open(_target(), Ch.find);
      if (stale()) return ch.close();
      _ch = ch;
      _attempt = 0;
      _heard = DateTime.now();
      _applyStatus(ch.info);
      _lines = lines(ch.stream).listen(_onLine, onDone: () => _lost(null), onError: (Object _) => _lost(null));
      ch.send(_wantLive ? 'LOCATE' : 'REFRESH');
      _ping?.cancel();
      _ping = Timer.periodic(const Duration(seconds: 5), (_) => _ch?.send('PING:0'));
      _changed();
    } on ChannelError catch (e) {
      if (stale()) return;
      final permanent = const ['unpaired', 'bad_auth', 'unknown_channel', 'unsupported_channel'].any(e.reply.contains);
      _unreachable = e.reply.contains('unreachable');
      _lost(findProblem(e.reply, peer.name), retry: !permanent);
    } on TimeoutException {
      if (!stale()) _lost('${peer.name} didn’t answer in time. Still trying…');
    } on SocketException {
      if (!stale()) _lost('The connection to ${peer.name} failed. Still trying…');
    } catch (e) {
      if (stale()) return;
      final msg = e.toString().replaceFirst('Exception: ', '');
      _unreachable = true;
      _lost('$msg. Still trying…');
    }
  }

  void _close() {
    _gen++;
    _ping?.cancel();
    _lines?.cancel();
    _lines = null;
    _ch?.close();
    _ch = null;
  }

  void _lost(String? why, {bool retry = true}) {
    if (_closing) return;
    _close();
    _attempt++;
    _error = why ?? 'Lost the connection to ${peer.name}. Reconnecting…';
    _permanent = !retry;
    // a lost phone may come back online at any moment: keep trying, gently
    if (retry) _retry = Timer(Duration(seconds: math.min(15, 2 * _attempt)), _connect);
    _changed();
  }

  void _onLine(String line) {
    _heard = DateTime.now();
    final i = line.indexOf(':');
    if (i < 0) return;
    Map<String, dynamic> json() {
      try {
        return (jsonDecode(line.substring(i + 1)) as Map).cast<String, dynamic>();
      } catch (_) {
        return {};
      }
    }

    switch (line.substring(0, i)) {
      case 'LOC':
        final l = json();
        if (l['lat'] is! num || l['lng'] is! num) return;
        _loc = l;
        if (l['cached'] != true) {
          _live = true;
          _refreshing = false;
          _refreshTimer?.cancel();
          _noFix = null;
          final p = LatLng((l['lat'] as num).toDouble(), (l['lng'] as num).toDouble());
          // the path walked: every fix that moved more than a couple of metres
          if (_trail.isEmpty || const Distance().as(LengthUnit.Meter, _trail.last, p) > 3) {
            _trail.add(p);
            if (_trail.length > 600) _trail.removeAt(0);
          }
          if (_follow) _moveMap(p);
        }
        _locError = null;
        unawaited(app.saveLastLocation(peer.id, l));
      case 'STATUS':
        final wasOff = _can['location_on'] == false;
        _applyStatus(json());
        _askAgainIfOn(wasOff);
      case 'INFO':
        final m = json();
        final wasOff = _can['location_on'] == false;
        if (m['can'] is Map) _can = (m['can'] as Map).cast<String, dynamic>();
        if (m['error'] == 'no_fix') {
          // asked, but no fresh fix within 20 s: say why (the last known one stays shown)
          _noFix = m['why'] is String ? m['why'] as String : 'no_signal';
          _refreshing = false;
          _refreshTimer?.cancel();
        } else if (m['error'] is String) {
          _locError = m['error'] as String;
          _refreshing = false;
        }
        if (m['location_on'] is bool) _locationOnAnswer(m['location_on'] as bool);
        _askAgainIfOn(wasOff);
    }
    _changed();
  }

  /// Location was off and is on now (turned on there, or from here): ask again.
  void _askAgainIfOn(bool wasOff) {
    if (!wasOff || _can['location_on'] != true) return;
    _locError = null;
    _noFix = null;
    _ch?.send(_wantLive ? 'LOCATE' : 'REFRESH');
  }

  void _applyStatus(Map<String, dynamic> j) {
    for (final k in const ['battery', 'charging', 'screen_on', 'locked', 'network']) {
      if (j.containsKey(k)) _status[k] = j[k];
    }
    if (j['can'] is Map) _can = (j['can'] as Map).cast<String, dynamic>();
  }

  // ------------------------------------------------------------- actions --

  void _turnLocationOn() {
    if (_ch == null || _turningOn) return;
    setState(() => _turningOn = true);
    _ch!.send('LOCATION_ON');
  }

  void _locationOnAnswer(bool on) {
    _turningOn = false;
    if (!mounted) return;
    if (on) {
      _locError = null;
      _ch?.send(_wantLive ? 'LOCATE' : 'REFRESH');
      showToast(context, 'Location turned on on ${peer.name}');
    } else {
      showToast(context,
          'Couldn’t turn location on: that takes direct access (${peer.name} plugged into your PC once since it last restarted).');
    }
  }

  Future<void> _ring() async {
    final on = !_ringing;
    try {
      // the control channel rings even when finding is off there
      await ringDevice(peer, on: on);
    } catch (e) {
      if (mounted) showToast(context, e.toString().replaceFirst('Exception: ', ''));
      return;
    }
    _ringTimer?.cancel();
    setState(() => _ringing = on);
    if (on) {
      _ringTimer = Timer(const Duration(seconds: 20), () {
        if (mounted) setState(() => _ringing = false);
      });
    }
  }

  String? get _mapUrl {
    final l = _loc;
    if (l == null) return null;
    return 'https://www.google.com/maps/search/?api=1&query=${l['lat']},${l['lng']}';
  }

  Future<void> _openMap() async {
    final url = _mapUrl;
    if (url == null) return;
    var ok = true;
    if (Platform.isWindows) {
      try {
        await Process.run('rundll32', ['url.dll,FileProtocolHandler', url]);
      } catch (_) {
        ok = false;
      }
    } else if (Platform.isAndroid) {
      ok = await AndroidBridge.openUrl(url);
    }
    if (!ok && mounted) showToast(context, 'No app could open the map. The coordinates are copied instead.');
    if (!ok) await _copy();
  }

  Future<void> _copy() async {
    final l = _loc;
    if (l == null) return;
    await Clipboard.setData(ClipboardData(text: '${l['lat']}, ${l['lng']}'));
    if (mounted) showToast(context, 'Coordinates copied');
  }

  bool _mapReady = false;

  void _moveMap(LatLng p) {
    if (!_mapReady) return; // it opens at the newest fix anyway
    try {
      _map.move(p, _map.camera.zoom);
    } catch (_) {}
  }

  void _zoomBy(double d) {
    if (!_mapReady) return;
    try {
      _map.move(_map.camera.center, (_map.camera.zoom + d).clamp(3, 19).toDouble());
    } catch (_) {}
  }

  /// A fresh fix now (also with live updates off).
  void _refresh() {
    final ch = _ch;
    if (ch == null) return;
    setState(() {
      _refreshing = true;
      _noFix = null;
      _follow = true;
    });
    ch.send('REFRESH');
    _refreshTimer?.cancel();
    // the phone says within 20 s if no fix came; this only clears the spinner if it can't
    _refreshTimer = Timer(const Duration(seconds: 25), () {
      if (mounted && _refreshing) setState(() => _refreshing = false);
    });
  }

  void _setLive(bool on) {
    setState(() {
      _wantLive = on;
      if (on) _follow = true;
    });
    _ch?.send(on ? 'LOCATE' : 'STOP');
  }

  // -------------------------------------------------------------- camera --

  Future<void> _camera(String? facing) async {
    await _stopCamera();
    if (!mounted) return;
    setState(() {
      _facing = facing;
      _camNote = null;
      _camLive = false;
      _camSize = Size.zero;
    });
    if (facing == null) return;
    final gen = ++_camGen;
    bool stale() => _closing || gen != _camGen;
    final remote = app.selectedRoute == NetRoute.remote;
    final opts = <String, dynamic>{
      'source': 'camera',
      'facing': facing,
      'codec': 'h264',
      'fps': 24,
      'bitrate_mbps': remote ? 1.5 : 4.0,
      'max_height': 0,
      'ack': true,
      if (remote) ...{'remote': true, 'start_mbps': 1},
    };
    try {
      await app.prepare(peer.id);
      if (stale()) return;
      final t = _target();
      if (Platform.isWindows) {
        final v = NativeVideo();
        _camWin = v;
        final id = await v.open(
          port: t.port,
          hello: jsonEncode(t.hello(Ch.video, opts)),
          bt709: true,
          onEvent: (e) => _onCamEvent(gen, e),
        );
        if (stale()) return;
        _camTexture = id;
      } else if (Platform.isAndroid) {
        final d = H264Decoder();
        _camAndroid = d;
        final id = await d.start(t, opts, (e) => _onCamEvent(gen, e));
        if (stale()) return;
        _camTexture = id;
      } else {
        _camNote = 'The camera preview isn’t available on this device.';
      }
    } catch (e) {
      if (!stale()) _camNote = e is ChannelError ? findProblem(e.reply, peer.name) : 'The camera preview failed.';
    }
    _changed();
  }

  void _onCamEvent(int gen, Map<String, dynamic> e) {
    if (gen != _camGen) return;
    Map<String, dynamic> json(Object? s) {
      try {
        return (jsonDecode(s as String) as Map).cast<String, dynamic>();
      } catch (_) {
        return {};
      }
    }

    switch (e['event']) {
      case 'hello':
        final info = json(e['info']);
        // `upright`: how the phone is held right now (newer phones send it as it changes)
        _camRotation = (info['upright'] as num? ?? info['rotation'] as num?)?.toInt() ?? _camRotation;
        if (info['cameras'] is List) _cameras = (info['cameras'] as List).whereType<String>().toList();
      case 'config':
        final c = e['json'] is String ? json(e['json']) : e;
        final w = (c['width'] as num?)?.toDouble(), h = (c['height'] as num?)?.toDouble();
        if (w != null && h != null && w > 0 && h > 0) _camSize = Size(w, h);
        if (c['upright'] is num) _camRotation = (c['upright'] as num).toInt();
        if (c['status'] == 'camera_unavailable') _camNote = findProblem('ERR camera_unavailable', peer.name);
      case 'stats':
        if (((e['fps'] as num?) ?? 0) > 0) _camLive = true;
      case 'error':
        final msg = '${e['message'] ?? ''}';
        _camNote = msg.startsWith('ERR') ? findProblem(msg, peer.name) : 'The camera preview stopped.';
        _camLive = false;
      case 'closed':
        _camNote ??= 'The camera preview stopped.';
        _camLive = false;
    }
    _changed();
  }

  Future<void> _stopCamera() async {
    _camGen++;
    final w = _camWin, a = _camAndroid;
    _camWin = null;
    _camAndroid = null;
    _camTexture = null;
    try {
      await w?.close();
      await a?.stop();
    } catch (_) {}
  }

  // --------------------------------------------------------------- build --

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text('Find ${peer.name}')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(Space.lg, Space.sm, Space.lg, Space.xxl),
        children: [
          Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 760),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                if (_error != null) ...[_connection(), const SizedBox(height: Space.md)],
                _location(),
                const SizedBox(height: Space.md),
                _phone(),
                const SizedBox(height: Space.md),
                _cameraCard(),
                const SizedBox(height: Space.md),
                _micCard(),
                const SizedBox(height: Space.lg),
                Text(
                  '${peer.name} shows a notification while you find it, with a Stop button, and logs every use. '
                  'Only your paired devices can find it, and only after it was turned on there '
                  '(Settings → Find this phone). It works while the phone is on and online.',
                  style: Theme.of(context).textTheme.bodySmall,
                  textAlign: TextAlign.center,
                ),
              ]),
            ),
          ),
        ],
      ),
    );
  }

  Widget _connection() {
    final r = app.remote;
    final tryRemote = _unreachable && app.selectedRoute != NetRoute.remote && r != null;
    return Callout(
      icon: _permanent ? Icons.block : Icons.portable_wifi_off,
      tone: _permanent ? Tone.danger : Tone.warning,
      title: _error!,
      message: tryRemote ? 'Lost phones are rarely on this network: Remote reaches it over the internet.' : null,
      action: tryRemote
          ? TextButton(
              onPressed: () async {
                if (!app.ui.remote.enabled) await app.setRemoteEnabled(true);
                app.chooseMode('remote');
                await Future<void>.delayed(const Duration(milliseconds: 300));
                _attempt = 0;
                unawaited(_connect());
              },
              child: const Text('Use Remote'),
            )
          : _permanent
              ? null
              : TextButton(
                  onPressed: () {
                    _attempt = 0;
                    _connect();
                  },
                  child: const Text('Retry now'),
                ),
    );
  }

  Widget _location() {
    final t = Theme.of(context).textTheme;
    final l = _loc;
    final connected = _ch != null;
    final lat = (l?['lat'] as num?)?.toDouble(), lng = (l?['lng'] as num?)?.toDouble();
    final acc = (l?['acc'] as num?)?.toDouble() ?? -1;
    final fixAt = l?['time'] is num ? DateTime.fromMillisecondsSinceEpoch((l!['time'] as num).toInt()) : null;
    final speed = (l?['speed'] as num?)?.toDouble();
    final provider = switch (l?['provider']) {
      'gps' => 'GPS',
      'network' => 'Wi-Fi / mobile network',
      'fused' => 'GPS + network',
      _ => null,
    };
    final fresh = _live && connected;
    final off = _can['location_on'] == false || _locError == 'location_off';
    final problem = switch (_locError) {
      'no_permission' => 'Ecosystem isn’t allowed to use the location of ${peer.name}. Allow it there: Settings → Find this phone.',
      'location_failed' => 'Couldn’t read the location on ${peer.name}.',
      _ => off ? 'Location is turned off on ${peer.name}.' : null,
    };
    final noFix = switch (_noFix) {
      'background' => (
          'No fresh location: Android doesn’t give it to Ecosystem in the background on ${peer.name}.',
          'On ${peer.name}: Settings → Apps → Ecosystem → Permissions → Location → Allow all the time. '
              'Opening Ecosystem there once also works until it restarts.'
        ),
      'location_off' => ('No fresh location: location is turned off on ${peer.name}.', null),
      'no_signal' => (
          'No fresh location yet: ${peer.name} can’t get a fix right now.',
          'Indoors GPS may not reach it; Wi-Fi or mobile data helps it find itself. Showing the last known place.'
        ),
      _ => null,
    };
    return AppCard(
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          const IconTile(Icons.location_on_outlined, size: 40),
          const SizedBox(width: Space.md),
          Expanded(child: Text('Location', style: t.titleMedium)),
          if (lat != null)
            StatusPill(fresh && _wantLive ? 'Live' : (fresh ? 'Updated' : 'Last known'),
                tone: fresh ? Tone.success : Tone.neutral, icon: fresh && _wantLive ? Icons.sensors : null)
          else if (connected && problem == null)
            const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
        ]),
        const SizedBox(height: Space.md),
        if (lat != null && lng != null) ...[
          _mapView(LatLng(lat, lng), acc),
          const SizedBox(height: Space.md),
          SelectableText('${lat.toStringAsFixed(6)}, ${lng.toStringAsFixed(6)}',
              style: t.titleLarge?.copyWith(fontFeatures: tabular)),
          const SizedBox(height: 4),
          Text(
            [
              if (acc >= 0) 'within ${acc < 1000 ? '${acc.round()} m' : '${(acc / 1000).toStringAsFixed(1)} km'}',
              ?provider,
              if (speed != null && speed >= 1) '${(speed * 3.6).round()} km/h',
              if (fixAt != null) timeAgo(fixAt),
            ].join(' · '),
            style: t.bodySmall,
          ),
          const SizedBox(height: Space.md),
          Wrap(spacing: Space.sm, runSpacing: Space.sm, crossAxisAlignment: WrapCrossAlignment.center, children: [
            FilledButton.tonalIcon(
              onPressed: connected && !_refreshing ? _refresh : null,
              icon: _refreshing
                  ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.my_location, size: 18),
              label: Text(_refreshing ? 'Locating…' : 'Refresh'),
            ),
            FilterChip(
              avatar: Icon(_wantLive ? Icons.sensors : Icons.sensors_off_outlined, size: 18),
              label: const Text('Live updates'),
              selected: _wantLive,
              showCheckmark: false,
              onSelected: connected ? _setLive : null,
              tooltip: 'Follow it as it moves (a new position every few seconds)',
            ),
            OutlinedButton.icon(
                onPressed: _openMap, icon: const Icon(Icons.map_outlined, size: 18), label: const Text('Open in Maps')),
            OutlinedButton.icon(onPressed: _copy, icon: const Icon(Icons.copy, size: 18), label: const Text('Copy')),
          ]),
        ] else
          Text(
            connected
                ? (problem == null ? 'Asking ${peer.name} where it is…' : 'No location yet.')
                : 'No location yet: it comes in once ${peer.name} is reachable.',
            style: t.bodyMedium,
          ),
        if (problem != null) ...[
          const SizedBox(height: Space.md),
          Callout(
            icon: Icons.location_off_outlined,
            tone: Tone.warning,
            title: problem,
            message: off ? 'With direct access (plugged into your PC once since it restarted) it can be turned on from here.' : null,
            action: off && connected
                ? TextButton(
                    onPressed: _turningOn ? null : _turnLocationOn,
                    child: Text(_turningOn ? 'Turning on…' : 'Turn on'),
                  )
                : null,
          ),
        ] else if (noFix != null) ...[
          const SizedBox(height: Space.md),
          Callout(
            icon: Icons.gps_not_fixed,
            tone: _noFix == 'no_signal' ? Tone.info : Tone.warning,
            title: noFix.$1,
            message: noFix.$2,
            action: connected ? TextButton(onPressed: _refreshing ? null : _refresh, child: const Text('Try again')) : null,
          ),
        ],
        if (_can['location'] == true && _can['precise'] == false) ...[
          const SizedBox(height: Space.sm),
          Text('Approximate only: precise location is off for Ecosystem on ${peer.name}.', style: t.bodySmall),
        ],
        if (_can['location'] == true && _can['background'] == false && _noFix != 'background') ...[
          const SizedBox(height: Space.sm),
          Text(
              'Tip: on ${peer.name}, allow Ecosystem location “All the time”, so it can answer after a restart too.',
              style: t.bodySmall),
        ],
      ]),
    );
  }

  /// The map: where it is (with how sure), and the way it went during this visit.
  Widget _mapView(LatLng at, double acc) {
    final zoom = acc > 2000 ? 12.0 : (acc > 300 ? 14.0 : 16.5);
    return ClipRRect(
      borderRadius: BorderRadius.circular(Radii.md),
      child: SizedBox(
        height: 240,
        child: Stack(children: [
          FlutterMap(
            mapController: _map,
            options: MapOptions(
              initialCenter: at,
              initialZoom: zoom,
              minZoom: 3,
              maxZoom: 19,
              backgroundColor: AppColors.field,
              interactionOptions: const InteractionOptions(flags: InteractiveFlag.all & ~InteractiveFlag.rotate),
              onMapReady: () => _mapReady = true,
              onPositionChanged: (camera, hasGesture) {
                if (hasGesture && _follow) setState(() => _follow = false);
              },
            ),
            children: [
              TileLayer(
                urlTemplate: 'https://tile.openstreetmap.org/{z}/{x}/{y}.png',
                userAgentPackageName: 'com.example.my_ecosystem',
                tileBuilder: darkModeTileBuilder,
                maxNativeZoom: 19,
              ),
              if (_trail.length > 1)
                PolylineLayer(polylines: [
                  Polyline(points: _trail, strokeWidth: 3, color: AppColors.accentBright.withValues(alpha: 0.8)),
                ]),
              if (acc > 0)
                CircleLayer(circles: [
                  CircleMarker(
                    point: at,
                    radius: acc,
                    useRadiusInMeter: true,
                    color: AppColors.accent.withValues(alpha: 0.18),
                    borderColor: AppColors.accentBright.withValues(alpha: 0.6),
                    borderStrokeWidth: 1,
                  ),
                ]),
              MarkerLayer(markers: [
                Marker(
                  point: at,
                  width: 22,
                  height: 22,
                  child: Container(
                    decoration: BoxDecoration(
                      color: _live ? AppColors.accent : AppColors.textFaint,
                      shape: BoxShape.circle,
                      border: Border.all(color: Colors.white, width: 3),
                      boxShadow: const [BoxShadow(color: Colors.black54, blurRadius: 6)],
                    ),
                  ),
                ),
              ]),
              // the tiles' required credit, on one line that shortens rather than overflow a narrow map
              const Align(
                alignment: Alignment.bottomRight,
                child: ColoredBox(
                  color: Color(0xCCFFFFFF),
                  child: Padding(
                    padding: EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                    child: Text('© OpenStreetMap contributors',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 10, color: Colors.black87)),
                  ),
                ),
              ),
            ],
          ),
          Positioned(
            top: Space.sm,
            right: Space.sm,
            child: Column(children: [
              _mapButton(Icons.add, 'Zoom in', () => _zoomBy(1)),
              const SizedBox(height: 6),
              _mapButton(Icons.remove, 'Zoom out', () => _zoomBy(-1)),
              if (!_follow) ...[
                const SizedBox(height: 6),
                _mapButton(Icons.center_focus_strong_outlined, 'Back to the phone', () {
                  setState(() => _follow = true);
                  _moveMap(at);
                }),
              ],
            ]),
          ),
        ]),
      ),
    );
  }

  Widget _mapButton(IconData icon, String tip, VoidCallback onTap) => Material(
        color: AppColors.scrim,
        shape: const CircleBorder(),
        child: IconButton(
          tooltip: tip,
          visualDensity: VisualDensity.compact,
          iconSize: 18,
          icon: Icon(icon, color: AppColors.text),
          onPressed: onTap,
        ),
      );

  Widget _phone() {
    final t = Theme.of(context).textTheme;
    final battery = (_status['battery'] as num?)?.toInt() ?? -1;
    final charging = _status['charging'] == true;
    final net = switch (_status['network']) {
      'wifi' => 'Wi-Fi',
      'mobile' => 'Mobile data',
      'ethernet' => 'Ethernet',
      'none' => 'No network',
      null => null,
      _ => 'Online',
    };
    final heard = _heard;
    return AppCard(
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          IconTile(Icons.smartphone_outlined, size: 40, tone: _ch != null ? Tone.accent : Tone.neutral),
          const SizedBox(width: Space.md),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(peer.name, style: t.titleMedium, maxLines: 1, overflow: TextOverflow.ellipsis),
              Text(
                _ch != null
                    ? 'Connected${heard == null ? '' : ' · heard from it ${timeAgo(heard)}'}'
                    : heard == null
                        ? 'Not connected'
                        : 'Last heard from it ${timeAgo(heard)}',
                style: t.bodySmall,
              ),
            ]),
          ),
          FilledButton.tonalIcon(
            onPressed: _ring,
            icon: Icon(_ringing ? Icons.notifications_off_outlined : Icons.notifications_active_outlined, size: 18),
            label: Text(_ringing ? 'Stop ringing' : 'Ring'),
          ),
        ]),
        if (_status.isNotEmpty) ...[
          const SizedBox(height: Space.md),
          Wrap(spacing: 6, runSpacing: 6, children: [
            if (battery >= 0)
              StatusPill(charging ? '$battery%, charging' : '$battery%',
                  tone: battery <= 15 && !charging ? Tone.warning : Tone.neutral,
                  icon: charging ? Icons.battery_charging_full : Icons.battery_std),
            if (_status['screen_on'] is bool)
              StatusPill(_status['screen_on'] == true ? 'Screen on' : 'Screen off',
                  icon: _status['screen_on'] == true ? Icons.light_mode_outlined : Icons.dark_mode_outlined),
            if (_status['locked'] is bool)
              StatusPill(_status['locked'] == true ? 'Locked' : 'Unlocked',
                  icon: _status['locked'] == true ? Icons.lock_outline : Icons.lock_open_outlined),
            if (net != null) StatusPill(net, icon: Icons.signal_cellular_alt),
          ]),
        ],
        const SizedBox(height: Space.sm),
        Text('Ring plays a loud sound for 20 seconds, even on silent. Its power button stops it.', style: t.bodySmall),
      ]),
    );
  }

  Widget _cameraCard() {
    final t = Theme.of(context).textTheme;
    final available = _can['camera'] != false;
    return AppCard(
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          const IconTile(Icons.photo_camera_outlined, size: 40),
          const SizedBox(width: Space.md),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('Camera', style: t.titleMedium),
              Text(available ? 'See what’s around it' : 'Ecosystem isn’t allowed to use the camera there',
                  style: t.bodySmall),
            ]),
          ),
          if (_facing != null)
            IconButton(
              tooltip: 'Rotate the picture',
              onPressed: () => setState(() => _extraTurns = (_extraTurns + 1) % 4),
              icon: const Icon(Icons.rotate_90_degrees_cw_outlined, size: 20),
            ),
        ]),
        const SizedBox(height: Space.md),
        SegmentedButton<String>(
          showSelectedIcon: false,
          segments: [
            const ButtonSegment(value: 'off', label: Text('Off')),
            if (_cameras.contains('back')) const ButtonSegment(value: 'back', label: Text('Back')),
            if (_cameras.contains('front')) const ButtonSegment(value: 'front', label: Text('Front')),
          ],
          selected: {_facing ?? 'off'},
          onSelectionChanged: available || _facing != null
              ? (v) => _camera(v.first == 'off' ? null : v.first)
              : null,
        ),
        if (_facing != null) ...[
          const SizedBox(height: Space.md),
          _cameraView(),
        ],
      ]),
    );
  }

  Widget _cameraView() {
    final tid = _camTexture;
    final size = _camSize.isEmpty ? const Size(1280, 720) : _camSize;
    final turns = ((_camRotation ~/ 90) + _extraTurns) % 4;
    final shown = turns.isOdd ? Size(size.height, size.width) : size;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 460),
        child: AspectRatio(
          aspectRatio: shown.width / shown.height,
          child: ClipRRect(
            borderRadius: BorderRadius.circular(Radii.md),
            child: Stack(fit: StackFit.expand, children: [
              const ColoredBox(color: Colors.black),
              if (tid != null)
                RotatedBox(quarterTurns: turns, child: Texture(textureId: tid, filterQuality: FilterQuality.medium)),
              if (!_camLive)
                Center(
                  child: Padding(
                    padding: const EdgeInsets.all(Space.lg),
                    child: _camNote != null
                        ? Text(_camNote!, textAlign: TextAlign.center, style: const TextStyle(color: AppColors.text))
                        : const SizedBox(width: 26, height: 26, child: CircularProgressIndicator(strokeWidth: 2.5)),
                  ),
                ),
            ]),
          ),
        ),
      ),
    );
  }

  Widget _micCard() {
    final t = Theme.of(context).textTheme;
    final available = _can['mic'] != false;
    final note = _mic.wanted
        ? (_mic.problem ?? (_mic.playing ? 'Listening… (it plays on this device)' : 'Connecting to its microphone…'))
        : available
            ? 'Hear what’s around it'
            : 'Ecosystem isn’t allowed to use the microphone there';
    return AppCard(
      child: Row(children: [
        IconTile(_mic.playing ? Icons.hearing : Icons.mic_none_outlined, size: 40),
        const SizedBox(width: Space.md),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Microphone', style: t.titleMedium),
            Text(note, style: t.bodySmall?.copyWith(color: _mic.wanted && _mic.problem != null ? AppColors.warningText : null)),
          ]),
        ),
        Switch(
          value: _mic.wanted,
          onChanged: available || _mic.wanted
              ? (v) {
                  if (v) {
                    unawaited(_mic.start());
                  } else {
                    unawaited(_mic.stop());
                  }
                }
              : null,
        ),
      ]),
    );
  }
}
