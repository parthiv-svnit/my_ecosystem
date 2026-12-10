import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'package:mqtt_client/mqtt_client.dart';
import 'package:mqtt_client/mqtt_server_client.dart';
import 'package:pointycastle/export.dart' as pc;

import 'auth.dart';
import 'constants.dart';

/// Remote mode: reach a paired device anywhere on the internet.
///
/// * Signaling goes through public MQTT brokers. Each pair has its own topic
///   derived from the pair secret, and every message is AES-256-GCM encrypted
///   with a key derived from it: brokers only ever see random-looking bytes,
///   and nobody without the secret can talk to (or impersonate) a device.
/// * The connection itself is WebRTC (peer-to-peer through NAT via STUN, or a
///   TURN relay if one is configured), carrying data channels.
/// * Each data channel tunnels one TCP connection to the other device's node
///   port. TLS + pairing auth still run end to end inside the tunnel, so the
///   rest of the app can't tell a remote device from a LAN device.
class RemoteSettings {
  RemoteSettings({this.enabled = true, List<String>? brokers, this.turnUrl = '', this.turnUser = '', this.turnPass = ''})
      : brokers = brokers ?? defaultBrokers;

  static const defaultBrokers = [
    'ssl://broker.emqx.io:8883',
    'ssl://broker.hivemq.com:8883',
    'ssl://test.mosquitto.org:8886',
  ];

  bool enabled;
  List<String> brokers;
  String turnUrl;
  String turnUser;
  String turnPass;

  List<Map<String, dynamic>> iceServers() => [
        {
          'urls': ['stun:stun.l.google.com:19302', 'stun:stun.cloudflare.com:3478', 'stun:global.stun.twilio.com:3478']
        },
        if (turnUrl.trim().isNotEmpty)
          {
            'urls': turnUrl.split(',').map((s) => s.trim()).where((s) => s.isNotEmpty).toList(),
            'username': turnUser,
            'credential': turnPass,
          },
      ];

  Map<String, dynamic> toJson() =>
      {'enabled': enabled, 'brokers': brokers, 'turnUrl': turnUrl, 'turnUser': turnUser, 'turnPass': turnPass};

  factory RemoteSettings.fromJson(Map<String, dynamic> j) => RemoteSettings(
        enabled: j['enabled'] as bool? ?? true,
        brokers: (j['brokers'] as List?)?.cast<String>(),
        turnUrl: j['turnUrl'] as String? ?? '',
        turnUser: j['turnUser'] as String? ?? '',
        turnPass: j['turnPass'] as String? ?? '',
      );
}

class _PairKeys {
  _PairKeys(this.peerId, List<int> secret)
      : topic = 'eco3/${hex(deriveKey(secret, 'eco3-topic')).substring(0, 40)}',
        key = Uint8List.fromList(deriveKey(secret, 'eco3-signal-key'));
  final String peerId;
  final String topic;
  final Uint8List key;
}

/// Remote diagnostics (also written to remote.log in the app data folder).
void Function(String) remoteLog = (m) {};

class RemoteService {
  RemoteService({
    required this.myId,
    required this.myName,
    required this.nodePort,
    required this.registerTunnel,
    required this.onChange,
  });

  final String myId;
  String myName;
  final int Function() nodePort;
  final Future<void> Function(String peerId, int? port) registerTunnel;
  final void Function() onChange;

  RemoteSettings settings = RemoteSettings();
  final Map<String, _PairKeys> _pairs = {}; // peerId -> keys
  final Map<String, _PairKeys> _byTopic = {};
  final List<MqttServerClient> _clients = [];
  final Map<MqttServerClient, String> _urlOf = {};
  final Map<String, DateTime> online = {}; // peerId -> last pong
  final Map<String, _Tunnel> _tunnels = {};
  final Set<String> _seen = {};
  final Map<String, Completer<Map<String, dynamic>>> _answers = {};
  int brokersUp = 0;
  String status = 'off';
  Timer? _pingTimer;
  bool _started = false;

  bool isOnline(String peerId) {
    final t = online[peerId];
    return t != null && DateTime.now().difference(t) < (_ttl[peerId] ?? const Duration(seconds: 25));
  }

