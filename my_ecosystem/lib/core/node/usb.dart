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
  AdbManager({
    required this.adbPath,
    required this.onChange,
    this.isPaired,
    this.onNotice,
    this.appBuild = 0,
    this.apkDir,
  });

  final String adbPath;

  /// This app's build number; a phone with an older one is offered the update ([outdated]).
  final int appBuild;

  /// The folder with the phone app's APKs (per CPU type, as the build names them).
  final String? apkDir;

  /// Device id -> the older app build it runs, for phones this PC can update over adb.
  final Map<String, int> outdated = {};
  final void Function() onChange;

  /// Only phones paired with this PC get direct access set up.
  final bool Function(DeviceInfo info)? isPaired;
  final void Function(String message)? onNotice;

  /// serial -> forward port on this PC
  final Map<String, int> forwards = {};
  final Map<String, _DirectState> _direct = {};

  /// Device ids whose direct-access helper is running.
  final Set<String> directIds = {};

  /// Device id -> why direct access isn't on for that phone on this cable:
  /// `control_off` (the phone doesn't let paired devices control it), `old_app`
  /// (its Ecosystem can't do direct access), `failed` (the helper didn't start).
  final Map<String, String> directProblem = {};

  /// Phones plugged in whose "Allow USB debugging?" prompt hasn't been accepted yet.
  final Set<String> unauthorized = {};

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
      final rows = [
        for (final ln in const LineSplitter().convert(out).skip(1))
          if (ln.trim().isNotEmpty) ln.trim().split(RegExp(r'\s+'))
      ];
      final serials = <String>[
        for (final r in rows)
          if (r.length > 1 && r[1] == 'device') r[0]
      ];
      final waiting = {
        for (final r in rows)
          if (r.length > 1 && r[1] == 'unauthorized') r[0]
      };
      if (waiting.length != unauthorized.length || !waiting.containsAll(unauthorized)) {
        unauthorized
          ..clear()
          ..addAll(waiting);
        changed = true;
      }
      // forget unplugged devices
      for (final gone in forwards.keys.where((s) => !serials.contains(s)).toList()) {
        forwards.remove(gone);
        final info = devices.remove(gone);
        if (info != null) {
          directProblem.remove(info.id); // about this cable only (the helper itself keeps running)
          outdated.remove(info.id);
          changed = true;
        }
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
          if (await _checkVersion(serial, info)) changed = true;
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
    final before = (directIds.contains(info.id), directProblem[info.id]);
    bool changed() => before != (directIds.contains(info.id), directProblem[info.id]);
    try {
      final q = (await _adb(['-s', serial, 'shell', 'content query --uri content://com.example.my_ecosystem.direct/info']))
          .stdout as String;
      final row = parseContentRow(q);
      final token = row['token'] ?? '';
      final apk = row['apk'] ?? '';
      final pkg = row['pkg'] ?? '';
      if (token.length < 16 || apk.isEmpty || pkg.isEmpty || row['control'] != '1') {
        directIds.remove(info.id);
        directProblem[info.id] = row['control'] == '0' ? 'control_off' : 'old_app';
        return changed();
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
      // Direct access after the cable comes out, until the phone restarts: many phones
      // restart adbd when unplugged, and Android then ends what adbd started, the helper
      // included. With adb on TCP the phone's app starts the helper again by itself
      // (AdbLocal.kt) - once its own adb key is allowed, which it asks for below.
      // Turning TCP on restarts adbd, so it happens before the helper starts.
      var askKeep = false;
      final cable = !serial.contains(':') && !serial.contains('._adb');
      // Reached with `adb connect <ip>:5555` (USB debugging over the network): TCP is on
      // already, only the key is to allow. Turning it on is for the cable only - for a phone
      // this PC reaches over the network, restarting adbd would cut it off. (Wireless
      // debugging with pairing, "._adb" names, uses its own port and TLS: not that.)
      final overTcp = serial.contains(':') && !serial.contains('._adb');
      if ((cable || overTcp) && row['keep'] == '1' && now.difference(st.tcpAt) > const Duration(minutes: 10)) {
        Future<bool> tcpOn() async =>
            ((await _adb(['-s', serial, 'shell', 'getprop service.adb.tcp.port'])).stdout as String).trim() ==
            '$adbTcpPort';
        var on = await tcpOn();
        if (!on && cable) {
          st.tcpAt = now; // some phones refuse it: don't restart their adbd over and over
          await _adb(['-s', serial, 'tcpip', '$adbTcpPort']);
          await _waitOnline(serial);
          on = await tcpOn();
        }
        askKeep = on && row['adb_allowed'] != '1' && now.difference(st.askedAt) > const Duration(minutes: 30);
      }
      var pid = ((await _adb(['-s', serial, 'shell', 'pidof ecosystem_shell'])).stdout as String).trim();
      if (pid.isEmpty) {
        // `trap '' HUP`: should adbd run this on a terminal (an old adb without the shell
        // protocol), the hang-up as the shell exits would end the helper before `setsid`.
        await _adb(['-s', serial, 'shell',
            "trap '' HUP; CLASSPATH='$apk' setsid app_process /system/bin --nice-name=ecosystem_shell "
                'com.example.my_ecosystem.ShellMain $token $pkg '
                '> /data/local/tmp/ecosystem_shell.log 2>&1 < /dev/null &']);
        await Future<void>.delayed(const Duration(milliseconds: 1200));
        pid = ((await _adb(['-s', serial, 'shell', 'pidof ecosystem_shell'])).stdout as String).trim();
        if (pid.isNotEmpty) onNotice?.call('${info.name}: direct access is on — no screen-share prompt, works with its screen off');
      }
      if (pid.isNotEmpty) {
        directIds.add(info.id);
        directProblem.remove(info.id);
        if (askKeep) {
          // the phone shows "Allow USB debugging?" for its own app's key, while the user is here
          st.askedAt = now;
          await _adb(['-s', serial, 'shell', 'content call --uri content://com.example.my_ecosystem.direct --method keep']);
          onNotice?.call('${info.name}: tap “Allow” on the phone and tick “Always allow” — direct access then '
              'keeps working ${cable ? 'after you unplug it' : 'without this PC'}, until the phone restarts');
        }
      } else {
        directIds.remove(info.id);
        directProblem[info.id] = 'failed';
      }
    } catch (_) {}
    return changed();
  }

  /// Whether the phone's app is older than this one (checked every 5 minutes, and
  /// after an update); true if that changed.
  Future<bool> _checkVersion(String serial, DeviceInfo info) async {
    if (appBuild <= 0 || apkDir == null) return false;
    final st = _direct.putIfAbsent(serial, _DirectState.new);
    final now = DateTime.now();
    if (now.difference(st.versionAt) < const Duration(minutes: 5)) return false;
    st.versionAt = now;
    try {
      final out = (await _adb(['-s', serial, 'shell', 'dumpsys package $appPackage | grep -m1 versionCode='])).stdout
          as String;
      final code = int.tryParse(RegExp(r'versionCode=(\d+)').firstMatch(out)?.group(1) ?? '');
      if (code == null) return false;
      // build.py makes one APK per processor type, which Flutter numbers 1000 × the type
      // + the build number (2032: 64-bit ARM, build 32): compare the build number
      final build = code % 1000;
      final was = outdated[info.id];
      if (build < appBuild && await _apkFor(serial) != null) {
        outdated[info.id] = build;
      } else {
        outdated.remove(info.id);
      }
      return was != outdated[info.id];
    } catch (_) {
      return false;
    }
  }

  /// The APK for this phone's processor, from [apkDir].
  Future<String?> _apkFor(String serial) async {
    final dir = apkDir;
    if (dir == null) return null;
    final abi = ((await _adb(['-s', serial, 'shell', 'getprop ro.product.cpu.abi'])).stdout as String).trim();
    final name = switch (abi) {
      'arm64-v8a' => 'Ecosystem-Android.apk',
      'armeabi-v7a' || 'armeabi' => 'Ecosystem-Android-32bit.apk',
      'x86_64' => 'Ecosystem-Android-x86_64.apk',
      _ => null,
    };
    if (name == null) return null;
    final f = File('$dir${Platform.pathSeparator}$name');
    return await f.exists() ? f.path : null;
  }

  /// Installs this PC's version of the app on that phone (over its adb link, cable or
  /// network); null when done, else why not.
  Future<String?> installApp(String deviceId) async {
    final serial = devices.entries.where((e) => e.value.id == deviceId).map((e) => e.key).firstOrNull;
    if (serial == null) return 'That phone isn’t connected to this PC by adb right now';
    final apk = await _apkFor(serial);
    if (apk == null) return 'No matching phone app next to this PC app';
    try {
      final r = await Process.run(adbPath, ['-s', serial, 'install', '-r', apk]).timeout(const Duration(minutes: 4));
      final out = '${r.stdout}\n${r.stderr}';
      if (!out.contains('Success')) {
        final why = RegExp(r'Failure \[([^\]]+)\]').firstMatch(out)?.group(1) ?? out.trim().split('\n').last;
        return 'The phone refused the update: $why';
      }
    } on TimeoutException {
      return 'The update took too long (is the phone still connected?)';
    }
    // Android stopped the old app; it starts again by itself (MY_PACKAGE_REPLACED)
    final st = _direct[serial];
    if (st != null) {
      st.versionAt = DateTime.fromMillisecondsSinceEpoch(0);
      st.checked = DateTime.fromMillisecondsSinceEpoch(0);
      st.granted = false; // grants of the old install carry over, but check again
    }
    outdated.remove(deviceId);
    onChange();
    return null;
  }

  /// Waits (up to ~10 s) for a phone to come back on the cable after adbd restarted.
  Future<void> _waitOnline(String serial) async {
    for (var i = 0; i < 20; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      try {
        final state = ((await _adb(['-s', serial, 'get-state'])).stdout as String).trim();
        if (state == 'device') return;
      } catch (_) {}
    }
  }

  int? portFor(String deviceId) {
    for (final e in devices.entries) {
      if (e.value.id == deviceId) return forwards[e.key];
    }
    return null;
  }
}

/// adb over TCP on the phone (what `adb tcpip` turns on, until the phone restarts).
const adbTcpPort = 5555;

class _DirectState {
  DateTime checked = DateTime.fromMillisecondsSinceEpoch(0);
  bool granted = false;
  DateTime tcpAt = DateTime.fromMillisecondsSinceEpoch(0); // last `adb tcpip` (it restarts adbd)
  DateTime askedAt = DateTime.fromMillisecondsSinceEpoch(0); // last time the phone was asked to allow its key
  DateTime versionAt = DateTime.fromMillisecondsSinceEpoch(0); // last look at its app's version
}

/// The phone app's package name.
const appPackage = 'com.example.my_ecosystem';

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
