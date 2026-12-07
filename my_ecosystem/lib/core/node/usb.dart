import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../conn.dart';
import '../constants.dart';

/// Result of asking a device "who are you" (the unauthenticated info channel).
class DeviceInfo {
  DeviceInfo(this.id, this.name, this.platform, this.fingerprint, this.certFp);
  final String id;
  final String name;
  final String platform;
  final String fingerprint; // what the device claims
  final String certFp; // what its TLS certificate really is
  bool get consistent => fingerprint == certFp;
}

String certSha256(X509Certificate c) => sha256.convert(c.der).toString();

Future<DeviceInfo?> probeInfo(String host, int port, {Duration timeout = const Duration(seconds: 2)}) async {
  SecureSocket? s;
  try {
    String? fp;
    s = await SecureSocket.connect(host, port, timeout: timeout, onBadCertificate: (c) {
      fp = certSha256(c);
      return true;
    });
    fp ??= s.peerCertificate == null ? '' : certSha256(s.peerCertificate!);
    final c = Conn(s);
    c.writeLine('HELLO ${jsonEncode({'v': Eco.protocol, 'ch': Ch.info})}');
    final line = await c.readLine(timeout: timeout);
    c.destroy();
    if (!line.startsWith('OK ')) return null;
    final j = decodeJsonObject(line.substring(3));
    return DeviceInfo(j['id'] as String, j['name'] as String? ?? 'Device', j['platform'] as String? ?? '?',
        j['fp'] as String? ?? '', fp ?? '');
  } catch (_) {
    s?.destroy();
    return null;
  }
}

/// PC side of Wired mode: keeps `adb reverse` (phone -> PC) and `adb forward`
/// (PC -> phone) alive for every USB-connected phone and finds out which
/// Ecosystem device sits behind each cable.
///
/// The old host only set tunnels for *new* serials, so a tunnel lost to an
/// adb restart or a quick re-plug was never restored. This re-checks the
/// actual tunnel lists on every poll.
class AdbManager {
  AdbManager({required this.adbPath, required this.onChange, this.isPaired, this.onNotice});

  final String adbPath;
  final void Function() onChange;

  /// Only phones paired with this PC get direct access set up.
  final bool Function(DeviceInfo info)? isPaired;
  final void Function(String message)? onNotice;

  /// serial -> forward port on this PC
  final Map<String, int> forwards = {};
  final Map<String, _DirectState> _direct = {};

  /// Device ids whose direct-access helper is running.
  final Set<String> directIds = {};

  /// serial -> device info found through the forward
  final Map<String, DeviceInfo> devices = {};
  Timer? _timer;
  bool _busy = false;
  String lastError = '';

  void start() {
    _timer = Timer.periodic(const Duration(seconds: 3), (_) => poll());
    poll();
  }

  void stop() => _timer?.cancel();

  Future<ProcessResult> _adb(List<String> args) =>
      Process.run(adbPath, args, runInShell: false).timeout(const Duration(seconds: 8));

  Future<void> poll() async {
    if (_busy) return;
    _busy = true;
    var changed = false;
    try {
      final out = (await _adb(['devices'])).stdout as String;
      final serials = <String>[
        for (final ln in const LineSplitter().convert(out).skip(1))
          if (ln.trim().endsWith('device')) ln.split(RegExp(r'\s+')).first
      ];
      // forget unplugged devices
      for (final gone in forwards.keys.where((s) => !serials.contains(s)).toList()) {
        forwards.remove(gone);
        if (devices.remove(gone) != null) changed = true;
      }
      if (serials.isEmpty) {
        if (changed) onChange();
        return;
      }
      final fwdList = (await _adb(['forward', '--list'])).stdout as String;
      for (final serial in serials) {
        // phone -> PC
        final rev = (await _adb(['-s', serial, 'reverse', '--list'])).stdout as String;
        if (!rev.contains('tcp:${Eco.usbReversePort} tcp:${Eco.tcpPort}')) {
          await _adb(['-s', serial, 'reverse', 'tcp:${Eco.usbReversePort}', 'tcp:${Eco.tcpPort}']);
        }
        // PC -> phone
        var port = forwards[serial];
        if (port == null) {
          final used = forwards.values.toSet();
          port = Eco.usbForwardBase;
          while (used.contains(port)) {
            port = port! + 1;
          }
          forwards[serial] = port!;
        }
        if (!fwdList.contains('$serial tcp:$port tcp:${Eco.tcpPort}')) {
          await _adb(['-s', serial, 'forward', 'tcp:$port', 'tcp:${Eco.tcpPort}']);
        }
        final info = await probeInfo('127.0.0.1', port);
        if (info != null && (isPaired?.call(info) ?? false)) {
          if (await _setupDirect(serial, info)) changed = true;
        }
        final old = devices[serial];
        if (info == null) {
          if (devices.remove(serial) != null) changed = true;
        } else if (old == null || old.id != info.id || old.name != info.name) {
          devices[serial] = info;
          changed = true;
        }
      }
      lastError = '';
    } catch (e) {
      lastError = e.toString();
    } finally {
      _busy = false;
    }
    if (changed) onChange();
  }