  // Presence: every device says "I'm here" to its pairs, and how long that holds (`ttl`).
  // On screen it says so every 10 s; out of sight once a minute (each message wakes the
  // radio of both devices, which on mobile data stays powered for seconds after).
  final Map<String, Duration> _ttl = {};
  final Map<String, DateTime> _toldAt = {};
  DateTime _pingedAt = DateTime.fromMillisecondsSinceEpoch(0);
  bool _background = false;
  int _ticks = 0;

  /// The app is out of sight: presence and broker checks slow down (sessions don't).
  set background(bool on) {
    if (on == _background) return;
    _background = on;
    pingAll(); // with the new ttl, so pairs don't think it left in between
  }

  Duration get _presenceEvery => Duration(seconds: _background ? 60 : 10);
  int get _ttlSeconds => _background ? 150 : 25;

  void _heard(String peerId, Map<String, dynamic> m) {
    online[peerId] = DateTime.now();
    final ttl = (m['ttl'] as num?)?.toInt();
    _ttl[peerId] = Duration(seconds: ttl == null ? 25 : ttl.clamp(10, 600));
  }

  void _tell(_PairKeys p, String t) {
    _toldAt[p.peerId] = DateTime.now();
    _publish(p, {'t': t, 'ttl': _ttlSeconds});
  }

  bool isConnected(String peerId) => _tunnels[peerId]?.ready == true;

  /// The network path of a live connection, e.g. "direct (host) …, 12 ms".
  String? pathOf(String peerId) => _tunnels[peerId]?.path;

  // ------------------------------------------------------------- broker --

