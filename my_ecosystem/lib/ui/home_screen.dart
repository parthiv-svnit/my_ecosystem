import 'dart:io';
import 'dart:math' as math;

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../app_state.dart';
import '../core/constants.dart';
import '../platform/android_bridge.dart';
import 'files_screen.dart';
import 'pairing.dart';
import 'settings_screen.dart';
import 'transfers_screen.dart';
import 'viewer/desktop_viewer.dart';
import 'viewer/remote_screen.dart';
import 'widgets.dart';

/// Start: Local or Remote. Local then asks Wired or Wireless; then the devices.
class HomeScreen extends StatelessWidget {
  const HomeScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final app = AppState.instance;
    return ListenableBuilder(
      listenable: app,
      builder: (context, _) => Scaffold(
        appBar: _appBar(context, title: const _Brand()),
        body: _Centered(
          children: [
            const _ThisDevice(),
            const SizedBox(height: 28),
            Text('How do you want to connect?', style: Theme.of(context).textTheme.headlineSmall),
            const SizedBox(height: 6),
            const Text('Pick one: Local and Remote work separately.', style: TextStyle(color: Colors.white54)),
            const SizedBox(height: 20),
            _ChoiceCard(
              icon: Icons.wifi_tethering,
              title: 'Local',
              subtitle: 'Same Wi-Fi / hotspot, or a USB cable. Fastest, lowest latency.',
              hint: _localHint(app),
              last: app.ui.mode == 'local',
              onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const LocalChoiceScreen())),
            ),
            const SizedBox(height: 14),
            _ChoiceCard(
              icon: Icons.public,
              title: 'Remote',
              subtitle: 'Over the internet, from anywhere. Both devices just need internet.',
              hint: _remoteHint(app),
              hintOk: app.ui.remote.enabled,
              last: app.ui.mode == 'remote',
              onTap: () {
                app.chooseMode('remote');
                Navigator.push(context, MaterialPageRoute(builder: (_) => const DevicesScreen()));
              },
            ),
            const SizedBox(height: 28),
            Center(
              child: TextButton.icon(
                icon: const Icon(Icons.add_link),
                label: const Text('Pair a new device'),
                onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const AddDeviceScreen())),
              ),
            ),
          ],
        ),
      ),
    );
  }

  static String _localHint(AppState app) {
    final usb = app.peers.where((p) => app.isWired(p.id)).length;
    final wifi = app.peers.where((p) => app.isWireless(p.id)).length;
    final parts = [if (usb > 0) '$usb on USB', if (wifi > 0) '$wifi on this network'];
    return parts.isEmpty ? '' : parts.join(' · ');
  }

  static String _remoteHint(AppState app) {
    if (!app.ui.remote.enabled) return 'Turned off in Settings';
    final online = app.peers.where((p) => app.isRemoteOnline(p.id)).length;
    return online > 0 ? '$online online' : '';
  }
}

/// Local: Wired or Wireless.
class LocalChoiceScreen extends StatelessWidget {
  const LocalChoiceScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final app = AppState.instance;
    return ListenableBuilder(
      listenable: app,
      builder: (context, _) {
        final usb = app.peers.where((p) => app.isWired(p.id)).map((p) => p.name).toList();
        final wifi = app.peers.where((p) => app.isWireless(p.id)).map((p) => p.name).toList();
        final String wiredHint;
        if (app.platform == 'windows' && app.state['adb'] != true) {
          wiredHint = 'Needs Android platform-tools (adb) on this PC';
        } else {
          wiredHint = usb.isEmpty ? 'Nothing plugged in right now' : 'Connected: ${usb.join(', ')}';
        }
        return Scaffold(
          appBar: _appBar(context, title: const Text('Local')),
          body: _Centered(children: [
            Text('Wired or wireless?', style: Theme.of(context).textTheme.headlineSmall),
            const SizedBox(height: 20),
            _ChoiceCard(
              icon: Icons.usb,
              title: 'Wired (USB)',
              subtitle: app.platform == 'windows'
                  ? 'Phone on this PC’s cable (USB debugging on). Lowest latency, and it sets up direct access: no screen-share prompts, works with the phone’s screen off.'
                  : 'This phone on a PC’s cable (USB debugging on). Lowest latency.',
              hint: wiredHint,
              hintOk: usb.isNotEmpty,
              last: app.ui.mode == 'local' && app.ui.localKind == 'wired',
              onTap: () {
                app.chooseMode('local', localKind: 'wired');
                Navigator.push(context, MaterialPageRoute(builder: (_) => const DevicesScreen()));
              },
            ),
            const SizedBox(height: 14),
            _ChoiceCard(
              icon: Icons.wifi,
              title: 'Wireless (Wi-Fi / hotspot)',
              subtitle: 'Devices on the same Wi-Fi or hotspot. 5 GHz is best.',
              hint: wifi.isEmpty ? 'Searching…' : 'Found: ${wifi.join(', ')}',
              hintOk: wifi.isNotEmpty,
              last: app.ui.mode == 'local' && app.ui.localKind == 'wireless',
              onTap: () {
                app.chooseMode('local', localKind: 'wireless');
                Navigator.push(context, MaterialPageRoute(builder: (_) => const DevicesScreen()));
              },
            ),
          ]),
        );
      },
    );
  }
}

