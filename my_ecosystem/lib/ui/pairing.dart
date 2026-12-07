import 'dart:async';

import 'package:flutter/material.dart';

import '../app_state.dart';
import '../core/constants.dart';
import 'home_screen.dart';
import 'widgets.dart';

/// Pair a new device: pick it from the list (same Wi-Fi / USB) or type its IP.
class AddDeviceScreen extends StatefulWidget {
  const AddDeviceScreen({super.key});

  @override
  State<AddDeviceScreen> createState() => _AddDeviceScreenState();
}

class _AddDeviceScreenState extends State<AddDeviceScreen> {
  final _ip = TextEditingController();
  Timer? _scan;

  @override
  void initState() {
    super.initState();
    AppState.instance.scan();
    _scan = Timer.periodic(const Duration(seconds: 3), (_) => AppState.instance.scan());
  }

  @override
  void dispose() {
    _scan?.cancel();
    _ip.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final app = AppState.instance;
    return ListenableBuilder(
      listenable: app,
      builder: (context, _) {
        final nearby = app.nearby;
        return Scaffold(
          appBar: AppBar(title: const Text('Pair a new device')),
          body: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              const _Steps(),
              const SizedBox(height: 18),
              Row(children: [
                Text('Devices found', style: Theme.of(context).textTheme.titleMedium),
                const SizedBox(width: 10),
                const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)),
              ]),
              const SizedBox(height: 8),
              if (nearby.isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 12),
                  child: Text('Searching… Make sure Ecosystem is open on the other device.',
                      style: TextStyle(color: Colors.white60)),
                ),
              for (final n in nearby) NearbyTile(n: n),
              const SizedBox(height: 20),
              Text('Or enter its IP address', style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 4),
              const Text('Shown in Ecosystem → Settings on the other device.', style: TextStyle(color: Colors.white60)),
              const SizedBox(height: 10),
              Row(children: [
                Expanded(
                  child: TextField(
                    controller: _ip,
                    keyboardType: TextInputType.url,
                    decoration: const InputDecoration(
                      hintText: '192.168.1.20',
                      border: OutlineInputBorder(),
                      prefixIcon: Icon(Icons.lan_outlined),
                    ),
                    onSubmitted: (_) => _manual(),
                  ),
                ),
                const SizedBox(width: 10),
                FilledButton(onPressed: _manual, child: const Text('Pair')),
              ]),
            ],
          ),
        );
      },
    );
  }

  void _manual() {
    var host = _ip.text.trim();
    if (host.isEmpty) return;
    var port = Eco.tcpPort;
    final m = RegExp(r'^(.+):(\d+)$').firstMatch(host);
    if (m != null && !host.contains('::')) {
      host = m.group(1)!;
      port = int.parse(m.group(2)!);
    }
    startPairing(context, host, port, host);
  }
}

class _Steps extends StatelessWidget {
  const _Steps();

  @override
  Widget build(BuildContext context) {
    Widget step(String n, String t) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 5),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            CircleAvatar(radius: 11, backgroundColor: const Color(0xFF312E81), child: Text(n, style: const TextStyle(fontSize: 12))),
            const SizedBox(width: 10),
            Expanded(child: Text(t)),
          ]),
        );
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          step('1', 'Open Ecosystem on the other device (phone or PC).'),
          step('2', 'Connect both to the same Wi-Fi / hotspot, or plug the phone into the PC with USB debugging on.'),
          step('3', 'Tap the device below. Check that both screens show the same 6-digit code and accept on the other device.'),
          step('4', 'Done — from now on they connect automatically: Wired, Wireless or Remote over the internet.'),
        ]),
      ),
    );
  }
}

/// Runs the pairing flow with a dialog that shows the verification code.
Future<void> startPairing(BuildContext context, String host, int port, String name) async {
  final app = AppState.instance;
  final done = Completer<String?>(); // error message or null
  unawaited(app.pair(host, port).then((_) => done.complete(null), onError: (Object e) {
    done.complete(e.toString().replaceFirst('Exception: ', ''));
  }));
  final result = await showDialog<String?>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) => _PairingDialog(name: name, done: done.future),
  );
  if (!context.mounted) return;
  if (result == null) {
    showToast(context, 'Paired with $name');
  } else if (result != 'cancelled') {
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Pairing failed'),
        content: Text(result.contains('Connection refused') || result.contains('timed out') || result.contains('SocketException')
            ? 'Could not reach $name. Is Ecosystem open there and on the same network?'
            : result),
        actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('OK'))],
      ),
    );
  }
}

class _PairingDialog extends StatefulWidget {
  const _PairingDialog({required this.name, required this.done});
  final String name;
  final Future<String?> done;

  @override
  State<_PairingDialog> createState() => _PairingDialogState();
}

class _PairingDialogState extends State<_PairingDialog> {
  String? _code;
  String _peerName = '';
  StreamSubscription<Map<String, dynamic>>? _sub;

  @override
  void initState() {
    super.initState();
    _peerName = widget.name;
    _sub = AppState.instance.pairEvents.listen((e) {
      if (e['type'] == 'code') {
        setState(() {
          _code = e['code'] as String;
          _peerName = e['name'] as String? ?? widget.name;
        });
      }
    });
    widget.done.then((err) {
      if (mounted) Navigator.pop(context, err);
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text('Pairing with $_peerName'),
      content: Column(mainAxisSize: MainAxisSize.min, children: [
        if (_code == null) ...[
          const SizedBox(height: 8),
          const CircularProgressIndicator(),
          const SizedBox(height: 16),
          const Text('Connecting…'),
        ] else ...[
          const Text('Make sure the other device shows the same code, then accept there:'),
          const SizedBox(height: 18),
          Text(_code!,
              style: const TextStyle(fontSize: 40, fontWeight: FontWeight.w700, letterSpacing: 4, color: accent)),
          const SizedBox(height: 18),
          const Row(mainAxisSize: MainAxisSize.min, children: [
            SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)),
            SizedBox(width: 10),
            Text('Waiting for approval…', style: TextStyle(color: Colors.white60)),
          ]),
        ],
      ]),
      actions: [
        TextButton(
          onPressed: () {
            AppState.instance.cancelPair();
            Navigator.pop(context, 'cancelled');
          },
          child: const Text('Cancel'),
        ),
      ],
    );
  }
}

/// Shown on the device that receives a pairing request.
Future<void> showPairRequest(BuildContext context, Map<String, dynamic> r) async {
  final app = AppState.instance;
  final req = r['req'] as String;
  StreamSubscription<Map<String, dynamic>>? sub;
  final accept = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (ctx) {
      sub = app.pairEvents.listen((e) {
        if (e['type'] == 'request_closed' && e['req'] == req && ctx.mounted) {
          Navigator.maybePop(ctx);
        }
      });
      return AlertDialog(
        icon: Icon(platformIcon(r['platform'] as String? ?? ''), size: 36),
        title: Text('Pair with ${r['name']}?'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          Text('${r['name']} wants to pair with this device. Accept only if it shows the same code:',
              textAlign: TextAlign.center),
          const SizedBox(height: 18),
          Text(r['code'] as String,
              style: const TextStyle(fontSize: 40, fontWeight: FontWeight.w700, letterSpacing: 4, color: accent)),
          const SizedBox(height: 12),
          const Text('Paired devices can see and control this device and access its files.',
              textAlign: TextAlign.center, style: TextStyle(color: Colors.white60, fontSize: 12.5)),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Decline')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Pair')),
        ],
      );
    },
  );
  await sub?.cancel();
  if (accept != null) await app.answerPair(req, accept);
}
