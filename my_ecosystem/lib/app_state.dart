import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState, WidgetsBinding, WidgetsBindingObserver;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'core/constants.dart';
import 'core/node/isolate.dart';
import 'core/node/node.dart';
import 'core/node/usb.dart';
import 'core/quickdrop.dart';
import 'core/remote.dart';
import 'platform/android_bridge.dart';
import 'platform/windows_engine.dart';
import 'platform/windows_shell.dart';
import 'platform/windows_startup.dart';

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
  bool phoneScreenOff = false; // start with the phone's screen off while a PC controls it (the viewer's button turns it off)
  bool sound = true; // play the sound of the device on show
  // desktop
  bool minimizeToTray = true;
  bool startWithWindows = false;
  bool explorerMenu = true; // right-click "Send with Ecosystem" in Explorer
  // a phone as this PC's webcam ("Ecosystem Camera"): which one, and how
  String? webcamPeer;
  String webcamFacing = 'front'; // front | back
  bool webcamMirror = false;
  int webcamTurn = 0; // clockwise degrees on top of how the phone is held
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
        'phoneScreenOffAtStart': phoneScreenOff,
        'sound': sound,
        'minimizeToTray': minimizeToTray,
        'startWithWindows': startWithWindows,
        'explorerMenu': explorerMenu,
        'webcamPeer': webcamPeer,
        'webcamFacing': webcamFacing,
        'webcamMirror': webcamMirror,
        'webcamTurn': webcamTurn,
        'remote': remote.toJson(),
        'videoV': 3,
      };

  void apply(Map<String, dynamic> j) {
    T v<T>(String k, T d) => j[k] is T ? j[k] as T : d;
    mode = v('mode', mode);
    localKind = v('localKind', localKind);
    codec = v('codec', codec);
    // Before v2 an H.264 bug (a keyframe every third frame) blurred the picture, which
    // made compatibility mode look like the better choice; before v3 a slow link could
    // save it by itself (see RemoteScreen._fallbackToJpeg). Give H.264 another go, once.
    if ((j['videoV'] as num? ?? 0) < 3 && codec == 'jpeg') codec = 'h264';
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
    // a new key: the old one saved `true` for everyone, when that was the default
    phoneScreenOff = v('phoneScreenOffAtStart', phoneScreenOff);
    sound = v('sound', sound);
    minimizeToTray = v('minimizeToTray', minimizeToTray);
    startWithWindows = v('startWithWindows', startWithWindows);
    explorerMenu = v('explorerMenu', explorerMenu);
    webcamPeer = j['webcamPeer'] is String ? j['webcamPeer'] as String : null;
    webcamFacing = v('webcamFacing', webcamFacing);
    webcamMirror = v('webcamMirror', webcamMirror);
    webcamTurn = (j['webcamTurn'] as num?)?.toInt() ?? webcamTurn;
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

/// Something handed to Ecosystem to pass on: files, or else a piece of text.
class SharedContent {
  const SharedContent({this.paths = const [], this.text});
  final List<String> paths;
  final String? text;
  bool get isText => paths.isEmpty && text != null;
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
class AppState extends ChangeNotifier with WidgetsBindingObserver {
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

  /// This app's version (pubspec.yaml's `version`, without the build number); '' until known.
  String appVersion = '';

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
  final _shared = StreamController<SharedContent>.broadcast();

  /// Files (or text) handed to Ecosystem from outside: the share sheet, Explorer.
  Stream<SharedContent> get shared => _shared.stream;
  Map<String, dynamic> hostStatus = {};
  String? adbPath;

  /// Windows: whether, and what, Windows starts at sign-in.
  StartupState startup = const StartupState();

  /// Turns starting with Windows on or off; false if Windows refused.
  Future<bool> setStartWithWindows(bool on) async {
    final ok = await WindowsStartup.set(on);
    startup = await WindowsStartup.read();
    ui.startWithWindows = startup.on;
    await saveUi();
    return ok && startup.on == on;
  }

  /// Windows: Explorer's right-click "Send with Ecosystem" is there.
  bool explorerMenu = false;

  Future<void> refreshExplorerMenu() async {
    explorerMenu = await WindowsShellMenu.isRegistered();
    notifyListeners();
  }

  Future<bool> setExplorerMenu(bool on) async {
    final ok = await WindowsShellMenu.set(on);
    ui.explorerMenu = on;
    await saveUi();
    await refreshExplorerMenu();
    return ok;
  }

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

  /// Who shows this phone's desktop (DeX) right now: the PCs' names.
  List<String> get dexViewers => [
        for (final s in sessions)
          if (s['ch'] == Ch.video && s['display'] == 'dex') '${s['peerName']}',
      ];

  bool get dexOn => dexViewers.isNotEmpty;

  bool isWired(String id) => ((state['wired'] as List?) ?? []).contains(id);
  bool isWireless(String id) => ((state['wireless'] as Map?) ?? {}).containsKey(id);

  /// Its address on this network, while it announces itself here.
  String? lanAddress(String id) => ((state['wireless'] as Map?) ?? {})[id] as String?;
  bool isRemoteOnline(String id) => remote?.isOnline(id) ?? false;
  bool hasTunnel(String id) => ((state['tunnels'] as List?) ?? []).contains(id);

  /// A phone's direct access (no prompts, real touch, screen-off control, its sound): set up
  /// by this PC on its cable, or as the phone itself last said (it ends when the phone restarts).
  bool isDirect(String id) {
    final setUpHere = ((state['direct'] as List?) ?? []).contains(id);
    if (setUpHere && isWired(id)) return true;
    final said = peerDirect(id);
    return said != null ? (said == 'on' || said == 'standby') : setUpHere;
  }

  /// What a phone last said about its direct access: `on`, `standby` (not running this
  /// moment; the phone starts it again itself when a session needs it), `restarted` (the
  /// phone restarted since), `never`, `updated`, `stopped`, `stopped_here`, `off` (control
  /// turned off), or null.
  String? peerDirect(String id) {
    final at = _statusAt[id];
    if (at == null || DateTime.now().difference(at) > const Duration(minutes: 10)) return null;
    return peerStatus[id]?['direct'] as String?;
  }

  /// Whether [id] (a phone) lets paired devices find it, as it last said (null: unknown).
  bool? peerFindable(String id) => peerStatus[id]?['find'] as bool?;

  /// PC: why direct access isn't on for a phone on this cable (`control_off`, `old_app`, `failed`).
  String? directProblem(String id) => ((state['directProblem'] as Map?) ?? {})[id] as String?;

  /// A phone on this PC's adb (cable or network) runs an older Ecosystem than this one: its build.
  int? appOutdated(String id) => (((state['appOutdated'] as Map?) ?? {})[id] as num?)?.toInt();

  /// Installs this PC's version of Ecosystem on that phone, over adb; null when done, else why not.
  Future<String?> installApp(String id) async => await node.call('installApp', {'peer': id}) as String?;

  /// PC: phones plugged in that still wait for "Allow USB debugging?" to be accepted.
  int get usbUnauthorized => (state['usbUnauthorized'] as num?)?.toInt() ?? 0;

  /// This phone lets paired devices find it.
  bool get allowFind => nodeSettings['allowFind'] == true;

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
    String? apkDir;
    var build = 0;
    try {
      appVersion = (await PackageInfo.fromPlatform()).version;
    } catch (_) {}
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
      // the phone app's APKs, as the build lays them out: next to this app, or one folder up
      final exeDir = File(Platform.resolvedExecutable).parent;
      for (final d in [exeDir.path, exeDir.parent.path]) {
        if (File('$d${Platform.pathSeparator}Ecosystem-Android.apk').existsSync() ||
            File('$d${Platform.pathSeparator}Ecosystem-Android-x86_64.apk').existsSync()) {
          apkDir = d;
          break;
        }
      }
      try {
        build = int.tryParse((await PackageInfo.fromPlatform()).buildNumber) ?? 0;
      } catch (_) {}
    }

    try {
      node = await NodeHandle.spawn(NodeConfig(
        dataDir: '${support.path}${Platform.pathSeparator}node',
        platform: platform,
        defaultName: name,
        defaultReceiveDir: receiveDir,
        adbPath: adb,
        usbProbe: Platform.isAndroid,
        appBuild: build,
        apkDir: apkDir,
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
      // An entry left by another build would start that program at sign-in, not this one.
      unawaited(WindowsStartup.heal(wanted: ui.startWithWindows).then((st) {
        startup = st;
        notifyListeners();
      }));
      unawaited(WindowsShellMenu.heal(wanted: ui.explorerMenu).then((_) => refreshExplorerMenu()));
    } else if (Platform.isAndroid) {
      await AndroidBridge.startService();
      await AndroidBridge.multicastLock(true);
      final host = await AndroidBridge.startHost();
      if (host != null) await node.call('engine', {'port': host['port'], 'token': host['token']});
      // the node's setting decides; the native side follows it
      unawaited(AndroidBridge.setFindEnabled(allowFind));
      AndroidBridge.events.listen(_onAndroidEvent);
      unawaited(_takeShared());
      await refreshHostStatus();
    }
    final t = await node.call('transfers') as List;
    for (final e in t) {
      final m = (e as Map).cast<String, dynamic>();
      transfers[m['id'] as String] = m;
    }
    ready = true;
    notifyListeners();
    WidgetsBinding.instance.addObserver(this);
    QuickDrop.instance.addListener(_onQuickDrop);
    inFront = _front(WidgetsBinding.instance.lifecycleState);
    _pace();
    unawaited(refresh());
  }

  Timer? _statusTimer;

  // -------------------------------------------------------------- pacing --
  //
  // Out of sight the app looks around far less often: the device list check, this phone's
  // status, network scans (each one wakes every device on the network) and Remote presence.
  // Everything still answers at once: connections, transfers, pairing, finding.

  /// The app is on screen (Windows: its window shows; Android: it's in front).
  bool inFront = true;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final front = _front(state);
    if (front == inFront || !ready) return;
    inFront = front;
    _pace();
    if (front) {
      unawaited(refreshHostStatus());
      unawaited(refresh());
    }
  }

  // No state yet: on Android, started by the service with no screen; on Windows, unknown
  // (nothing reported so far), so treated as shown.
  static bool _front(AppLifecycleState? s) =>
      s == null ? !Platform.isAndroid : s == AppLifecycleState.resumed || s == AppLifecycleState.inactive;

  void _pace() {
    _statusTimer?.cancel();
    _statusTimer = inFront ? Timer.periodic(const Duration(seconds: 20), (_) => refresh()) : null;
    if (Platform.isAndroid) {
      _hostPoll?.cancel();
      _hostPoll = Timer.periodic(Duration(seconds: inFront ? 4 : 60), (_) => refreshHostStatus());
      // broadcasts reach the app only while it holds this; unicast (what paired devices
      // send to a known address) always does
      unawaited(AndroidBridge.multicastLock(inFront));
    }
    unawaited(node.call('background', {'on': !inFront}).then((_) {}, onError: (_) {}));
    remote?.background = !inFront;
  }

  bool _quickDropOn = false;

  /// QuickDrop shares: the phone stays awake, its Wi-Fi without naps, until it stops.
  void _onQuickDrop() {
    _syncTransferLock();
    final on = QuickDrop.instance.running;
    if (on == _quickDropOn || !Platform.isAndroid) return;
    _quickDropOn = on;
    unawaited(AndroidBridge.quickDropWifi(on));
  }

  bool _transferring = false;
  DateTime _transferLockAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// Android: keeps the processor running while a transfer runs (the lock times out by itself
  /// after 10 minutes, so it's renewed every few).
  void _syncTransferLock() {
    if (!Platform.isAndroid) return;
    final busy = transfers.values.any((t) => t['state'] == 'running') || QuickDrop.instance.running;
    final now = DateTime.now();
    if (busy == _transferring && (!busy || now.difference(_transferLockAt) < const Duration(minutes: 3))) return;
    _transferring = busy;
    _transferLockAt = now;
    unawaited(AndroidBridge.transferring(busy));
  }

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
    await _shareStatus(s);
    if (!mapEquals(s, hostStatus)) {
      hostStatus = s;
      notifyListeners();
    }
  }

  Map<String, dynamic> _sharedStatus = const {};

  /// What paired devices see about this phone: its battery, its direct access, whether it may be found.
  Future<void> _shareStatus(Map<String, dynamic> s) async {
    final status = {
      'battery': s['batteryLevel'],
      'charging': s['charging'],
      'direct': s['directState'],
      'find': allowFind,
    };
    if (mapEquals(status, _sharedStatus)) return;
    _sharedStatus = status;
    try {
      await node.call('deviceStatus', status);
    } catch (_) {}
  }

  /// Android: paired devices may find this phone (location, camera, microphone).
  Future<void> setAllowFind(bool on) async {
    await updateNodeSettings({'allowFind': on});
    if (Platform.isAndroid) {
      await AndroidBridge.setFindEnabled(on);
      await refreshHostStatus();
    }
  }

  /// Android: stay reachable with the screen off (keeps the processor awake; costs some battery).
  Future<void> setStayAwake(bool on) async {
    await AndroidBridge.setStayAwake(on);
    await refreshHostStatus();
  }

  // --------------------------------------------------------------- sound --

  final _sound = StreamController<Map<String, dynamic>>.broadcast();

  /// Events of sound being played here: `id`, `state` (open / playing / status / error / closed).
  Stream<Map<String, dynamic>> get soundEvents => _sound.stream;

  /// Plays [peerId]'s sound on this device ([source]: `output` = what it plays, `mic` = its
  /// microphone, for finding a lost phone). Stop it with [stopListening] and the same [listenId].
  ///
  /// [ask]: sound without the screen; a phone without direct access may show Android's
  /// share prompt for it (the only way Android lets an app record what it plays).
  Future<void> listen(String listenId, String peerId, {String source = 'output', bool ask = false, String? device}) async {
    await prepare(peerId);
    final hello = {
      'token': proxyToken,
      'device': peerId,
      'route': routeFor(peerId),
      'ch': Ch.audio,
      'source': source,
      if (ask) 'ask': true,
      // over the internet: lighter, still clear (Opus)
      'bitrate_kbps': source == 'mic' ? 32 : (selectedRoute == NetRoute.remote ? 64 : 128),
    };
    if (Platform.isWindows) {
      final e = engine;
      if (e == null || e.status != 'running') throw Exception('Ecosystem’s sound engine isn’t running on this PC yet');
      e.listen(listenId, proxyPort, hello, device: device);
    } else if (Platform.isAndroid) {
      await AndroidBridge.listenStart(listenId, proxyPort, jsonEncode(hello));
    }
  }

  Future<void> stopListening(String listenId) async {
    if (Platform.isWindows) {
      engine?.stopListening(listenId);
    } else if (Platform.isAndroid) {
      await AndroidBridge.listenStop(listenId);
    }
  }

  // ------------------------------------------------------------- webcam --

  /// Windows: the engine's word on "Ecosystem Camera": `state` (off / ready / wanted /
  /// starting / live / error), `message`, `fps`.
  Map<String, dynamic> webcam = const {'state': 'off'};

  /// Windows: `camera` (this build has it), `cable` (a virtual audio cable's name, or null).
  Map<String, dynamic> webcamInfo = const {};

  /// Windows: whose microphone plays into the audio cable now (until Ecosystem closes), and
  /// how that's going (`audio` events: open / playing / error / closed).
  String? micPeer;
  Map<String, dynamic> micState = const {};

  String? get audioCable => Platform.isWindows ? webcamInfo['cable'] as String? : null;

  /// Turns [peerId]'s camera into this PC's camera (null: off, and out of apps' lists).
  /// It stays on across restarts; the phone's camera itself is opened only while an app
  /// here uses Ecosystem Camera.
  Future<void> setWebcam(String? peerId) async {
    ui.webcamPeer = peerId;
    webcam = {'state': peerId == null ? 'off' : 'ready'};
    await saveUi();
    if (peerId == null) {
      engine?.stopWebcam(forget: true);
    } else {
      _armWebcam();
    }
  }

  Future<void> setWebcamOptions({String? facing, bool? mirror, int? turn}) async {
    final otherCamera = facing != null && facing != ui.webcamFacing;
    if (facing != null) ui.webcamFacing = facing;
    if (mirror != null) ui.webcamMirror = mirror;
    if (turn != null) ui.webcamTurn = turn % 360;
    await saveUi();
    _armWebcam();
    if (otherCamera) engine?.webcamRestart();
  }

  void checkWebcamInfo() => engine?.webcamInfo();

  void _armWebcam() {
    final id = ui.webcamPeer, e = engine;
    if (id == null || e == null || e.status != 'running') return;
    final name = peers.where((p) => p.id == id).map((p) => p.name).firstOrNull ?? 'the phone';
    e.webcam(id: id, name: name, mirror: ui.webcamMirror, turn: ui.webcamTurn);
  }

  /// An app started using Ecosystem Camera: the phone's camera channel, on the route in use.
  Future<void> _webcamWanted() async {
    final id = ui.webcamPeer, e = engine;
    if (id == null || e == null) return;
    try {
      await prepare(id);
      final remote = selectedRoute == NetRoute.remote;
      e.webcamOpen(proxyPort, {
        'token': proxyToken,
        'device': id,
        'route': routeFor(id),
        'ch': Ch.video,
        'source': 'camera',
        'facing': ui.webcamFacing,
        'codec': 'h264',
        'fps': 30,
        'bitrate_mbps': remote ? 2.5 : 8.0,
        'max_height': 0,
        'ack': true,
        if (remote) ...{'remote': true, 'start_mbps': 1.2},
      });
    } catch (err) {
      e.webcamFailed(err.toString().replaceFirst('Exception: ', ''));
    }
  }

  /// Windows: [peerId]'s microphone into the audio cable, so apps here can take "CABLE Output"
  /// as their microphone, until [stopPhoneMic] or Ecosystem closes.
  Future<void> startPhoneMic(String peerId) async {
    final cable = audioCable;
    if (cable == null) throw Exception('Install a virtual audio cable (VB-CABLE) first');
    if (micPeer != null && micPeer != peerId) await stopPhoneMic();
    micPeer = peerId;
    micState = {'state': 'starting'};
    notifyListeners();
    try {
      await listen('mic:$peerId', peerId, source: 'mic', device: cable);
    } catch (_) {
      micPeer = null;
      micState = const {};
      notifyListeners();
      rethrow;
    }
  }

  Future<void> stopPhoneMic() async {
    final p = micPeer;
    micPeer = null;
    micState = const {};
    notifyListeners();
    if (p != null) await stopListening('mic:$p');
  }

  // -------------------------------------------------------------- events --

  void _onNodeEvent(NodeEvent e) {
    switch (e.name) {
      case 'state':
        final oldPeers = (state['peers'] as List?)?.length;
        final oldControl = nodeSettings['allowControl'];
        final oldFind = nodeSettings['allowFind'];
        state = e.data;
        if (Platform.isAndroid && nodeSettings['allowControl'] != oldControl && nodeSettings['allowControl'] is bool) {
          AndroidBridge.setAllowControl(nodeSettings['allowControl'] as bool);
        }
        if (Platform.isAndroid && nodeSettings['allowFind'] != oldFind) {
          // the native side shows / logs finding and asks Android for what it needs
          AndroidBridge.setFindEnabled(allowFind);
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
        _syncTransferLock();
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
        _armWebcam(); // after a restart of the engine too
        engine!.webcamInfo();
      case 'webcam':
        webcam = ev;
        if (ev['state'] == 'wanted') unawaited(_webcamWanted());
      case 'webcam_info':
        webcamInfo = ev;
      case 'files_dropped':
        final id = ev['id'] as String?;
        if (id != null) sendFiles(id, (ev['paths'] as List).cast<String>());
      case 'viewer_closed':
        break;
      case 'audio':
        _sound.add(ev);
        if (micPeer != null && ev['id'] == 'mic:$micPeer') {
          micState = ev;
          if (ev['state'] == 'closed' && micState['state'] != 'error') micPeer = null;
          if (ev['state'] == 'error') micPeer = null;
          break;
        }
        return;
    }
    notifyListeners();
  }

  void _onAndroidEvent(Map<String, dynamic> ev) {
    switch (ev['event']) {
      case 'shared':
        unawaited(_takeShared());
      case 'host' || 'permissions':
        refreshHostStatus();
      case 'audio':
        _sound.add(ev);
        return;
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
    await _prefs.remove('find_last_$id');
  }

  /// Where a phone last said it was (kept on this device only, for when it's offline):
  /// `lat`, `lng`, `acc` (m), `time` (ms), `provider`.
  Map<String, dynamic>? lastLocation(String id) {
    final s = _prefs.getString('find_last_$id');
    if (s == null) return null;
    try {
      return decodeJsonObject(s);
    } catch (_) {
      return null;
    }
  }

  Future<void> saveLastLocation(String id, Map<String, dynamic> loc) => _prefs.setString(
      'find_last_$id', jsonEncode({for (final k in const ['lat', 'lng', 'acc', 'time', 'provider']) k: loc[k]}));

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
    final files = paths
        .map((p) => p.trim())
        .where((p) => p.isNotEmpty && FileSystemEntity.typeSync(p) != FileSystemEntityType.notFound)
        .toSet()
        .toList();
    if (files.isEmpty) return;
    _shared.add(SharedContent(paths: files));
  }

  /// Android: what another app shared with Ecosystem (a file, several, or a link).
  Future<void> _takeShared() async {
    final (paths, text) = await AndroidBridge.takeShared();
    if (paths.isNotEmpty) {
      _shared.add(SharedContent(paths: paths));
    } else if (text != null && text.trim().isNotEmpty) {
      _shared.add(SharedContent(text: text.trim()));
    }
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