  /// Direct access for a paired phone on this cable: starts the helper
  /// (prompt-free screen + real input + screen-off control, until the phone
  /// reboots) and grants what keeps working afterwards without the cable:
  /// screen capture without the "Start now" dialog, the input service and
  /// background running. Checked every 20 s; returns true if the state changed.
  Future<bool> _setupDirect(String serial, DeviceInfo info) async {
    final st = _direct.putIfAbsent(serial, _DirectState.new);
    final now = DateTime.now();
    if (now.difference(st.checked) < const Duration(seconds: 20)) return false;
    st.checked = now;
    final before = directIds.contains(info.id);
    try {
      final q = (await _adb(['-s', serial, 'shell', 'content query --uri content://com.example.my_ecosystem.direct/info']))
          .stdout as String;
      final row = parseContentRow(q);
      final token = row['token'] ?? '';
      final apk = row['apk'] ?? '';
      final pkg = row['pkg'] ?? '';
      if (token.length < 16 || apk.isEmpty || pkg.isEmpty || row['control'] != '1') {
        directIds.remove(info.id);
        return before;
      }
      if (!st.granted) {
        await _adb(['-s', serial, 'shell',
            'appops set $pkg PROJECT_MEDIA allow; appops set $pkg SYSTEM_ALERT_WINDOW allow; '
                'dumpsys deviceidle whitelist +$pkg >/dev/null 2>&1']);
        final a11y = row['a11y'] ?? '';
        if (a11y.isNotEmpty) {
          final cur = ((await _adb(['-s', serial, 'shell', 'settings get secure enabled_accessibility_services'])).stdout
                  as String)
              .trim();
          final list = cur.isEmpty || cur == 'null' ? <String>[] : cur.split(':');
          if (!list.contains(a11y)) {
            await _adb(['-s', serial, 'shell',
                "settings put secure enabled_accessibility_services '${[...list, a11y].join(':')}'; "
                    'settings put secure accessibility_enabled 1']);
          }
        }
        st.granted = true;
      }
      var pid = ((await _adb(['-s', serial, 'shell', 'pidof ecosystem_shell'])).stdout as String).trim();
      if (pid.isEmpty) {
        await _adb(['-s', serial, 'shell',
            "CLASSPATH='$apk' setsid app_process /system/bin --nice-name=ecosystem_shell "
                'com.example.my_ecosystem.ShellMain $token $pkg '
                '> /data/local/tmp/ecosystem_shell.log 2>&1 < /dev/null &']);
        await Future<void>.delayed(const Duration(milliseconds: 1200));
        pid = ((await _adb(['-s', serial, 'shell', 'pidof ecosystem_shell'])).stdout as String).trim();
        if (pid.isNotEmpty) onNotice?.call('${info.name}: direct access is on — no screen-share prompt, works with its screen off');
      }
      if (pid.isNotEmpty) {
        directIds.add(info.id);
      } else {
        directIds.remove(info.id);
      }
    } catch (_) {}
    return before != directIds.contains(info.id);
  }

  int? portFor(String deviceId) {
    for (final e in devices.entries) {
      if (e.value.id == deviceId) return forwards[e.key];
    }
    return null;
  }
}

class _DirectState {
  DateTime checked = DateTime.fromMillisecondsSinceEpoch(0);
  bool granted = false;
}

/// `content query` output: `Row: 0 key=value, key=value, ...` (values have no ", ").
Map<String, String> parseContentRow(String out) {
  final line = const LineSplitter().convert(out).firstWhere((l) => l.startsWith('Row:'), orElse: () => '');
  if (line.isEmpty) return {};
  final body = line.replaceFirst(RegExp(r'^Row:\s*\d+\s*'), '');
  final res = <String, String>{};
  for (final part in body.split(', ')) {
    final i = part.indexOf('=');
    if (i > 0) res[part.substring(0, i).trim()] = part.substring(i + 1).trim();
  }
  return res;
}

/// Phone side of Wired mode: is a PC reachable through `adb reverse`?
class UsbProbe {
  UsbProbe({required this.onChange});
  final void Function() onChange;
  DeviceInfo? pc;
  Timer? _timer;

  void start() {
    _timer = Timer.periodic(const Duration(seconds: 3), (_) => poll());
    poll();
  }

  void stop() => _timer?.cancel();

  Future<void> poll() async {
    final info = await probeInfo('127.0.0.1', Eco.usbReversePort, timeout: const Duration(milliseconds: 1500));
    final changed = (info?.id != pc?.id) || (info?.name != pc?.name);
    pc = info;
    if (changed) onChange();
  }
}

/// Finds adb: bundled next to the app, on PATH, or in the Android SDK.
String? findAdb(String? bundledDir) {
  final candidates = <String>[
    if (bundledDir != null) '$bundledDir\\adb.exe',
    for (final base in [
      Platform.environment['ANDROID_HOME'],
      Platform.environment['ANDROID_SDK_ROOT'],
      if (Platform.environment['LOCALAPPDATA'] != null) '${Platform.environment['LOCALAPPDATA']}\\Android\\Sdk',
    ])
      if (base != null) '$base\\platform-tools\\adb.exe',
  ];
  for (final c in candidates) {
    if (File(c).existsSync()) return c;
  }
  final path = Platform.environment['PATH'] ?? '';
  for (final dir in path.split(Platform.isWindows ? ';' : ':')) {
    final c = '$dir${Platform.pathSeparator}adb${Platform.isWindows ? '.exe' : ''}';
    if (dir.isNotEmpty && File(c).existsSync()) return c;
  }
  return null;
}
