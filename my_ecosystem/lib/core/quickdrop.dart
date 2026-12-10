import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import 'discovery.dart' show lanAddresses;
import 'node/files.dart' show baseName;
import 'quickdrop_page.dart';

/// One place a QuickDrop page can open: a shared file or folder, or a storage root.
class DropRoot {
  const DropRoot(this.name, this.path, {this.dir = true});
  final String name;
  final String path;
  final bool dir;
}

/// A download under way, for the app to show.
class DropDownload {
  DropDownload(this.client, this.name, this.total);
  final String client; // the browser's address
  final String name;
  final int? total; // null: a zip, whose size isn't known up front
  int sent = 0;
}

/// QuickDrop: share files (or the whole storage) with any device on the same network
/// through its web browser - no app needed there. Scan the QR code or type the address.
///
/// It listens on every network the device is on, on a fixed port, so the address only
/// changes when the device's own IP does. When that happens the QR code and address here
/// update by themselves, and an open QuickDrop page finds the device again on its own
/// (it asks the device's other addresses, then the rest of its network) and moves there.
/// Downloads answer range requests, so a browser can resume one cut off by a short drop.
class QuickDrop extends ChangeNotifier {
  QuickDrop._();
  static final QuickDrop instance = QuickDrop._();

  /// The port tried first; the next few if it's taken.
  static const basePort = 8800;

  HttpServer? _server;
  Timer? _tick;
  List<DropRoot> _roots = const [];
  bool _storage = false;
  String _title = 'QuickDrop';
  String _session = '';

  /// The addresses this device has now, most likely reachable first.
  List<String> addresses = const [];

  /// The address the page was on before the last change, and when it changed.
  String? previousAddress;
  DateTime? addressChangedAt;

  /// Who opened the page (address -> last request), downloads under way, and bytes sent.
  final Map<String, DateTime> clients = {};
  final List<DropDownload> downloads = [];
  int bytesSent = 0;
  int filesSent = 0;
  String? error;

  bool _dirty = false;

  bool get running => _server != null;
  bool get sharesStorage => _storage;
  List<DropRoot> get roots => _roots;
  int get port => _server?.port ?? basePort;

  /// What to scan or type: `http://<address>:<port>` (null while there's no network).
  String? get url => addresses.isEmpty || !running ? null : 'http://${addresses.first}:$port';
  List<String> get urls => [for (final a in addresses) 'http://$a:$port'];

  /// Devices that asked for something in the last minute.
  List<String> get recentClients {
    final now = DateTime.now();
    return [
      for (final e in clients.entries)
        if (now.difference(e.value) < const Duration(minutes: 1)) e.key
    ];
  }

  /// Shares [roots]: the files / folders picked ([storage] false) or this device's
  /// storage ([storage] true). Restarts if it was sharing something else.
  Future<void> start(List<DropRoot> roots, {required bool storage, required String title}) async {
    _roots = List.unmodifiable(roots);
    _storage = storage;
    _title = title;
    error = null;
    if (_server == null) {
      _session = _randomId();
      clients.clear();
      bytesSent = 0;
      filesSent = 0;
      try {
        _server = await _bind();
      } catch (e) {
        error = 'Couldn’t start sharing: $e';
        notifyListeners();
        return;
      }
      _server!.listen(_handle, onError: (Object _) {});
      _tick = Timer.periodic(const Duration(seconds: 2), (_) => _onTick());
      addresses = await lanAddresses(noCellular: true);
      previousAddress = null;
      addressChangedAt = null;
    }
    notifyListeners();
  }

  /// Shares the files / folders at [paths].
  Future<void> shareFiles(List<String> paths) {
    final roots = <DropRoot>[];
    for (final p in paths) {
      final type = FileSystemEntity.typeSync(p);
      if (type == FileSystemEntityType.notFound) continue;
      roots.add(DropRoot(baseName(p), p, dir: type == FileSystemEntityType.directory));
    }
    final title = roots.length == 1 ? roots.first.name : '${roots.length} files';
    return start(roots, storage: false, title: title);
  }

  Future<void> stop() async {
    final s = _server;
    _server = null;
    _tick?.cancel();
    _tick = null;
    downloads.clear();
    clients.clear();
    notifyListeners();
    await s?.close(force: true);
  }

  static Future<HttpServer> _bind() async {
    for (var p = basePort; p < basePort + 10; p++) {
      try {
        return await HttpServer.bind(InternetAddress.anyIPv4, p);
      } on SocketException {
        // taken: the next one
      }
    }
    return HttpServer.bind(InternetAddress.anyIPv4, 0);
  }

