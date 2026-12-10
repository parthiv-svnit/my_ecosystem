import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../auth.dart';
import '../conn.dart';
import '../constants.dart';
import '../discovery.dart';
import '../identity.dart';
import '../peers.dart';
import 'files.dart';
import 'usb.dart';

/// User-adjustable behaviour of this device.
class NodeSettings {
  NodeSettings({
    required this.receiveDir,
    this.allowControl = true,
    this.allowBrowse = true,
    this.allowFind = false,
    this.lanes = 4,
  });

  String receiveDir;
  bool allowControl;
  bool allowBrowse;

  /// Paired devices may find this phone: its location, camera and microphone (off until turned on).
  bool allowFind;
  int lanes;

  Map<String, dynamic> toJson() => {
        'receiveDir': receiveDir,
        'allowControl': allowControl,
        'allowBrowse': allowBrowse,
        'allowFind': allowFind,
        'lanes': lanes,
      };

  void apply(Map<String, dynamic> j) {
    if (j['receiveDir'] is String && (j['receiveDir'] as String).isNotEmpty) receiveDir = j['receiveDir'] as String;
    if (j['allowControl'] is bool) allowControl = j['allowControl'] as bool;
    if (j['allowBrowse'] is bool) allowBrowse = j['allowBrowse'] as bool;
    if (j['allowFind'] is bool) allowFind = j['allowFind'] as bool;
    if (j['lanes'] is num) lanes = (j['lanes'] as num).toInt().clamp(1, 8);
  }
}

/// Local screen engine: the Python engine on Windows, the Kotlin service on Android.
class EngineEndpoint {
  EngineEndpoint(this.port, this.token);
  final int port;
  final String token;
}

class NodeConfig {
  NodeConfig({
    required this.dataDir,
    required this.platform,
    required this.defaultName,
    required this.defaultReceiveDir,
    this.port = Eco.tcpPort,
    this.adbPath,
    this.usbProbe = false,
    this.discovery = true,
    this.appBuild = 0,
    this.apkDir,
  });

  final String dataDir;
  final String platform;
  final String defaultName;
  final String defaultReceiveDir;
  final int port;
  final String? adbPath;
  final bool usbProbe;
  final bool discovery;

  /// This app's build number (the phones' app is compared with it), 0 = unknown.
  final int appBuild;

  /// Where the phone app's APKs are (next to this PC app, as the build makes them), if anywhere.
  final String? apkDir;

  Map<String, dynamic> toJson() => {
        'dataDir': dataDir,
        'platform': platform,
        'defaultName': defaultName,
        'defaultReceiveDir': defaultReceiveDir,
        'port': port,
        'adbPath': adbPath,
        'usbProbe': usbProbe,
        'discovery': discovery,
        'appBuild': appBuild,
        'apkDir': apkDir,
      };

  factory NodeConfig.fromJson(Map<String, dynamic> j) => NodeConfig(
        dataDir: j['dataDir'] as String,
        platform: j['platform'] as String,
        defaultName: j['defaultName'] as String,
        defaultReceiveDir: j['defaultReceiveDir'] as String,
        port: (j['port'] as num?)?.toInt() ?? Eco.tcpPort,
        adbPath: j['adbPath'] as String?,
        usbProbe: j['usbProbe'] as bool? ?? false,
        discovery: j['discovery'] as bool? ?? true,
        appBuild: (j['appBuild'] as num?)?.toInt() ?? 0,
        apkDir: j['apkDir'] as String?,
      );
}

typedef Emit = void Function(String event, Map<String, dynamic> data);

class _PendingPair {
  _PendingPair(this.info);
  final Map<String, dynamic> info;
  final Completer<bool> decision = Completer<bool>();
}

/// One Ecosystem device on the network: identity, pairing, discovery, the TLS
/// server every other device talks to, connections out to paired devices
/// (USB, Wi-Fi or remote tunnel), file transfer, and the local proxy the
/// native screen engines use.
class Node {
  Node(this.cfg, this.emit);

  final NodeConfig cfg;
  final Emit emit;

  late Identity me;
  late PeerStore store;
  late NodeSettings settings;
  late FileService files;
  late Directory _dir;
  final NonceCache _nonces = NonceCache();