PreferredSizeWidget _appBar(BuildContext context, {required Widget title, List<Widget> extra = const []}) {
  final app = AppState.instance;
  final running = app.transfers.values.where((t) => t['state'] == 'running').length;
  return AppBar(
    titleSpacing: Navigator.canPop(context) ? 0 : 16,
    title: title,
    actions: [
      ...extra,
      IconButton(
        tooltip: 'Transfers',
        icon: Badge(isLabelVisible: running > 0, label: Text('$running'), child: const Icon(Icons.swap_vert)),
        onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const TransfersScreen())),
      ),
      IconButton(
        tooltip: 'Settings',
        icon: const Icon(Icons.settings_outlined),
        onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const SettingsScreen())),
      ),
      const SizedBox(width: 4),
    ],
  );
}

class _Brand extends StatelessWidget {
  const _Brand();

  @override
  Widget build(BuildContext context) => const Row(children: [
        Icon(Icons.hub_outlined, color: accent),
        SizedBox(width: 10),
        Text('Ecosystem', style: TextStyle(fontWeight: FontWeight.w600)),
      ]);
}

class _Centered extends StatelessWidget {
  const _Centered({required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 620),
          child: ListView(
            padding: const EdgeInsets.fromLTRB(18, 12, 18, 32),
            children: children,
          ),
        ),
      );
}

class _ChoiceCard extends StatelessWidget {
  const _ChoiceCard({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.hint = '',
    this.hintOk = true,
    this.last = false,
  });
  final bool hintOk;
  final IconData icon;
  final String title;
  final String subtitle;
  final String hint;
  final bool last;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Card(
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(18),
          side: BorderSide(color: last ? accent.withValues(alpha: 0.6) : Colors.transparent),
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(18),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.all(20),
            child: Row(children: [
              Container(
                width: 56,
                height: 56,
                decoration: BoxDecoration(color: const Color(0xFF262840), borderRadius: BorderRadius.circular(16)),
                child: Icon(icon, size: 30, color: accent),
              ),
              const SizedBox(width: 18),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Row(children: [
                    Text(title, style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w600)),
                    if (last) ...[
                      const SizedBox(width: 8),
                      const Text('last used', style: TextStyle(color: accent, fontSize: 12)),
                    ],
                  ]),
                  const SizedBox(height: 4),
                  Text(subtitle, style: const TextStyle(color: Colors.white60, fontSize: 13.5)),
                  if (hint.isNotEmpty) ...[
                    const SizedBox(height: 6),
                    Text(hint, style: TextStyle(color: hintOk ? Colors.greenAccent : Colors.white38, fontSize: 12.5)),
                  ],
                ]),
              ),
              const Icon(Icons.chevron_right, color: Colors.white38),
            ]),
          ),
        ),
      );
}

// =========================================================== devices ==

/// Paired devices on the chosen route: multi-select, drop box, screens, files.
class DevicesScreen extends StatefulWidget {
  const DevicesScreen({super.key});