  int _ticks = 0;

  Future<void> _onTick() async {
    if (!running) return;
    final now = await lanAddresses(noCellular: true);
    if (!running) return;
    if (!listEquals(now, addresses)) {
      final before = addresses.firstOrNull;
      addresses = now;
      if (before != null && now.firstOrNull != before) {
        previousAddress = before;
        addressChangedAt = DateTime.now();
      }
      _dirty = true;
    }
    // a heartbeat now and then, so whoever keeps the phone awake for us hears we still run
    if (++_ticks % 60 == 0) _dirty = true;
    if (_dirty) {
      _dirty = false;
      notifyListeners();
    }
  }

  void _changed() {
    if (_dirty) return;
    _dirty = true;
    Timer(const Duration(milliseconds: 400), () {
      if (!_dirty) return;
      _dirty = false;
      notifyListeners();
    });
  }

  // ---- HTTP ----

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    final who = req.connectionInfo?.remoteAddress.address ?? '?';
    try {
      // Only answer requests made to an address, not to a name: a web page elsewhere
      // can't point a name of its own at this device and read its files that way.
      if (!_hostAllowed(req.headers.host)) {
        res.statusCode = HttpStatus.forbidden;
        return await res.close();
      }
      res.headers.set('Cache-Control', 'no-store');
      res.headers.set('X-Content-Type-Options', 'nosniff');
      final path = req.uri.path;
      if (path == '/api/ping') {
        // asked across addresses by a page looking for this device again
        res.headers.set('Access-Control-Allow-Origin', '*');
        return await _json(res, {'session': _session});
      }
      if (req.method != 'GET' && req.method != 'HEAD') {
        res.statusCode = HttpStatus.methodNotAllowed;
        return await res.close();
      }
      clients[who] = DateTime.now();
      _changed();
      switch (path) {
        case '/':
        case '/index.html':
          res.headers.contentType = ContentType.html;
          res.headers.set('Content-Security-Policy',
              "default-src 'self'; style-src 'self' 'unsafe-inline'; script-src 'self' 'unsafe-inline'; connect-src *; img-src 'self' data:");
          if (req.method == 'GET') res.write(quickDropPage);
          return await res.close();
        case '/api/info':
          return await _json(res, {
            'title': _title,
            'mode': _storage ? 'storage' : 'shared',
            'session': _session,
            'port': port,
            'addresses': addresses,
          });
        case '/api/list':
          return await _json(res, await _list(req.uri.queryParameters['p'] ?? ''));
        case '/dl':
          return await _download(req, who);
        case '/zip':
          return await _zip(req, who);
      }
      res.statusCode = HttpStatus.notFound;
      await res.close();
    } catch (e) {
      try {
        res.statusCode = e is _NotFound ? HttpStatus.notFound : HttpStatus.internalServerError;
        await res.close();
      } catch (_) {
        // already sending: just drop it
      }
    }
  }

  static bool _hostAllowed(String? host) {
    if (host == null) return true; // HTTP/1.0: no name involved
    final h = host.startsWith('[') ? host.substring(1, host.indexOf(']').clamp(1, host.length)) : host;
    return h == 'localhost' || InternetAddress.tryParse(h) != null;
  }

  static Future<void> _json(HttpResponse res, Object body) {
    res.headers.contentType = ContentType.json;
    res.write(jsonEncode(body));
    return res.close();
  }

  // Paths on the page: '' is the list of roots, '<root>/<name>/<name>...' is inside one.
  String _resolve(String p) {
    final parts = p.split('/');
    final i = int.tryParse(parts.first);
    if (i == null || i < 0 || i >= _roots.length) throw _NotFound();
    final root = _roots[i];
    final rest = parts.skip(1).where((s) => s.isNotEmpty).toList();
    if (rest.isEmpty) return root.path;
    if (!root.dir) throw _NotFound();
    for (final s in rest) {
      if (s == '.' || s == '..' || s.contains('\\') || s.contains('\u0000') || (Platform.isWindows && s.contains(':'))) {
        throw _NotFound();
      }
    }
    final sep = Platform.pathSeparator;
    final base = root.path.endsWith(sep) ? root.path : '${root.path}$sep';
    return base + rest.join(sep);
  }

  Future<Map<String, dynamic>> _list(String p) async {
    if (p.isEmpty) {
      final entries = <Map<String, dynamic>>[];
      for (var i = 0; i < _roots.length; i++) {
        final r = _roots[i];
        FileStat? st;
        try {
          st = await FileStat.stat(r.path);
        } catch (_) {}
        entries.add({
          'name': r.name,
          'p': '$i',
          'dir': r.dir,
          'size': r.dir ? 0 : (st?.size ?? 0),
          'mtime': st?.modified.millisecondsSinceEpoch ?? 0,
        });
      }
      return {'p': '', 'entries': entries};
    }
    final dir = Directory(_resolve(p));
    if (!await dir.exists()) throw _NotFound();
    final entries = <Map<String, dynamic>>[];
    try {
      await for (final e in dir.list(followLinks: false)) {
        final name = baseName(e.path);
        if (name.isEmpty) continue;
        try {
          final st = await e.stat();
          final isDir = st.type == FileSystemEntityType.directory;
          if (!isDir && st.type != FileSystemEntityType.file) continue;
          entries.add({
            'name': name,
            'p': '$p/$name',
            'dir': isDir,
            'size': isDir ? 0 : st.size,
            'mtime': st.modified.millisecondsSinceEpoch,
          });
        } catch (_) {}
      }
    } on FileSystemException {
      return {'p': p, 'entries': entries, 'denied': true};
    }
    return {'p': p, 'entries': entries};
  }

  Future<void> _download(HttpRequest req, String who) async {
    final res = req.response;
    final f = File(_resolve(req.uri.queryParameters['p'] ?? ''));
    final st = await f.stat();
    if (st.type != FileSystemEntityType.file) throw _NotFound();
    final size = st.size;
    final name = baseName(f.path);
    final etag = '"${size.toRadixString(16)}-${st.modified.millisecondsSinceEpoch.toRadixString(16)}"';
    res.headers.set('Accept-Ranges', 'bytes');
    res.headers.set('ETag', etag);
    res.headers.set('Last-Modified', HttpDate.format(st.modified));
    res.headers.set('Content-Type', _mime(name));
    res.headers.set('Content-Disposition', _disposition(name));

    var start = 0;
    var end = size - 1;
    final range = req.headers.value('range');
    final ifRange = req.headers.value('if-range');
    final rangeValid = ifRange == null || ifRange == etag || ifRange == HttpDate.format(st.modified);
    if (range != null && rangeValid && size > 0) {
      final m = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(range.trim());
      if (m != null && (m[1]!.isNotEmpty || m[2]!.isNotEmpty)) {
        if (m[1]!.isEmpty) {
          start = max(0, size - int.parse(m[2]!));
        } else {
          start = int.parse(m[1]!);
          if (m[2]!.isNotEmpty) end = min(end, int.parse(m[2]!));
        }
        if (start >= size || start > end) {
          res.statusCode = HttpStatus.requestedRangeNotSatisfiable;
          res.headers.set('Content-Range', 'bytes */$size');
          return res.close();
        }
        res.statusCode = HttpStatus.partialContent;
        res.headers.set('Content-Range', 'bytes $start-$end/$size');
      }
    }
    final length = size == 0 ? 0 : end - start + 1;
    res.contentLength = length;
    if (req.method == 'HEAD' || length == 0) return res.close();

    final d = DropDownload(who, name, size)..sent = start;
    downloads.add(d);
    _changed();
    try {
      await res.addStream(f.openRead(start, end + 1).map((chunk) {
        d.sent += chunk.length;
        bytesSent += chunk.length;
        _changed();
        return chunk;
      }));
      await res.close();
      if (d.sent >= size) filesSent++;
    } finally {
      downloads.remove(d);
      _changed();
    }
  }

  /// Several items (or folders) as one .zip, stored as they are (nothing to gain from
  /// squeezing photos and videos, and it starts at once). `p` repeats; none means all.
  Future<void> _zip(HttpRequest req, String who) async {
    final res = req.response;
    final ps = req.uri.queryParametersAll['p'] ?? const [];
    final picked = ps.isEmpty ? [for (var i = 0; i < _roots.length; i++) '$i'] : ps;
    final files = <(String, String)>[]; // (path on disk, name in the zip)
    final used = <String>{};
    String unique(String n) {
      var name = n;
      for (var k = 2; !used.add(name); k++) {
        final dot = n.lastIndexOf('.');
        name = dot > 0 ? '${n.substring(0, dot)} ($k)${n.substring(dot)}' : '$n ($k)';
      }
      return name;
    }

    for (final p in picked) {
      final path = _resolve(p);
      final type = await FileSystemEntity.type(path, followLinks: true);
      final top = p.contains('/') ? p.split('/').last : _roots[int.parse(p)].name;
      if (type == FileSystemEntityType.file) {
        files.add((path, unique(top)));
      } else if (type == FileSystemEntityType.directory) {
        final prefix = unique(top);
        final cut = path.length + (path.endsWith(Platform.pathSeparator) ? 0 : 1);
        try {
          await for (final e in Directory(path).list(recursive: true, followLinks: false)) {
            if (e is File) files.add((e.path, '$prefix/${e.path.substring(cut).replaceAll('\\', '/')}'));
          }
        } on FileSystemException {
          // what it could list
        }
      }
    }
    if (files.isEmpty) throw _NotFound();

    final zipName = req.uri.queryParameters['name']?.trim().isNotEmpty == true
        ? req.uri.queryParameters['name']!
        : (picked.length == 1 ? '${_firstName(picked.first)}.zip' : '$_title.zip');
    res.headers.set('Content-Type', 'application/zip');
    res.headers.set('Content-Disposition', _disposition(zipName.endsWith('.zip') ? zipName : '$zipName.zip'));
    if (req.method == 'HEAD') return res.close();

    final d = DropDownload(who, zipName, null);
    downloads.add(d);
    _changed();
    try {
      await ZipStream(res, (n) {
        d.sent += n;
        bytesSent += n;
        _changed();
      }).write(files);
      await res.close();
      filesSent += files.length;
    } finally {
      downloads.remove(d);
      _changed();
    }
  }

  String _firstName(String p) => p.contains('/') ? p.split('/').last : _roots[int.parse(p)].name;

  static String _disposition(String name) {
    final ascii = name.replaceAll(RegExp(r'[^\x20-\x7e]|["\\]'), '_');
    return 'attachment; filename="$ascii"; filename*=UTF-8\'\'${Uri.encodeComponent(name)}';
  }

  static String _mime(String name) {
    final ext = name.contains('.') ? name.split('.').last.toLowerCase() : '';
    return switch (ext) {
      'jpg' || 'jpeg' => 'image/jpeg',
      'png' => 'image/png',
      'gif' => 'image/gif',
      'webp' => 'image/webp',
      'heic' => 'image/heic',
      'mp4' => 'video/mp4',
      'mkv' => 'video/x-matroska',
      'webm' => 'video/webm',
      'mov' => 'video/quicktime',
      'mp3' => 'audio/mpeg',
      'm4a' => 'audio/mp4',
      'ogg' => 'audio/ogg',
      'wav' => 'audio/wav',
      'pdf' => 'application/pdf',
      'zip' => 'application/zip',
      'apk' => 'application/vnd.android.package-archive',
      'txt' => 'text/plain; charset=utf-8',
      _ => 'application/octet-stream',
    };
  }

  static String _randomId() {
    final r = Random.secure();
    return List.generate(8, (_) => r.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
  }
}