  EngineEndpoint? engine;
  SecureServerSocket? _server;
  ServerSocket? _proxy;
  final String proxyToken = randomHex(16);
  Discovery? _discovery;
  AdbManager? adb;
  UsbProbe? usb;

  final Map<String, Nearby> nearby = {};

  /// How long a device counts as "on this network" after we last heard from it
  /// (scans run every 6 s; phones on Wi-Fi power save miss some).
  static const nearbyTtl = Duration(seconds: 45);

  /// The app is out of sight (see the `background` request).
  bool _away = false;
  Duration get _nearbyTtl => _away ? const Duration(seconds: 150) : nearbyTtl;
  final Map<String, int> tunnels = {}; // peerId -> local tunnel port (remote route)
  /// Route chosen by the user (Local wired / Local wireless / Remote). Channels
  /// only use that route, so Local and Remote really are separate.
  NetRoute? routePolicy;
  final Map<String, _PendingPair> _pairRequests = {};
  Conn? _outgoingPair;
  final Map<String, Map<String, dynamic>> sessions = {}; // active screen sessions on this device
  final Map<String, List<Conn>> _sessionConns = {}; // ... and their connections, to end them
  final Map<String, DateTime> _endedUntil = {}; // peers whose sessions were just ended here

  /// Ends what other devices see, hear and control here now (not finding this phone,
  /// nor a desktop made for them), leaving every setting - direct access too - as it is.
  /// Their viewers would connect again by themselves: for a few seconds they're told
  /// it was stopped here instead, and stop trying; connecting again later works.
  int endScreenSessions() {
    var n = 0;
    final until = DateTime.now().add(const Duration(seconds: 15));
    for (final e in sessions.entries.toList()) {
      final s = e.value;
      if (_finding(s) || s['display'] == 'dex') continue;
      _endedUntil[s['peer'] as String] = until;
      for (final c in _sessionConns[e.key] ?? const <Conn>[]) {
        c.destroy();
      }
      n++;
    }
    return n;
  }

  static bool _finding(Map<String, dynamic> s) => s['ch'] == Ch.find || s['source'] == 'camera' || s['source'] == 'mic';

  /// What paired devices may know about this one (a phone's battery), from the UI.
  Map<String, dynamic> deviceStatus = {};
  Timer? _stateTimer;
  Timer? _saveTimer;
  int _proxyPort = 0;
  int _port = 0;
  Timer? _expireTimer;
  bool _stopped = false;
  int get proxyPort => _proxyPort;
  int get port => _port;

  // ================================================================ start ==

  Future<void> start() async {
    _dir = Directory(cfg.dataDir);
    await _dir.create(recursive: true);
    me = await Identity.loadOrCreate(_dir, defaultName: cfg.defaultName, platform: cfg.platform);
    store = PeerStore(_dir);
    await store.load();
    settings = NodeSettings(receiveDir: cfg.defaultReceiveDir);
    try {
      final f = File('${_dir.path}${Platform.pathSeparator}settings.json');
      if (await f.exists()) settings.apply(decodeJsonObject(await f.readAsString()));
    } catch (_) {}

    files = FileService(
      platform: cfg.platform,
      inbox: () => settings.receiveDir,
      allowBrowse: () => settings.allowBrowse,
      // Over the internet parallel connections share one link: more than two would only add buffering.
      lanes: () => routePolicy == NetRoute.remote ? 2 : settings.lanes,
      emit: emit,
      open: (peer, ch, opts) => openChannel(peer, ch, opts),
      status: () => deviceStatus,
    );

    await _bindServer();
    _proxy = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    _proxyPort = _proxy!.port;
    _proxy!.listen(_onProxyClient);

    if (cfg.discovery) {
      _discovery = Discovery(
        info: _discoveryInfo,
        onFound: _onNearby,
        knownAddresses: () => store.peers.values.expand((p) => p.addresses.take(2)),
      );
      try {
        await _discovery!.start();
      } catch (_) {
        // no usable network right now: USB and remote still work
      }
    }
    if (cfg.adbPath != null) {
      adb = AdbManager(
        adbPath: cfg.adbPath!,
        appBuild: cfg.appBuild,
        apkDir: cfg.apkDir,
        onChange: _stateChanged,
        isPaired: (info) {
          final p = store[info.id];
          return p != null && p.fingerprint == info.certFp;
        },
        onNotice: (m) => emit('notice', {'message': m}),
      );
      adb!.start();
    }
    if (cfg.usbProbe) {
      usb = UsbProbe(onChange: _stateChanged);
      usb!.start();
    }
    _expireTimer = Timer.periodic(const Duration(seconds: 5), (_) {
      // expire devices that stopped answering
      final now = DateTime.now();
      final before = nearby.length;
      nearby.removeWhere((_, n) => now.difference(n.seen) > _nearbyTtl);
      if (nearby.length != before) _stateChanged();
    });
    _stateChanged();
  }

