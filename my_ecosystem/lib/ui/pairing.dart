import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_state.dart';
import '../core/constants.dart';
import '../core/discovery.dart';
import 'components.dart';
import 'home_screen.dart';
import 'theme.dart';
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
  List<String> _mine = []; // this device's addresses, to type on the other one

  @override
  void initState() {
    super.initState();
    lanAddresses().then((v) {
      if (mounted) setState(() => _mine = v);
    });
    // after this frame: a scan tells the app's listeners at once, and they are being built now
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) AppState.instance.scan();
    });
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
    final t = Theme.of(context).textTheme;
    return ListenableBuilder(
      listenable: app,
      builder: (context, _) {
        final nearby = app.nearby;
        final phone = MediaQuery.sizeOf(context).width < 600;
        final pad = phone ? Space.lg : Space.xxl;
        return Scaffold(
          appBar: AppBar(title: const Text('Pair a device')),
          body: Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 780),
              child: ListView(
                padding: EdgeInsets.fromLTRB(pad, Space.sm, pad, 48),
                children: [
                  Text('Pair once, then your devices find each other: Local (same Wi-Fi), Wired (USB) and Remote (internet).',
                      style: t.bodyMedium?.copyWith(color: AppColors.textMuted)),
                  const SizedBox(height: Space.xl),
                  const _Steps(),
                  const SizedBox(height: Space.xl),
                  SectionLabel(
                    'Devices nearby',
                    trailing: const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)),
                  ),
                  if (nearby.isEmpty)
                    const AppCard(
                      child: EmptyState(
                        icon: Icons.radar,
                        tone: Tone.accent,
                        title: 'Looking for devices…',
                        message: 'Open Ecosystem on the other device and keep both on the same Wi-Fi or hotspot — '
                            'or connect the phone to this PC by USB.',
                      ),
                    )
                  else
                    SettingsGroup(children: [for (final n in nearby) NearbyTile(n: n)]),
                  const SizedBox(height: Space.xl),
                  const SectionLabel('Or pair by IP address'),
                  AppCard(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text('The other device’s address is shown in its Settings.', style: t.bodySmall),
                      const SizedBox(height: Space.md),
                      Row(children: [
                        Expanded(
                          child: TextField(
                            controller: _ip,
                            keyboardType: TextInputType.url,
                            decoration: const InputDecoration(
                              hintText: '192.168.1.20',
                              prefixIcon: Icon(Icons.lan_outlined, size: 20),
                            ),
                            onSubmitted: (_) => _manual(),
                          ),
                        ),
                        const SizedBox(width: Space.md),
                        FilledButton(onPressed: _manual, child: const Text('Pair')),
                      ]),
                      if (_mine.isNotEmpty) ...[
                        const SizedBox(height: Space.lg),
                        const Divider(height: 1),
                        const SizedBox(height: Space.md),
                        Row(children: [
                          const Icon(Icons.info_outline_rounded, size: 16, color: AppColors.textFaint),
                          const SizedBox(width: Space.sm),
                          Expanded(
                            child: Text.rich(
                              TextSpan(children: [
                                const TextSpan(text: 'Pairing from the other device instead? Type this one’s address: '),
                                TextSpan(
                                  text: _mine.join(', '),
                                  style: const TextStyle(color: AppColors.text, fontWeight: FontWeight.w600, fontFeatures: tabular),
                                ),
                              ]),
                              style: t.bodySmall,
                            ),
                          ),
                          IconButton(
                            tooltip: 'Copy',
                            visualDensity: VisualDensity.compact,
                            icon: const Icon(Icons.copy_rounded, size: 16),
                            onPressed: () {
                              Clipboard.setData(ClipboardData(text: _mine.first));
                              showToast(context, 'Copied ${_mine.first}');
                            },
                          ),
                        ]),
                      ],
                    ]),
                  ),
                ],
              ),
            ),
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
    final t = Theme.of(context).textTheme;
    const steps = [
      (Icons.devices_outlined, 'Open Ecosystem on both', 'On the phone and on the PC.'),
      (Icons.wifi, 'Same network or cable', 'Same Wi-Fi or hotspot, or the phone on the PC’s USB (debugging on).'),
      (Icons.pin_outlined, 'Compare the code', 'Pick the device below; accept on the other one if both show the same 6 digits.'),
    ];
    Widget step(int i) {
      final (icon, title, body) = steps[i];
      return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Stack(clipBehavior: Clip.none, children: [
          IconTile(icon, size: 40),
          Positioned(
            right: -4,
            top: -4,
            child: Container(
              width: 18,
              height: 18,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: AppColors.accent,
                shape: BoxShape.circle,
                border: Border.all(color: AppColors.surface, width: 2),
              ),
              child: Text('${i + 1}', style: t.labelSmall?.copyWith(color: Colors.white, letterSpacing: 0, fontSize: 9.5)),
            ),
          ),
        ]),
        const SizedBox(width: Space.md),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title, style: t.titleSmall),
            const SizedBox(height: 2),
            Text(body, style: t.bodySmall),
          ]),
        ),
      ]);
    }

    return AppCard(
      child: LayoutBuilder(builder: (context, c) {
        if (c.maxWidth < 620) {
          return Column(children: [
            for (var i = 0; i < steps.length; i++) ...[
              if (i > 0) const SizedBox(height: Space.lg),
              step(i),
            ],
          ]);
        }
        return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          for (var i = 0; i < steps.length; i++) ...[
            if (i > 0) const SizedBox(width: Space.lg),
            Expanded(child: step(i)),
          ],
        ]);
      }),
    );
  }
}