class _NotFound implements Exception {}

/// Writes a .zip of files as they are (no compression) while reading them: sizes and
/// checksums go after each file's data, and Zip64 records only where 4 GB is passed.
class ZipStream {
  ZipStream(this.out, [this.onBytes]);
  final IOSink out;
  final void Function(int n)? onBytes;
  int _offset = 0;

  static const _max32 = 0xFFFFFFFF;

  void _put(Uint8List b) {
    out.add(b);
    _offset += b.length;
  }

  Future<void> write(List<(String, String)> files) async {
    final central = BytesBuilder(copy: false);
    var count = 0;
    for (final (path, name) in files) {
      final f = File(path);
      int size;
      DateTime mtime;
      try {
        final st = await f.stat();
        size = st.size;
        mtime = st.modified;
      } catch (_) {
        continue; // gone meanwhile
      }
      final nameBytes = utf8.encode(name);
      final big = size >= _max32;
      final (time, date) = _dos(mtime);
      final at = _offset;

      // local header: sizes and checksum follow the data (flag bit 3), names are UTF-8 (bit 11)
      final local = _Bytes()
        ..u32(0x04034b50)
        ..u16(big ? 45 : 20)
        ..u16(0x0808)
        ..u16(0)
        ..u16(time)
        ..u16(date)
        ..u32(0)
        ..u32(big ? _max32 : 0)
        ..u32(big ? _max32 : 0)
        ..u16(nameBytes.length)
        ..u16(big ? 20 : 0)
        ..bytes(nameBytes);
      if (big) {
        local
          ..u16(0x0001)
          ..u16(16)
          ..u64(0)
          ..u64(0);
      }
      _put(local.take());

      var crc = 0xFFFFFFFF;
      var sent = 0;
      try {
        await for (final chunk in f.openRead(0, size)) {
          crc = _crc32(crc, chunk);
          sent += chunk.length;
          out.add(chunk);
          onBytes?.call(chunk.length);
        }
      } on FileSystemException {
        // unreadable: the entry keeps what was read
      }
      _offset += sent;
      crc ^= 0xFFFFFFFF;

      final desc = _Bytes()
        ..u32(0x08074b50)
        ..u32(crc);
      if (big) {
        desc
          ..u64(sent)
          ..u64(sent);
      } else {
        desc
          ..u32(sent)
          ..u32(sent);
      }
      _put(desc.take());

      final needSizes = sent >= _max32;
      final needOffset = at >= _max32;
      final extra = _Bytes();
      if (needSizes || needOffset) {
        extra
          ..u16(0x0001)
          ..u16((needSizes ? 16 : 0) + (needOffset ? 8 : 0));
        if (needSizes) {
          extra
            ..u64(sent)
            ..u64(sent);
        }
        if (needOffset) extra.u64(at);
      }
      final extraBytes = extra.take();
      final zip64 = needSizes || needOffset || big;
      central.add((_Bytes()
            ..u32(0x02014b50)
            ..u16(zip64 ? 45 : 20)
            ..u16(zip64 ? 45 : 20)
            ..u16(0x0808)
            ..u16(0)
            ..u16(time)
            ..u16(date)
            ..u32(crc)
            ..u32(needSizes ? _max32 : sent)
            ..u32(needSizes ? _max32 : sent)
            ..u16(nameBytes.length)
            ..u16(extraBytes.length)
            ..u16(0)
            ..u16(0)
            ..u16(0)
            ..u32(0)
            ..u32(needOffset ? _max32 : at)
            ..bytes(nameBytes)
            ..bytes(extraBytes))
          .take());
      count++;
    }

    final cdAt = _offset;
    final cd = central.takeBytes();
    _put(cd);
    final zip64End = count >= 0xFFFF || cdAt >= _max32 || cd.length >= _max32;
    if (zip64End) {
      final endAt = _offset;
      _put((_Bytes()
            ..u32(0x06064b50)
            ..u64(44)
            ..u16(45)
            ..u16(45)
            ..u32(0)
            ..u32(0)
            ..u64(count)
            ..u64(count)
            ..u64(cd.length)
            ..u64(cdAt))
          .take());
      _put((_Bytes()
            ..u32(0x07064b50)
            ..u32(0)
            ..u64(endAt)
            ..u32(1))
          .take());
    }
    _put((_Bytes()
          ..u32(0x06054b50)
          ..u16(0)
          ..u16(0)
          ..u16(zip64End ? 0xFFFF : count)
          ..u16(zip64End ? 0xFFFF : count)
          ..u32(zip64End ? _max32 : cd.length)
          ..u32(zip64End ? _max32 : cdAt)
          ..u16(0))
        .take());
  }

