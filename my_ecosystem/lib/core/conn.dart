import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

class ConnClosed implements Exception {
  final String message;
  const ConnClosed([this.message = 'connection closed']);
  @override
  String toString() => message;
}

/// A socket with a read buffer: protocol code can `readLine()` / `readExact()`
/// and then hand the remaining byte stream to someone else with [takeRest]
/// (e.g. a proxy or a decoder) without losing bytes that were already read.
///
/// Backpressure is preserved end to end: when nobody consumes data the
/// underlying socket is paused.
class Conn {
  Conn(this.socket) {
    _sub = socket.listen(_onData, onError: _onError, onDone: _onDone, cancelOnError: false);
  }

  final Socket socket;
  late final StreamSubscription<Uint8List> _sub;
  final List<Uint8List> _chunks = [];
  int _len = 0;
  bool _done = false;
  Object? _error;
  Completer<void>? _wait;
  StreamController<Uint8List>? _rest;
  bool _closed = false;

  static const _maxBuffered = 8 << 20;

  int get buffered => _len;
  bool get isDone => _done;
  String get remoteAddress {
    try {
      return socket.remoteAddress.address;
    } catch (_) {
      return '?';
    }
  }

  void _onData(Uint8List d) {
    final rest = _rest;
    if (rest != null) {
      rest.add(d);
      return;
    }
    _chunks.add(d);
    _len += d.length;
    if (_len > _maxBuffered && !_sub.isPaused) _sub.pause();
    _wake();
  }

  void _onError(Object e) {
    _error = e;
    final rest = _rest;
    if (rest != null) {
      rest.addError(e);
      return;
    }
    _wake();
  }

  void _onDone() {
    _done = true;
    _rest?.close();
    _wake();
  }

  void _wake() {
    final w = _wait;
    _wait = null;
    w?.complete();
  }

  Future<void> _more() async {
    if (_error != null) throw _error!;
    if (_done) throw const ConnClosed();
    if (_sub.isPaused) _sub.resume();
    _wait ??= Completer<void>();
    await _wait!.future;
  }

  int _indexOf(int byte) {
    var base = 0;
    for (final c in _chunks) {
      final i = c.indexOf(byte);
      if (i >= 0) return base + i;
      base += c.length;
    }
    return -1;
  }

  Uint8List _take(int n) {
    final out = Uint8List(n);
    var off = 0;
    while (off < n) {
      final c = _chunks.first;
      final need = n - off;
      if (c.length <= need) {
        out.setRange(off, off + c.length, c);
        off += c.length;
        _chunks.removeAt(0);
      } else {
        out.setRange(off, n, c);
        _chunks[0] = Uint8List.sublistView(c, need);
        off = n;
      }
    }
    _len -= n;
    if (_len < _maxBuffered ~/ 2 && _sub.isPaused && _rest == null) _sub.resume();
    return out;
  }

  /// Reads one '\n'-terminated UTF-8 line (without the terminator).
  Future<String> readLine({int maxLength = 4 << 20, Duration? timeout}) async {
    Future<String> go() async {
      while (true) {
        final i = _indexOf(10);
        if (i >= 0) {
          final bytes = _take(i + 1);
          var end = bytes.length - 1;
          if (end > 0 && bytes[end - 1] == 13) end--;
          return utf8.decode(Uint8List.sublistView(bytes, 0, end), allowMalformed: true);
        }
        if (_len > maxLength) throw const FormatException('line too long');
        await _more();
      }
    }

    return timeout == null ? go() : go().timeout(timeout);
  }

  Future<Uint8List> readExact(int n) async {
    while (_len < n) {
      await _more();
    }
    return _take(n);
  }

  /// Streams exactly [n] bytes as chunks (for file bodies), then stops.
  Stream<Uint8List> readStream(int n) async* {
    var left = n;
    while (left > 0) {
      if (_len == 0) await _more();
      final c = _chunks.first;
      if (c.length <= left) {
        _chunks.removeAt(0);
        _len -= c.length;
        left -= c.length;
        yield c;
      } else {
        _chunks[0] = Uint8List.sublistView(c, left);
        _len -= left;
        final part = Uint8List.sublistView(c, 0, left);
        left = 0;
        yield part;
      }
      if (_len < _maxBuffered ~/ 2 && _sub.isPaused) _sub.resume();
    }
  }

  /// Everything after what was already read, as a stream (single subscriber).
  Stream<Uint8List> takeRest() {
    if (_rest != null) throw StateError('rest already taken');
    final rest = StreamController<Uint8List>(
      onPause: () => _sub.pause(),
      onResume: () => _sub.resume(),
      onCancel: () => _sub.cancel(),
      sync: true,
    );
    _rest = rest;
    final pending = List<Uint8List>.of(_chunks);
    _chunks.clear();
    _len = 0;
    for (final c in pending) {
      rest.add(c);
    }
    if (_error != null) rest.addError(_error!);
    if (_done) {
      rest.close();
    } else if (_sub.isPaused) {
      _sub.resume();
    }
    return rest.stream;
  }

  void writeLine(String line) => socket.add(utf8.encode('$line\n'));

  void add(List<int> data) => socket.add(data);

  Future<void> flush() => socket.flush();

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      await socket.flush().timeout(const Duration(seconds: 2));
    } catch (_) {}
    try {
      await socket.close();
    } catch (_) {}
    socket.destroy();
  }

  void destroy() {
    _closed = true;
    try {
      socket.destroy();
    } catch (_) {}
  }
}

/// Pipes two connections into each other until either side closes.
Future<void> pipeBoth(Conn a, Conn b) async {
  final ab = b.socket.addStream(a.takeRest()).then((_) => b.socket.close()).catchError((_) {});
  final ba = a.socket.addStream(b.takeRest()).then((_) => a.socket.close()).catchError((_) {});
  await Future.any([ab, ba]);
  // Give the other direction a moment to drain, then tear both down.
  await Future.any([Future.wait([ab, ba]), Future<void>.delayed(const Duration(seconds: 2))]);
  a.destroy();
  b.destroy();
}

/// Applies low-latency socket options where available.
void tuneSocket(Socket s) {
  try {
    s.setOption(SocketOption.tcpNoDelay, true);
  } catch (_) {}
}
