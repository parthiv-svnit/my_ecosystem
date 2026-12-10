import 'dart:io';

import 'windows_startup.dart';

/// Explorer integration for files and folders: right-click → "Send with
/// Ecosystem" (on Windows 11 under "Show more options": the new short menu only
/// takes packaged apps) and "Send to → Ecosystem". Both start Ecosystem.exe with
/// the files; a running app takes them over from the new process.
///
/// The installer registers the same entries; this lets the portable folder do
/// it too, and keeps them pointing at the app that's in use.
class WindowsShellMenu {
  static const _verb = 'EcosystemSend';
  static const _label = 'Send with Ecosystem';
  static const _classes = [r'HKCU\Software\Classes\*\shell', r'HKCU\Software\Classes\Directory\shell'];

  static String get _exe => Platform.resolvedExecutable;

  static File get _sendTo {
    final appData = Platform.environment['APPDATA'] ?? '';
    return File('$appData\\Microsoft\\Windows\\SendTo\\Ecosystem.lnk');
  }

  /// The program the right-click entry starts, or null when there's none.
  static Future<String?> registeredExe() async {
    try {
      final r = await Process.run('reg', ['query', '${_classes.first}\\$_verb\\command', '/ve']);
      if (r.exitCode != 0) return null;
      final data = firstRegData(r.stdout as String);
      return data == null ? null : exeOfCommand(data);
    } catch (_) {
      return null;
    }
  }

  static Future<bool> isRegistered() async => await registeredExe() != null;

  static Future<bool> set(bool on) async {
    if (!Platform.isWindows) return false;
    var ok = true;
    try {
      for (final base in _classes) {
        final key = '$base\\$_verb';
        if (on) {
          for (final args in [
            ['add', key, '/ve', '/d', _label, '/f'],
            ['add', key, '/v', 'Icon', '/d', '"$_exe",0', '/f'],
            ['add', key, '/v', 'MultiSelectModel', '/d', 'Player', '/f'],
            ['add', '$key\\command', '/ve', '/d', '"$_exe" "%1"', '/f'],
          ]) {
            ok = (await Process.run('reg', args)).exitCode == 0 && ok;
          }
        } else {
          await Process.run('reg', ['delete', key, '/f']);
        }
      }
      if (on) {
        await _shortcut(_sendTo.path, _exe);
      } else if (_sendTo.existsSync()) {
        _sendTo.deleteSync();
      }
    } catch (_) {
      return false;
    }
    return ok;
  }

  /// At start (release builds): entries that start another copy of the app start
  /// this one instead; [wanted] (not turned off by the user) adds missing ones.
  static Future<void> heal({required bool wanted}) async {
    if (!WindowsStartup.supported) return;
    final exe = await registeredExe();
    if ((exe != null && !sameExe(exe, _exe)) || (wanted && (exe == null || !_sendTo.existsSync()))) {
      await set(true);
    }
  }

  static Future<void> _shortcut(String lnk, String target) async {
    String q(String s) => "'${s.replaceAll("'", "''")}'";
    await Process.run('powershell.exe', [
      '-NoProfile',
      '-NonInteractive',
      '-ExecutionPolicy',
      'Bypass',
      '-Command',
      '\$s = (New-Object -ComObject WScript.Shell).CreateShortcut(${q(lnk)}); '
          '\$s.TargetPath = ${q(target)}; \$s.IconLocation = ${q('$target,0')}; '
          '\$s.Description = ${q('Send to your devices with Ecosystem')}; \$s.Save()',
    ]);
  }
}

/// The data of the first value in `reg query` output (the default value's name
/// is translated on non-English Windows, so it isn't matched by name).
String? firstRegData(String out) {
  for (final line in out.split(RegExp(r'\r?\n'))) {
    final m = RegExp(r'^\s+.*?\s{4}(REG_\w+)\s{4}(.*)$').firstMatch(line);
    if (m != null) return m.group(2)!.trim();
  }
  return null;
}
