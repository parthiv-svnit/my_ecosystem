import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'core/constants.dart';
import 'core/node/isolate.dart';
import 'core/node/node.dart';
import 'core/node/usb.dart';
import 'core/remote.dart';
import 'platform/android_bridge.dart';
import 'platform/windows_engine.dart';

/// Viewer / input preferences (per device that *controls*).
class UiSettings {
  String mode = 'local'; // local | remote
  String localKind = 'wireless'; // wireless | wired
  // stream quality
  String codec = 'h264';
  int fps = 60;
  double bitrateMbps = 16; // ceiling: flow control lowers it to what the link carries
  int maxHeight = 1080;
  int phoneMaxSide = 0; // phones are streamed at full resolution by default
  // pointer / touch
  double pointerSpeed = 1.5;
  bool pointerAccel = true;
  bool naturalScroll = true;
  double scrollSpeed = 1.0;
  String touchMode = 'trackpad'; // trackpad | direct
  bool haptics = true;
  bool showStats = false;
  bool keepScreenOn = true;
  bool phoneScreenOff = true; // turn the phone's screen off while a PC controls it
  // desktop
  bool minimizeToTray = true;
  bool startWithWindows = false;
  RemoteSettings remote = RemoteSettings();

  Map<String, dynamic> toJson() => {
        'mode': mode,
        'localKind': localKind,
        'codec': codec,
        'fps': fps,
        'bitrateMbps': bitrateMbps,
        'maxHeight': maxHeight,
        'phoneMaxSide': phoneMaxSide,
        'pointerSpeed': pointerSpeed,
        'pointerAccel': pointerAccel,
        'naturalScroll': naturalScroll,
        'scrollSpeed': scrollSpeed,
        'touchMode': touchMode,
        'haptics': haptics,
        'showStats': showStats,
        'keepScreenOn': keepScreenOn,
        'phoneScreenOff': phoneScreenOff,
        'minimizeToTray': minimizeToTray,
        'startWithWindows': startWithWindows,
        'remote': remote.toJson(),
        'videoV': 2,
      };

  void apply(Map<String, dynamic> j) {
    T v<T>(String k, T d) => j[k] is T ? j[k] as T : d;
    mode = v('mode', mode);
    localKind = v('localKind', localKind);
    codec = v('codec', codec);
    // Before v2 an H.264 bug (a keyframe every third frame) blurred the picture, which
    // made compatibility mode look like the better choice: give H.264 another go, once.
    if (j['videoV'] != 2 && codec == 'jpeg') codec = 'h264';
    fps = (j['fps'] as num?)?.toInt() ?? fps;
    bitrateMbps = (j['bitrateMbps'] as num?)?.toDouble() ?? bitrateMbps;
    maxHeight = (j['maxHeight'] as num?)?.toInt() ?? maxHeight;
    phoneMaxSide = (j['phoneMaxSide'] as num?)?.toInt() ?? phoneMaxSide;
    pointerSpeed = (j['pointerSpeed'] as num?)?.toDouble() ?? pointerSpeed;
    pointerAccel = v('pointerAccel', pointerAccel);
    naturalScroll = v('naturalScroll', naturalScroll);
    scrollSpeed = (j['scrollSpeed'] as num?)?.toDouble() ?? scrollSpeed;
    touchMode = v('touchMode', touchMode);
    haptics = v('haptics', haptics);
    showStats = v('showStats', showStats);
    keepScreenOn = v('keepScreenOn', keepScreenOn);
    phoneScreenOff = v('phoneScreenOff', phoneScreenOff);
    minimizeToTray = v('minimizeToTray', minimizeToTray);
    startWithWindows = v('startWithWindows', startWithWindows);
    if (j['remote'] is Map) remote = RemoteSettings.fromJson((j['remote'] as Map).cast<String, dynamic>());
  }

  Map<String, dynamic> videoOptions() => {
        'codec': codec,
        'fps': fps,
        'bitrate_mbps': bitrateMbps,
        'max_height': maxHeight,
        'jpeg_quality': 80,
        'ack': true, // flow control: the host never lets frames queue up
      };
}

