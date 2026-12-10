import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import '../conn.dart';
import '../constants.dart';
import '../peers.dart';

/// Opens an authenticated channel to a peer (provided by the node).
typedef OpenChannel = Future<UpstreamConn> Function(Peer peer, String ch, Map<String, dynamic> opts);

class UpstreamConn {
  UpstreamConn(this.conn, this.reply, this.route);
  final Conn conn;
  final String reply; // the "OK {...}" line
  final NetRoute route;
  Map<String, dynamic> get info => reply.length > 3 ? decodeJsonObject(reply.substring(3)) : {};
}

const _chunk = 1 << 20; // 1 MiB disk reads / writes
const _piece = 8 << 20; // stripe size for files split across connections
const _write = 64 << 10; // bytes per socket write while paced by a [SendWindow]

/// A bulk sender's view of the receiver's `ACK <bytes>`: real progress (what
/// arrived, not what sits in buffers), stall detection, and - over the
/// internet ([paced]) - how much may be in flight.
///
/// Pacing is delay-based (like LEDBAT): the window grows while
/// acknowledgements come back about as fast as on an idle link, and shrinks as
/// soon as they slow down, i.e. when data starts to queue up in the network.
/// A transfer then fills the link without bloating its buffers, so a screen
/// session on the same link stays responsive. On a local link the socket's
/// own back-pressure is used instead (full speed).
class SendWindow {
  SendWindow({this.paced = false, this.targetUs = 80000});

  /// Limit what's in flight by the delay rule (else only the socket limits it).
  bool paced;

  /// Queueing delay accepted on top of the link's own round trip.
  final int targetUs;
  static const int minWindow = 64 << 10;
  static const int maxWindow = 32 << 20;
  static const Duration stall = Duration(seconds: 120);

  int window = minWindow;
  int sent = 0;
  int acked = 0;
  int _baseUs = 1 << 40;
  int _cutAt = 0;
  final _clock = Stopwatch()..start();
  final List<(int, int)> _marks = []; // (byte position, µs sent)
  final List<int> _recent = []; // last round trips: their minimum filters out one-off spikes
  Completer<void>? _room;
  Object? _error;

  int get inFlight => sent - acked;

  void onSent(int n) {
    sent += n;
    if (_marks.isEmpty || sent - _marks.last.$1 >= (16 << 10)) _marks.add((sent, _clock.elapsedMicroseconds));
  }

  /// The receiver has [n] bytes in total.
  void onAck(int n) {
    if (n <= acked || n > sent) return;
    final newly = n - acked;
    acked = n;
    final now = _clock.elapsedMicroseconds;
    int? rtt;
    var i = 0;
    while (i < _marks.length && _marks[i].$1 <= n) {
      rtt = now - _marks[i].$2;
      i++;
    }
    if (i > 0) _marks.removeRange(0, i);
    if (rtt != null) {
      if (rtt < _baseUs) _baseUs = rtt;
      _recent.add(rtt);
      if (_recent.length > 4) _recent.removeAt(0);
      // Only a delay that persists means a queue (a receiver busy writing to
      // disk for a moment doesn't).
      final queued = _recent.reduce(math.min) - _baseUs;
      if (queued <= targetUs ~/ 2) {
        window = (window + newly).clamp(minWindow, maxWindow); // doubles per round trip
      } else if (queued <= targetUs) {
        window = (window + newly * (16 << 10) ~/ window).clamp(minWindow, maxWindow);
      } else if (n > _cutAt) {
        window = (window * 3 ~/ 4).clamp(minWindow, maxWindow); // once per round trip
        _cutAt = sent;
      }
    }
    _wake();
  }

  void fail(Object e) {
    _error ??= e;
    _wake();
  }

  void _wake() {
    final r = _room;
    _room = null;
    r?.complete();
  }

  /// Waits until [n] more bytes fit in the window.
  Future<void> room(int n) async {
    while (true) {
      if (_error != null) throw _error!;
      if (!paced || inFlight == 0 || inFlight + n <= window) return;
      final r = _room ??= Completer<void>();
      await r.future.timeout(stall, onTimeout: () => throw TimeoutException('The other device stopped receiving'));
    }
  }

  /// Waits until everything sent is acknowledged.
  Future<void> drained() async {
    while (inFlight > 0) {
      if (_error != null) throw _error!;
      final r = _room ??= Completer<void>();
      await r.future.timeout(stall, onTimeout: () => throw TimeoutException('The other device stopped receiving'));
    }
  }
}

/// Receiver side of [SendWindow]: acknowledges bytes as they arrive. For a
/// paced sender ([fine]) at most every 2 ms or 256 KiB and never later than
/// 5 ms after the last bytes; otherwise only for progress (every 2 MiB / 200 ms).
class AckSender {
  AckSender(this._write, {this.fine = false});
  final void Function(String line) _write;
  bool fine;
  final _clock = Stopwatch()..start();
  int got = 0;
  int _sentAt = 0;
  int _lastUs = 0;
  Timer? _timer;
  bool _closed = false;