  Future<void> start(Map<String, String> secrets) async {
    setPeers(secrets);
    if (!settings.enabled || _started) return;
    _started = true;
    status = 'connecting';
    onChange();
    await Future.wait(settings.brokers.map(_connectBroker));
    _pingTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      if (!_background || ++_ticks % 3 == 0) _health(); // out of sight: every 30 s
    });
    pingAll();
  }

  Future<void> stop() async {
    _started = false;
    _pingTimer?.cancel();
    for (final c in _clients) {
      try {
        c.disconnect();
      } catch (_) {}
    }
    _clients.clear();
    _urlOf.clear();
    for (final t in _tunnels.values.toList()) {
      await t.close();
    }
    _tunnels.clear();
    brokersUp = 0;
    status = 'off';
    online.clear();
    _ttl.clear();
    _toldAt.clear();
    onChange();
  }

  void setPeers(Map<String, String> secrets) {
    final old = _byTopic.keys.toSet();
    _pairs
      ..clear()
      ..addAll({for (final e in secrets.entries) e.key: _PairKeys(e.key, base64Decode(e.value))});
    _byTopic
      ..clear()
      ..addAll({for (final p in _pairs.values) p.topic: p});
    for (final c in _clients) {
      if (c.connectionStatus?.state != MqttConnectionState.connected) continue;
      for (final t in _byTopic.keys.where((t) => !old.contains(t))) {
        c.subscribe(t, MqttQos.atMostOnce);
      }
      for (final t in old.where((t) => !_byTopic.containsKey(t))) {
        c.unsubscribe(t);
      }
    }
  }

  Future<void> _connectBroker(String url) async {
    final uri = Uri.parse(url);
    final client = MqttServerClient.withPort(uri.host, 'eco-${randomHex(8)}', uri.port)
      ..secure = uri.scheme == 'ssl' || uri.scheme == 'mqtts'
      ..keepAlivePeriod = 45
      ..connectTimeoutPeriod = 8000
      ..logging(on: false)
      ..setProtocolV311();
    client.onConnected = () {
      brokersUp = _clients.where((c) => c.connectionStatus?.state == MqttConnectionState.connected).length;
      status = 'online';
      onChange();
    };
    client.onDisconnected = () {
      brokersUp = _clients.where((c) => c.connectionStatus?.state == MqttConnectionState.connected).length;
      if (brokersUp == 0 && _started) status = 'connecting';
      onChange();
    };
    _clients.add(client);
    _urlOf[client] = url;
    try {
      final st = await client.connect();
      if (st?.state != MqttConnectionState.connected) throw Exception('not connected');
    } catch (_) {
      try {
        client.disconnect();
      } catch (_) {}
      _clients.remove(client);
      _urlOf.remove(client);
      return;
    }
    for (final t in _byTopic.keys) {
      client.subscribe(t, MqttQos.atMostOnce);
    }
    client.updates?.listen((batch) {
      for (final m in batch) {
        final msg = m.payload;
        if (msg is! MqttPublishMessage) continue;
        _onMessage(m.topic, MqttPublishPayload.bytesToStringAsString(msg.payload.message));
      }
    });
    brokersUp = _clients.where((c) => c.connectionStatus?.state == MqttConnectionState.connected).length;
    status = brokersUp > 0 ? 'online' : 'connecting';
    onChange();
  }

  void _publish(_PairKeys p, Map<String, dynamic> msg) {
    final body = _seal(p.key, utf8.encode(jsonEncode({...msg, 'from': myId, 'ts': DateTime.now().millisecondsSinceEpoch, 'n': randomHex(8)})));
    for (final c in _clients) {
      if (c.connectionStatus?.state != MqttConnectionState.connected) continue;
      final b = MqttClientPayloadBuilder()..addString(body);
      try {
        c.publishMessage(p.topic, MqttQos.atMostOnce, b.payload!);
      } catch (_) {}
    }
  }

  void _onMessage(String topic, String body) {
    final p = _byTopic[topic];
    if (p == null) return;
    final Map<String, dynamic> m;
    try {
      m = decodeJsonObject(utf8.decode(_open(p.key, body)));
    } catch (_) {
      return; // not from our pair (or tampered)
    }
    if (m['from'] == myId) return; // our own echo
    final n = m['n'] as String? ?? '';
    if (!_seen.add(n)) return; // same message via another broker
    if (_seen.length > 2000) _seen.clear();
    final ts = (m['ts'] as num?)?.toInt() ?? 0;
    if ((DateTime.now().millisecondsSinceEpoch - ts).abs() > const Duration(minutes: 10).inMilliseconds) return;
    switch (m['t']) {
      case 'ping':
        _heard(p.peerId, m);
        // Out of sight, answered at most about once a minute: what was said last still holds.
        final told = _toldAt[p.peerId];
        if (!_background || told == null || DateTime.now().difference(told) > const Duration(seconds: 50)) {
          _tell(p, 'pong');
        }
        onChange();
      case 'pong':
        _heard(p.peerId, m);
        onChange();
      case 'offer':
        online[p.peerId] = DateTime.now();
        _answerOffer(p, m);
      case 'answer':
        _answers.remove(m['sid'])?.complete(m);
      case 'bye':
        _tunnels.remove(p.peerId)?.close();
        registerTunnel(p.peerId, null);
        onChange();
    }
  }

  /// Every 10 s (30 s out of sight): keep presence fresh, and rebuild broker connections
  /// that died (network switched, PC slept, phone changed from Wi-Fi to mobile data...).
  Future<void> _health({bool ping = false}) async {
    if (!_started) return;
    // Rebuild every broker connection that died (network switched, PC slept,
    // phone moved from Wi-Fi to mobile data...). We reconnect ourselves:
    // the library's auto-reconnect never starts if the *first* attempt failed.
    final dead = _clients.where((c) => c.connectionStatus?.state != MqttConnectionState.connected).toList();
    final urls = <String>[];
    for (final c in dead) {
      _clients.remove(c);
      final url = _urlOf[c];
      if (url != null) urls.add(url);
      try {
        c.disconnect();
      } catch (_) {}
    }
    // brokers that never got a client at all
    for (final u in settings.brokers) {
      if (!_urlOf.entries.any((e) => e.value == u && _clients.contains(e.key)) && !urls.contains(u)) urls.add(u);
    }
    _urlOf.removeWhere((c, _) => !_clients.contains(c));
    if (urls.isNotEmpty) await Future.wait(urls.map(_connectBroker));
    brokersUp = _clients.where((c) => c.connectionStatus?.state == MqttConnectionState.connected).length;
    status = brokersUp > 0 ? 'online' : 'connecting';
    // a broker that just came back hasn't heard us yet
    if (ping || urls.isNotEmpty || DateTime.now().difference(_pingedAt) >= _presenceEvery - const Duration(seconds: 2)) {
      pingAll();
    }
    onChange();
  }

  /// Forces an immediate presence refresh (pull-to-refresh).
  Future<void> refresh() async {
    await _health(ping: true);
    await Future<void>.delayed(const Duration(seconds: 2));
    onChange();
  }

  void pingAll() {
    _pingedAt = DateTime.now();
    for (final p in _pairs.values) {
      _tell(p, 'ping');
    }
  }

  // ------------------------------------------------------------- crypto --

  static String _seal(Uint8List key, List<int> plain) {
    final nonce = randomBytes(12);
    final gcm = pc.GCMBlockCipher(pc.AESEngine())
      ..init(true, pc.AEADParameters(pc.KeyParameter(key), 128, nonce, Uint8List(0)));
    final ct = gcm.process(Uint8List.fromList(plain));
    return base64Encode([...nonce, ...ct]);
  }

  static Uint8List _open(Uint8List key, String body) {
    final raw = base64Decode(body);
    if (raw.length < 28) throw const FormatException('short');
    final gcm = pc.GCMBlockCipher(pc.AESEngine())
      ..init(false, pc.AEADParameters(pc.KeyParameter(key), 128, Uint8List.sublistView(raw, 0, 12), Uint8List(0)));
    return gcm.process(Uint8List.sublistView(raw, 12));
  }

  // ------------------------------------------------------------- tunnel --

  /// Controller side: connect to [peerId] and return the local tunnel port.
  Future<int> connect(String peerId) async {
    final existing = _tunnels[peerId];
    if (existing != null && existing.ready) return existing.localPort;
    if (existing != null) unawaited(existing.close());
    _tunnels.remove(peerId);
    final p = _pairs[peerId];
    if (p == null) throw Exception('unpaired');
    remoteLog('connecting to $peerId (brokers up: $brokersUp)');
    if (brokersUp == 0) throw Exception('No internet connection to the signaling servers');
    final t = _Tunnel(peerId, controller: true, nodePort: nodePort);
    _tunnels[peerId] = t;
    try {
      await t.createPc(settings.iceServers());
      final sid = randomHex(6);
      final offer = await t.makeOffer();
      final answer = Completer<Map<String, dynamic>>();
      _answers[sid] = answer;
      remoteLog('offer -> $peerId (${_candTypes(offer)})');
      _publish(p, {'t': 'offer', 'sid': sid, 'sdp': offer, 'name': myName});
      final a = await answer.future.timeout(const Duration(seconds: 25),
          onTimeout: () => throw Exception('The device did not answer (is Ecosystem running there with Remote on?)'));
      remoteLog('answer <- $peerId ${a['error'] ?? _candTypes(a['sdp'] as String? ?? '')}');
      if (a['error'] != null) throw Exception(a['error']);
      await t.acceptAnswer(a['sdp'] as String);
      await t.connected.future.timeout(const Duration(seconds: 25),
          onTimeout: () => throw Exception('Could not connect peer-to-peer (strict NAT/firewall). Add a TURN server in Settings → Remote.'));
      await t.listenLocally();
      remoteLog('connected to $peerId');
      t.watchPath(onChange);
      await registerTunnel(peerId, t.localPort);
      t.onClosed = () {
        if (_tunnels[peerId] == t) _tunnels.remove(peerId);
        registerTunnel(peerId, null);
        onChange();
      };
      onChange();
      return t.localPort;
    } catch (e) {
      remoteLog('connect $peerId failed: $e');
      _tunnels.remove(peerId);
      await t.close();
      rethrow;
    }
  }

  Future<void> disconnect(String peerId) async {
    final t = _tunnels.remove(peerId);
    if (t == null) return;
    final p = _pairs[peerId];
    if (p != null) _publish(p, {'t': 'bye'});
    await t.close();
    await registerTunnel(peerId, null);
    onChange();
  }

  /// Host side: a paired device wants to connect to us.
  Future<void> _answerOffer(_PairKeys p, Map<String, dynamic> m) async {
    if (!settings.enabled) {
      _publish(p, {'t': 'answer', 'sid': m['sid'], 'error': 'Remote access is turned off on that device'});
      return;
    }
    final old = _tunnels.remove(p.peerId);
    if (old != null) unawaited(old.close());
    final t = _Tunnel(p.peerId, controller: false, nodePort: nodePort);
    _tunnels[p.peerId] = t;
    t.onClosed = () {
      if (_tunnels[p.peerId] == t) _tunnels.remove(p.peerId);
      onChange();
    };
    try {
      await t.createPc(settings.iceServers());
      remoteLog('offer <- ${p.peerId} (${_candTypes(m['sdp'] as String)})');
      final sdp = await t.makeAnswer(m['sdp'] as String);
      remoteLog('answer -> ${p.peerId} (${_candTypes(sdp)})');
      _publish(p, {'t': 'answer', 'sid': m['sid'], 'sdp': sdp});
      onChange();
      unawaited(t.connected.future.then((_) => t.watchPath(onChange), onError: (_) {}));
    } catch (e) {
      remoteLog('answer failed: $e');
      _publish(p, {'t': 'answer', 'sid': m['sid'], 'error': 'Remote setup failed: $e'});
      _tunnels.remove(p.peerId);
      await t.close();
    }
  }
}

