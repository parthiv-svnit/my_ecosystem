import 'dart:io';

import 'package:flutter/foundation.dart';

/// Whether Windows starts Ecosystem when the user signs in.
class StartupState {
  const StartupState({this.registered = false, this.disabled = false, this.command = '', this.ours = false});

  /// An entry exists in the Run key...
  final bool registered;

  /// ...but Task Manager's "Startup apps" page has turned it off.
  final bool disabled;

  /// What it starts.
  final String command;

  /// It starts this very program (not an older build somewhere else).
  final bool ours;

  bool get on => registered && !disabled;
}

/// "Start with Windows": the per-user Run key, which is what Windows itself
/// reads at sign-in.
///
/// The registry is the truth, not a saved preference: an entry written by
/// another copy of the app (a debug build in the source tree, an older folder)
/// showed the setting as on while Windows started a program that wasn't the
/// one in use. Release builds point the entry at themselves every time they
/// start; debug builds never write it.
class WindowsStartup {
  static const _run = r'HKCU\Software\Microsoft\Windows\CurrentVersion\Run';
  static const _approved = r'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\StartupApproved\Run';
  static const _value = 'Ecosystem';

  /// Only a built app (dist folder or installed) may register itself: a debug
  /// build lives in the source tree and is gone or stale after the next build.
  static bool get supported => Platform.isWindows && kReleaseMode;

  static String get _exe => Platform.resolvedExecutable;

  static String get command => '"$_exe" --minimized';

  static Future<String?> _query(String key) async {
    try {
      final r = await Process.run('reg', ['query', key, '/v', _value]);
      if (r.exitCode != 0) return null;
      return parseRegValue(r.stdout as String, _value);
    } catch (_) {
      return null;
    }
  }

  static Future<StartupState> read() async {
    if (!Platform.isWindows) return const StartupState();
    final cmd = await _query(_run);
    if (cmd == null) return const StartupState();
    return StartupState(
      registered: true,
      disabled: startupApprovedOff(await _query(_approved)),
      command: cmd,
      ours: sameExe(exeOfCommand(cmd), _exe),
    );
  }

  /// Turns starting with Windows on or off for this copy of the app.
  static Future<bool> set(bool on) async {
    if (!Platform.isWindows) return false;
    try {
      if (on) {
        final r = await Process.run('reg', ['add', _run, '/v', _value, '/t', 'REG_SZ', '/d', command, '/f']);
        if (r.exitCode != 0) return false;
      } else {
        await Process.run('reg', ['delete', _run, '/v', _value, '/f']);
      }
      // Turned off in Task Manager earlier: that switch would keep it from starting.
      await Process.run('reg', ['delete', _approved, '/v', _value, '/f']);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// At start (release builds): an entry that starts another program - an old
  /// build, a moved folder - starts this one instead. [wanted] is the saved
  /// choice: an entry that went missing is made again. Returns the state.
  static Future<StartupState> heal({required bool wanted}) async {
    var st = await read();
    if (!supported) return st;
    if ((st.registered && !st.ours) || (wanted && !st.registered)) {
      try {
        await Process.run('reg', ['add', _run, '/v', _value, '/t', 'REG_SZ', '/d', command, '/f']);
      } catch (_) {}
      st = await read();
    }
    return st;
  }
}

/// The data of [name] in `reg query` output:
/// `    Ecosystem    REG_SZ    "C:\...\Ecosystem.exe" --minimized`.
@visibleForTesting
String? parseRegValue(String out, String name) {
  for (final line in out.split(RegExp(r'\r?\n'))) {
    final m = RegExp(r'^\s+(.+?)\s{4}(REG_\w+)\s{4}(.*)$').firstMatch(line);
    if (m != null && m.group(1)!.toLowerCase() == name.toLowerCase()) return m.group(3)!.trim();
  }
  return null;
}

/// StartupApproved data (REG_BINARY hex): an odd first byte (03, 07) means
/// the entry was turned off in Task Manager.
@visibleForTesting
bool startupApprovedOff(String? hexData) {
  if (hexData == null || hexData.length < 2) return false;
  final b = int.tryParse(hexData.substring(0, 2), radix: 16);
  return b != null && b.isOdd;
}

/// The program a Run command starts: `"C:\a b\x.exe" --flag` or `C:\x.exe --flag`.
String exeOfCommand(String cmd) {
  final c = cmd.trim();
  if (c.startsWith('"')) {
    final end = c.indexOf('"', 1);
    return end > 0 ? c.substring(1, end) : c.substring(1);
  }
  final sp = c.indexOf(' ');
  return sp > 0 ? c.substring(0, sp) : c;
}

bool sameExe(String a, String b) =>
    a.replaceAll('/', r'\').toLowerCase() == b.replaceAll('/', r'\').toLowerCase();