  Future<void> _bindServer() async {
    final ctx = me.serverContext();
    Object? err;
    for (final addr in [InternetAddress.anyIPv6, InternetAddress.anyIPv4]) {
      try {
        _server = await SecureServerSocket.bind(addr, cfg.port, ctx, v6Only: false, backlog: 64);
        break;
      } catch (e) {
        err = e;
      }
    }
    if (_server == null) throw err ?? StateError('cannot listen on ${cfg.port}');
    _port = _server!.port;
    _server!.listen(_onSecureClient, onError: (_) {});
  }

  Map<String, dynamic> _discoveryInfo() => {...me.publicInfo(), 'port': port};

  /// `::ffff:1.2.3.4` (IPv4 seen through a dual-stack socket) -> `1.2.3.4`.
  static String _plainAddress(String a) => a.startsWith('::ffff:') ? a.substring(7) : a;

  void _onNearby(Nearby n) {
    final isNew = !nearby.containsKey(n.id) || nearby[n.id]!.address != n.address;
    nearby[n.id] = n;
    final p = store[n.id];
    if (p != null && p.fingerprint == n.fingerprint) {
      p.lastSeen = DateTime.now();
      if (p.addresses.isEmpty || p.addresses.first != n.address) {
        p.addresses = {
          n.address,
          ...p.addresses.map(_plainAddress),
        }.take(4).toList();
        p.port = n.port;
        _saveSoon();
      }
    }
    if (isNew) _stateChanged();
  }

  /// A paired device just talked to us directly over the LAN: it is "on this
  /// network" even if its discovery packets got lost.
  void _sawOnLan(Peer peer, String address) {
    final a = _plainAddress(address);
    final ip = InternetAddress.tryParse(a);
    if (ip == null || ip.isLoopback || ip.type != InternetAddressType.IPv4 || a.startsWith('169.254.')) return;
    _onNearby(Nearby(
      id: peer.id,
      name: peer.name,
      platform: peer.platform,
      address: a,
      port: peer.port,
      fingerprint: peer.fingerprint,
      seen: DateTime.now(),
    ));
  }