class PeerView {
  PeerView(this.j);
  final Map<String, dynamic> j;
  String get id => j['id'] as String;
  String get name => j['name'] as String? ?? 'Device';
  String get platform => j['platform'] as String? ?? '?';
  bool get isPhone => platform == 'android' || platform == 'ios';

  /// When it last connected to this device, or this device to it.
  DateTime? get lastSeen {
    final ms = j['lastSeen'];
    return ms is num ? DateTime.fromMillisecondsSinceEpoch(ms.toInt()) : null;
  }
}

/// Everything the UI needs, in one place.
class AppState extends ChangeNotifier {
  AppState._();
  static final AppState instance = AppState._();

  late NodeHandle node;
  Map<String, dynamic> state = {};
  final ui = UiSettings();
  RemoteService? remote;
  WindowsEngine? engine;
  bool ready = false;
  String? fatal;
  String platform = Platform.isAndroid ? 'android' : (Platform.isWindows ? 'windows' : Platform.operatingSystem);
  bool get isDesktop => Platform.isWindows || Platform.isLinux || Platform.isMacOS;

  /// Incoming pairing requests waiting for the user.
  final List<Map<String, dynamic>> pairRequests = [];

  /// Code shown while we wait for the other device to approve.
  Map<String, dynamic>? outgoingPair;
  final Map<String, Map<String, dynamic>> transfers = {};
  final List<Map<String, dynamic>> engineSessions = [];
  final _toasts = StreamController<String>.broadcast();
  Stream<String> get toasts => _toasts.stream;
  final _pairEvents = StreamController<Map<String, dynamic>>.broadcast();
  Stream<Map<String, dynamic>> get pairEvents => _pairEvents.stream;
  final _sharedFiles = StreamController<List<String>>.broadcast();
  Stream<List<String>> get sharedFiles => _sharedFiles.stream;
  List<String> pendingShared = [];
  Map<String, dynamic> hostStatus = {};
  String? adbPath;

  /// Devices ticked on the home screen (send files to several at once, open several screens).
  final Set<String> selected = {};
  /// Result of the last reachability check on the selected route.
  final Map<String, bool> reach = {};

  /// What paired devices said about themselves at that check: `battery` (percent), `charging`.
  final Map<String, Map<String, dynamic>> peerStatus = {};
  final Map<String, DateTime> _statusAt = {};

  /// [id]'s battery charge and whether it's charging, if it told us in the last few minutes.
  (int, bool)? battery(String id) {
    final st = peerStatus[id], at = _statusAt[id];
    final level = st?['battery'];
    if (st == null || at == null || level is! num || level < 0) return null;
    if (DateTime.now().difference(at) > const Duration(minutes: 3)) return null;
    return (level.toInt(), st['charging'] == true);
  }
  bool refreshing = false;
  late SharedPreferences _prefs;
  Timer? _hostPoll;

  // ------------------------------------------------------------- getters --

  Map<String, dynamic> get me => (state['me'] as Map?)?.cast<String, dynamic>() ?? {};
  String get myName => me['name'] as String? ?? '';
  List<PeerView> get peers =>
      ((state['peers'] as List?) ?? []).map((e) => PeerView((e as Map).cast<String, dynamic>())).toList()
        ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
  List<Map<String, dynamic>> get nearby => [
        ...((state['usbUnpaired'] as List?) ?? []).map((e) => (e as Map).cast<String, dynamic>()),
        ...((state['nearby'] as List?) ?? []).map((e) => (e as Map).cast<String, dynamic>()),
      ];
  Map<String, dynamic> get nodeSettings => (state['settings'] as Map?)?.cast<String, dynamic>() ?? {};
  int get proxyPort => ((state['proxy'] as Map?)?['port'] as num?)?.toInt() ?? 0;
  String get proxyToken => (state['proxy'] as Map?)?['token'] as String? ?? '';
  List<Map<String, dynamic>> get sessions =>
      ((state['sessions'] as List?) ?? []).map((e) => (e as Map).cast<String, dynamic>()).toList();

  bool isWired(String id) => ((state['wired'] as List?) ?? []).contains(id);
  bool isWireless(String id) => ((state['wireless'] as Map?) ?? {}).containsKey(id);

