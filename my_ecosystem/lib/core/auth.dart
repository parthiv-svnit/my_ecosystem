import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'constants.dart';
import 'peers.dart';

/// HMAC-SHA256 as lower-case hex.
String hmacHex(List<int> key, String message) => Hmac(sha256, key).convert(utf8.encode(message)).toString();

String _macInput(String ch, String from, String to, int ts, String nonce) => 'eco3|$ch|$from|$to|$ts|$nonce';

/// The HELLO a client sends to a paired device. The MAC proves we hold the
/// pair secret; ts + nonce make it single-use.
Map<String, dynamic> signedHello({
  required String myId,
  required Peer peer,
  required String ch,
  Map<String, dynamic> extra = const {},
}) {
  final ts = DateTime.now().millisecondsSinceEpoch;
  final nonce = randomHex(12);
  return {
    ...extra,
    'v': Eco.protocol,
    'ch': ch,
    'from': myId,
    'to': peer.id,
    'ts': ts,
    'nonce': nonce,
    'mac': hmacHex(peer.secretBytes, _macInput(ch, myId, peer.id, ts, nonce)),
  };
}

/// Remembers recently used nonces so a captured HELLO can't be replayed.
class NonceCache {
  final Map<String, int> _seen = {};

  bool fresh(String nonce, int now) {
    if (_seen.length > 5000) {
      _seen.removeWhere((_, t) => now - t > const Duration(minutes: 10).inMilliseconds);
    }
    if (_seen.containsKey(nonce)) return false;
    _seen[nonce] = now;
    return true;
  }
}

enum AuthResult { ok, unpaired, badMac, stale, replay }

AuthResult verifyHello(Map<String, dynamic> hello, Peer? peer, String myId, NonceCache cache) {
  if (peer == null) return AuthResult.unpaired;
  final ch = hello['ch'] as String? ?? '';
  final from = hello['from'] as String? ?? '';
  final to = hello['to'] as String? ?? '';
  final ts = (hello['ts'] as num?)?.toInt() ?? 0;
  final nonce = hello['nonce'] as String? ?? '';
  final mac = hello['mac'] as String? ?? '';
  if (to.isNotEmpty && to != myId) return AuthResult.unpaired;
  final expected = hmacHex(peer.secretBytes, _macInput(ch, from, to, ts, nonce));
  if (!_constantTimeEquals(expected, mac)) return AuthResult.badMac;
  final now = DateTime.now().millisecondsSinceEpoch;
  // Generous window: phone and PC clocks are often a few minutes apart.
  if ((now - ts).abs() > const Duration(hours: 12).inMilliseconds) return AuthResult.stale;
  if (nonce.length < 16 || !cache.fresh(nonce, now)) return AuthResult.replay;
  return AuthResult.ok;
}

bool _constantTimeEquals(String a, String b) {
  if (a.length != b.length) return false;
  var r = 0;
  for (var i = 0; i < a.length; i++) {
    r |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
  }
  return r == 0;
}

/// Pairing verification code. Both devices compute it from what *they* saw:
/// the server's TLS fingerprint, the client's fingerprint and both nonces.
/// The client commits to its nonce before seeing the server's, so a
/// man-in-the-middle can't steer the two codes to match (1 in a million).
String pairingCode({
  required String serverFp,
  required String clientFp,
  required String clientNonce,
  required String serverNonce,
}) {
  final d = sha256.convert(utf8.encode('eco3-pair|$serverFp|$clientFp|$clientNonce|$serverNonce')).bytes;
  final n = ((d[0] << 24) | (d[1] << 16) | (d[2] << 8) | d[3]) & 0x7fffffff;
  final code = (n % 1000000).toString().padLeft(6, '0');
  return '${code.substring(0, 3)} ${code.substring(3)}';
}

String commitment(String nonce) => sha256.convert(utf8.encode('eco3-commit|$nonce')).toString();

/// Key material derived from a pair secret (for remote signaling).
List<int> deriveKey(List<int> secret, String label) => Hmac(sha256, secret).convert(utf8.encode(label)).bytes;
