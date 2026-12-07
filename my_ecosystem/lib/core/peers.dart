import 'dart:convert';
import 'dart:io';

import 'constants.dart';

/// A paired device. [secret] is shared only by the two devices (exchanged
/// once, inside TLS, during pairing) and authenticates every later
/// connection; [fingerprint] pins the device's TLS certificate.
class Peer {
  Peer({
    required this.id,
    required this.name,
    required this.platform,
    required this.fingerprint,
    required this.secret,
    List<String>? addresses,
    this.port = Eco.tcpPort,
    this.lastSeen,
    DateTime? pairedAt,
  })  : addresses = addresses ?? [],
        pairedAt = pairedAt ?? DateTime.now();

  final String id;
  String name;
  final String platform;
  final String fingerprint;
  final String secret; // base64
  List<String> addresses;
  int port;
  DateTime? lastSeen;
  final DateTime pairedAt;

  bool get isPhone => platform == 'android' || platform == 'ios';

  List<int> get secretBytes => base64Decode(secret);

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'platform': platform,
        'fp': fingerprint,
        'secret': secret,
        'addresses': addresses,
        'port': port,
        'lastSeen': lastSeen?.millisecondsSinceEpoch,
        'pairedAt': pairedAt.millisecondsSinceEpoch,
      };

  /// What the UI may see (no secret).
  Map<String, dynamic> toPublicJson() => {...toJson()..remove('secret')};

  factory Peer.fromJson(Map<String, dynamic> j) => Peer(
        id: j['id'] as String,
        name: j['name'] as String? ?? 'Device',
        platform: j['platform'] as String? ?? 'unknown',
        fingerprint: j['fp'] as String,
        secret: j['secret'] as String,
        addresses: (j['addresses'] as List?)?.cast<String>() ?? [],
        port: (j['port'] as num?)?.toInt() ?? Eco.tcpPort,
        lastSeen: j['lastSeen'] == null ? null : DateTime.fromMillisecondsSinceEpoch((j['lastSeen'] as num).toInt()),
        pairedAt: j['pairedAt'] == null ? null : DateTime.fromMillisecondsSinceEpoch((j['pairedAt'] as num).toInt()),
      );
}

class PeerStore {
  PeerStore(this.dir);

  final Directory dir;
  final Map<String, Peer> peers = {};

  File get _file => File('${dir.path}${Platform.pathSeparator}peers.json');

  Future<void> load() async {
    peers.clear();
    try {
      final list = jsonDecode(await _file.readAsString()) as List;
      for (final e in list) {
        final p = Peer.fromJson((e as Map).cast<String, dynamic>());
        peers[p.id] = p;
      }
    } catch (_) {
      // first run / unreadable: start empty
    }
  }

  Future<void> save() async {
    await dir.create(recursive: true);
    final tmp = File('${_file.path}.tmp');
    await tmp.writeAsString(jsonEncode(peers.values.map((p) => p.toJson()).toList()), flush: true);
    await tmp.rename(_file.path);
  }

  Peer? operator [](String? id) => id == null ? null : peers[id];

  Future<void> put(Peer p) async {
    peers[p.id] = p;
    await save();
  }

  Future<void> remove(String id) async {
    peers.remove(id);
    await save();
  }
}
