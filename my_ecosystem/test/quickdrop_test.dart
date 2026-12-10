import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ecosystem/core/quickdrop.dart';

void main() {
  late Directory tmp;
  final qd = QuickDrop.instance;
  final client = HttpClient();

  Future<(int, Map<String, String>, Uint8List)> get(String path, {Map<String, String> headers = const {}}) async {
    final req = await client.getUrl(Uri.parse('http://127.0.0.1:${qd.port}$path'));
    headers.forEach(req.headers.set);
    final res = await req.close();
    final b = BytesBuilder();
    await for (final c in res) {
      b.add(c);
    }
    final h = <String, String>{};
    res.headers.forEach((k, v) => h[k] = v.join(','));
    return (res.statusCode, h, b.takeBytes());
  }

  Future<dynamic> getJson(String path) async => jsonDecode(utf8.decode((await get(path)).$3));

  setUpAll(() async {
    tmp = await Directory.systemTemp.createTemp('quickdrop_test');
    await File('${tmp.path}/a.txt').writeAsString('hello world');
    await Directory('${tmp.path}/folder/sub').create(recursive: true);
    await File('${tmp.path}/folder/one.bin').writeAsBytes(List.generate(70000, (i) => i % 251));
    await File('${tmp.path}/folder/sub/two – é.txt').writeAsString('second');
    await File('${tmp.path}/secret.txt').writeAsString('not shared');
    await qd.shareFiles(['${tmp.path}/a.txt', '${tmp.path}/folder']);
  });

  tearDownAll(() async {
    await qd.stop();
    client.close(force: true);
    await tmp.delete(recursive: true);
  });

  test('serves the page and what is shared', () async {
    expect(qd.running, isTrue);
    final (code, h, body) = await get('/');
    expect(code, 200);
    expect(h['content-type'], contains('text/html'));
    expect(utf8.decode(body), contains('QuickDrop'));

    final info = await getJson('/api/info');
    expect(info['mode'], 'shared');
    expect(info['title'], '2 files');

    final roots = (await getJson('/api/list?p='))['entries'] as List;
    expect(roots.map((e) => e['name']), ['a.txt', 'folder']);
    expect(roots[1]['dir'], isTrue);

    final inside = (await getJson('/api/list?p=1'))['entries'] as List;
    expect(inside.map((e) => e['name']).toSet(), {'one.bin', 'sub'});
  });

  test('refuses paths outside what is shared, and names in Host', () async {
    expect((await get('/dl?p=1/../secret.txt')).$1, 404);
    expect((await get('/dl?p=1/..%5Csecret.txt')).$1, 404);
    expect((await get('/dl?p=0/x')).$1, 404); // a shared file has no inside
    expect((await get('/dl?p=7')).$1, 404);
    expect((await get('/api/list?p=', headers: {'host': 'evil.example:8800'})).$1, 403);
  });

  test('downloads whole and in ranges', () async {
    final (code, h, body) = await get('/dl?p=0');
    expect(code, 200);
    expect(utf8.decode(body), 'hello world');
    expect(h['accept-ranges'], 'bytes');
    expect(h['content-disposition'], contains('a.txt'));

    final (c2, h2, part) = await get('/dl?p=0', headers: {'range': 'bytes=6-'});
    expect(c2, 206);
    expect(utf8.decode(part), 'world');
    expect(h2['content-range'], 'bytes 6-10/11');

    final (c3, _, tail) = await get('/dl?p=0', headers: {'range': 'bytes=-3'});
    expect(c3, 206);
    expect(utf8.decode(tail), 'rld');

    // a changed file (another ETag) gets the whole of it again
    final (c4, _, all) = await get('/dl?p=0', headers: {'range': 'bytes=6-', 'if-range': '"other"'});
    expect(c4, 200);
    expect(all.length, 11);

    expect((await get('/dl?p=0', headers: {'range': 'bytes=50-'})).$1, 416);
  });

  test('zips folders with correct entries and checksums', () async {
    final (code, h, zip) = await get('/zip');
    expect(code, 200);
    expect(h['content-type'], 'application/zip');
    final entries = _readZip(zip);
    expect(entries.keys.toSet(), {'a.txt', 'folder/one.bin', 'folder/sub/two – é.txt'});
    expect(utf8.decode(entries['a.txt']!), 'hello world');
    expect(entries['folder/one.bin']!.length, 70000);
    expect(entries['folder/one.bin']![300], 300 % 251);
    expect(utf8.decode(entries['folder/sub/two – é.txt']!), 'second');
  });

  test('ping answers across origins', () async {
    final (code, h, body) = await get('/api/ping');
    expect(code, 200);
    expect(h['access-control-allow-origin'], '*');
    expect(jsonDecode(utf8.decode(body))['session'], (await getJson('/api/info'))['session']);
  });
}

/// Reads a stored (uncompressed) zip through its central directory, checking each CRC.
Map<String, Uint8List> _readZip(Uint8List z) {
  final d = ByteData.sublistView(z);
  var end = z.length - 22;
  while (d.getUint32(end, Endian.little) != 0x06054b50) {
    end--;
  }
  final count = d.getUint16(end + 10, Endian.little);
  var at = d.getUint32(end + 16, Endian.little);
  final out = <String, Uint8List>{};
  for (var i = 0; i < count; i++) {
    expect(d.getUint32(at, Endian.little), 0x02014b50);
    final crc = d.getUint32(at + 16, Endian.little);
    final size = d.getUint32(at + 20, Endian.little);
    final nameLen = d.getUint16(at + 28, Endian.little);
    final extraLen = d.getUint16(at + 30, Endian.little);
    final commentLen = d.getUint16(at + 32, Endian.little);
    final local = d.getUint32(at + 42, Endian.little);
    final name = utf8.decode(z.sublist(at + 46, at + 46 + nameLen));
    expect(d.getUint32(local, Endian.little), 0x04034b50);
    final start = local + 30 + d.getUint16(local + 26, Endian.little) + d.getUint16(local + 28, Endian.little);
    final data = z.sublist(start, start + size);
    expect(ZipStream.crc32(data), crc, reason: name);
    out[name] = data;
    at += 46 + nameLen + extraLen + commentLen;
  }
  return out;
}
