import 'package:flutter_test/flutter_test.dart';
import 'package:my_ecosystem/ui/viewer/cursor.dart';

void main() {
  test('the local pointer moves at once and is sent as an absolute position', () {
    final c = CursorModel()..server(const Offset(0.2, 0.2));
    final sent = c.moveBy(const Offset(0.1, 0.05));
    expect(c.pos.dx, closeTo(0.3, 1e-9));
    expect(c.pos.dy, closeTo(0.25, 1e-9));
    expect(sent, c.pos);
    expect(c.moveBy(const Offset(5, -5)), const Offset(1, 0)); // clamped to the screen
  });

  test('older PC reports never pull the pointer back while ours is in flight', () {
    final c = CursorModel()..server(const Offset(0.2, 0.2));
    c.moveBy(const Offset(0.1, 0));
    c.moveBy(const Offset(0.1, 0));
    c.server(const Offset(0.2, 0.2)); // reports from before our moves landed
    c.server(const Offset(0.3, 0.2)); // (or the network dropped for a while)
    expect(c.pos.dx, closeTo(0.4, 1e-9));
  });

  test('once the PC confirms our position, its own moves are followed', () {
    final c = CursorModel()..server(const Offset(0.2, 0.2));
    c.moveTo(const Offset(0.5, 0.5));
    c.server(const Offset(0.5005, 0.4998)); // our position, pixel-rounded
    c.server(const Offset(0.7, 0.1)); // an app moved the mouse
    expect(c.pos, const Offset(0.7, 0.1));
  });

  test('a position the PC never takes is given up on after a while', () async {
    final c = CursorModel()
      ..rttMs = 0
      ..server(const Offset(0.2, 0.2));
    c.moveTo(const Offset(0.9, 0.9)); // e.g. control is off on the PC
    c.server(const Offset(0.2, 0.2));
    expect(c.pos, const Offset(0.9, 0.9));
    await Future<void>.delayed(const Duration(milliseconds: 1600));
    c.server(const Offset(0.2, 0.2)); // the 1 Hz heartbeat
    expect(c.pos, const Offset(0.2, 0.2));
  });
}