  /// Its address on this network, while it announces itself here.
  String? lanAddress(String id) => ((state['wireless'] as Map?) ?? {})[id] as String?;
  bool isRemoteOnline(String id) => remote?.isOnline(id) ?? false;
  bool hasTunnel(String id) => ((state['tunnels'] as List?) ?? []).contains(id);

  /// PC: phones on this PC's cable whose direct-access helper runs (no prompts, screen-off control).
  bool isDirect(String id) => ((state['direct'] as List?) ?? []).contains(id);

  NetRoute get selectedRoute =>
      ui.mode == 'remote' ? NetRoute.remote : (ui.localKind == 'wired' ? NetRoute.wired : NetRoute.wireless);

  /// Reachable with the selected mode only: Local and Remote are separate.
  bool available(String id, [NetRoute? route]) {
    final r = route ?? selectedRoute;
    return switch (r) {
      NetRoute.wired => isWired(id),
      // [reach] holds the last check of the selected route only
      NetRoute.wireless => isWireless(id) || (r == selectedRoute && reach[id] == true),
      NetRoute.remote => isRemoteOnline(id) || hasTunnel(id),
    };
  }

  /// The proxy always uses exactly the selected route.
  String? routeFor(String id) => selectedRoute.name;

  /// Pull-to-refresh: rescan the LAN / USB, ping remote presence and test
  /// every paired device on the selected route, so the status is real.
  ///
  /// A check takes a while (up to 6 s per device that doesn't answer). One already
  /// running for the selected route is shared; one for a route since left is
  /// overtaken, and its results are dropped.
  Future<void> refresh() {
    final route = selectedRoute;
    final running = _refreshing;
    if (running != null && _refreshRoute == route) return running;
    final gen = ++_refreshGen;
    _refreshRoute = route;
    refreshing = true;
    notifyListeners();
    return _refreshing = _check(route, gen);
  }

  Future<void>? _refreshing;
  NetRoute? _refreshRoute;
  int _refreshGen = 0;

  Future<void> _check(NetRoute route, int gen) async {
    try {
      await node.call('scan');
      if (route == NetRoute.remote) {
        await remote?.refresh();
      } else {
        final r = await node.call('probeAll', {'route': route.name}) as Map;
        if (gen == _refreshGen) {
          reach
            ..clear()
            ..addAll((r['reach'] as Map).cast<String, bool>());
          final now = DateTime.now();
          (r['status'] as Map).forEach((id, st) => peerStatus[id as String] = (st as Map).cast<String, dynamic>());
          for (final id in (r['status'] as Map).keys) {
            _statusAt[id as String] = now;
          }
        }
      }
    } catch (_) {
    } finally {
      if (gen == _refreshGen) {
        _refreshing = null;
        refreshing = false;
        notifyListeners();
      }
    }
  }

  // ---------------------------------------------------------------- init --