  @override
  State<DevicesScreen> createState() => _DevicesScreenState();
}

class _DevicesScreenState extends State<DevicesScreen> {
  AppState get app => AppState.instance;

  @override
  void initState() {
    super.initState();
    app.refresh();
  }

  String get _title => switch (app.selectedRoute) {
        NetRoute.wired => 'Local · Wired',
        NetRoute.wireless => 'Local · Wireless',
        NetRoute.remote => 'Remote',
      };

  List<PeerView> get _targets {
    final sel = app.peers.where((p) => app.selected.contains(p.id)).toList();
    if (sel.isNotEmpty) return sel;
    return app.peers.where((p) => app.available(p.id)).toList();
  }

  Future<void> _sendTo(List<String> paths) async {
    final targets = _targets;
    if (paths.isEmpty) return;
    if (targets.isEmpty) {
      showToast(context, 'No device is reachable here. Tick a device or pick another mode.');
      return;
    }
    final n = await app.sendToMany(targets.map((p) => p.id), paths);
    if (mounted && n > 0) {
      showToast(context, 'Sending ${paths.length} item(s) to ${targets.map((p) => p.name).join(', ')}…');
    }
  }

  Future<void> _pick() async {
    final res = await FilePicker.pickFiles();
    final paths = res.map((f) => f.path).whereType<String>().toList();
    await _sendTo(paths);
  }