/// "host x2 srflx relay" - which candidate types an SDP offers (for logs).
String _candTypes(String sdp) {
  final c = <String, int>{};
  for (final m in RegExp(r'a=candidate:.* typ (\w+)').allMatches(sdp)) {
    c[m.group(1)!] = (c[m.group(1)!] ?? 0) + 1;
  }
  return c.entries.map((e) => '${e.key} x${e.value}').join(' ');
}

/// Private / link-local addresses (a shared local network), as opposed to public ones.
bool _isPrivate(String a) {
  final ip = InternetAddress.tryParse(a);
  if (ip == null) return false;
  final b = ip.rawAddress;
  if (ip.type == InternetAddressType.IPv4) {
    return b[0] == 10 || (b[0] == 172 && b[1] >= 16 && b[1] < 32) || (b[0] == 192 && b[1] == 168) || (b[0] == 169 && b[1] == 254);
  }
  return (b[0] & 0xfe) == 0xfc || (b[0] == 0xfe && (b[1] & 0xc0) == 0x80); // fc00::/7, fe80::/10
}

/// One WebRTC peer connection carrying TCP-over-data-channel streams.
class _Tunnel {
  _Tunnel(this.peerId, {required this.controller, required this.nodePort});

  final String peerId;
  final bool controller;
  final int Function() nodePort;
  RTCPeerConnection? _pc;
  ServerSocket? _local;
  int localPort = 0;
  bool ready = false;
  final connected = Completer<void>();
  void Function()? onClosed;
  final _gathered = Completer<void>();
  int _n = 0;
  bool _closed = false;
  String? path; // which network path ICE picked (see [watchPath])
  Timer? _pathTimer;

