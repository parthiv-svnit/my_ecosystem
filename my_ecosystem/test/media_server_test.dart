import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ecosystem/ui/media_preview.dart';

/// A "remote" file served from memory, in uneven pieces like a network would.
class _MemFile extends RemoteFile {
  _MemFile(this.data) : super(peerId: 'p', path: '/x/clip.mp4', name: 'clip.mp4', size: data.length);
  final Uint8List data;
  final asked = <(int, int)>[];

  @override
  Stream<Uint8List> range(int off, int len) async* {
    asked.add((off, len));
    var at = off;
    while (at < off + len) {
      final n = (off + len - at).clamp(0, 777);
      yield Uint8List.sublistView(data, at, at + n);
      at += n;
    }
  }
}

void main() {
  final data = Uint8List.fromList(List.generate(10000, (i) => i * 7 % 251));
  late _MemFile f;
  late Uri url;
  final http = HttpClient();

  setUp(() async {
    f = _MemFile(data);
    url = await MediaServer.instance.url(f);
  });

  Future<(int, Map<String, String>, List<int>)> get(String? range) async {
    final rq = await http.getUrl(url);
    if (range != null) rq.headers.set(HttpHeaders.rangeHeader, range);
    final rs = await rq.close();
    final body = <int>[];
    await for (final c in rs) {
      body.addAll(c);
    }
    final h = <String, String>{};
    rs.headers.forEach((k, v) => h[k] = v.join(','));
    return (rs.statusCode, h, body);
  }

  test('whole file without a range', () async {
    final (code, h, body) = await get(null);
    expect(code, 200);
    expect(h['accept-ranges'], 'bytes');
    expect(h['content-type'], 'video/mp4');
    expect(body, data);
  });

  test('a closed range', () async {
    final (code, h, body) = await get('bytes=100-199');
    expect(code, 206);
    expect(h['content-range'], 'bytes 100-199/10000');
    expect(body, data.sublist(100, 200));
    expect(f.asked.last, (100, 100));
  });

  test('an open range and a suffix range', () async {
    var (code, h, body) = await get('bytes=9000-');
    expect(code, 206);
    expect(h['content-range'], 'bytes 9000-9999/10000');
    expect(body, data.sublist(9000));
    (code, h, body) = await get('bytes=-500');
    expect(code, 206);
    expect(h['content-range'], 'bytes 9500-9999/10000');
    expect(body, data.sublist(9500));
  });

  test('a range past the end', () async {
    final (code, h, _) = await get('bytes=20000-');
    expect(code, 416);
    expect(h['content-range'], 'bytes */10000');
  });

  test('a forgotten file is gone', () async {
    MediaServer.instance.forget(url);
    final (code, _, _) = await get(null);
    expect(code, 404);
  });

  test('what plays here', () {
    expect(mediaKind('a.JPG'), MediaKind.image);
    expect(mediaKind('b.mkv'), MediaKind.video);
    expect(mediaKind('c.flac'), MediaKind.audio);
    expect(mediaKind('d.pdf'), isNull);
    expect(mediaKind('noext'), isNull);
  });
}