  void _openScreens() {
    final sel = app.peers.where((p) => app.selected.contains(p.id)).toList();
    if (sel.isEmpty) return;
    Navigator.push(context, MaterialPageRoute(builder: (_) => DesktopViewerScreen(peers: sel)));
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: app,
      builder: (context, _) {
        final peers = app.peers;
        final wide = MediaQuery.of(context).size.width > 760;
        final sel = app.selected.length;
        return Scaffold(
          appBar: _appBar(context, title: Text(_title), extra: [
            IconButton(
              tooltip: 'Check devices again',
              icon: app.refreshing
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.refresh),
              onPressed: app.refresh,
            ),
          ]),
          bottomNavigationBar: sel == 0
              ? null
              : _SelectionBar(
                  count: sel,
                  onSend: _pick,
                  onScreens: Platform.isWindows ? _openScreens : null,
                  onClear: () {
                    app.selected.clear();
                    setState(() {});
                  },
                ),
          body: RefreshIndicator(
            onRefresh: app.refresh,
            child: ListView(
              padding: EdgeInsets.symmetric(horizontal: wide ? 32 : 16, vertical: 8),
              children: [
                const _ModeHint(),
                if (app.sessions.isNotEmpty) ...[const SizedBox(height: 10), const _SessionsBanner()],
                if (Platform.isAndroid) const _AndroidSetupCard(),
                const SizedBox(height: 12),
                _DropBox(
                  targets: _targets.map((p) => p.name).toList(),
                  selected: sel > 0,
                  onFiles: _sendTo,
                  onPick: _pick,
                ),
                const SizedBox(height: 18),
                Row(children: [
                  Text('My devices', style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600)),
                  const SizedBox(width: 8),
                  Text('${peers.length}', style: const TextStyle(color: Colors.white38)),
                  const Spacer(),
                  if (peers.length > 1)
                    TextButton(
                      onPressed: () {
                        if (app.selected.length == peers.length) {
                          app.selected.clear();
                        } else {
                          app.selected.addAll(peers.map((p) => p.id));
                        }
                        setState(() {});
                      },
                      child: Text(app.selected.length == peers.length ? 'Select none' : 'Select all'),
                    ),
                ]),
                const SizedBox(height: 6),
                if (peers.isEmpty)
                  const _EmptyDevices()
                else
                  LayoutBuilder(builder: (context, c) {
                    final cols = math.max(1, (c.maxWidth / 360).floor());
                    final w = (c.maxWidth - (cols - 1) * 12) / cols;
                    final sorted = [...peers]..sort((a, b) {
                        final ra = app.available(a.id) ? 0 : 1, rb = app.available(b.id) ? 0 : 1;
                        return ra != rb ? ra - rb : a.name.toLowerCase().compareTo(b.name.toLowerCase());
                      });
                    return Wrap(spacing: 12, runSpacing: 12, children: [
                      for (final p in sorted) SizedBox(width: w, child: DeviceCard(peer: p)),
                    ]);
                  }),
                if (app.ui.mode == 'local' && app.nearby.isNotEmpty) ...[
                  const SizedBox(height: 22),
                  Text('Nearby — not paired yet', style: Theme.of(context).textTheme.titleMedium),
                  const SizedBox(height: 8),
                  for (final n in app.nearby) NearbyTile(n: n),
                ],
                const SizedBox(height: 18),
                Center(
                  child: OutlinedButton.icon(
                    icon: const Icon(Icons.add_link),
                    label: const Text('Pair a new device'),
                    onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const AddDeviceScreen())),
                  ),
                ),
                const SizedBox(height: 40),
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Drag files here (desktop) or tap to pick (anywhere): sends to the ticked devices.
class _DropBox extends StatefulWidget {
  const _DropBox({required this.targets, required this.selected, required this.onFiles, required this.onPick});
  final List<String> targets;
  final bool selected;
  final Future<void> Function(List<String>) onFiles;
  final Future<void> Function() onPick;

  @override
  State<_DropBox> createState() => _DropBoxState();
}

class _DropBoxState extends State<_DropBox> {
  bool _over = false;

  @override
  Widget build(BuildContext context) {
    final to = widget.targets.isEmpty
        ? 'no reachable device'
        : widget.targets.length <= 3
            ? widget.targets.join(', ')
            : '${widget.targets.length} devices';
    final box = InkWell(
      borderRadius: BorderRadius.circular(18),
      onTap: widget.onPick,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 150),
        padding: const EdgeInsets.symmetric(vertical: 18, horizontal: 18),
        decoration: BoxDecoration(
          color: _over ? const Color(0x334F46E5) : const Color(0xFF15161D),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: _over ? accent : const Color(0xFF34364A), width: 1.6),
        ),
        child: Column(children: [
          Icon(_over ? Icons.file_download_done : Icons.upload_file, size: 30, color: accent),
          const SizedBox(height: 8),
          Text(
            Platform.isAndroid ? 'Tap to choose files to send' : 'Drop files or folders here — or click to choose',
            style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w500),
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 4),
          Text(
            '${widget.selected ? 'To the ticked devices' : 'To every reachable device'}: $to',
            style: TextStyle(color: widget.targets.isEmpty ? Colors.amber : Colors.white54, fontSize: 12.5),
            textAlign: TextAlign.center,
          ),
        ]),
      ),
    );
    return DropTarget(
      onDragEntered: (_) => setState(() => _over = true),
      onDragExited: (_) => setState(() => _over = false),
      onDragDone: (d) {
        setState(() => _over = false);
        widget.onFiles(d.files.map((f) => f.path).toList());
      },
      child: box,
    );
  }
}

class _SelectionBar extends StatelessWidget {
  const _SelectionBar({required this.count, required this.onSend, required this.onClear, this.onScreens});
  final int count;
  final VoidCallback onSend;
  final VoidCallback onClear;
  final VoidCallback? onScreens;

  @override
  Widget build(BuildContext context) => SafeArea(
        child: Container(
          margin: const EdgeInsets.fromLTRB(12, 0, 12, 10),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
          decoration: BoxDecoration(color: const Color(0xFF23253A), borderRadius: BorderRadius.circular(16)),
          child: Row(children: [
            Text('$count selected', style: const TextStyle(fontWeight: FontWeight.w600)),
            const Spacer(),
            if (onScreens != null) ...[
              FilledButton.tonalIcon(onPressed: onScreens, icon: const Icon(Icons.grid_view, size: 18), label: const Text('Open screens')),
              const SizedBox(width: 8),
            ],
            FilledButton.icon(onPressed: onSend, icon: const Icon(Icons.send, size: 18), label: const Text('Send files')),
            IconButton(tooltip: 'Clear selection', onPressed: onClear, icon: const Icon(Icons.close)),
          ]),
        ),
      );
}

class _ThisDevice extends StatelessWidget {
  const _ThisDevice();