  /// Looks up (and logs, on change) the path ICE picked and its round trip,
  /// now and every 15 s: whether a slow session is the network or the app.
  void watchPath(void Function() changed) {
    Future<void> look() async {
      final p = await _selectedPath();
      if (p == null || _closed) return;
      String pairOf(String x) => x.split(', network round trip').first;
      int? rttOf(String x) => int.tryParse(RegExp(r'round trip (\d+) ms').firstMatch(x)?.group(1) ?? '');
      final was = path == null ? null : rttOf(path!), now = rttOf(p);
      // Log a new path, and round trips that changed a lot (a link filling up shows here).
      if (path == null || pairOf(path!) != pairOf(p) ||
          (was != null && now != null && (now > was * 2 + 50 || now * 2 + 50 < was))) {
        remoteLog('path $peerId: $p');
      }
      path = p;
      changed();
    }

    unawaited(Future<void>.delayed(const Duration(seconds: 2), look));
    _pathTimer?.cancel();
    _pathTimer = Timer.periodic(const Duration(seconds: 15), (_) => look());
  }

  Future<String?> _selectedPath() async {
    final pc = _pc;
    if (pc == null) return null;
    try {
      final stats = await pc.getStats();
      final byId = {for (final r in stats) r.id: r.values};
      bool yes(Object? v) => v == true || v == 'true';
      Map? pair;
      for (final r in stats) {
        if (r.type == 'transport' && r.values['selectedCandidatePairId'] != null) {
          pair = byId[r.values['selectedCandidatePairId']];
        }
      }
      pair ??= stats
          .where((r) => r.type == 'candidate-pair' && yes(r.values['nominated']) && r.values['state'] == 'succeeded')
          .map((r) => r.values)
          .firstOrNull;
      if (pair == null) return null;
      final local = byId[pair['localCandidateId']] ?? const {};
      final remote = byId[pair['remoteCandidateId']] ?? const {};
      final kinds = {local['candidateType'], remote['candidateType']};
      final lan = _isPrivate('${local['address'] ?? local['ip'] ?? ''}') &&
          _isPrivate('${remote['address'] ?? remote['ip'] ?? ''}');
      final how = kinds.contains('relay')
          ? 'relayed (TURN)'
          : lan && kinds.every((k) => k == 'host')
              ? 'direct, same network'
              : 'direct over the internet';
      String side(Map v) => '${v['address'] ?? v['ip'] ?? '?'} (${v['candidateType'] ?? '?'})';
      final rtt = double.tryParse('${pair['currentRoundTripTime']}');
      return '$how, ${side(local)} <-> ${side(remote)} ${local['protocol'] ?? ''}'
          '${rtt == null ? '' : ', network round trip ${(rtt * 1000).round()} ms'}';
    } catch (_) {
      return null;
    }
  }

