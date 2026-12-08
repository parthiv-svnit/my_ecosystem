import 'dart:async';

import 'package:flutter/services.dart';

/// Windows: remote screens decoded in hardware (Media Foundation) straight
/// into a Flutter texture by the app's own runner (windows/runner/video_texture.cpp).
/// The native side reads the video channel from the node's local proxy
/// itself, so frames never pass through Dart.
class NativeVideo {
  static const _ch = MethodChannel('ecosystem/video');
  static final _events = StreamController<Map<String, dynamic>>.broadcast();
  static bool _init = false;

  static void _ensure() {
    if (_init) return;
    _init = true;
    _ch.setMethodCallHandler((call) async {
      if (call.method == 'event' && call.arguments is Map) {
        _events.add((call.arguments as Map).cast<String, dynamic>());
      }
      return null;
    });
  }

  static Future<bool> available() async {
    try {
      return await _ch.invokeMethod<bool>('available') ?? false;
    } catch (_) {
      return false;
    }
  }

  int? id;
  int? textureId;
  StreamSubscription<Map<String, dynamic>>? _sub;
  bool _closed = false;

  /// Connects to the proxy and starts decoding. Returns the Flutter texture id.
  Future<int> open({
    required int port,
    required String hello,
    required bool bt709,
    required void Function(Map<String, dynamic> event) onEvent,
  }) async {
    _ensure();
    final r = await _ch.invokeMapMethod<String, dynamic>('open', {
      'host': '127.0.0.1',
      'port': port,
      'hello': hello,
      'bt709': bt709,
    });
    final newId = (r!['id'] as num).toInt();
    if (_closed) {
      // closed while it was opening: don't leave the decoder (and the device's stream) running
      await _ch.invokeMethod('close', {'id': newId});
      throw StateError('video closed while opening');
    }
    id = newId;
    textureId = (r['texture'] as num).toInt();
    final myId = id;
    _sub = _events.stream.where((e) => (e['id'] as num?)?.toInt() == myId).listen(onEvent);
    return textureId!;
  }

  Future<void> send(String line) async {
    final i = id;
    if (i == null) return;
    await _ch.invokeMethod('send', {'id': i, 'line': line});
  }

  Future<void> close() async {
    _closed = true;
    final i = id;
    id = null;
    textureId = null;
    await _sub?.cancel();
    _sub = null;
    if (i != null) await _ch.invokeMethod('close', {'id': i});
  }
}

/// Windows: the remote PC's real cursor shapes as native cursors.
class NativeCursor {
  static const _ch = MethodChannel('ecosystem/cursor');

  static Future<void> set(int id, Uint8List png, int hx, int hy) =>
      _ch.invokeMethod('set', {'id': id, 'png': png, 'hx': hx, 'hy': hy});

  /// -1 hides the cursor (the remote one is hidden).
  static Future<void> use(int id) => _ch.invokeMethod('use', {'id': id});

  static Future<void> reset() => _ch.invokeMethod('reset');
}
