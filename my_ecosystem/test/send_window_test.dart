import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ecosystem/core/node/files.dart';

/// A slow link with an unbounded buffer (like a phone's mobile uplink):
/// bytes queue up, leave at [rate], and arrive [oneWay] later; the receiver's
/// acknowledgements take [oneWay] back.
class _Link {
  _Link(this.window, {required this.rate, required this.oneWay}) {
    ack = AckSender((line) {
      final n = int.parse(line.substring(4));
      Timer(oneWay, () => window.onAck(n));
    }, fine: true);
    _tick = Timer.periodic(const Duration(milliseconds: 5), (_) {
      final now = _clock.elapsedMicroseconds;
      final budget = (rate * (now - _last) / 1e6).round();
      _last = now;
      final n = math.min(queued, budget);
      queued -= n;
      delays.add(queued / rate);
      if (n > 0) Timer(oneWay, () => ack.add(n));
    });
  }

  final SendWindow window;
  final double rate; // bytes/s
  final Duration oneWay;
  late final AckSender ack;
  late final Timer _tick;
  final _clock = Stopwatch()..start();
  int _last = 0;
  int queued = 0;
  final List<double> delays = []; // seconds of data waiting in the buffer

  void close() {
    _tick.cancel();
    ack.close();
  }
}

void main() {
  test('over the internet the window fills a slow link without bloating its buffer', () async {
    final w = SendWindow(paced: true);
    final link = _Link(w, rate: 4e6 / 8, oneWay: const Duration(milliseconds: 30));
    final sw = Stopwatch()..start();
    while (sw.elapsed < const Duration(seconds: 5)) {
      await w.room(16 << 10);
      w.onSent(16 << 10);
      link.queued += 16 << 10;
    }
    link.close();
    final late = link.delays.sublist(link.delays.length ~/ 2); // after the start-up
    final avgDelay = late.reduce((a, b) => a + b) / late.length;
    final rateUsed = w.acked / 5 / link.rate;
    // ignore: avoid_print
    print('used ${(rateUsed * 100).round()}% of the link, buffer delay ${(avgDelay * 1000).round()} ms '
        '(max ${(late.reduce(math.max) * 1000).round()} ms), window ${w.window >> 10} KiB');
    expect(rateUsed, greaterThan(0.6));
    expect(avgDelay, lessThan(0.2)); // an unpaced sender would have seconds queued here
  });

  test('on a local link only the socket limits what is in flight', () async {
    final w = SendWindow();
    for (var i = 0; i < 1000; i++) {
      await w.room(1 << 20);
      w.onSent(1 << 20);
    }
    expect(w.inFlight, 1000 << 20);
    w.onAck(1000 << 20);
    await w.drained();
  });

  test('a receiver that stops acknowledging fails the transfer instead of hanging', () async {
    final w = SendWindow(paced: true);
    w.onSent(SendWindow.minWindow);
    w.fail(Exception('connection lost'));
    await expectLater(w.room(1), throwsException);
  });
}
