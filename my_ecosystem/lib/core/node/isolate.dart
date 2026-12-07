import 'dart:async';
import 'dart:isolate';

import 'node.dart';

/// The node runs in its own isolate: TLS, proxying and file I/O never wait
/// for the UI thread (and the UI never stutters because of a transfer).
class NodeHandle {
  NodeHandle._(this._send, this._events, this.initialState);

  final SendPort _send;
  final Stream<NodeEvent> _events;
  final Map<String, dynamic> initialState;
  final Map<int, Completer<dynamic>> _calls = {};
  int _next = 0;

  Stream<NodeEvent> get events => _events;

  static Future<NodeHandle> spawn(NodeConfig cfg) async {
    final rp = ReceivePort();
    final events = StreamController<NodeEvent>.broadcast();
    final ready = Completer<(SendPort, Map<String, dynamic>)>();
    late NodeHandle handle;
    SendPort? send;
    rp.listen((msg) {
      if (msg is! Map) return;
      if (msg['port'] is SendPort) {
        send = msg['port'] as SendPort;
        return;
      }
      if (msg.containsKey('ready')) {
        ready.complete((send!, (msg['ready'] as Map).cast<String, dynamic>()));
        return;
      }
      if (msg.containsKey('fatal')) {
        if (!ready.isCompleted) ready.completeError(Exception(msg['fatal']));
        return;
      }
      if (msg.containsKey('ev')) {
        events.add(NodeEvent(msg['ev'] as String, (msg['d'] as Map).cast<String, dynamic>()));
        return;
      }
      final id = msg['id'] as int?;
      final c = id == null ? null : handle._calls.remove(id);
      if (c == null) return;
      if (msg.containsKey('e')) {
        c.completeError(Exception(msg['e']));
      } else {
        c.complete(msg['r']);
      }
    });
    await Isolate.spawn(_entry, [rp.sendPort, cfg.toJson()], debugName: 'ecosystem-node', errorsAreFatal: false);
    final (port, state) = await ready.future;
    handle = NodeHandle._(port, events.stream, state);
    return handle;
  }

  Future<dynamic> call(String method, [Map<String, dynamic> args = const {}]) {
    final id = _next++;
    final c = Completer<dynamic>();
    _calls[id] = c;
    _send.send({'id': id, 'm': method, 'a': args});
    return c.future;
  }
}

class NodeEvent {
  NodeEvent(this.name, this.data);
  final String name;
  final Map<String, dynamic> data;
}

void _entry(List<dynamic> args) {
  // A stray socket error must never take the whole node down.
  runZonedGuarded(() => _run(args), (e, st) {});
}

Future<void> _run(List<dynamic> args) async {
  final out = args[0] as SendPort;
  final cfg = NodeConfig.fromJson((args[1] as Map).cast<String, dynamic>());
  final rp = ReceivePort();
  out.send({'port': rp.sendPort});
  final node = Node(cfg, (ev, data) => out.send({'ev': ev, 'd': data}));
  try {
    await node.start();
  } catch (e) {
    out.send({'fatal': e.toString()});
    return;
  }
  rp.listen((msg) async {
    if (msg is! Map) return;
    final id = msg['id'];
    try {
      final r = await node.handle(msg['m'] as String, (msg['a'] as Map).cast<String, dynamic>());
      out.send({'id': id, 'r': r});
    } catch (e) {
      out.send({'id': id, 'e': e.toString().replaceFirst('Exception: ', '')});
    }
  });
  out.send({'ready': node.snapshot()});
}