  @override
  Widget build(BuildContext context) {
    final app = AppState.instance;
    final ns = app.nodeSettings;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(color: const Color(0xFF181A21), borderRadius: BorderRadius.circular(14)),
      child: Row(children: [
        Icon(platformIcon(app.platform), color: Colors.white54),
        const SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('This device: ${app.myName}', style: const TextStyle(fontWeight: FontWeight.w500)),
            Text(
              [
                if (ns['allowControl'] == true) 'Can be controlled' else 'Control off',
                if (ns['allowBrowse'] == true) 'Files shared' else 'Files private',
                if (app.ui.remote.enabled) 'Remote ${app.remote?.status ?? 'off'}' else 'Remote off',
                if (Platform.isAndroid && app.hostStatus['direct'] == true) 'Direct access on',
              ].join(' · '),
              style: const TextStyle(color: Colors.white54, fontSize: 12.5),
            ),
          ]),
        ),
      ]),
    );
  }
}

class _ModeHint extends StatelessWidget {
  const _ModeHint();

  @override
  Widget build(BuildContext context) {
    final app = AppState.instance;
    final String text;
    IconData icon = Icons.info_outline;
    Color color = Colors.white60;
    if (app.ui.mode == 'remote') {
      final r = app.remote;
      if (!app.ui.remote.enabled) {
        text = 'Remote is off. Turn it on in Settings → Remote.';
        color = Colors.orangeAccent;
      } else if (r == null || r.brokersUp == 0) {
        text = 'Connecting to the internet relay… (needs internet on both devices)';
      } else {
        text = 'Online. Paired devices that are on and have internet show up here — anywhere in the world.';
        icon = Icons.cloud_done_outlined;
        color = Colors.greenAccent;
      }
    } else if (app.ui.localKind == 'wired') {
      if (app.platform == 'windows') {
        text = app.state['adb'] == true
            ? 'Plug in a phone with USB debugging on. A paired phone gets direct access: no prompts, works with its screen off.'
            : 'USB needs Android platform-tools (adb). Install it or use Wireless.';
      } else {
        text = 'Plug this phone into a PC running Ecosystem (USB debugging on). Lowest latency.';
      }
    } else {
      text = 'Devices on the same Wi-Fi or hotspot appear automatically. 5 GHz Wi-Fi is fastest.';
    }
    return Row(children: [
      Icon(icon, size: 18, color: color),
      const SizedBox(width: 8),
      Expanded(child: Text(text, style: TextStyle(color: color, fontSize: 13))),
    ]);
  }
}

class _SessionsBanner extends StatelessWidget {
  const _SessionsBanner();

  @override
  Widget build(BuildContext context) {
    final app = AppState.instance;
    final names = app.sessions.map((s) => s['peerName']).toSet().join(', ');
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(color: const Color(0x334F46E5), borderRadius: BorderRadius.circular(12)),
      child: Row(children: [
        const Icon(Icons.screen_share_outlined, color: accent),
        const SizedBox(width: 10),
        Expanded(child: Text('$names is viewing / controlling this device')),
        TextButton(
          onPressed: () async {
            await app.updateNodeSettings({'allowControl': false});
            if (Platform.isAndroid) await AndroidBridge.stopScreenCapture();
            app.toast('Remote control turned off (turn it back on in Settings)');
          },
          child: const Text('Stop'),
        ),
      ]),
    );
  }
}

class _AndroidSetupCard extends StatelessWidget {
  const _AndroidSetupCard();

  @override
  Widget build(BuildContext context) {
    final app = AppState.instance;
    final hs = app.hostStatus;
    if (hs.isEmpty) return const SizedBox.shrink();
    final direct = hs['direct'] == true;
    final missing = <String>[
      if (!direct && hs['accessibility'] != true) 'Allow PCs to control it (Accessibility)',
      if (hs['allFiles'] != true) 'Allow browsing all files',
      if (hs['battery'] == false) 'Let it run in the background (otherwise it can drop offline while the screen is off)',
    ];
    if (missing.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Card(
        color: const Color(0xFF1E1B2E),
        child: ListTile(
          leading: const Icon(Icons.verified_user_outlined, color: accent),
          title: const Text('Finish setting up this phone'),
          subtitle: Text('${missing.join(' · ')}\nEasiest: plug it into your PC once — Ecosystem sets it up.'),
          isThreeLine: true,
          trailing: const Icon(Icons.chevron_right),
          onTap: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const SettingsScreen())),
        ),
      ),
    );
  }
}

