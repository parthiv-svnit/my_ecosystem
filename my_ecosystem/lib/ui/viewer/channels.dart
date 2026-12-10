import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';

import '../../core/conn.dart';
import '../../core/constants.dart';

/// Where a viewer connects: the node's local proxy, which opens the real
/// (TLS, paired) channel to [device] over [route].
class ProxyTarget {
  ProxyTarget({required this.port, required this.token, required this.device, this.route});
  final int port;
  final String token;
  final String device;
  final String? route;

  Map<String, dynamic> hello(String ch, [Map<String, dynamic> extra = const {}]) => {
        'token': token,
        'device': device,
        if (route != null) 'route': route,
        'ch': ch,
        ...extra,
      };
}

class ChannelError implements Exception {
  ChannelError(this.reply);
  final String reply;

  /// Trying again by itself won't help (or isn't wanted): stop retrying.
  bool get permanent => const ['unpaired', 'bad_auth', 'stopped_by_owner'].any(reply.contains);

  String get friendly {
    final parts = reply.split(' ');
    final code = parts.length > 1 ? parts[1] : reply;
    return switch (code) {
      'unreachable' => 'Can’t reach the device this way. Is it on and running Ecosystem? Or try Local, Wired or Remote.',
      'unpaired' => 'This device isn’t paired anymore. Pair it again.',
      'bad_auth' => 'Authentication failed. Unpair and pair the devices again.',
      'no_engine' => 'Screen sharing isn’t running on that device.',
      'control_disabled' => 'Remote control is turned off on that device.',
      'bad_token' => 'Internal error (proxy token).',
      'unknown_channel' || 'unsupported_channel' => 'That device needs the latest Ecosystem for this. Update it there.',
      'find_disabled' => 'Find this phone is turned off on that phone (it can only be turned on there).',
      'camera_unavailable' => 'That phone’s camera couldn’t be opened.',
      'busy' => 'That device is busy. Try again in a moment.',
      'stopped_by_owner' => 'Sharing was stopped on that device. Connect again when you need it.',
      'dex_needs_direct' =>
        'The desktop needs direct access on that phone: plug it into this PC once, with USB debugging on.',
      _ => reply,
    };
  }

  @override
  String toString() => friendly;
}

/// A text / framed channel opened through the proxy.
class ViewerChannel {
  ViewerChannel._(this.conn, this.info, this.stream);
  final Conn conn;
  final Map<String, dynamic> info;
  final Stream<Uint8List> stream;

  static Future<ViewerChannel> open(ProxyTarget t, String ch, [Map<String, dynamic> extra = const {}]) async {
    final (c, info) = await _handshake(t, ch, extra);
    return ViewerChannel._(c, info, c.takeRest());
  }

  /// Like [open], for a request/reply protocol read with the connection's own reader.
  static Future<Conn> openConn(ProxyTarget t, String ch, [Map<String, dynamic> extra = const {}]) async =>
      (await _handshake(t, ch, extra)).$1;

  static Future<(Conn, Map<String, dynamic>)> _handshake(ProxyTarget t, String ch, Map<String, dynamic> extra) async {
    final s = await Socket.connect(InternetAddress.loopbackIPv4, t.port, timeout: const Duration(seconds: 5));
    tuneSocket(s);
    final c = Conn(s);
    c.writeLine('HELLO ${jsonEncode(t.hello(ch, extra))}');
    final String line;
    try {
      line = await c.readLine(timeout: const Duration(seconds: 40));
    } catch (e) {
      c.destroy();
      rethrow;
    }
    if (!line.startsWith('OK')) {
      c.destroy();
      throw ChannelError(line);
    }
    return (c, line.length > 3 ? decodeJsonObject(line.substring(3)) : <String, dynamic>{});
  }

  void send(String line) {
    try {
      conn.writeLine(line);
    } catch (_) {}
  }

  void close() => conn.destroy();
}

/// Incremental parser for `[type u8][len u32 BE][payload]` packets.
class PacketParser {
  PacketParser(this.onPacket);
  final void Function(int type, Uint8List payload) onPacket;
  Uint8List _buf = Uint8List(256 * 1024);
  int _len = 0;

  void add(Uint8List chunk) {
    if (_len + chunk.length > _buf.length) {
      var cap = _buf.length;
      while (cap < _len + chunk.length) {
        cap *= 2;
      }
      _buf = Uint8List(cap)..setRange(0, _len, _buf);
    }
    _buf.setRange(_len, _len + chunk.length, chunk);
    _len += chunk.length;
    var off = 0;
    while (_len - off >= 5) {
      final type = _buf[off];
      final size = ByteData.sublistView(_buf, off + 1, off + 5).getUint32(0, Endian.big);
      if (_len - off - 5 < size) break;
      final payload = Uint8List.fromList(Uint8List.sublistView(_buf, off + 5, off + 5 + size));
      off += 5 + size;
      onPacket(type, payload);
    }
    if (off > 0) {
      _buf.setRange(0, _len - off, _buf, off);
      _len -= off;
    }
  }
}

/// Lines of a text channel.
Stream<String> lines(Stream<Uint8List> s) =>
    s.cast<List<int>>().transform(utf8.decoder).transform(const LineSplitter());

/// The phone's hardware H.264 decoder (Kotlin, MediaCodec) rendering into a
/// Flutter texture. It reads the video channel itself, straight from the
/// proxy socket: frames never pass through Dart.
class H264Decoder {
  static const _method = MethodChannel('ecosystem/h264');
  static const _events = EventChannel('ecosystem/h264/events');
  static Stream<Map<String, dynamic>>? _shared;

  StreamSubscription<Map<String, dynamic>>? _sub;

  static Stream<Map<String, dynamic>> get _stream =>
      _shared ??= _events.receiveBroadcastStream().map((e) => (e as Map).cast<String, dynamic>()).asBroadcastStream();

  Future<int> start(ProxyTarget t, Map<String, dynamic> options, void Function(Map<String, dynamic>) onEvent) async {
    _sub = _stream.listen(onEvent);
    final id = await _method.invokeMethod<int>('start', {
      'host': '127.0.0.1',
      'port': t.port,
      'hello': jsonEncode(t.hello(Ch.video, {...options, 'codec': 'h264'})),
    });
    return id!;
  }

  Future<void> send(String line) => _method.invokeMethod('send', line);

  Future<void> requestKeyframe() => _method.invokeMethod('requestKeyframe');

  Future<void> stop() async {
    await _sub?.cancel();
    _sub = null;
    await _method.invokeMethod('stop');
  }
}
