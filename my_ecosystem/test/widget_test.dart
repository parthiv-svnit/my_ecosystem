import 'dart:typed_data';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ecosystem/ui/viewer/channels.dart';
import 'package:my_ecosystem/ui/viewer/keyboard.dart';
import 'package:my_ecosystem/ui/viewer/touch_controller.dart';
import 'package:flutter/material.dart';

class _Rec implements TouchActions {
  final log = <String>[];
  double mx = 0, my = 0, sx = 0, sy = 0, zoomF = 1;

  @override
  void move(double dx, double dy) {
    mx += dx;
    my += dy;
    if (log.isEmpty || log.last != 'move') log.add('move');
  }

  @override
  void moveTo(Offset local) => log.add('moveTo');
  @override
  void click(String button) => log.add('click:$button');
  @override
  void button(String button, bool down) => log.add('${down ? 'down' : 'up'}:$button');
  @override
  void scroll(double dx, double dy) {
    sx += dx;
    sy += dy;
    if (log.isEmpty || log.last != 'scroll') log.add('scroll');
  }

  @override
  void zoom(double factor, Offset focal) {
    zoomF *= factor;
    if (log.isEmpty || log.last != 'zoom') log.add('zoom');
  }

  @override
  void panView(Offset delta) {}
  @override
  void feedback() {}

  @override
  void touch(String action, Offset local) => log.add('touch:$action');
}

Duration ms(int v) => Duration(milliseconds: v);

