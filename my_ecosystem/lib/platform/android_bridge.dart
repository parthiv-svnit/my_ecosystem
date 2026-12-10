import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';

/// Native (Kotlin) side of the Android app: the background service, the
/// screen-sharing host (MediaProjection + MediaCodec + Accessibility input),
/// permissions and the share sheet.
class AndroidBridge {
  static const _ch = MethodChannel('ecosystem/native');
  static const _events = EventChannel('ecosystem/native/events');

  static Stream<Map<String, dynamic>>? _stream;

  static Stream<Map<String, dynamic>> get events =>
      _stream ??= _events.receiveBroadcastStream().map((e) => (e as Map).cast<String, dynamic>()).asBroadcastStream();

  static Future<T?> _call<T>(String method, [Object? args]) async {
    try {
      return await _ch.invokeMethod<T>(method, args);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  static Future<Map<String, dynamic>> info() async =>
      ((await _call<Map>('info')) ?? {}).cast<String, dynamic>();

  /// Foreground service: keeps Ecosystem reachable while the app is closed.
  static Future<void> startService() => _call('startService');
  static Future<void> stopService() => _call('stopService');

  /// Local screen host (127.0.0.1) the node forwards screen channels to.
  static Future<Map<String, dynamic>?> startHost() async => (await _call<Map>('hostStart'))?.cast<String, dynamic>();

  static Future<Map<String, dynamic>> hostStatus() async =>
      ((await _call<Map>('hostStatus')) ?? {}).cast<String, dynamic>();

  static Future<void> openAccessibilitySettings() => _call('openAccessibilitySettings');
  static Future<bool> allFilesAccess() async => await _call<bool>('allFilesAccess') ?? false;
  static Future<void> requestAllFilesAccess() => _call('requestAllFilesAccess');
  static Future<bool> notificationsAllowed() async => await _call<bool>('notificationsAllowed') ?? true;
  static Future<void> requestNotifications() => _call('requestNotifications');
  static Future<bool> batteryUnrestricted() async => await _call<bool>('batteryUnrestricted') ?? true;
  static Future<void> requestBatteryUnrestricted() => _call('requestBatteryUnrestricted');
  static Future<void> requestScreenCapture() => _call('requestScreenCapture');
  static Future<void> stopScreenCapture() => _call('stopScreenCapture');
  /// What another app shared to Ecosystem (taken once): `paths`, or else `text`.
  static Future<(List<String>, String?)> takeShared() async {
    final m = (await _call<Map>('takeShared')) ?? const {};
    return (((m['paths'] as List?) ?? const []).cast<String>(), m['text'] as String?);
  }
  static Future<void> openFile(String path) => _call('openFile', {'path': path});
  static Future<void> openFolder(String path) => _call('openFolder', {'path': path});
  static Future<void> keepScreenOn(bool on) => _call('keepScreenOn', on);

  /// While this phone shows another device: Wi-Fi without power-save naps (they hold
  /// single packets back 50-300 ms, and the picture with them).
  static Future<void> viewing(bool on) => _call('viewing', on);
  static Future<void> multicastLock(bool on) => _call('multicastLock', on);

  /// While QuickDrop shares: Wi-Fi without power-save naps, with the screen off too.
  static Future<void> quickDropWifi(bool on) => _call('quickDropWifi', on);
  static Future<void> notify(String title, String text) => _call('notify', {'title': title, 'text': text});

  /// Mirrors "let paired devices control this phone" to the native side (the
  /// PC only sets up direct access when it is on; turning it off stops the helper).
  static Future<void> setAllowControl(bool on) => _call('setAllowControl', on);

  /// Stops the direct-access helper until a PC starts it again.
  static Future<void> directStop() => _call('directStop');

  /// Keeps the phone awake enough for paired devices to reach it with the screen off.
  static Future<void> setStayAwake(bool on) => _call('setStayAwake', on);

  /// A transfer runs (keeps the processor awake with the screen off until told otherwise,
  /// at most 10 minutes per call).
  static Future<void> transferring(bool on) => _call('transferring', on);

  /// Keep direct access after unplugging (the PC reads this before turning on adb over TCP).
  static Future<void> setKeepDirect(bool on) => _call('setKeepUnplugged', on);

  /// Asks the phone to let this app restart direct access (Android shows its
  /// "Allow USB debugging?" prompt for the app's own key).
  static Future<void> allowDirectRestart() => _call('allowDirectRestart');

  /// "Find this phone": paired devices may locate it and use its camera / microphone.
  static Future<void> setFindEnabled(bool on) => _call('setFindEnabled', on);

  /// Every time a paired device found this phone, oldest first: `t` (ms), `peer`, `what`.
  static Future<List<Map<String, dynamic>>> findLog() async {
    final s = await _call<String>('findLog');
    if (s == null) return const [];
    try {
      return (jsonDecode(s) as List).map((e) => (e as Map).cast<String, dynamic>()).toList();
    } catch (_) {
      return const [];
    }
  }

  static Future<void> clearFindLog() => _call('clearFindLog');

  /// This phone as the trackpad of its desktop (DeX) that a PC shows: null once connected,
  /// or why not (`no_direct`: the direct-access helper isn't running).
  static Future<String?> dexPadOpen() => _call<String>('dexPadOpen');
  static Future<void> dexPadSend(String line) => _call('dexPadSend', line);
  static Future<void> dexPadClose() => _call('dexPadClose');

  /// Ends what paired devices are doing to find this phone right now (it stays findable).
  static Future<void> findStop() => _call('findStop');

  /// Asks for runtime permissions: location, background_location, camera, microphone,
  /// notifications. False when there was nothing to ask (all granted, or no activity).
  static Future<bool> requestPermissions(List<String> names) async =>
      await _call<bool>('requestPermissions', names) ?? false;

  static Future<void> openAppSettings() => _call('openAppSettings');

  /// Opens a map link (https or geo:) in the maps app or the browser; false if nothing could.
  static Future<bool> openUrl(String url) async => await _call<bool>('openUrl', url) ?? false;

  static const _audio = MethodChannel('ecosystem/audio');

  /// Plays a device's sound: its audio channel through the node's proxy (events: `audio`).
  static Future<void> listenStart(String id, int port, String hello) async {
    try {
      await _audio.invokeMethod('start', {'id': id, 'host': '127.0.0.1', 'port': port, 'hello': hello});
    } on MissingPluginException {
      // tests / other platforms
    }
  }

  static Future<void> listenStop(String id) async {
    try {
      await _audio.invokeMethod('stop', {'id': id});
    } on MissingPluginException {
      // tests / other platforms
    }
  }
}
