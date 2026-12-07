import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'constants.dart';

/// A device that answered on the LAN.
class Nearby {
  Nearby({
    required this.id,
    required this.name,
    required this.platform,
    required this.address,
    required this.port,
    required this.fingerprint,
    required this.seen,
  });

  final String id;
  final String name;
  final String platform;
  final String address;
  final int port;
  final String fingerprint;
  DateTime seen;

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'platform': platform,
        'address': address,
        'port': port,
        'fp': fingerprint,
        'seen': seen.millisecondsSinceEpoch,
      };
}

const _ask = 'ECO3?';
const _answer = 'ECO3!';

/// Answers discovery requests on UDP [Eco.discoveryPort] and scans for others.
///
/// Request:  `ECO3?{"id","name","platform","port","fp","v"}` (broadcast + unicast to known peers)
/// Answer:   `ECO3!{"id","name","platform","port","fp","v"}` (unicast back)
///
/// The request carries the asker's full info, so hearing it is enough to list
/// the asker: phones often drop *incoming* broadcasts while their screen is
/// off, but their own requests still reach the PC.
class Discovery {
  Discovery({required this.info, required this.onFound, this.knownAddresses});

  /// This device's public info (id, name, platform, fp, port).
  final Map<String, dynamic> Function() info;
  final void Function(Nearby) onFound;

  /// Last known addresses of paired devices: asked directly as well (works on
  /// networks that block broadcasts or aren't /24).
  final Iterable<String> Function()? knownAddresses;

  RawDatagramSocket? _responder;
  RawDatagramSocket? _scanner;
  Timer? _timer;

  Future<void> start({Duration scanEvery = const Duration(seconds: 6)}) async {
    try {
      _responder = await RawDatagramSocket.bind(InternetAddress.anyIPv4, Eco.discoveryPort, reuseAddress: true);
      _responder!.broadcastEnabled = true;
      _responder!.listen((ev) {
        if (ev != RawSocketEvent.read) return;
        final dg = _responder?.receive();
        if (dg != null) _handle(dg, _responder!);
      }, onError: (_) {}); // e.g. no route on this network: never fatal
    } catch (_) {
      _responder = null; // port busy (another instance): we can still scan
    }
    try {
      _scanner = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      _scanner!.broadcastEnabled = true;
      _scanner!.listen((ev) {
        if (ev != RawSocketEvent.read) return;
        final dg = _scanner?.receive();
        if (dg != null) _handle(dg, _scanner!);
      }, onError: (_) {});
    } catch (_) {
      _scanner = null;
    }
    try {
      await announce();
    } catch (_) {}
    _timer = Timer.periodic(scanEvery, (_) async {
      if (_responder == null || _scanner == null) await _rebind(); // e.g. started before any network
      await scan().catchError((_) {});
    });
    scan().catchError((_) {});
  }

  Future<void> _rebind() async {
    try {
      _responder ??= (await RawDatagramSocket.bind(InternetAddress.anyIPv4, Eco.discoveryPort, reuseAddress: true))
        ..broadcastEnabled = true
        ..listen((ev) {
          final dg = ev == RawSocketEvent.read ? _responder?.receive() : null;
          if (dg != null) _handle(dg, _responder!);
        }, onError: (_) {});
    } catch (_) {}
    try {
      _scanner ??= (await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0))
        ..broadcastEnabled = true
        ..listen((ev) {
          final dg = ev == RawSocketEvent.read ? _scanner?.receive() : null;
          if (dg != null) _handle(dg, _scanner!);
        }, onError: (_) {});
    } catch (_) {}
  }

  void _found(Map j, InternetAddress from) {
    onFound(Nearby(
      id: j['id'] as String,
      name: j['name'] as String? ?? 'Device',
      platform: j['platform'] as String? ?? 'unknown',
      address: from.address,
      port: (j['port'] as num?)?.toInt() ?? Eco.tcpPort,
      fingerprint: j['fp'] as String? ?? '',
      seen: DateTime.now(),
    ));
  }

  void _handle(Datagram dg, RawDatagramSocket via) {
    final text = utf8.decode(dg.data, allowMalformed: true);
    final me = info();
    if (text.startsWith(_ask)) {
      try {
        final req = jsonDecode(text.substring(_ask.length)) as Map;
        if (req['id'] == me['id']) return;
        if (req['id'] is String && req['fp'] is String) _found(req, dg.address);
      } catch (_) {}
      final reply = utf8.encode(_answer + jsonEncode({...me, 'v': Eco.protocol}));
      try {
        via.send(reply, dg.address, dg.port);
      } catch (_) {}
    } else if (text.startsWith(_answer)) {
      try {
        final j = jsonDecode(text.substring(_answer.length)) as Map<String, dynamic>;
        if (j['id'] == me['id'] || j['id'] == null) return;
        _found(j, dg.address);
      } catch (_) {}
    }
  }

  Future<List<InternetAddress>> _broadcastTargets() async {
    final targets = <String>{'255.255.255.255'};
    try {
      final ifs = await NetworkInterface.list(type: InternetAddressType.IPv4);
      for (final i in ifs) {
        for (final a in i.addresses) {
          final p = a.address.split('.');
          if (p.length == 4 && !a.isLoopback) targets.add('${p[0]}.${p[1]}.${p[2]}.255');
        }
      }
    } catch (_) {}
    return targets.map(InternetAddress.new).toList();
  }

  /// Asks everyone on the LAN to answer.
  Future<void> scan() async {
    final s = _scanner;
    if (s == null) return;
    final msg = utf8.encode(_ask + jsonEncode({...info(), 'v': Eco.protocol}));
    final targets = [
      ...await _broadcastTargets(),
      for (final a in knownAddresses?.call() ?? const <String>[])
        if (InternetAddress.tryParse(a)?.type == InternetAddressType.IPv4) InternetAddress(a),
    ];
    for (final t in targets) {
      try {
        s.send(msg, t, Eco.discoveryPort);
      } catch (_) {}
    }
  }

  /// Tells everyone we're here (sent at start-up so others list us at once).
  Future<void> announce() async {
    final s = _responder ?? _scanner;
    if (s == null) return;
    final msg = utf8.encode(_answer + jsonEncode({...info(), 'v': Eco.protocol}));
    for (final t in await _broadcastTargets()) {
      try {
        s.send(msg, t, Eco.discoveryPort);
      } catch (_) {}
    }
  }

  void stop() {
    _timer?.cancel();
    _responder?.close();
    _scanner?.close();
  }
}

/// IPv4 addresses of this device on its LANs (for display).
Future<List<String>> lanAddresses() async {
  try {
    final ifs = await NetworkInterface.list(type: InternetAddressType.IPv4);
    return [
      for (final i in ifs)
        for (final a in i.addresses)
          if (!a.isLoopback && !a.address.startsWith('169.254.')) a.address
    ];
  } catch (_) {
    return [];
  }
}