class _EmptyDevices extends StatelessWidget {
  const _EmptyDevices();

  @override
  Widget build(BuildContext context) => Card(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(children: [
            const Icon(Icons.devices_other, size: 44, color: Colors.white38),
            const SizedBox(height: 10),
            const Text('No paired devices yet', style: TextStyle(fontSize: 16)),
            const SizedBox(height: 6),
            const Text(
              'Install Ecosystem on your phone and PC, connect them to the same Wi-Fi (or a USB cable) '
              'and pair once. After that they connect from anywhere.',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.white60),
            ),
            const SizedBox(height: 14),
            FilledButton.icon(
              icon: const Icon(Icons.add_link),
              label: const Text('Pair a device'),
              onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const AddDeviceScreen())),
            ),
          ]),
        ),
      );
}

/// A paired device: status on the chosen route, tick box, screen / files / send.
class DeviceCard extends StatefulWidget {
  const DeviceCard({super.key, required this.peer});
  final PeerView peer;

  @override
  State<DeviceCard> createState() => _DeviceCardState();
}

class _DeviceCardState extends State<DeviceCard> {
  bool _busy = false;
  bool _drag = false;

  AppState get app => AppState.instance;
  PeerView get p => widget.peer;

  (String, Color) _status() {
    final ok = app.available(p.id);
    final checking = app.refreshing;
    final direct = app.isDirect(p.id) ? ' · direct access' : '';
    return switch (app.selectedRoute) {
      NetRoute.wired => ok ? ('Connected by USB$direct', Colors.greenAccent) : ('Not connected by USB', Colors.white38),
      NetRoute.wireless => ok
          ? ('On this network$direct', Colors.greenAccent)
          : (checking ? 'Checking…' : 'Not on this network', Colors.white38),
      NetRoute.remote => app.hasTunnel(p.id)
          ? ('Connected over the internet$direct', Colors.greenAccent)
          : ok
              ? ('Online$direct', Colors.greenAccent)
              : (checking ? 'Checking…' : 'Offline (no internet or app closed)', Colors.white38),
    };
  }

