import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:my_ecosystem/ui/viewer/pointer_catch.dart';

/// Windows' pointer, as far as the catch can see it.
class _Screen {
  math.Point<int> at = const math.Point(500, 400);
  int warps = 0;

  void mouse(int dx, int dy) => at = math.Point(at.x + dx, at.y + dy);
}

void main() {
  const home = math.Point(800, 600);

  PointerCatch catchOn(_Screen s) => PointerCatch(
        read: () => s.at,
        warp: (p) {
          s.at = p;
          s.warps++;
        },
      )..start(home);

  test('catching puts the pointer home', () {
    final s = _Screen();
    final c = catchOn(s);
    expect(s.at, home);
    expect(c.poll(), Offset.zero);
  });

  test('a long steady move arrives whole: no snap back when the pointer is put back home', () {
    final s = _Screen();
    final c = catchOn(s);
    var sent = Offset.zero;
    for (var i = 0; i < 200; i++) {
      s.mouse(7, -3);
      sent += c.poll();
      expect((s.at.x - home.x).abs(), lessThanOrEqualTo(c.leash));
    }
    expect(sent, const Offset(1400, -600));
    expect(s.warps, greaterThan(50)); // it was put back home all along
  });

  test('events that come late or bunched still add up to the real motion', () {
    final s = _Screen();
    final c = catchOn(s);
    final rnd = math.Random(7);
    var real = Offset.zero, sent = Offset.zero;
    for (var i = 0; i < 2000; i++) {
      // the mouse moves a few times before an event is handled, or not at all
      for (var k = rnd.nextInt(4); k > 0; k--) {
        final dx = rnd.nextInt(41) - 20, dy = rnd.nextInt(41) - 20;
        s.mouse(dx, dy);
        real += Offset(dx.toDouble(), dy.toDouble());
      }
      sent += c.poll();
    }
    expect(sent, real);
  });

  test('the event of the jump back itself adds nothing', () {
    final s = _Screen();
    final c = catchOn(s);
    s.mouse(30, 0);
    expect(c.poll(), const Offset(30, 0)); // ...and back home it goes
    expect(s.at, home);
    expect(c.poll(), Offset.zero); // Windows' event for that jump
    s.mouse(-5, 2);
    expect(c.poll(), const Offset(-5, 2));
  });

  test('let go: nothing more is read', () {
    final s = _Screen();
    final c = catchOn(s)..stop();
    s.mouse(50, 50);
    expect(c.poll(), Offset.zero);
    expect(c.caught, isFalse);
  });
}