  Future<void> init() async {
    _prefs = await SharedPreferences.getInstance();
    try {
      final s = _prefs.getString('ui_settings');
      if (s != null) ui.apply(decodeJsonObject(s));
    } catch (_) {}

    final support = await getApplicationSupportDirectory();
    String name;
    String receiveDir;
    String? adb;
    if (Platform.isAndroid) {
      final info = await AndroidBridge.info();
      name = '${info['manufacturer'] ?? ''} ${info['model'] ?? 'Android'}'.trim();
      if (name.toLowerCase().startsWith('google ')) name = name.substring(7);
      receiveDir = '${info['downloads'] ?? '/storage/emulated/0/Download'}/Ecosystem';
    } else {
      name = Platform.localHostname;
      final home = Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'] ?? support.path;
      receiveDir = '$home${Platform.pathSeparator}Downloads${Platform.pathSeparator}Ecosystem';
      if (Platform.isWindows) adb = findAdb('${File(Platform.resolvedExecutable).parent.path}\\adb');
      adbPath = adb;
    }

    try {
      node = await NodeHandle.spawn(NodeConfig(
        dataDir: '${support.path}${Platform.pathSeparator}node',
        platform: platform,
        defaultName: name,
        defaultReceiveDir: receiveDir,
        adbPath: adb,
        usbProbe: Platform.isAndroid,
      ));
    } catch (e) {
      fatal = e.toString().contains('47800') || e.toString().contains('Address already in use') ||
              e.toString().contains('errno = 10048')
          ? 'Ecosystem is already running on this device (port ${Eco.tcpPort} is busy).'
          : 'Could not start: $e';
      notifyListeners();
      return;
    }
    state = node.initialState;
    node.events.listen(_onNodeEvent);
    await node.call('route', {'route': selectedRoute.name});

    // Remote mode (diagnostics go to remote.log)
    final logFile = File('${support.path}${Platform.pathSeparator}remote.log');
    remoteLog = (m) {
      final line = '${DateTime.now().toIso8601String().substring(11, 23)} $m';
      debugPrint('[remote] $line');
      try {
        logFile.writeAsStringSync('$line\n', mode: FileMode.append);
      } catch (_) {}
    };
    remote = RemoteService(
      myId: me['id'] as String,
      myName: myName,
      nodePort: () => (me['port'] as num?)?.toInt() ?? Eco.tcpPort,
      registerTunnel: (id, port) async {
        await node.call('tunnel', {'id': id, 'port': port});
      },
      onChange: notifyListeners,
    )..settings = ui.remote;
    unawaited(_startRemote());

    if (Platform.isWindows) {
      engine = WindowsEngine(onEvent: _onEngineEvent);
      unawaited(engine!.start());
    } else if (Platform.isAndroid) {
      await AndroidBridge.startService();
      await AndroidBridge.multicastLock(true);
      final host = await AndroidBridge.startHost();
      if (host != null) await node.call('engine', {'port': host['port'], 'token': host['token']});
      AndroidBridge.events.listen(_onAndroidEvent);
      final shared = await AndroidBridge.takeSharedFiles();
      if (shared.isNotEmpty) {
        pendingShared = shared;
        _sharedFiles.add(shared);
      }
      await refreshHostStatus();
      _hostPoll = Timer.periodic(const Duration(seconds: 4), (_) => refreshHostStatus());
    }
    final t = await node.call('transfers') as List;
    for (final e in t) {
      final m = (e as Map).cast<String, dynamic>();
      transfers[m['id'] as String] = m;
    }
    ready = true;
    notifyListeners();
    unawaited(refresh());
    _statusTimer = Timer.periodic(const Duration(seconds: 20), (_) => refresh());
  }

  Timer? _statusTimer;

  Future<void> _startRemote() async {
    final r = remote;
    if (r == null) return;
    if (!ui.remote.enabled) {
      await r.stop();
      return;
    }
    final secrets = (await node.call('peerSecret') as Map).cast<String, String>();
    await r.start(secrets);
  }

  Future<void> refreshHostStatus() async {
    if (!Platform.isAndroid) return;
    final s = await AndroidBridge.hostStatus();
    if (!mapEquals(s, hostStatus)) {
      if (s['batteryLevel'] != hostStatus['batteryLevel'] || s['charging'] != hostStatus['charging']) {
        // paired devices see it on this phone's card
        try {
          await node.call('deviceStatus', {'battery': s['batteryLevel'], 'charging': s['charging']});
        } catch (_) {}
      }
      hostStatus = s;
      notifyListeners();
    }
  }

  // -------------------------------------------------------------- events --