  Future<void> createPc(List<Map<String, dynamic>> ice) async {
    final pc = await createPeerConnection({'iceServers': ice, 'sdpSemantics': 'unified-plan'});
    _pc = pc;
    pc.onIceGatheringState = (s) {
      if (s == RTCIceGatheringState.RTCIceGatheringStateComplete && !_gathered.isCompleted) _gathered.complete();
    };
    pc.onIceConnectionState = (s) => remoteLog('ice $peerId: $s');
    pc.onConnectionState = (s) {
      remoteLog('pc $peerId: $s');
      if (s == RTCPeerConnectionState.RTCPeerConnectionStateConnected) {
        ready = true;
        if (!connected.isCompleted) connected.complete();
      } else if (s == RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
          s == RTCPeerConnectionState.RTCPeerConnectionStateClosed ||
          s == RTCPeerConnectionState.RTCPeerConnectionStateDisconnected) {
        if (s != RTCPeerConnectionState.RTCPeerConnectionStateDisconnected || ready) close();
      }
    };
    if (!controller) {
      pc.onDataChannel = (dc) {
        remoteLog('channel from $peerId: ${dc.label}');
        if (dc.label == 'boot') return; // labels can be empty on some platforms
        _hostChannel(dc);
      };
    }
  }

  Future<String> _localSdp() async {
    // Non-trickle: wait for candidates (bounded), then send the complete SDP.
    await _gathered.future.timeout(const Duration(seconds: 4), onTimeout: () {});
    final d = await _pc!.getLocalDescription();
    return d!.sdp!;
  }

  Future<String> makeOffer() async {
    // A data channel must exist before the offer so SCTP is negotiated.
    await _pc!.createDataChannel('boot', RTCDataChannelInit()..ordered = true);
    final offer = await _pc!.createOffer({});
    await _pc!.setLocalDescription(offer);
    return _localSdp();
  }

  Future<void> acceptAnswer(String sdp) => _pc!.setRemoteDescription(RTCSessionDescription(sdp, 'answer'));

  Future<String> makeAnswer(String offerSdp) async {
    await _pc!.setRemoteDescription(RTCSessionDescription(offerSdp, 'offer'));
    final ans = await _pc!.createAnswer({});
    await _pc!.setLocalDescription(ans);
    return _localSdp();
  }

  /// Controller: every local TCP connection becomes a data channel.
  Future<void> listenLocally() async {
    _local = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    localPort = _local!.port;
    _local!.listen((sock) async {
      try {
        final dc = await _pc!.createDataChannel('tcp${_n++}', RTCDataChannelInit()..ordered = true);
        remoteLog('channel to $peerId: ${dc.label} state=${dc.state}');
        _bridge(dc, sock, waitOpen: true);
      } catch (_) {
        sock.destroy();
      }
    });
  }

  /// Host: a new channel = a new connection to our own node. Messages that
  /// arrive while we connect (the TLS hello comes at once) are buffered.
  Future<void> _hostChannel(RTCDataChannel dc) async {
    final early = <Uint8List>[];
    dc.onMessage = (m) => early.add(m.isBinary ? m.binary : Uint8List.fromList(utf8.encode(m.text)));
    try {
      final sock = await Socket.connect(InternetAddress.loopbackIPv4, nodePort(), timeout: const Duration(seconds: 3));
      remoteLog('channel ${dc.label} -> node (${early.length} early msgs)');
      for (final b in early) {
        sock.add(b);
      }
      _bridge(dc, sock, waitOpen: false);
      _sendReady(dc);
    } catch (_) {
      await dc.close();
    }
  }