  void add(int n) {
    got += n;
    final bytes = fine ? 256 << 10 : 2 << 20;
    final us = fine ? 2000 : 200000;
    if (got - _sentAt >= bytes || _clock.elapsedMicroseconds - _lastUs >= us) {
      flush();
    } else {
      _timer ??= Timer(Duration(microseconds: fine ? 5000 : us), flush);
    }
  }

  void flush() {
    _timer?.cancel();
    _timer = null;
    if (_closed || got == _sentAt) return;
    _sentAt = got;
    _lastUs = _clock.elapsedMicroseconds;
    try {
      _write('ACK $got');
    } catch (_) {
      _closed = true;
    }
  }

  void close() {
    flush();
    _closed = true;
    _timer?.cancel();
  }
}

String _sep = Platform.pathSeparator;

String joinPath(String a, String b) {
  if (a.isEmpty) return b;
  return a.endsWith('/') || a.endsWith('\\') ? '$a$b' : '$a$_sep$b';
}

String baseName(String p) {
  final s = p.replaceAll('\\', '/');
  final t = s.endsWith('/') ? s.substring(0, s.length - 1) : s;
  final i = t.lastIndexOf('/');
  return i < 0 ? t : t.substring(i + 1);
}

final _badChars = RegExp(r'[<>:"|?*\x00-\x1f]');

/// Makes a relative path from the other device safe for this file system.
String safeRelative(String rel) {
  final parts = rel
      .replaceAll('\\', '/')
      .split('/')
      .map((p) => p.replaceAll(_badChars, '_').trim())
      .where((p) => p.isNotEmpty && p != '.' && p != '..')
      .toList();
  if (parts.isEmpty) return 'file';
  return parts.join(_sep);
}

Future<String> uniquePath(String path) async {
  if (!await File(path).exists() && !await Directory(path).exists()) return path;
  final dot = path.lastIndexOf('.');
  final slash = path.lastIndexOf(_sep);
  final hasExt = dot > slash + 1;
  final stem = hasExt ? path.substring(0, dot) : path;
  final ext = hasExt ? path.substring(dot) : '';
  for (var n = 1;; n++) {
    final cand = '$stem ($n)$ext';
    if (!await File(cand).exists() && !await Directory(cand).exists()) return cand;
  }
}

