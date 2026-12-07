import 'dart:convert';
import 'dart:io';

import 'package:basic_utils/basic_utils.dart';
import 'package:crypto/crypto.dart';

import 'constants.dart';

/// This device: a stable id, a display name and a TLS key + self-signed
/// certificate. The certificate's SHA-256 fingerprint is what paired devices
/// pin, so nobody can impersonate this device even on a hostile network.
class Identity {
  Identity({
    required this.id,
    required this.name,
    required this.platform,
    required this.certPem,
    required this.keyPem,
  }) : fingerprint = certFingerprint(certPem);

  final String id;
  String name;
  final String platform;
  final String certPem;
  final String keyPem;
  final String fingerprint;

  SecurityContext serverContext() => SecurityContext()
    ..useCertificateChainBytes(utf8.encode(certPem))
    ..usePrivateKeyBytes(utf8.encode(keyPem));

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'platform': platform,
        'cert': certPem,
        'key': keyPem,
      };

  /// Public part, safe to show / send.
  Map<String, dynamic> publicInfo() => {'id': id, 'name': name, 'platform': platform, 'fp': fingerprint};

  static String certFingerprint(String pem) =>
      sha256.convert(CryptoUtils.getBytesFromPEMString(pem)).toString();

  static Identity generate({required String name, required String platform}) {
    final pair = CryptoUtils.generateEcKeyPair();
    final priv = pair.privateKey as ECPrivateKey;
    final pub = pair.publicKey as ECPublicKey;
    final id = randomHex(12);
    final csr = X509Utils.generateEccCsrPem({'CN': 'ecosystem-$id', 'O': 'Ecosystem'}, priv, pub);
    final cert = X509Utils.generateSelfSignedCertificate(priv, csr, 365 * 30,
        serialNumber: (BigInt.parse(randomHex(8), radix: 16) >> 1).toString()); // positive, 63 bit
    return Identity(
      id: id,
      name: name,
      platform: platform,
      certPem: cert,
      keyPem: CryptoUtils.encodeEcPrivateKeyToPem(priv),
    );
  }

  /// Loads `identity.json` from [dir], creating it on first run.
  static Future<Identity> loadOrCreate(Directory dir, {required String defaultName, required String platform}) async {
    final f = File('${dir.path}${Platform.pathSeparator}identity.json');
    if (await f.exists()) {
      try {
        final j = decodeJsonObject(await f.readAsString());
        return Identity(
          id: j['id'] as String,
          name: (j['name'] as String?)?.trim().isNotEmpty == true ? j['name'] as String : defaultName,
          platform: platform,
          certPem: j['cert'] as String,
          keyPem: j['key'] as String,
        );
      } catch (_) {
        // corrupt: regenerate (devices will need to pair again)
      }
    }
    await dir.create(recursive: true);
    final me = generate(name: defaultName, platform: platform);
    await me.save(dir);
    return me;
  }

  Future<void> save(Directory dir) async {
    final f = File('${dir.path}${Platform.pathSeparator}identity.json');
    final tmp = File('${f.path}.tmp');
    await tmp.writeAsString(jsonEncode(toJson()), flush: true);
    await tmp.rename(f.path);
  }
}