  static const _ready = '\u0000eco-ready';

  /// Host -> controller: "your channel is open and wired to my node". Android's
  /// WebRTC doesn't always report the open state of channels it created, so
  /// the controller can't rely on that event alone.
  void _sendReady(RTCDataChannel dc) {
    var sent = false;
    void go() {
      if (sent) return;
      sent = true;
      dc.send(RTCDataChannelMessage(_ready)).catchError((_) {});
    }

    if (dc.state == RTCDataChannelState.RTCDataChannelOpen) {
      go();
    } else {
      final prev = dc.onDataChannelState;
      dc.onDataChannelState = (st) {
        prev?.call(st);
        if (st == RTCDataChannelState.RTCDataChannelOpen) go();
      };
      Timer(const Duration(milliseconds: 600), go);
    }
  }

  static const _chunk = 16 << 10; // SCTP message size every WebRTC stack accepts
  static const _high = 512 << 10; // stop reading the socket once this much waits to be sent...
  static const _low = 128 << 10; // ...and resume when the queue drained to this

  void _bridge(RTCDataChannel dc, Socket sock, {required bool waitOpen}) {
    try {
      sock.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}
    final opened = Completer<void>();
    if (!waitOpen || dc.state == RTCDataChannelState.RTCDataChannelOpen) opened.complete();
    var buffered = 0; // estimate: grows as we send, refreshed from the channel when high
    var closed = false;
    StreamSubscription<Uint8List>? sub;
    void shut() {
      if (closed) return;
      closed = true;
      sub?.cancel();
      sock.destroy();
      dc.close();
    }

    dc.onDataChannelState = (s) {
      remoteLog('${dc.label} $s');
      if (s == RTCDataChannelState.RTCDataChannelOpen && !opened.isCompleted) opened.complete();
      if (s == RTCDataChannelState.RTCDataChannelClosed) shut();
    };
    if (waitOpen) {
      // last resort if neither the open event nor the ready marker shows up
      Timer(const Duration(seconds: 3), () {
        if (!opened.isCompleted) opened.complete();
      });
    }
    dc.onMessage = (m) {
      if (closed) return;
      if (!m.isBinary && m.text == _ready) {
        if (!opened.isCompleted) opened.complete();
        return;
      }
      try {
        sock.add(m.isBinary ? m.binary : utf8.encode(m.text));
      } catch (_) {
        shut();
      }
    };
    sub = sock.listen((data) async {
      sub!.pause();
      try {
        await opened.future;
        // Queue every chunk at once (platform calls keep their order) instead
        // of waiting for each one: no idle round trip between chunks.
        final sends = <Future<void>>[
          for (var off = 0; off < data.length; off += _chunk)
            dc.send(RTCDataChannelMessage.fromBinary(Uint8List.sublistView(data, off, min(off + _chunk, data.length)))),
        ];
        await Future.wait(sends);
        buffered += data.length;
        // Back-pressure. Ask the channel directly how much is still queued:
        // the "buffered amount" events never arrive on Windows, and waiting
        // for them froze every stream after its first megabyte.
        if (buffered >= _high) {
          buffered = await dc.getBufferedAmount();
          var pause = 1;
          while (!closed && buffered > _low) {
            await Future<void>.delayed(Duration(milliseconds: pause));
            pause = min(pause * 2, 16);
            buffered = await dc.getBufferedAmount();
          }
        }
      } catch (_) {
        shut();
        return;
      }
      if (!closed) sub.resume();
    }, onDone: shut, onError: (_) => shut(), cancelOnError: true);
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    ready = false;
    _pathTimer?.cancel();
    if (!connected.isCompleted) connected.completeError(Exception('closed'));
    connected.future.catchError((_) {});
    onClosed?.call();
    // Never let teardown block a reconnect: closing an already-dead peer
    // connection can hang inside the WebRTC plugin.
    unawaited(_local?.close().catchError((_) => _local!));
    final pc = _pc;
    _pc = null;
    if (pc != null) unawaited(pc.close().timeout(const Duration(seconds: 3), onTimeout: () {}).catchError((_) {}));
  }
}