/// Antivirus / indexers briefly lock freshly written files on Windows.
Future<void> _renameWithRetry(String from, String to) async {
  for (var i = 0;; i++) {
    try {
      await File(from).rename(to);
      return;
    } on FileSystemException {
      if (i >= 40) rethrow;
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
  }
}

// ============================================================ receiving ==

/// Tracks files arriving in pieces (possibly over several connections).
class _IncomingFile {
  _IncomingFile(this.partPath, this.finalPath, this.total, this.mtime);
  final String partPath;
  final String finalPath;
  final int total;
  final int? mtime;
  int done = 0;
  bool finished = false;
}

class IncomingRegistry {
  // Futures, registered synchronously: pieces of one file arriving at the same
  // moment on parallel connections must share a single record.
  final Map<String, Future<_IncomingFile>> _files = {};

  Future<_IncomingFile> _create(String dir, String rel, int total, int? mtime) async {
    final target = joinPath(dir, safeRelative(rel));
    await Directory(File(target).parent.path).create(recursive: true);
    final finalPath = await uniquePath(target);
    return _IncomingFile('$finalPath.ecopart', finalPath, total, mtime);
  }

  /// Writes one piece from [body] into dir/rel at [off]; returns the final
  /// path once the whole file has arrived.
  Future<String?> receivePiece({
    required String batch,
    required String dir,
    required String rel,
    required int off,
    required int len,
    required int total,
    int? mtime,
    required Stream<Uint8List> body,
    void Function(int bytes)? onBytes,
  }) async {
    final key = '$batch|$dir|$rel';
    final f = await (_files[key] ??= _create(dir, rel, total, mtime));
    final raf = await File(f.partPath).open(mode: FileMode.append);
    try {
      await raf.setPosition(off);
      final buf = BytesBuilder(copy: false);
      await for (final c in body) {
        buf.add(c);
        onBytes?.call(c.length);
        if (buf.length >= _chunk) await raf.writeFrom(buf.takeBytes());
      }
      if (buf.isNotEmpty) await raf.writeFrom(buf.takeBytes());
    } finally {
      await raf.close();
    }
    f.done += len;
    if (f.done >= f.total && !f.finished) {
      f.finished = true;
      _files.remove(key);
      final target = await uniquePath(f.finalPath);
      await _renameWithRetry(f.partPath, target);
      if (f.mtime != null) {
        try {
          await File(target).setLastModified(DateTime.fromMillisecondsSinceEpoch(f.mtime!));
        } catch (_) {}
      }
      return target;
    }
    return null;
  }

  /// Removes leftovers of an aborted batch.
  Future<void> abort(String batch) async {
    final dead = _files.entries.where((e) => e.key.startsWith('$batch|')).toList();
    for (final e in dead) {
      _files.remove(e.key);
      try {
        await File((await e.value).partPath).delete();
      } catch (_) {}
    }
  }
}

// ============================================================== sending ==

Stream<Uint8List> fileRange(String path, int off, int len) async* {
  final raf = await File(path).open();
  try {
    await raf.setPosition(off);
    var left = len;
    while (left > 0) {
      final data = await raf.read(left < _chunk ? left : _chunk);
      if (data.isEmpty) throw FileSystemException('file shrank while sending', path);
      left -= data.length;
      yield data;
    }
  } finally {
    await raf.close();
  }
}

/// One unit of work for a transfer connection.
class Piece {
  Piece(this.path, this.rel, this.off, this.len, this.total, this.mtime);
  final String path; // source path on the sending side
  final String rel; // relative destination path
  final int off;
  final int len;
  final int total;
  final int? mtime;

  Map<String, dynamic> header() => {'rel': rel, 'off': off, 'len': len, 'total': total, 'mtime': mtime};
}

/// Plans the work queue. Big files are cut into fixed 8 MiB stripes handed
/// out in ascending offset order, so the parallel connections always write
/// close to the end of the file: NTFS zero-fills any gap before an
/// out-of-order write, which made widely spaced pieces *slower* than one lane.
/// Largest files go first so every lane stays busy until the end.
List<Piece> splitIntoPieces(List<Map<String, dynamic>> files, int lanes) {
  final sorted = List<Map<String, dynamic>>.of(files)
    ..sort((a, b) => (b['size'] as num).compareTo(a['size'] as num));
  final out = <Piece>[];
  for (final f in sorted) {
    final size = (f['size'] as num).toInt();
    final path = f['path'] as String;
    final rel = f['rel'] as String;
    final mtime = (f['mtime'] as num?)?.toInt();
    if (size <= _piece * 2 || lanes <= 1) {
      out.add(Piece(path, rel, 0, size, size, mtime));
      continue;
    }
    for (var off = 0; off < size; off += _piece) {
      out.add(Piece(path, rel, off, (size - off) < _piece ? size - off : _piece, size, mtime));
    }
  }
  return out;
}

/// Expands local paths (files and folders) into {path, rel, size, mtime}.
Future<List<Map<String, dynamic>>> walkLocal(List<String> paths) async {
  final out = <Map<String, dynamic>>[];
  for (final p in paths) {
    final type = await FileSystemEntity.type(p);
    if (type == FileSystemEntityType.file) {
      final st = await File(p).stat();
      out.add({'path': p, 'rel': baseName(p), 'size': st.size, 'mtime': st.modified.millisecondsSinceEpoch});
    } else if (type == FileSystemEntityType.directory) {
      final root = Directory(p);
      final base = baseName(p);
      await for (final e in root.list(recursive: true, followLinks: false)) {
        if (e is File) {
          try {
            final st = await e.stat();
            final rel = e.path.substring(root.path.length).replaceAll('\\', '/');
            out.add({
              'path': e.path,
              'rel': '$base${rel.startsWith('/') ? rel : '/$rel'}',
              'size': st.size,
              'mtime': st.modified.millisecondsSinceEpoch
            });
          } catch (_) {}
        }
      }
    }
  }
  return out;
}

// =========================================================== transfers ==

class Transfer {
  Transfer({
    required this.id,
    required this.peerId,
    required this.peerName,
    required this.direction,
    required this.totalBytes,
    required this.totalFiles,
    this.dest,
  });

  final String id;
  final String peerId;
  final String peerName;
  final String direction; // 'send' | 'receive' (we pull) | 'incoming' (they push)
  List<String> sources = const []; // what was asked for (local paths to send / remote ones to fetch): to try again
  int totalBytes;
  int totalFiles;
  String? dest;
  int doneBytes = 0;
  int doneFiles = 0;
  String state = 'running'; // running | done | failed | cancelled
  String? error;
  String? detail; // raw error, for logs
  String? current;
  final List<String> saved = [];
  final Stopwatch clock = Stopwatch()..start();
  bool cancelled = false;
  final List<Conn> conns = [];

  double get speed => clock.elapsedMilliseconds == 0 ? 0 : doneBytes * 1000 / clock.elapsedMilliseconds;

  Map<String, dynamic> toJson() => {
        'id': id,
        'peer': peerId,
        'peerName': peerName,
        'direction': direction,
        'total': totalBytes,
        'done': doneBytes,
        'files': totalFiles,
        'filesDone': doneFiles,
        'state': state,
        'error': error,
        'detail': detail,
        'current': current,
        'speed': speed,
        'elapsed': clock.elapsedMilliseconds,
        'dest': dest,
        'saved': saved.length > 50 ? saved.sublist(saved.length - 50) : saved,
        // only once it has stopped short: progress updates stay small
        if ((state == 'failed' || state == 'cancelled') && sources.isNotEmpty) 'sources': sources,
      };
}

/// File browsing + transfers, both the serving and the requesting side.
class FileService {
  FileService({
    required this.platform,
    required this.inbox,
    required this.allowBrowse,
    required this.emit,
    required this.open,
    required this.lanes,
    this.status,
  });

  final String platform;

  /// This device's status for paired devices (a phone's battery), in the greeting.
  final Map<String, dynamic> Function()? status;
  final String Function() inbox;
  final bool Function() allowBrowse;
  final int Function() lanes;
  final void Function(String event, Map<String, dynamic> data) emit;
  final OpenChannel open;

  final IncomingRegistry _incoming = IncomingRegistry();
  final Map<String, Transfer> transfers = {};
  Timer? _progressTimer;

  void _progress(Transfer t, {bool force = false}) {
    if (force) {
      emit('transfer', t.toJson());
      return;
    }
    _progressTimer ??= Timer(const Duration(milliseconds: 200), () {
      _progressTimer = null;
      for (final x in transfers.values) {
        if (x.state == 'running') emit('transfer', x.toJson());
      }
    });
  }

  void _finish(Transfer t, String state, [String? error, Object? raw]) {
    if (t.state != 'running') return;
    t.state = state;
    t.error = error;
    t.detail = raw?.toString();
    t.clock.stop();
    emit('transfer', t.toJson());
    for (final c in t.conns) {
      c.destroy();
    }
    t.conns.clear();
  }

  // ------------------------------------------------------------ serving --

  /// The `files` channel: JSON request lines, one JSON reply line each.
  Future<void> serveFiles(Conn c, Map<String, dynamic> hello, Peer peer) async {
    c.writeLine('OK ${jsonEncode({...?status?.call(), 'ch': Ch.files, 'platform': platform, 'inbox': inbox(), 'sep': _sep})}');
    while (true) {
      final String line;
      try {
        line = await c.readLine();
      } catch (_) {
        break;
      }
      if (line.isEmpty) continue;
      Map<String, dynamic> reply;
      try {
        final req = decodeJsonObject(line);
        reply = await _fileOp(req);
      } catch (e) {
        reply = {'ok': false, 'error': _err(e)};
      }
      c.writeLine(jsonEncode(reply));
    }
    await c.close();
  }

  String _err(Object e) {
    if (e is FileSystemException) {
      final code = e.osError?.errorCode;
      if (code == 13 || code == 5 || code == 1) return 'permission_denied';
      if (code == 2 || code == 3) return 'not_found';
      return e.osError?.message ?? e.message;
    }
    return e.toString();
  }

  Future<Map<String, dynamic>> _fileOp(Map<String, dynamic> req) async {
    final op = req['op'];
    if (op == 'roots') return {'ok': true, 'roots': await _roots()};
    if (!allowBrowse()) return {'ok': false, 'error': 'browse_disabled'};
    final path = req['path'] as String? ?? '';
    switch (op) {
      case 'list':
        final dir = Directory(path);
        final entries = <Map<String, dynamic>>[];
        await for (final e in dir.list(followLinks: false)) {
          try {
            final st = await e.stat();
            final isDir = st.type == FileSystemEntityType.directory;
            entries.add({
              'name': baseName(e.path),
              'path': e.path,
              'dir': isDir,
              'size': isDir ? 0 : st.size,
              'mtime': st.modified.millisecondsSinceEpoch,
            });
          } catch (_) {}
        }
        entries.sort((a, b) {
          if (a['dir'] != b['dir']) return a['dir'] == true ? -1 : 1;
          return (a['name'] as String).toLowerCase().compareTo((b['name'] as String).toLowerCase());
        });
        return {'ok': true, 'path': path, 'entries': entries};
      case 'walk':
        // gone since it was listed: say so, rather than "done" with nothing in it
        if (await FileSystemEntity.type(path) == FileSystemEntityType.notFound) return {'ok': false, 'error': 'not_found'};
        final files = await walkLocal([path]);
        return {'ok': true, 'files': files};
      case 'stat':
        final st = await FileStat.stat(path);
        return {
          'ok': st.type != FileSystemEntityType.notFound,
          'dir': st.type == FileSystemEntityType.directory,
          'size': st.size,
          'mtime': st.modified.millisecondsSinceEpoch
        };
      case 'mkdir':
        await Directory(path).create(recursive: true);
        return {'ok': true};
      case 'delete':
        final t = await FileSystemEntity.type(path);
        if (t == FileSystemEntityType.directory) {
          await Directory(path).delete(recursive: true);
        } else {
          await File(path).delete();
        }
        return {'ok': true};
      case 'rename':
        final to = joinPath(File(path).parent.path, safeRelative(req['name'] as String));
        final t = await FileSystemEntity.type(path);
        if (t == FileSystemEntityType.directory) {
          await Directory(path).rename(to);
        } else {
          await File(path).rename(to);
        }
        return {'ok': true, 'path': to};
    }
    return {'ok': false, 'error': 'bad_op'};
  }

  Future<List<Map<String, dynamic>>> _roots() => storageRoots(inbox());

  /// The `xfer` channel: bulk data (put = they send to us, get = we send to them).
  Future<void> serveXfer(Conn c, Map<String, dynamic> hello, Peer peer) async {
    final op = hello['op'];
    if (op == 'put') {
      await _servePut(c, hello, peer);
    } else if (op == 'get') {
      await _serveGet(c, hello, peer);
    } else {
      c.writeLine('ERR bad_op');
      await c.close();
    }
  }

  Future<void> _servePut(Conn c, Map<String, dynamic> hello, Peer peer) async {
    final dest = (hello['dest'] as String?)?.trim();
    if (dest != null && dest.isNotEmpty && !allowBrowse()) {
      c.writeLine('ERR browse_disabled');
      return c.close();
    }
    final dir = (dest == null || dest.isEmpty) ? inbox() : dest;
    final batch = '${peer.id}:${hello['batch'] ?? randomHex(6)}';
    // One Transfer per incoming batch, shared by its parallel connections.
    var t = transfers[batch];
    if (t == null) {
      t = Transfer(
        id: batch,
        peerId: peer.id,
        peerName: peer.name,
        direction: 'incoming',
        totalBytes: (hello['total'] as num?)?.toInt() ?? 0,
        totalFiles: (hello['files'] as num?)?.toInt() ?? 0,
        dest: dir,
      );
      transfers[batch] = t;
      _progress(t, force: true);
    }
    final tr = t;
    tr.conns.add(c);
    // Senders that pace themselves ask for acknowledgements (older ones don't).
    final acks = hello['acks'] == true ? AckSender(c.writeLine) : null;
    c.writeLine('OK ${jsonEncode({'ch': Ch.xfer, 'dir': dir, if (acks != null) 'acks': true})}');
    var files = 0;
    var bytes = 0;
    try {
      while (true) {
        final line = await c.readLine();
        if (line == 'END') {
          acks?.close();
          break;
        }
        if (line.startsWith('PACE ')) {
          acks?.fine = line.contains('remote'); // the sender paces itself by our acknowledgements
          continue;
        }
        if (!line.startsWith('F ')) throw const FormatException('bad record');
        final h = decodeJsonObject(line.substring(2));
        final len = (h['len'] as num).toInt();
        tr.current = h['rel'] as String?;
        final saved = await _incoming.receivePiece(
          batch: batch,
          dir: dir,
          rel: h['rel'] as String,
          off: (h['off'] as num).toInt(),
          len: len,
          total: (h['total'] as num).toInt(),
          mtime: (h['mtime'] as num?)?.toInt(),
          body: c.readStream(len),
          onBytes: (n) {
            tr.doneBytes += n;
            acks?.add(n);
            _progress(tr);
          },
        );
        acks?.flush();
        bytes += len;
        if (saved != null) {
          files++;
          tr.doneFiles++;
          tr.saved.add(saved);
        }
      }
      c.writeLine('DONE ${jsonEncode({'files': files, 'bytes': bytes})}');
      await c.flush();
    } catch (e) {
      acks?.close();
      tr.conns.remove(c);
      final why = e is FileSystemException ? 'Could not save: ${_err(e)}' : 'Connection lost';
      if (e is FileSystemException) {
        try {
          c.writeLine('ERR save_failed ${_err(e)}');
          await c.flush();
        } catch (_) {}
      }
      if (tr.conns.isEmpty && tr.state == 'running') {
        await _incoming.abort(batch);
        _finish(tr, 'failed', why, e);
      }
      c.destroy();
      return;
    }
    tr.conns.remove(c);
    if (tr.conns.isEmpty) {
      if (tr.totalFiles == 0 || tr.doneFiles >= tr.totalFiles || tr.doneBytes >= tr.totalBytes) {
        _finish(tr, 'done');
        emit('received', {'peer': peer.id, 'peerName': peer.name, 'files': tr.saved, 'dir': dir});
        // Forget finished incoming batches after a while.
        Timer(const Duration(minutes: 30), () => transfers.remove(batch));
      }
    }
    await c.close();
  }

  Future<void> _serveGet(Conn c, Map<String, dynamic> hello, Peer peer) async {
    if (!allowBrowse()) {
      c.writeLine('ERR browse_disabled');
      return c.close();
    }
    // Requesters that acknowledge what they receive get a paced stream (see SendWindow).
    final pace = hello['acks'] == true ? SendWindow() : null;
    c.writeLine('OK ${jsonEncode({'ch': Ch.xfer, if (pace != null) 'acks': true})}');
    final sock = c.socket;
    // Requests and acknowledgements arrive on the same line stream.
    final requests = StreamController<String>();
    unawaited(() async {
      try {
        while (true) {
          final line = await c.readLine();
          if (pace != null && line.startsWith('ACK ')) {
            pace.onAck(int.tryParse(line.substring(4)) ?? 0);
            continue;
          }
          if (pace != null && line.startsWith('PACE ')) {
            pace.paced = line.contains('remote'); // the requester reached us over the internet
            continue;
          }
          requests.add(line);
          if (line == 'END') break;
        }
      } catch (e) {
        pace?.fail(e);
        requests.addError(e);
      }
      await requests.close();
    }());
    try {
      await for (final line in requests.stream) {
        if (line == 'END') {
          sock.add(utf8.encode('END\n'));
          break;
        }
        if (!line.startsWith('GET ')) throw const FormatException('bad request');
        final r = decodeJsonObject(line.substring(4));
        final path = r['path'] as String;
        final off = (r['off'] as num).toInt();
        final len = (r['len'] as num).toInt();
        sock.add(utf8.encode('F ${jsonEncode({...r, 'len': len})}\n'));
        if (len > 0) {
          if (pace != null) {
            await _pacedSend(sock, fileRange(path, off, len), pace);
          } else {
            await sock.addStream(fileRange(path, off, len));
          }
        }
      }
      await sock.flush();
    } catch (_) {
      c.destroy();
      return;
    }
    await c.close();
  }

  /// Writes [data]: over the internet in small pieces, each once the window
  /// has room for it; locally as fast as the socket takes it.
  Future<void> _pacedSend(Socket sock, Stream<Uint8List> data, SendWindow pace, [void Function(int n)? onSent]) async {
    if (!pace.paced) {
      await sock.addStream(data.map((d) {
        pace.onSent(d.length);
        onSent?.call(d.length);
        return d;
      }));
      return;
    }
    await for (final d in data) {
      for (var off = 0; off < d.length; off += _write) {
        final end = math.min(off + _write, d.length);
        await pace.room(end - off);
        sock.add(Uint8List.sublistView(d, off, end));
        pace.onSent(end - off);
        onSent?.call(end - off);
      }
    }
  }

  // --------------------------------------------------------- requesting --

  Future<Map<String, dynamic>> request(Peer peer, Map<String, dynamic> req) async {
    final up = await open(peer, Ch.files, {});
    try {
      up.conn.writeLine(jsonEncode(req));
      final line = await up.conn.readLine(timeout: const Duration(seconds: 60));
      return decodeJsonObject(line);
    } finally {
      up.conn.destroy();
    }
  }

  /// Sends local files / folders to [peer] (into [dest] or its inbox).
  Future<Transfer> send(Peer peer, List<String> paths, {String? dest}) async {
    final files = await walkLocal(paths);
    final total = files.fold<int>(0, (s, f) => s + (f['size'] as num).toInt());
    final t = Transfer(
      id: randomHex(6),
      peerId: peer.id,
      peerName: peer.name,
      direction: 'send',
      totalBytes: total,
      totalFiles: files.length,
      dest: dest,
    )..sources = List.of(paths);
    transfers[t.id] = t;
    _progress(t, force: true);
    unawaited(_runSend(peer, t, files, dest));
    return t;
  }

  Future<void> _runSend(Peer peer, Transfer t, List<Map<String, dynamic>> files, String? dest) async {
    final lanes = this.lanes().clamp(1, 8);
    final queue = splitIntoPieces(files, lanes);
    final pieceCount = queue.length;
    var next = 0;
    final hello = {
      'op': 'put',
      'batch': t.id,
      'total': t.totalBytes,
      'files': t.totalFiles,
      if (dest != null) 'dest': dest,
      'acks': true,
    };
    final done = <String>{};

    Future<void> lane(UpstreamConn up) async {
      final c = up.conn;
      t.conns.add(c);
      final sock = c.socket;
      // A receiver that acknowledges lets us pace the data (no bloated buffers,
      // no lag for a screen session on the same link) and show real progress.
      final pace = up.info['acks'] == true ? SendWindow(paced: up.route == NetRoute.remote) : null;
      if (pace != null && pace.paced) c.writeLine('PACE remote');
      final reply = Completer<String>();
      if (pace != null) {
        unawaited(() async {
          try {
            while (true) {
              final line = await c.readLine();
              if (line.startsWith('ACK ')) {
                final before = pace.acked;
                pace.onAck(int.tryParse(line.substring(4)) ?? 0);
                t.doneBytes += pace.acked - before;
                _progress(t);
                continue;
              }
              if (!line.startsWith('DONE')) pace.fail(Exception(line));
              if (!reply.isCompleted) reply.complete(line);
              return;
            }
          } catch (e) {
            pace.fail(e);
            if (!reply.isCompleted) reply.completeError(e);
          }
        }());
      }
      while (!t.cancelled) {
        if (next >= pieceCount) break;
        final p = queue[next++];
        t.current = p.rel;
        sock.add(utf8.encode('F ${jsonEncode(p.header())}\n'));
        if (p.len > 0) {
          if (pace != null) {
            await _pacedSend(sock, fileRange(p.path, p.off, p.len), pace);
          } else {
            await sock.addStream(fileRange(p.path, p.off, p.len).map((d) {
              t.doneBytes += d.length;
              _progress(t);
              return d;
            }));
          }
        }
        if (p.off + p.len >= p.total) done.add(p.rel);
        t.doneFiles = done.length;
      }
      sock.add(utf8.encode('END\n'));
      final String last;
      if (pace != null) {
        await pace.drained(); // fails if the receiver stops making progress
        last = await reply.future.timeout(const Duration(minutes: 2));
      } else {
        last = await c.readLine(timeout: const Duration(minutes: 5));
      }
      if (!last.startsWith('DONE')) throw Exception(last);
      t.conns.remove(c);
      await c.close();
    }

    try {
      Future<void> start(bool always) async {
        if (!always && next >= pieceCount) return;
        await lane(await open(peer, Ch.xfer, hello));
      }

      // An empty transfer still needs one connection so the other side sees it.
      final n = pieceCount == 0 ? 1 : math.min(lanes, pieceCount);
      await Future.wait([for (var i = 0; i < n; i++) start(i == 0)]);
      if (t.cancelled) {
        _finish(t, 'cancelled');
      } else {
        t.doneFiles = t.totalFiles;
        _finish(t, 'done');
      }
    } catch (e) {
      _finish(t, t.cancelled ? 'cancelled' : 'failed', _friendly(e), e);
    }
  }

  /// Downloads remote [paths] (files or folders) from [peer] into [localDir].
  Future<Transfer> download(Peer peer, List<String> paths, String localDir) async {
    final t = Transfer(
      id: randomHex(6),
      peerId: peer.id,
      peerName: peer.name,
      direction: 'receive',
      totalBytes: 0,
      totalFiles: 0,
      dest: localDir,
    )..sources = List.of(paths);
    transfers[t.id] = t;
    _progress(t, force: true);
    unawaited(_runDownload(peer, t, paths, localDir));
    return t;
  }

  Future<void> _runDownload(Peer peer, Transfer t, List<String> paths, String localDir) async {
    try {
      final files = <Map<String, dynamic>>[];
      for (final p in paths) {
        final r = await request(peer, {'op': 'walk', 'path': p});
        if (r['ok'] != true) throw Exception(r['error'] ?? 'walk failed');
        files.addAll((r['files'] as List).cast<Map>().map((m) => m.cast<String, dynamic>()));
      }
      t.totalFiles = files.length;
      t.totalBytes = files.fold<int>(0, (s, f) => s + (f['size'] as num).toInt());
      _progress(t, force: true);
      final lanes = this.lanes().clamp(1, 8);
      final queue = splitIntoPieces(files, lanes);
      var next = 0;
      const hello = {'op': 'get', 'acks': true};

      Future<void> lane(UpstreamConn up) async {
        final c = up.conn;
        t.conns.add(c);
        // Acknowledging what arrives lets the other side pace its sending.
        final remote = up.route == NetRoute.remote;
        final acks = up.info['acks'] == true ? AckSender(c.writeLine, fine: remote) : null;
        if (acks != null && remote) c.writeLine('PACE remote');
        while (!t.cancelled && next < queue.length) {
          // Pipeline up to 8 small requests (or one big piece) per round trip.
          final batch = <Piece>[];
          var bytes = 0;
          while (next < queue.length && batch.length < 8 && (batch.isEmpty || bytes < (4 << 20))) {
            final p = queue[next++];
            batch.add(p);
            bytes += p.len;
          }
          for (final p in batch) {
            c.writeLine('GET ${jsonEncode({'path': p.path, 'off': p.off, 'len': p.len, 'rel': p.rel, 'total': p.total, 'mtime': p.mtime})}');
          }
          for (final p in batch) {
            final line = await c.readLine(timeout: const Duration(minutes: 2));
            if (!line.startsWith('F ')) throw Exception(line);
            t.current = p.rel;
            final saved = await _incoming.receivePiece(
              batch: t.id,
              dir: localDir,
              rel: p.rel,
              off: p.off,
              len: p.len,
              total: p.total,
              mtime: p.mtime,
              body: c.readStream(p.len),
              onBytes: (n) {
                t.doneBytes += n;
                acks?.add(n);
                _progress(t);
              },
            );
            acks?.flush();
            if (saved != null) {
              t.doneFiles++;
              t.saved.add(saved);
            }
          }
        }
        acks?.close();
        c.writeLine('END');
        try {
          await c.readLine(timeout: const Duration(seconds: 10));
        } catch (_) {}
        t.conns.remove(c);
        await c.close();
      }

      Future<void> start() async {
        if (next >= queue.length) return;
        await lane(await open(peer, Ch.xfer, hello));
      }

      await Future.wait([for (var i = 0; i < math.min(lanes, queue.length); i++) start()]);
      if (t.cancelled) {
        await _incoming.abort(t.id);
        _finish(t, 'cancelled');
      } else {
        _finish(t, 'done');
      }
    } catch (e) {
      await _incoming.abort(t.id);
      _finish(t, t.cancelled ? 'cancelled' : 'failed', _friendly(e));
    }
  }

  void cancel(String id) {
    final t = transfers[id];
    if (t == null || t.state != 'running') return;
    t.cancelled = true;
    for (final c in List.of(t.conns)) {
      c.destroy();
    }
    if (t.direction == 'incoming') {
      _incoming.abort(id);
      _finish(t, 'cancelled');
    }
  }

  /// Forgets finished transfers: all of them, or just [id].
  void clearFinished({String? id}) {
    transfers.removeWhere((k, t) => t.state != 'running' && (id == null || k == id));
  }

  String _friendly(Object e) {
    final s = e.toString();
    if (s.contains('browse_disabled')) return 'File access is turned off on the other device';
    if (s.contains('permission_denied')) return 'Permission denied on the other device';
    if (s.contains('not_found')) return 'Not found on the other device (moved or deleted?)';
    if (s.contains('unreachable') || e is SocketException) return 'Connection lost';
    return s.replaceFirst('Exception: ', '');
  }
}

/// This device's places worth browsing: received files, the usual folders, drives / SD cards.
Future<List<Map<String, dynamic>>> storageRoots(String inbox) async {
  final roots = <Map<String, dynamic>>[];
  Future<void> add(String name, String path, String kind) async {
    if (await Directory(path).exists()) roots.add({'name': name, 'path': path, 'kind': kind});
  }

  await Directory(inbox).create(recursive: true).catchError((_) => Directory(inbox));
  await add('Received files', inbox, 'inbox');
  if (Platform.isWindows) {
    final home = Platform.environment['USERPROFILE'] ?? '';
    for (final (n, d) in [
      ('Desktop', 'Desktop'),
      ('Downloads', 'Downloads'),
      ('Documents', 'Documents'),
      ('Pictures', 'Pictures'),
      ('Videos', 'Videos'),
      ('Music', 'Music'),
    ]) {
      await add(n, '$home\\$d', 'folder');
    }
    for (var c = 'A'.codeUnitAt(0); c <= 'Z'.codeUnitAt(0); c++) {
      final drive = '${String.fromCharCode(c)}:\\';
      if (await Directory(drive).exists()) roots.add({'name': 'Drive ${String.fromCharCode(c)}:', 'path': drive, 'kind': 'drive'});
    }
  } else if (Platform.isAndroid) {
    const base = '/storage/emulated/0';
    await add('Internal storage', base, 'drive');
    for (final (n, d) in [
      ('Download', 'Download'),
      ('Camera', 'DCIM/Camera'),
      ('Pictures', 'Pictures'),
      ('Documents', 'Documents'),
      ('Movies', 'Movies'),
      ('Music', 'Music'),
    ]) {
      await add(n, '$base/$d', 'folder');
    }
    try {
      await for (final e in Directory('/storage').list()) {
        final n = baseName(e.path);
        if (n != 'emulated' && n != 'self' && RegExp(r'^[0-9A-F]{4}-[0-9A-F]{4}$').hasMatch(n)) {
          roots.add({'name': 'SD card ($n)', 'path': e.path, 'kind': 'drive'});
        }
      }
    } catch (_) {}
  } else {
    await add('Home', Platform.environment['HOME'] ?? '/', 'drive');
  }
  return roots;
}
