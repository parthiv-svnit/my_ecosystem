import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ecosystem/core/auth.dart';
import 'package:my_ecosystem/core/conn.dart';
import 'package:my_ecosystem/core/constants.dart';
import 'package:my_ecosystem/core/node/node.dart';

class _TestNode {
  _TestNode(this.name, this.root);
  final String name;
  final Directory root;
  final events = <String, List<Map<String, dynamic>>>{};
  final _waiters = <String, Completer<Map<String, dynamic>>>{};
  late Node node;
  void Function(String, Map<String, dynamic>)? onEvent;

  Future<void> start() async {
    node = Node(
      NodeConfig(
        dataDir: '${root.path}/data',
        platform: name == 'pc' ? 'windows' : 'android',
        defaultName: name,
        defaultReceiveDir: '${root.path}/inbox',
        port: 0,
        discovery: false,
      ),
      (ev, data) {
        events.putIfAbsent(ev, () => []).add(data);
        onEvent?.call(ev, data);
        final w = _waiters.remove(ev);
        w?.complete(data);
      },
    );
    await node.start();
  }

  Future<Map<String, dynamic>> next(String ev) => (_waiters[ev] = Completer()).future;
}

Future<Map<String, dynamic>> _waitTransfer(_TestNode n, String id) async {
  for (var i = 0; i < 600; i++) {
    final t = n.node.files.transfers[id];
    if (t != null && t.state != 'running') return t.toJson();
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  throw TimeoutException('transfer $id did not finish');
}

String _md5(File f) => md5.convert(f.readAsBytesSync()).toString();

void main() {
  late Directory tmp;
  late _TestNode pc, phone;

  setUpAll(() async {
    tmp = await Directory.systemTemp.createTemp('eco_test_');
    pc = _TestNode('pc', Directory('${tmp.path}/pc'));
    phone = _TestNode('phone', Directory('${tmp.path}/phone'));
    await pc.start();
    await phone.start();
  });

  tearDownAll(() async {
    await pc.node.stop();
    await phone.node.stop();
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
  });

  test('pairing: both sides see the same code, then store each other', () async {
    String? serverCode;
    pc.onEvent = (ev, data) {
      if (ev == 'pair_request') {
        serverCode = data['code'] as String;
        pc.node.answerPair(data['req'] as String, true);
      }
    };
    final clientCode = phone.next('pair_code');
    final peer = await phone.node.pairWith('127.0.0.1', pc.node.port);
    expect(peer['id'], pc.node.me.id);
    expect((await clientCode)['code'], serverCode);
    expect(serverCode, matches(RegExp(r'^\d{3} \d{3}$')));
    expect(pc.node.store[phone.node.me.id]?.fingerprint, phone.node.me.fingerprint);
    expect(phone.node.store[pc.node.me.id]?.fingerprint, pc.node.me.fingerprint);
    // Loopback addresses aren't remembered; point both at each other for the tests.
    phone.node.store[pc.node.me.id]!
      ..addresses = ['127.0.0.1']
      ..port = pc.node.port;
    pc.node.store[phone.node.me.id]!
      ..addresses = ['127.0.0.1']
      ..port = phone.node.port;
  });

  test('declined pairing fails on the client', () async {
    final third = _TestNode('third', Directory('${tmp.path}/third'));
    await third.start();
    pc.onEvent = (ev, data) {
      if (ev == 'pair_request') pc.node.answerPair(data['req'] as String, false);
    };
    await expectLater(third.node.pairWith('127.0.0.1', pc.node.port), throwsA(isA<Exception>()));
    expect(pc.node.store[third.node.me.id], isNull);
    await third.node.stop();
  });

  test('unauthenticated and forged HELLOs are refused', () async {
    Future<String> hello(Map<String, dynamic> h) async {
      final s = await SecureSocket.connect('127.0.0.1', pc.node.port, onBadCertificate: (_) => true);
      final c = Conn(s);
      c.writeLine('HELLO ${jsonEncode(h)}');
      final r = await c.readLine(timeout: const Duration(seconds: 5));
      c.destroy();
      return r;
    }

    expect(await hello({'ch': Ch.files, 'from': 'nobody'}), startsWith('ERR unpaired'));
    final good = signedHello(myId: phone.node.me.id, peer: phone.node.store[pc.node.me.id]!, ch: Ch.files);
    expect(await hello({...good, 'mac': '00' * 32}), startsWith('ERR bad_auth'));
    expect(await hello(good), startsWith('OK'));
    expect(await hello(good), startsWith('ERR bad_auth'), reason: 'replayed nonce');
  });

  test('send files (parallel lanes, big file split) and download them back', () async {
    final src = Directory('${tmp.path}/src/album')..createSync(recursive: true);
    final rnd = Random(7);
    final big = File('${src.path}/big.bin');
    big.writeAsBytesSync(Uint8List.fromList(List.generate(40 << 20, (i) => (i * 31 + i ~/ 4096) & 0xff)));
    for (var i = 0; i < 25; i++) {
      File('${src.path}/sub/small_$i.txt')
        ..createSync(recursive: true)
        ..writeAsStringSync(List.generate(rnd.nextInt(5000), (_) => 'x').join());
    }
    File('${src.path}/empty.dat').writeAsBytesSync([]);

    final peer = phone.node.store[pc.node.me.id]!;
    final sw = Stopwatch()..start();
    final t = await phone.node.files.send(peer, [src.path]);
    final res = await _waitTransfer(phone, t.id);
    sw.stop();
    expect(res['state'], 'done', reason: '${res['error']}');
    final inbox = pc.node.settings.receiveDir;
    final got = File('$inbox/album/big.bin');
    if (!got.existsSync()) {
      // ignore: avoid_print
      print('DEBUG res=$res\n${Directory(inbox).listSync(recursive: true).map((e) => e.path).take(10).join('\n')}');
    }
    expect(got.existsSync(), isTrue);
    expect(_md5(got), _md5(big));
    expect(File('$inbox/album/sub/small_7.txt').readAsStringSync(), File('${src.path}/sub/small_7.txt').readAsStringSync());
    expect(File('$inbox/album/empty.dat').existsSync(), isTrue);
    expect(Directory(inbox).listSync(recursive: true).where((e) => e.path.endsWith('.ecopart')), isEmpty);
    // ignore: avoid_print
    print('send: ${(40 + 0.06).toStringAsFixed(1)} MB in ${sw.elapsedMilliseconds} ms '
        '(${formatSpeed((40 << 20) * 1000 / sw.elapsedMilliseconds)} on loopback)');

    // Incoming side saw the batch too.
    expect(pc.events['received'], isNotEmpty);

    // Browse + download back
    final roots = await phone.node.files.request(peer, {'op': 'roots'});
    expect(roots['ok'], isTrue);
    final list = await phone.node.files.request(peer, {'op': 'list', 'path': '$inbox${Platform.pathSeparator}album'});
    expect((list['entries'] as List).map((e) => e['name']), containsAll(['big.bin', 'sub', 'empty.dat']));
    final back = Directory('${tmp.path}/back')..createSync();
    final d = await phone.node.files.download(peer, ['$inbox${Platform.pathSeparator}album'], back.path);
    final dres = await _waitTransfer(phone, d.id);
    expect(dres['state'], 'done', reason: '${dres['error']}');
    expect(_md5(File('${back.path}/album/big.bin')), _md5(big));
    expect(File('${back.path}/album/sub/small_3.txt').existsSync(), isTrue);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('a transfer that fails keeps what it was asked for, to try it again', () async {
    final peer = phone.node.store[pc.node.me.id]!;
    final gone = '${pc.node.settings.receiveDir}${Platform.pathSeparator}deleted meanwhile';
    final d = await phone.node.files.download(peer, [gone], '${tmp.path}/back2');
    final res = await _waitTransfer(phone, d.id);
    expect(res['state'], 'failed');
    expect(res['error'], contains('Not found'));
    expect(res['sources'], [gone]);

    final others = phone.node.files.transfers.keys.where((k) => k != d.id).toList();
    phone.node.files.clearFinished(id: d.id);
    expect(phone.node.files.transfers.containsKey(d.id), isFalse);
    expect(phone.node.files.transfers.keys, containsAll(others));
  });

  test('screen channels go through the local proxy to the engine', () async {
    // A fake engine on the PC side: checks the token, echoes lines.
    final engine = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    Map<String, dynamic>? engineHello;
    engine.listen((s) async {
      final c = Conn(s);
      final line = await c.readLine();
      engineHello = decodeJsonObject(line.substring(6));
      if (engineHello!['token'] != 'tok') {
        c.writeLine('ERR bad_token');
        return c.close();
      }
      c.writeLine('OK {"ch":"control","platform":"windows"}');
      await for (final d in c.takeRest()) {
        s.add(d);
      }
    });
    await pc.node.handle('engine', {'port': engine.port, 'token': 'tok'});

    final s = await Socket.connect('127.0.0.1', phone.node.proxyPort);
    final c = Conn(s);
    c.writeLine('HELLO ${jsonEncode({'token': phone.node.proxyToken, 'device': pc.node.me.id, 'ch': Ch.control, 'clip': true})}');
    final reply = await c.readLine(timeout: const Duration(seconds: 5));
    expect(reply, startsWith('OK'));
    expect(decodeJsonObject(reply.substring(3))['route'], 'wireless');
    expect(engineHello?['peer'], 'phone');
    expect(engineHello?['clip'], true);
    expect(engineHello?.containsKey('mac'), isFalse, reason: 'auth fields are stripped');
    c.writeLine('PING:42');
    expect(await c.readLine(timeout: const Duration(seconds: 5)), 'PING:42');
    c.destroy();

    // wrong proxy token
    final s2 = await Socket.connect('127.0.0.1', phone.node.proxyPort);
    final c2 = Conn(s2);
    c2.writeLine('HELLO ${jsonEncode({'token': 'nope', 'device': pc.node.me.id, 'ch': Ch.control})}');
    expect(await c2.readLine(timeout: const Duration(seconds: 5)), 'ERR bad_token');
    c2.destroy();
    await engine.close();
  });

  test('a quick control line (ring, clipboard) gets no input and is no session to show', () async {
    final engine = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final hellos = <Map<String, dynamic>>[];
    engine.listen((s) async {
      final c = Conn(s);
      hellos.add(decodeJsonObject((await c.readLine()).substring(6)));
      c.writeLine('OK {"ch":"control"}');
      await for (final d in c.takeRest()) {
        s.add(d);
      }
    });
    await pc.node.handle('engine', {'port': engine.port, 'token': 'tok'});

    Future<Conn> open(bool quick) async {
      final c = Conn(await Socket.connect('127.0.0.1', phone.node.proxyPort));
      c.writeLine('HELLO ${jsonEncode({
            'token': phone.node.proxyToken,
            'device': pc.node.me.id,
            'ch': Ch.control,
            if (quick) 'quick': true,
          })}');
      expect(await c.readLine(timeout: const Duration(seconds: 5)), startsWith('OK'));
      c.writeLine('PING:1'); // answered once the channel is piped through
      expect(await c.readLine(timeout: const Duration(seconds: 5)), 'PING:1');
      return c;
    }

    final before = pc.node.sessions.length; // the fake engines here never hang up
    final quick = await open(true);
    expect(hellos.last['allow_input'], isFalse);
    expect(pc.node.sessions, hasLength(before));
    quick.destroy();

    final normal = await open(false);
    expect(hellos.last['allow_input'], pc.node.settings.allowControl);
    expect(pc.node.sessions, hasLength(before + 1));
    normal.destroy();
    await engine.close();
  });

  test('Stop ends what this device shares, keeps control allowed, and the viewer isn’t let straight back', () async {
    final engine = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    engine.listen((s) async {
      final c = Conn(s);
      await c.readLine();
      c.writeLine('OK {"ch":"control"}');
      await for (final d in c.takeRest()) {
        s.add(d);
      }
    });
    await pc.node.handle('engine', {'port': engine.port, 'token': 'tok'});
    Conn hello(Socket s) => Conn(s)
      ..writeLine('HELLO ${jsonEncode({'token': phone.node.proxyToken, 'device': pc.node.me.id, 'ch': Ch.control})}');

    final c = hello(await Socket.connect('127.0.0.1', phone.node.proxyPort));
    expect(await c.readLine(timeout: const Duration(seconds: 5)), startsWith('OK'));
    c.writeLine('PING:1');
    expect(await c.readLine(timeout: const Duration(seconds: 5)), 'PING:1');
    final mine = pc.node.sessions.values.where((s) => s['peer'] == phone.node.me.id);
    expect(mine, isNotEmpty);
    final allowed = pc.node.settings.allowControl;

    expect(await pc.node.handle('endScreenSessions', {}), greaterThan(0));
    for (var i = 0; i < 40 && mine.isNotEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(mine, isEmpty, reason: 'its sessions ended');
    expect(pc.node.settings.allowControl, allowed, reason: 'control (and direct access) stay as they were');

    // the viewer's own retry is told it was stopped here, so it stops trying
    final again = hello(await Socket.connect('127.0.0.1', phone.node.proxyPort));
    expect(await again.readLine(timeout: const Duration(seconds: 5)), 'ERR stopped_by_owner');
    again.destroy();
    c.destroy();
    await engine.close();
  });

  test('a reachability check brings back what the device says about itself (battery)', () async {
    await phone.node.handle('deviceStatus', {'battery': 64, 'charging': true});
    final r = await pc.node.handle('probeAll', {'route': 'wireless'}) as Map;
    expect((r['reach'] as Map)[phone.node.me.id], isTrue);
    expect((r['status'] as Map)[phone.node.me.id], {'battery': 64, 'charging': true});
  });
}