void main() {
  group('TouchController (trackpad)', () {
    test('tap clicks immediately on lift', () {
      final r = _Rec();
      final t = TouchController(r);
      t.down(1, const Offset(100, 100), ms(0));
      t.up(1, const Offset(101, 100), ms(90));
      expect(r.log, ['click:left']);
      t.dispose();
    });

    test('drag moves the cursor without clicking, travel is preserved', () {
      final r = _Rec();
      final t = TouchController(r);
      t.down(1, const Offset(100, 100), ms(0));
      for (var i = 1; i <= 10; i++) {
        t.move(1, Offset(100.0 + i * 5, 100), ms(i * 8));
      }
      t.up(1, const Offset(150, 100), ms(100));
      expect(r.log, ['move']);
      expect(r.mx, closeTo(50, 0.001));
      t.dispose();
    });

    test('two-finger tap is a right click, three-finger tap a middle click', () {
      final r = _Rec();
      final t = TouchController(r);
      t.down(1, const Offset(100, 100), ms(0));
      t.down(2, const Offset(200, 100), ms(10));
      t.up(1, const Offset(100, 100), ms(80));
      t.up(2, const Offset(200, 100), ms(90));
      t.down(1, const Offset(100, 100), ms(1000));
      t.down(2, const Offset(150, 100), ms(1005));
      t.down(3, const Offset(200, 100), ms(1010));
      t.up(1, const Offset(100, 100), ms(1080));
      t.up(2, const Offset(150, 100), ms(1085));
      t.up(3, const Offset(200, 100), ms(1090));
      expect(r.log, ['click:right', 'click:middle']);
      t.dispose();
    });

    test('two-finger drag scrolls, pinch zooms', () {
      final r = _Rec();
      final t = TouchController(r);
      t.down(1, const Offset(100, 100), ms(0));
      t.down(2, const Offset(200, 100), ms(5));
      for (var i = 1; i <= 10; i++) {
        t.move(1, Offset(100, 100.0 + i * 6), ms(i * 8));
        t.move(2, Offset(200, 100.0 + i * 6), ms(i * 8 + 1));
      }
      t.up(1, const Offset(100, 160), ms(200));
      t.up(2, const Offset(200, 160), ms(201));
      expect(r.log, ['scroll']);
      expect(r.sy, closeTo(60, 0.001));

      final z = _Rec();
      final t2 = TouchController(z);
      t2.down(1, const Offset(100, 100), ms(0));
      t2.down(2, const Offset(200, 100), ms(5));
      for (var i = 1; i <= 10; i++) {
        t2.move(1, Offset(100.0 - i * 5, 100), ms(i * 8));
        t2.move(2, Offset(200.0 + i * 5, 100), ms(i * 8 + 1));
      }
      t2.up(1, Offset.zero, ms(200));
      t2.up(2, Offset.zero, ms(201));
      expect(z.log, ['zoom']);
      expect(z.zoomF, greaterThan(1.5));
      t.dispose();
      t2.dispose();
    });

    test('long-press then drag holds the left button', () {
      fakeAsync((async) {
        final r = _Rec();
        final t = TouchController(r);
        t.down(1, const Offset(100, 100), ms(0));
        async.elapse(ms(500));
        t.move(1, const Offset(140, 100), ms(520));
        t.up(1, const Offset(140, 100), ms(600));
        expect(r.log, ['down:left', 'move', 'up:left']);
        t.dispose();
      });
    });
  });

  group('TouchController (direct)', () {
    test('tap moves there and clicks; long-press right-clicks', () {
      fakeAsync((async) {
        final r = _Rec();
        final t = TouchController(r)..mode = TouchMode.direct;
        t.down(1, const Offset(10, 10), ms(0));
        t.up(1, const Offset(10, 10), ms(50));
        t.down(1, const Offset(10, 10), ms(1000));
        async.elapse(ms(500));
        t.up(1, const Offset(10, 10), ms(1600));
        expect(r.log, ['moveTo', 'click:left', 'moveTo', 'click:right']);
        t.dispose();
      });
    });
  });

  test('direct mode on a phone host passes one finger through as a real touch', () {
    final r = _Rec();
    final t = TouchController(r)
      ..mode = TouchMode.direct
      ..passthrough = true;
    t.down(1, const Offset(10, 10), ms(0));
    t.move(1, const Offset(30, 10), ms(20));
    t.up(1, const Offset(30, 10), ms(40));
    expect(r.log, ['touch:down', 'touch:move', 'touch:up']);
    t.dispose();
  });

  testWidgets('PC keyboard: tap-latched Shift applies to one key; held keys send down/up', (tester) async {
    final keys = <String>[];
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.bottomCenter,
          child: SizedBox(width: 900, child: PcKeyboard(onKey: (k, d) => keys.add('${d ? '+' : '-'}$k'), haptics: false)),
        ),
      ),
    ));
    await tester.tap(find.text('Shift').first);
    await tester.pump();
    await tester.tap(find.text('A'));
    await tester.pump();
    await tester.tap(find.text('a'));
    await tester.pump();
    expect(keys, ['+shift', '+a', '-a', '-shift', '+a', '-a']);
    // Hold Ctrl while tapping C (multi-touch): Ctrl is released when lifted.
    keys.clear();
    final ctrl = await tester.startGesture(tester.getCenter(find.text('Ctrl').first));
    await tester.tap(find.text('c'));
    await ctrl.up();
    await tester.pump();
    expect(keys, ['+ctrl', '+c', '-c', '-ctrl']);
  });

  test('PacketParser handles split and merged packets', () {
    final got = <(int, List<int>)>[];
    final p = PacketParser((t, payload) => got.add((t, payload.toList())));
    Uint8List pkt(int type, List<int> body) {
      final b = BytesBuilder()
        ..addByte(type)
        ..add((ByteData(4)..setUint32(0, body.length)).buffer.asUint8List())
        ..add(body);
      return b.toBytes();
    }

    final stream = BytesBuilder()
      ..add(pkt(3, [1, 2, 3, 4, 5, 6, 7, 8]))
      ..add(pkt(4, List.filled(300000, 7)))
      ..add(pkt(6, []));
    final all = stream.toBytes();
    // Feed in awkward chunk sizes.
    for (var i = 0; i < all.length; i += 7777) {
      p.add(Uint8List.sublistView(all, i, (i + 7777).clamp(0, all.length)));
    }
    expect(got.map((e) => e.$1), [3, 4, 6]);
    expect(got[0].$2, [1, 2, 3, 4, 5, 6, 7, 8]);
    expect(got[1].$2.length, 300000);
    expect(got[2].$2, isEmpty);
  });
}