  void _onNodeEvent(NodeEvent e) {
    switch (e.name) {
      case 'state':
        final oldPeers = (state['peers'] as List?)?.length;
        final oldControl = nodeSettings['allowControl'];
        state = e.data;
        if (Platform.isAndroid && nodeSettings['allowControl'] != oldControl && nodeSettings['allowControl'] is bool) {
          AndroidBridge.setAllowControl(nodeSettings['allowControl'] as bool);
        }
        selected.removeWhere((id) => !peers.any((p) => p.id == id));
        if (oldPeers != (state['peers'] as List?)?.length) unawaited(_refreshRemotePeers());
        remote?.myName = myName;
      case 'pair_request':
        pairRequests.add(e.data);
        _pairEvents.add({'type': 'request', ...e.data});
      case 'pair_request_closed':
        pairRequests.removeWhere((r) => r['req'] == e.data['req']);
        _pairEvents.add({'type': 'request_closed', ...e.data});
      case 'pair_code':
        outgoingPair = e.data;
        _pairEvents.add({'type': 'code', ...e.data});
      case 'paired':
        _toasts.add('Paired with ${e.data['name']}');
        unawaited(_refreshRemotePeers());
      case 'transfer':
        transfers[e.data['id'] as String] = e.data;
        if (e.data['state'] == 'failed' && e.data['direction'] != 'incoming') {
          _toasts.add('Transfer failed: ${e.data['error']}');
        }
        if (e.data['state'] == 'done' && e.data['direction'] == 'send') {
          _toasts.add('Sent ${e.data['files']} file(s) to ${e.data['peerName']}');
        }
      case 'notice':
        _toasts.add(e.data['message'] as String? ?? '');
      case 'received':
        final files = (e.data['files'] as List).length;
        _toasts.add('Received $files file(s) from ${e.data['peerName']}');
        if (Platform.isAndroid) {
          AndroidBridge.notify('Files received', '$files file(s) from ${e.data['peerName']} → ${e.data['dir']}');
        }
    }
    notifyListeners();
  }

  Future<void> _refreshRemotePeers() async {
    final secrets = (await node.call('peerSecret') as Map).cast<String, String>();
    remote?.setPeers(secrets);
    remote?.pingAll();
  }

  void _onEngineEvent(Map<String, dynamic> ev) {
    switch (ev['event']) {
      case 'ready':
        node.call('engine', {'port': engine!.hostPort, 'token': engine!.token});
      case 'files_dropped':
        final id = ev['id'] as String?;
        if (id != null) sendFiles(id, (ev['paths'] as List).cast<String>());
      case 'viewer_closed':
        break;
    }
    notifyListeners();
  }

  void _onAndroidEvent(Map<String, dynamic> ev) {
    switch (ev['event']) {
      case 'shared_files':
        pendingShared = (ev['paths'] as List).cast<String>();
        _sharedFiles.add(pendingShared);
      case 'host':
        refreshHostStatus();
    }
    notifyListeners();
  }

  // ------------------------------------------------------------- actions --

  @visibleForTesting
  set debugPrefs(SharedPreferences prefs) => _prefs = prefs;

  Future<void> saveUi() async {
    await _prefs.setString('ui_settings', jsonEncode(ui.toJson()));
    notifyListeners();
  }

  Future<void> setMode(String mode, {String? localKind}) async {
    final before = selectedRoute;
    ui.mode = mode;
    if (localKind != null) ui.localKind = localKind;
    if (selectedRoute == before) return;
    reach.clear();
    notifyListeners(); // the switch and every device card follow at once
    unawaited(saveUi());
    try {
      await node.call('route', {'route': selectedRoute.name});
    } catch (_) {}
    unawaited(refresh()); // also scans
    if (mode == 'remote') remote?.pingAll();
  }

  /// Turns Remote (connections over the internet) on or off on this device.
  Future<void> setRemoteEnabled(bool on) async {
    ui.remote.enabled = on;
    notifyListeners();
    await updateRemoteSettings();
    notifyListeners();
  }

  Future<void> updateRemoteSettings() async {
    remote?.settings = ui.remote;
    await saveUi();
    await remote?.stop();
    await _startRemote();
  }

  Future<void> scan() => refresh();

  Future<Map<String, dynamic>> pair(String host, int port) async {
    outgoingPair = null;
    try {
      final r = await node.call('pair', {'host': host, 'port': port});
      return (r as Map).cast<String, dynamic>();
    } finally {
      outgoingPair = null;
      notifyListeners();
    }
  }

  Future<void> cancelPair() => node.call('cancelPair');

  Future<void> answerPair(String req, bool accept) async {
    await node.call('answerPair', {'req': req, 'accept': accept});
    pairRequests.removeWhere((r) => r['req'] == req);
    notifyListeners();
  }

  Future<void> unpair(String id) async {
    await remote?.disconnect(id);
    await node.call('unpair', {'id': id});
  }