  Future<void> _run(Future<void> Function() f) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await f();
    } catch (e) {
      if (mounted) showToast(context, e.toString().replaceFirst('Exception: ', ''));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _screen() => _run(() async {
        if (Platform.isAndroid) {
          await app.prepare(p.id);
          if (!mounted) return;
          await Navigator.push(context, MaterialPageRoute(builder: (_) => RemoteScreen(peer: p)));
        } else {
          if (!mounted) return;
          await Navigator.push(context, MaterialPageRoute(builder: (_) => DesktopViewerScreen(peers: [p])));
        }
      });

  Future<void> _files() => _run(() async {
        await app.prepare(p.id);
        if (!mounted) return;
        await Navigator.push(context, MaterialPageRoute(builder: (_) => FilesScreen(peer: p)));
      });

  Future<void> _send([List<String>? paths]) => _run(() async {
        var files = paths;
        if (files == null) {
          final res = await FilePicker.pickFiles();
          files = res.map((f) => f.path).whereType<String>().toList();
        }
        if (files.isEmpty) return;
        await app.sendFiles(p.id, files);
        if (mounted) showToast(context, 'Sending ${files.length} item(s) to ${p.name}…');
      });

  Future<void> _menu(String v) async {
    switch (v) {
      case 'rename':
        final name = await promptText(context, 'Rename', 'Name', initial: p.name);
        if (name != null && name.trim().isNotEmpty) await app.renamePeer(p.id, name.trim());
      case 'unpair':
        if (await confirm(context, 'Unpair ${p.name}?', 'You will need to pair again to connect.', 'Unpair')) {
          await app.unpair(p.id);
        }
      case 'disconnect':
        await app.remote?.disconnect(p.id);
    }
  }

  @override
  Widget build(BuildContext context) {
    final (status, color) = _status();
    final selected = app.selected.contains(p.id);
    final reachable = app.available(p.id);
    final card = Card(
      color: _drag
          ? const Color(0xFF26244A)
          : selected
              ? const Color(0xFF22243A)
              : reachable
                  ? null
                  : const Color(0xFF17181E),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: selected ? accent : Colors.transparent),
      ),
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: () => app.toggleSelected(p.id),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(6, 10, 6, 12),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Checkbox(value: selected, onChanged: (_) => app.toggleSelected(p.id)),
              Stack(children: [
                CircleAvatar(
                  radius: 21,
                  backgroundColor: const Color(0xFF262833),
                  child: Icon(platformIcon(p.platform), color: Colors.white70),
                ),
                Positioned(
                  right: 0,
                  bottom: 0,
                  child: Container(
                    width: 12,
                    height: 12,
                    decoration: BoxDecoration(
                      color: color == Colors.white38 ? const Color(0xFF555A66) : color,
                      shape: BoxShape.circle,
                      border: Border.all(color: const Color(0xFF1C1D24), width: 2),
                    ),
                  ),
                ),
              ]),
              const SizedBox(width: 12),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(p.name, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600), overflow: TextOverflow.ellipsis),
                  const SizedBox(height: 2),
                  Text(status, style: TextStyle(color: color, fontSize: 12.5)),
                ]),
              ),
              if (_busy)
                const Padding(
                  padding: EdgeInsets.all(12),
                  child: SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
                ),
              PopupMenuButton<String>(
                onSelected: _menu,
                itemBuilder: (_) => [
                  const PopupMenuItem(value: 'rename', child: Text('Rename')),
                  if (app.hasTunnel(p.id)) const PopupMenuItem(value: 'disconnect', child: Text('Close remote connection')),
                  const PopupMenuItem(value: 'unpair', child: Text('Unpair')),
                ],
              ),
            ]),
            const SizedBox(height: 8),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8),
              child: Row(children: [
                Expanded(
                  child: reachable
                      ? FilledButton.icon(
                          onPressed: _busy ? null : _screen,
                          icon: Icon(p.isPhone ? Icons.phone_android : Icons.cast, size: 18),
                          label: Text(p.isPhone ? 'Screen' : 'Control'),
                        )
                      : OutlinedButton.icon(
                          onPressed: _busy ? null : _screen,
                          icon: Icon(p.isPhone ? Icons.phone_android : Icons.cast, size: 18),
                          label: Text(p.isPhone ? 'Screen' : 'Control'),
                        ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: FilledButton.tonalIcon(
                    onPressed: _busy ? null : _files,
                    icon: const Icon(Icons.folder_open, size: 18),
                    label: const Text('Files'),
                  ),
                ),
                const SizedBox(width: 8),
                IconButton.filledTonal(
                  tooltip: 'Send files',
                  onPressed: _busy ? null : _send,
                  icon: const Icon(Icons.upload_file, size: 20),
                ),
              ]),
            ),
          ]),
        ),
      ),
    );
    return DropTarget(
      onDragEntered: (_) => setState(() => _drag = true),
      onDragExited: (_) => setState(() => _drag = false),
      onDragDone: (d) {
        setState(() => _drag = false);
        _send(d.files.map((f) => f.path).toList());
      },
      child: card,
    );
  }
}

class NearbyTile extends StatelessWidget {
  const NearbyTile({super.key, required this.n});
  final Map<String, dynamic> n;

  @override
  Widget build(BuildContext context) {
    final usb = n['usb'] == true;
    return Card(
      child: ListTile(
        leading: Icon(platformIcon(n['platform'] as String? ?? ''), color: Colors.white60),
        title: Text(n['name'] as String? ?? 'Device'),
        subtitle: Text(usb ? 'USB cable' : '${n['address']}'),
        trailing: FilledButton.tonal(
          onPressed: () => startPairing(context, n['address'] as String, (n['port'] as num).toInt(), n['name'] as String? ?? 'Device'),
          child: const Text('Pair'),
        ),
      ),
    );
  }
}
