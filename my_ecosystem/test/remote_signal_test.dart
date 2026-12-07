import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ecosystem/core/constants.dart';
import 'package:my_ecosystem/core/remote.dart';

void main() {
  test('two devices find each other through the public brokers', () async {
    final secret = base64Encode(randomBytes(32));
    RemoteService mk(String id, String peer) => RemoteService(
        myId: id, myName: id, nodePort: () => 1, registerTunnel: (_, _) async {}, onChange: () {});
    final a = mk('aaaa', 'bbbb'), b = mk('bbbb', 'aaaa');
    await a.start({'bbbb': secret});
    await b.start({'aaaa': secret});
    // ignore: avoid_print
    print('brokers up: a=${a.brokersUp} b=${b.brokersUp} status=${a.status}/${b.status}');
    for (var i = 0; i < 40 && !(a.isOnline('bbbb') && b.isOnline('aaaa')); i++) {
      a.pingAll();
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
    expect(a.isOnline('bbbb'), isTrue);
    expect(b.isOnline('aaaa'), isTrue);
    await a.stop();
    await b.stop();
  }, timeout: const Timeout(Duration(minutes: 2)));
}
