import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

/// Network constants of protocol v3 (shared by every Ecosystem device).
class Eco {
  static const protocol = 3;
  static const appName = 'Ecosystem';

  /// TLS port every device listens on (all channels).
  static const tcpPort = 47800;

  /// UDP port for LAN discovery.
  static const discoveryPort = 47801;

  /// On a phone: `adb reverse tcp:47810 tcp:47800` reaches the PC over USB.
  static const usbReversePort = 47810;

  /// On a PC: `adb forward tcp:4782x tcp:47800` reaches phone #x over USB.
  static const usbForwardBase = 47820;
}

/// Channel names (the `ch` field of HELLO).
class Ch {
  static const info = 'info';
  static const pair = 'pair';
  static const control = 'control';
  static const video = 'video';
  static const cursor = 'cursor';
  static const files = 'files';
  static const xfer = 'xfer';

  /// The device's sound (`source: output`), or a lost phone's microphone (`source: mic`).
  static const audio = 'audio';

  /// Finding a lost phone: its location and how it is doing (camera: [video] with `source: camera`).
  static const find = 'find';

  /// Served by the device's screen engine (the PC engine / the phone's screen host).
  static const screen = {control, video, cursor, audio, find};
}

/// Framed-packet types (video, cursor and audio channels).
class PacketType {
  static const config = 0;
  static const jpeg = 1;
  static const cursorShape = 2;
  static const cursorPos = 3;
  static const h264 = 4;
  static const cursorCached = 5;
  static const cursorHidden = 6;

  /// One Opus packet: 20 ms of sound at 48 kHz.
  static const opus = 7;
}

/// How to reach a device.
enum NetRoute { wired, wireless, remote }

extension NetRouteName on NetRoute {
  /// What the app calls the route.
  String get title => switch (this) {
        NetRoute.wired => 'Wired',
        NetRoute.wireless => 'Local',
        NetRoute.remote => 'Remote',
      };

  /// What it runs over.
  String get means => switch (this) {
        NetRoute.wired => 'USB cable',
        NetRoute.wireless => 'Wi-Fi / hotspot',
        NetRoute.remote => 'Internet',
      };

  String get label => switch (this) {
        NetRoute.wired => 'Wired (USB)',
        NetRoute.wireless => 'Local (Wi-Fi)',
        NetRoute.remote => 'Remote (internet)',
      };
}

final _rng = Random.secure();

Uint8List randomBytes(int n) => Uint8List.fromList(List.generate(n, (_) => _rng.nextInt(256)));

String hex(List<int> bytes) {
  final sb = StringBuffer();
  for (final b in bytes) {
    sb.write(b.toRadixString(16).padLeft(2, '0'));
  }
  return sb.toString();
}

Uint8List unhex(String s) {
  final out = Uint8List(s.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    out[i] = int.parse(s.substring(i * 2, i * 2 + 2), radix: 16);
  }
  return out;
}

String randomHex(int bytes) => hex(randomBytes(bytes));

Map<String, dynamic> decodeJsonObject(String s) {
  final v = jsonDecode(s);
  if (v is Map<String, dynamic>) return v;
  throw const FormatException('expected a JSON object');
}

String formatBytes(num bytes) {
  if (bytes < 1024) return '${bytes.toInt()} B';
  const units = ['KB', 'MB', 'GB', 'TB'];
  var v = bytes / 1024;
  var i = 0;
  while (v >= 1024 && i < units.length - 1) {
    v /= 1024;
    i++;
  }
  return '${v.toStringAsFixed(v >= 100 ? 0 : (v >= 10 ? 1 : 2))} ${units[i]}';
}

String formatSpeed(num bytesPerSec) => '${formatBytes(bytesPerSec)}/s';