/// The 6-digit code both devices show, large and easy to compare.
class PairCode extends StatelessWidget {
  const PairCode(this.code, {super.key});
  final String code;

  @override
  Widget build(BuildContext context) {
    final digits = code.replaceAll(' ', '');
    final style = Theme.of(context).textTheme.headlineMedium?.copyWith(
          fontSize: 30,
          fontWeight: FontWeight.w700,
          fontFeatures: tabular,
          color: AppColors.text,
          letterSpacing: 0,
        );
    return Row(mainAxisSize: MainAxisSize.min, children: [
      for (var i = 0; i < digits.length; i++) ...[
        if (i > 0) SizedBox(width: i == digits.length ~/ 2 ? 14 : 6),
        Container(
          width: 38,
          height: 50,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: AppColors.field,
            borderRadius: BorderRadius.circular(Radii.sm),
            border: Border.all(color: AppColors.borderStrong),
          ),
          child: Text(digits[i], style: style),
        ),
      ],
    ]);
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
        icon: const Center(child: IconTile(Icons.link_off, tone: Tone.danger, size: 48)),
        title: const Text('Pairing failed'),
        content: SizedBox(
          width: 360,
          child: Text(
            result.contains('Connection refused') || result.contains('timed out') || result.contains('SocketException')
                ? 'Could not reach $name. Is Ecosystem open there, and on the same network?'
                : result,
            textAlign: TextAlign.center,
          ),
        ),
        actions: [FilledButton(onPressed: () => Navigator.pop(ctx), child: const Text('OK'))],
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
    final t = Theme.of(context).textTheme;
    return AlertDialog(
      // (centred: a dialog stretches its icon across its width)
      icon: const Center(child: IconTile(Icons.add_link, size: 48)),
      title: Text('Pairing with $_peerName', textAlign: TextAlign.center),
      content: SizedBox(
        width: 380,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          if (_code == null) ...[
            const SizedBox(height: Space.sm),
            const SizedBox(width: 28, height: 28, child: CircularProgressIndicator(strokeWidth: 2.5)),
            const SizedBox(height: Space.lg),
            const Text('Connecting…'),
          ] else ...[
            const Text('Check that the other device shows the same code, then accept there.', textAlign: TextAlign.center),
            const SizedBox(height: Space.xl),
            PairCode(_code!),
            const SizedBox(height: Space.xl),
            Row(mainAxisSize: MainAxisSize.min, children: [
              const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2)),
              const SizedBox(width: 10),
              Text('Waiting for approval…', style: t.bodySmall),
            ]),
          ],
        ]),
      ),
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
  final accept = await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _PairRequestDialog(r),
  );
  if (accept != null) {
    await app.answerPair(req, accept);
  } else if (context.mounted) {
    showToast(context, '${r['name']} stopped pairing'); // (null: the request was withdrawn)
  }
}

class _PairRequestDialog extends StatefulWidget {
  const _PairRequestDialog(this.r);
  final Map<String, dynamic> r;

  @override
  State<_PairRequestDialog> createState() => _PairRequestDialogState();
}

class _PairRequestDialogState extends State<_PairRequestDialog> {
  StreamSubscription<Map<String, dynamic>>? _sub;

  @override
  void initState() {
    super.initState();
    // the other device gave up (cancelled, timed out): nothing left to answer
    _sub = AppState.instance.pairEvents.listen((e) {
      if (e['type'] != 'request_closed' || e['req'] != widget.r['req'] || !mounted) return;
      // only while this dialog is on top: one already closing must not take the page below with it
      if (ModalRoute.of(context)?.isCurrent == true) Navigator.pop(context);
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final r = widget.r;
    // Back declines, so the other device hears at once instead of waiting until it times out.
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) Navigator.pop(context, false);
      },
      child: _dialog(context, r),
    );
  }

  Widget _dialog(BuildContext context, Map<String, dynamic> r) {
    return AlertDialog(
      icon: Center(child: IconTile(platformIcon(r['platform'] as String? ?? ''), size: 48)),
      title: Text('Pair with ${r['name']}?', textAlign: TextAlign.center),
      content: SizedBox(
        width: 380,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Text('${r['name']} wants to pair with this device. Accept only if it shows the same code:',
              textAlign: TextAlign.center),
          const SizedBox(height: Space.xl),
          PairCode(r['code'] as String),
          const SizedBox(height: Space.xl),
          const Callout(
            icon: Icons.shield_outlined,
            tone: Tone.warning,
            title: 'Paired devices can see and control this device and open its files.',
          ),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Decline')),
        FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Pair')),
      ],
    );
  }
}