  Future<void> renameDevice(String name) => node.call('rename', {'name': name});
  Future<void> renamePeer(String id, String name) => node.call('renamePeer', {'id': id, 'name': name});

  Future<void> updateNodeSettings(Map<String, dynamic> s) => node.call('settings', s);

  /// Makes sure the device can be reached with the selected mode (opens the
  /// remote tunnel first in Remote mode). Throws a readable error.
  Future<void> prepare(String id) async {
    if (ui.mode == 'remote') {
      final r = remote;
      if (r == null || !ui.remote.enabled) throw Exception('Remote mode is turned off in Settings');
      if (!r.isConnected(id)) await r.connect(id);
    }
  }

  Future<String> sendFiles(String id, List<String> paths, {String? dest}) async {
    await prepare(id);
    return await node.call('send', {'id': id, 'paths': paths, 'dest': dest}) as String;
  }

  Future<String> download(String id, List<String> paths, [String? dir]) async {
    await prepare(id);
    return await node.call('download', {'id': id, 'paths': paths, 'dir': dir}) as String;
  }

  Future<Map<String, dynamic>> files(String id, Map<String, dynamic> req) async {
    await prepare(id);
    final r = await node.call('files', {'id': id, 'req': req});
    return (r as Map).cast<String, dynamic>();
  }

  Future<void> cancelTransfer(String id) => node.call('cancelTransfer', {'id': id});

  Future<void> clearTransfers() async {
    await node.call('clearTransfers');
    transfers.removeWhere((_, t) => t['state'] != 'running');
    notifyListeners();
  }

  /// Can [t] (a transfer that failed or was cancelled) be started again?
  static bool canRetry(Map<String, dynamic> t) =>
      (t['state'] == 'failed' || t['state'] == 'cancelled') &&
      (t['direction'] == 'send' || t['direction'] == 'receive') &&
      t['peer'] is String &&
      (t['sources'] as List?)?.isNotEmpty == true;

  final _retrying = <String>{}; // transfers being started again (a double click starts one)

  /// Starts [t] again from the beginning; the new transfer takes its place in the list.
  /// Throws a readable error when the device can't be reached.
  Future<void> retryTransfer(Map<String, dynamic> t) async {
    final id = t['id'] as String;
    if (!canRetry(t) || !_retrying.add(id)) return;
    try {
      final peer = t['peer'] as String;
      final sources = (t['sources'] as List).cast<String>();
      if (t['direction'] == 'send') {
        await sendFiles(peer, sources, dest: t['dest'] as String?);
      } else {
        await download(peer, sources, t['dest'] as String?);
      }
      await node.call('clearTransfers', {'id': id});
      transfers.remove(id);
      notifyListeners();
    } finally {
      _retrying.remove(id);
    }
  }

  /// Files to send that came from outside the app (share sheet, Explorer "Send to").
  void offerFiles(List<String> paths) {
    final files = paths.map((p) => p.trim()).where((p) => p.isNotEmpty && FileSystemEntity.typeSync(p) != FileSystemEntityType.notFound).toList();
    if (files.isEmpty) return;
    pendingShared = files;
    _sharedFiles.add(files);
  }

  /// Sends the same files to several devices at once (each transfer runs in parallel).
  Future<int> sendToMany(Iterable<String> ids, List<String> paths) async {
    var ok = 0;
    await Future.wait(ids.map((id) async {
      try {
        await sendFiles(id, paths);
        ok++;
      } catch (e) {
        final name = peers.where((p) => p.id == id).map((p) => p.name).firstOrNull ?? 'device';
        _toasts.add('$name: ${e.toString().replaceFirst('Exception: ', '')}');
      }
    }));
    return ok;
  }

  void toggleSelected(String id) {
    if (!selected.remove(id)) selected.add(id);
    notifyListeners();
  }

  void chooseMode(String mode, {String? localKind}) => unawaited(setMode(mode, localKind: localKind));

  void toast(String msg) => _toasts.add(msg);

  Future<void> shutdown() async {
    _hostPoll?.cancel();
    _statusTimer?.cancel();
    await engine?.stop();
    await remote?.stop();
  }
}
