import 'dart:async';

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
  static Future<List<String>> takeSharedFiles() async => ((await _call<List>('takeSharedFiles')) ?? []).cast<String>();
  static Future<void> openFile(String path) => _call('openFile', {'path': path});
  static Future<void> openFolder(String path) => _call('openFolder', {'path': path});
  static Future<void> keepScreenOn(bool on) => _call('keepScreenOn', on);
  static Future<void> multicastLock(bool on) => _call('multicastLock', on);
  static Future<void> notify(String title, String text) => _call('notify', {'title': title, 'text': text});

  /// Mirrors "let paired devices control this phone" to the native side (the
  /// PC only sets up direct access when it is on; turning it off stops the helper).
  static Future<void> setAllowControl(bool on) => _call('setAllowControl', on);

  /// Stops the direct-access helper until a PC starts it again.
  static Future<void> directStop() => _call('directStop');
}