  void _saveSoon() {
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(seconds: 2), () => store.save());
  }

  void _stateChanged() {
    if (_stopped) return;
    _stateTimer ??= Timer(const Duration(milliseconds: 150), () {
      _stateTimer = null;
      emit('state', snapshot());
    });
  }

  Map<String, dynamic> snapshot() {
    final wired = <String>{};
    final usbUnpaired = <Map<String, dynamic>>[];
    if (adb != null) {
      for (final e in adb!.devices.entries) {
        final info = e.value;
        final p = store[info.id];
        if (p != null && p.fingerprint == info.certFp) {
          wired.add(info.id);
        } else {
          usbUnpaired.add({
            'id': info.id,
            'name': info.name,
            'platform': info.platform,
            'address': '127.0.0.1',
            'port': adb!.forwards[e.key],
            'fp': info.certFp,
            'usb': true,
          });
        }
      }
    }
    final pc = usb?.pc;
    if (pc != null) {
      final p = store[pc.id];
      if (p != null && p.fingerprint == pc.certFp) {
        wired.add(pc.id);
      } else {
        usbUnpaired.add({
          'id': pc.id,
          'name': pc.name,
          'platform': pc.platform,
          'address': '127.0.0.1',
          'port': Eco.usbReversePort,
          'fp': pc.certFp,
          'usb': true,
        });
      }
    }
    final now = DateTime.now();
    return {
      'me': {...me.publicInfo(), 'port': port},
      'proxy': {'port': proxyPort, 'token': proxyToken},
      'peers': [for (final p in store.peers.values) p.toPublicJson()],
      'wireless': {
        for (final n in nearby.values)
          if (store[n.id] != null && now.difference(n.seen) < _nearbyTtl) n.id: n.address
      },
      'wired': wired.toList(),
      'nearby': [
        for (final n in nearby.values)
          if (store[n.id] == null) n.toJson()
      ],
      'usbUnpaired': usbUnpaired,
      'tunnels': tunnels.keys.toList(),
      'settings': settings.toJson(),
      'sessions': sessions.values.toList(),
      'adb': cfg.adbPath != null,
      'adbError': adb?.lastError ?? '',
      'usbSerials': {for (final e in (adb?.devices ?? <String, DeviceInfo>{}).entries) e.value.id: e.key},
      'usbUnauthorized': adb?.unauthorized.length ?? 0,
      'direct': adb?.directIds.toList() ?? [],
      'directProblem': adb?.directProblem ?? {},
      'appOutdated': adb?.outdated ?? {},
      'addresses': [],
    };
  }

  Future<void> saveSettings() async {
    final f = File('${_dir.path}${Platform.pathSeparator}settings.json');
    await f.writeAsString(jsonEncode(settings.toJson()));
  }

  // =============================================================== server ==

  Future<void> _onSecureClient(SecureSocket s) async {
    tuneSocket(s);
    final c = Conn(s);
    try {
      final line = await c.readLine(timeout: const Duration(seconds: 15), maxLength: 64 << 10);
      if (!line.startsWith('HELLO ')) {
        c.writeLine('ERR bad_hello');
        return c.close();
      }
      final hello = decodeJsonObject(line.substring(6));
      final ch = hello['ch'] as String? ?? '';
      if (ch == Ch.info) {
        c.writeLine('OK ${jsonEncode({...me.publicInfo(), 'port': port, 'v': Eco.protocol})}');
        return c.close();
      }
      if (ch == Ch.pair) return _servePair(c, hello);
      final peer = store[hello['from'] as String?];
      final auth = verifyHello(hello, peer, me.id, _nonces);
      if (auth != AuthResult.ok) {
        c.writeLine('ERR ${auth == AuthResult.unpaired ? 'unpaired' : 'bad_auth'}');
        return c.close();
      }
      peer!.lastSeen = DateTime.now();
      _sawOnLan(peer, c.remoteAddress);
      switch (ch) {
        case Ch.control || Ch.video || Ch.cursor || Ch.audio || Ch.find:
          return _serveScreen(c, hello, peer);
        case Ch.files:
          return files.serveFiles(c, hello, peer);
        case Ch.xfer:
          return files.serveXfer(c, hello, peer);
        default:
          c.writeLine('ERR unknown_channel');
          return c.close();
      }
    } catch (_) {
      c.destroy();
    }
  }

  static const _authKeys = {'v', 'from', 'to', 'ts', 'nonce', 'mac'};

  Future<void> _serveScreen(Conn c, Map<String, dynamic> hello, Peer peer) async {
    final eng = engine;
    if (eng == null) {
      c.writeLine('ERR no_engine');
      return c.close();
    }
    // A one-off line from a device card (ring, clipboard): it gets no input, so it's no session to show.
    final quick = hello['ch'] == Ch.control && hello['quick'] == true;
    final ended = _endedUntil[peer.id];
    if (ended != null && !quick && !_finding(hello) && hello['display'] != 'dex') {
      if (DateTime.now().isBefore(ended)) {
        c.writeLine('ERR stopped_by_owner');
        return c.close();
      }
      _endedUntil.remove(peer.id);
    }
    Conn? up;
    try {
      final s = await Socket.connect(InternetAddress.loopbackIPv4, eng.port, timeout: const Duration(seconds: 3));
      tuneSocket(s);
      up = Conn(s);
      final opts = Map<String, dynamic>.of(hello)..removeWhere((k, _) => _authKeys.contains(k));
      // What the device may do is decided here, after its own options: it can't grant itself anything.
      up.writeLine('HELLO ${jsonEncode({
            ...opts,
            'token': eng.token,
            'peer': peer.name,
            'peer_id': peer.id,
            'allow_input': settings.allowControl && !quick,
            'allow_find': settings.allowFind,
          })}');
      final reply = await up.readLine(timeout: const Duration(seconds: 20));
      c.writeLine(reply);
      if (!reply.startsWith('OK')) {
        up.destroy();
        return c.close();
      }
    } catch (_) {
      up?.destroy();
      c.writeLine('ERR no_engine');
      return c.close();
    }
    if (quick) return pipeBoth(c, up);
    final sid = randomHex(4);
    sessions[sid] = {
      'peer': peer.id,
      'peerName': peer.name,
      'ch': hello['ch'],
      'source': hello['source'],
      if (hello['display'] != null) 'display': hello['display'],
    };
    _sessionConns[sid] = [c, up];
    _stateChanged();
    await pipeBoth(c, up);
    sessions.remove(sid);
    _sessionConns.remove(sid);
    _stateChanged();
  }

  // ============================================================== pairing ==

  /// Server side: someone wants to pair with us. The user must approve, and
  /// should compare the code shown on both screens.
  Future<void> _servePair(Conn c, Map<String, dynamic> hello) async {
    final id = hello['id'] as String?;
    final clientFp = hello['fp'] as String?;
    final commit = hello['commit'] as String?;
    if (id == null || clientFp == null || commit == null || id == me.id) {
      c.writeLine('ERR bad_request');
      return c.close();
    }
    if (_pairRequests.length > 3) {
      c.writeLine('ERR busy');
      return c.close();
    }
    final ns = randomHex(16);
    c.writeLine('OK ${jsonEncode({...me.publicInfo(), 'ns': ns})}');
    final String nc;
    try {
      final line = await c.readLine(timeout: const Duration(seconds: 30));
      if (!line.startsWith('NONCE ')) throw const FormatException();
      nc = line.substring(6).trim();
      if (commitment(nc) != commit) throw const FormatException();
    } catch (_) {
      c.writeLine('ERR bad_request');
      return c.close();
    }
    final code = pairingCode(serverFp: me.fingerprint, clientFp: clientFp, clientNonce: nc, serverNonce: ns);
    final req = randomHex(6);
    final pending = _PendingPair({
      'req': req,
      'id': id,
      'name': hello['name'] ?? 'Device',
      'platform': hello['platform'] ?? '?',
      'code': code,
      'address': c.remoteAddress,
    });
    _pairRequests[req] = pending;
    emit('pair_request', pending.info);
    // If the other side gives up, withdraw the request.
    unawaited(c.readLine().then((_) {}, onError: (_) {
      if (!pending.decision.isCompleted) pending.decision.complete(false);
    }));
    bool ok;
    try {
      ok = await pending.decision.future.timeout(const Duration(minutes: 2));
    } catch (_) {
      ok = false;
    }
    _pairRequests.remove(req);
    emit('pair_request_closed', {'req': req});
    if (!ok) {
      c.writeLine('ERR rejected');
      return c.close();
    }
    final secret = base64Encode(randomBytes(32));
    final addr = c.remoteAddress;
    final peer = Peer(
      id: id,
      name: (hello['name'] as String?) ?? 'Device',
      platform: (hello['platform'] as String?) ?? '?',
      fingerprint: clientFp,
      secret: secret,
      addresses: _isLoopback(addr) ? [] : [_plainAddress(addr)],
    );
    await store.put(peer);
    c.writeLine('PAIRED ${jsonEncode({'secret': secret})}');
    await c.close();
    emit('paired', peer.toPublicJson());
    _stateChanged();
  }

  bool _isLoopback(String a) => a.startsWith('127.') || a == '::1' || a.startsWith('::ffff:127.');

  void answerPair(String req, bool accept) {
    final p = _pairRequests[req];
    if (p != null && !p.decision.isCompleted) p.decision.complete(accept);
  }

  /// Client side: pair with the device at host:port. Emits `pair_code`
  /// while waiting for the other device to approve.
  Future<Map<String, dynamic>> pairWith(String host, int port) async {
    String? serverFp;
    final s = await SecureSocket.connect(host, port, timeout: const Duration(seconds: 6), onBadCertificate: (cert) {
      serverFp = sha256.convert(cert.der).toString();
      return true;
    });
    serverFp ??= s.peerCertificate == null ? null : sha256.convert(s.peerCertificate!.der).toString();
    final c = Conn(s);
    _outgoingPair = c;
    try {
      if (serverFp == null) throw Exception('no certificate');
      final nc = randomHex(16);
      c.writeLine('HELLO ${jsonEncode({'v': Eco.protocol, 'ch': Ch.pair, ...me.publicInfo(), 'commit': commitment(nc)})}');
      final reply = await c.readLine(timeout: const Duration(seconds: 10));
      if (!reply.startsWith('OK ')) throw Exception(_pairError(reply));
      final info = decodeJsonObject(reply.substring(3));
      if (info['id'] == me.id) throw Exception('That is this device');
      c.writeLine('NONCE $nc');
      final code = pairingCode(serverFp: serverFp!, clientFp: me.fingerprint, clientNonce: nc, serverNonce: info['ns'] as String);
      emit('pair_code', {'code': code, 'name': info['name'], 'platform': info['platform']});
      final res = await c.readLine(timeout: const Duration(minutes: 2, seconds: 10));
      if (!res.startsWith('PAIRED ')) throw Exception(_pairError(res));
      final secret = decodeJsonObject(res.substring(7))['secret'] as String;
      final peer = Peer(
        id: info['id'] as String,
        name: info['name'] as String? ?? 'Device',
        platform: info['platform'] as String? ?? '?',
        fingerprint: serverFp!,
        secret: secret,
        addresses: _isLoopback(host) ? [] : [host],
        port: _isLoopback(host) ? Eco.tcpPort : port,
      );
      await store.put(peer);
      emit('paired', peer.toPublicJson());
      _stateChanged();
      return peer.toPublicJson();
    } finally {
      _outgoingPair = null;
      c.destroy();
    }
  }

  void cancelPairing() => _outgoingPair?.destroy();

  String _pairError(String line) => switch (line.split(' ').length > 1 ? line.split(' ')[1] : line) {
        'rejected' => 'Pairing was declined on the other device',
        'busy' => 'The other device is busy, try again',
        _ => line.isEmpty ? 'Pairing failed' : line,
      };

  Future<void> unpair(String id) async {
    await store.remove(id);
    tunnels.remove(id);
    _stateChanged();
  }

  // ============================================================ outgoing ==

  List<(NetRoute, String, int)> _routes(Peer peer, NetRoute? only) {
    final out = <(NetRoute, String, int)>[];
    if (only == null || only == NetRoute.wired) {
      if (usb?.pc?.id == peer.id) out.add((NetRoute.wired, '127.0.0.1', Eco.usbReversePort));
      final fwd = adb?.portFor(peer.id);
      if (fwd != null) out.add((NetRoute.wired, '127.0.0.1', fwd));
    }
    if (only == null || only == NetRoute.wireless) {
      final seen = <String>{};
      final n = nearby[peer.id];
      if (n != null) {
        seen.add(n.address);
        out.add((NetRoute.wireless, n.address, n.port));
      }
      for (final a in peer.addresses) {
        if (seen.add(a)) out.add((NetRoute.wireless, a, peer.port));
      }
    }
    if (only == null || only == NetRoute.remote) {
      final t = tunnels[peer.id];
      if (t != null) out.add((NetRoute.remote, '127.0.0.1', t));
    }
    return out;
  }

  /// Opens an authenticated channel to [peer], trying the allowed routes in
  /// order (USB first, then Wi-Fi, then the remote tunnel).
  Future<UpstreamConn> openChannel(Peer peer, String ch, Map<String, dynamic> opts, {NetRoute? only}) async {
    final routes = _routes(peer, only ?? routePolicy);
    if (routes.isEmpty) throw Exception('unreachable');
    Object? last;
    for (final (route, host, port) in routes) {
      try {
        return await _connect(peer, ch, opts, route, host, port);
      } on _Refused catch (e) {
        throw Exception(e.reply); // the device answered: don't try other routes
      } catch (e) {
        last = e;
      }
    }
    throw Exception('unreachable ($last)');
  }

  Future<UpstreamConn> _connect(Peer peer, String ch, Map<String, dynamic> opts, NetRoute route, String host, int port) async {
    var pinned = false;
    final s = await SecureSocket.connect(host, port,
        timeout: Duration(seconds: route == NetRoute.remote ? 15 : 4), onBadCertificate: (cert) {
      pinned = sha256.convert(cert.der).toString() == peer.fingerprint;
      return pinned;
    });
    final cert = s.peerCertificate;
    if (!pinned && (cert == null || sha256.convert(cert.der).toString() != peer.fingerprint)) {
      s.destroy();
      throw Exception('certificate mismatch');
    }
    tuneSocket(s);
    final c = Conn(s);
    c.writeLine('HELLO ${jsonEncode(signedHello(myId: me.id, peer: peer, ch: ch, extra: opts))}');
    final reply = await c.readLine(timeout: Duration(seconds: route == NetRoute.remote ? 30 : 15));
    if (!reply.startsWith('OK')) {
      c.destroy();
      throw _Refused(reply);
    }
    peer.lastSeen = DateTime.now();
    if (route == NetRoute.wireless) _sawOnLan(peer, host);
    return UpstreamConn(c, reply, route);
  }

  /// Local clients (the Python viewer, the Kotlin decoder, the Flutter UI)
  /// connect here in plain text with the proxy token; we open the real,
  /// authenticated channel to the device and splice the two together.
  ///
  /// `HELLO {"token","device","ch","route"?, ...channel options}`
  Future<void> _onProxyClient(Socket s) async {
    tuneSocket(s);
    final c = Conn(s);
    try {
      final line = await c.readLine(timeout: const Duration(seconds: 10));
      if (!line.startsWith('HELLO ')) throw const FormatException();
      final hello = decodeJsonObject(line.substring(6));
      if (hello['token'] != proxyToken) {
        c.writeLine('ERR bad_token');
        return c.close();
      }
      final peer = store[hello['device'] as String?];
      if (peer == null) {
        c.writeLine('ERR unpaired');
        return c.close();
      }
      final routeName = hello['route'] as String?;
      final only = NetRoute.values.where((r) => r.name == routeName).firstOrNull;
      final ch = hello['ch'] as String;
      final opts = Map<String, dynamic>.of(hello)..removeWhere((k, _) => const {'token', 'device', 'route', 'ch'}.contains(k));
      final UpstreamConn up;
      try {
        up = await openChannel(peer, ch, opts, only: only);
      } catch (e) {
        final msg = e.toString().replaceFirst('Exception: ', '');
        c.writeLine(msg.startsWith('ERR') ? msg : 'ERR unreachable $msg');
        return c.close();
      }
      // Tell the local client which route was used.
      final reply = up.reply.startsWith('OK ')
          ? 'OK ${jsonEncode({...up.info, 'route': up.route.name})}'
          : up.reply;
      c.writeLine(reply);
      await pipeBoth(c, up.conn);
    } catch (_) {
      c.destroy();
    }
  }

  // ================================================================== API ==

  /// Requests from the UI isolate.
  Future<dynamic> handle(String method, Map<String, dynamic> a) async {
    switch (method) {
      case 'state':
        return snapshot();
      case 'installApp':
        final a2 = adb;
        if (a2 == null) return 'No adb on this PC';
        return await a2.installApp(a['peer'] as String);
      case 'scan':
        await _discovery?.scan();
        await adb?.poll();
        await usb?.poll();
        return null;
      case 'background':
        // The app is out of sight: ask the network once a minute instead of every 6 s (each
        // ask wakes every device on it), and keep devices listed for longer in between.
        // Answering others stays immediate.
        _away = a['on'] == true;
        _discovery?.scanEvery = Duration(seconds: _away ? 60 : 6);
        if (!_away) await _discovery?.scan();
        return null;
      case 'pair':
        return pairWith(a['host'] as String, (a['port'] as num?)?.toInt() ?? Eco.tcpPort);
      case 'cancelPair':
        cancelPairing();
        return null;
      case 'answerPair':
        answerPair(a['req'] as String, a['accept'] == true);
        return null;
      case 'unpair':
        await unpair(a['id'] as String);
        return null;
      case 'rename':
        me.name = (a['name'] as String).trim();
        await me.save(_dir);
        await _discovery?.announce();
        _stateChanged();
        return null;
      case 'renamePeer':
        final p = store[a['id'] as String];
        if (p != null) {
          p.name = a['name'] as String;
          await store.save();
          _stateChanged();
        }
        return null;
      case 'settings':
        settings.apply(a);
        await saveSettings();
        _stateChanged();
        return settings.toJson();
      case 'endScreenSessions':
        return endScreenSessions();
      case 'engine':
        engine = a['port'] == null ? null : EngineEndpoint((a['port'] as num).toInt(), a['token'] as String);
        return null;
      case 'tunnel':
        final id = a['id'] as String;
        if (a['port'] == null) {
          tunnels.remove(id);
        } else {
          tunnels[id] = (a['port'] as num).toInt();
        }
        _stateChanged();
        return null;
      case 'peerSecret':
        // Remote signaling (UI isolate) needs the pair secrets.
        return {for (final p in store.peers.values) p.id: p.secret};
      case 'route':
        routePolicy = NetRoute.values.where((r) => r.name == a['route']).firstOrNull;
        return null;
      case 'probeAll':
        final only = NetRoute.values.where((r) => r.name == a['route']).firstOrNull;
        final out = <String, bool>{};
        final status = <String, Map<String, dynamic>>{};
        await Future.wait(store.peers.values.map((p) async {
          try {
            final up = await openChannel(p, Ch.files, {}, only: only).timeout(const Duration(seconds: 6));
            up.conn.destroy();
            out[p.id] = true;
            // what it says about itself in its greeting (newer versions): its battery, direct access
            final info = up.info;
            status[p.id] = {
              if (info['battery'] is num) 'battery': info['battery'],
              if (info['battery'] is num) 'charging': info['charging'] == true,
              if (info['direct'] is String) 'direct': info['direct'],
              if (info['find'] is bool) 'find': info['find'],
            };
          } catch (_) {
            out[p.id] = false;
          }
        }));
        return {'reach': out, 'status': status};
      case 'deviceStatus':
        deviceStatus = {
          if (a['battery'] is num && (a['battery'] as num) >= 0) 'battery': (a['battery'] as num).toInt(),
          if (a['charging'] is bool) 'charging': a['charging'],
          // a phone's direct access (on / restarted / ...) and whether it may be found
          if (a['direct'] is String) 'direct': a['direct'],
          if (a['find'] is bool) 'find': a['find'],
        };
        return null;
      case 'probe':
        final p = store[a['id'] as String];
        if (p == null) return false;
        final only = NetRoute.values.where((r) => r.name == a['route']).firstOrNull;
        try {
          final up = await openChannel(p, Ch.files, {}, only: only);
          up.conn.destroy();
          return up.route.name;
        } catch (_) {
          return null;
        }
      case 'files':
        final p = _peer(a);
        return files.request(p, (a['req'] as Map).cast<String, dynamic>());
      case 'send':
        final p = _peer(a);
        final t = await files.send(p, (a['paths'] as List).cast<String>(), dest: a['dest'] as String?);
        return t.id;
      case 'download':
        final p = _peer(a);
        final t = await files.download(p, (a['paths'] as List).cast<String>(), a['dir'] as String? ?? settings.receiveDir);
        return t.id;
      case 'cancelTransfer':
        files.cancel(a['id'] as String);
        return null;
      case 'clearTransfers':
        files.clearFinished(id: a['id'] as String?);
        return null;
      case 'transfers':
        return [for (final t in files.transfers.values) t.toJson()];
    }
    throw UnsupportedError('unknown method $method');
  }

  Peer _peer(Map<String, dynamic> a) {
    final p = store[a['id'] as String?];
    if (p == null) throw Exception('unpaired');
    return p;
  }

  Future<void> stop() async {
    _stopped = true;
    _stateTimer?.cancel();
    _expireTimer?.cancel();
    _saveTimer?.cancel();
    _discovery?.stop();
    adb?.stop();
    usb?.stop();
    await _server?.close();
    await _proxy?.close();
  }
}

class _Refused implements Exception {
  _Refused(this.reply);
  final String reply;
  @override
  String toString() => reply;
}