  static (int, int) _dos(DateTime t) {
    final l = t.toLocal();
    if (l.year < 1980) return (0, (1 << 5) | 1);
    return ((l.hour << 11) | (l.minute << 5) | (l.second ~/ 2), ((l.year - 1980) << 9) | (l.month << 5) | l.day);
  }

  static final Uint32List _table = () {
    final t = Uint32List(256);
    for (var n = 0; n < 256; n++) {
      var c = n;
      for (var k = 0; k < 8; k++) {
        c = (c & 1) != 0 ? 0xEDB88320 ^ (c >> 1) : c >> 1;
      }
      t[n] = c;
    }
    return t;
  }();

  static int _crc32(int crc, List<int> data) {
    final t = _table;
    var c = crc;
    for (var i = 0; i < data.length; i++) {
      c = t[(c ^ data[i]) & 0xFF] ^ (c >> 8);
    }
    return c;
  }

  /// CRC-32 of [data] (as zip files use it).
  static int crc32(List<int> data) => _crc32(0xFFFFFFFF, data) ^ 0xFFFFFFFF;
}

class _Bytes {
  final _b = BytesBuilder();
  void u16(int v) => _b.add([v & 0xFF, (v >> 8) & 0xFF]);
  void u32(int v) => _b.add([v & 0xFF, (v >> 8) & 0xFF, (v >> 16) & 0xFF, (v >> 24) & 0xFF]);
  void u64(int v) {
    u32(v & 0xFFFFFFFF);
    u32((v >> 32) & 0xFFFFFFFF);
  }

  void bytes(List<int> b) => _b.add(b);
  Uint8List take() => _b.takeBytes();
}
