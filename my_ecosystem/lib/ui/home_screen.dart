import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_state.dart';
import '../core/constants.dart';
import '../core/discovery.dart';
import '../platform/android_bridge.dart';
import 'components.dart';
import 'device_actions.dart';
import 'files_screen.dart';
import 'find_screen.dart';
import 'pairing.dart';
import 'quickdrop_screen.dart';
import 'settings_screen.dart';
import 'theme.dart';
import 'transfers_screen.dart';
import 'viewer/desktop_viewer.dart';
import 'viewer/dex_pad_screen.dart';
import 'webcam_screen.dart';
import 'viewer/remote_screen.dart';
import 'viewer/sound.dart';
import 'viewer/trackpad_screen.dart';
import 'widgets.dart';

/// The app's frame: a sidebar on wide windows, a bottom bar on phones.
class HomeScreen extends StatelessWidget {
  const HomeScreen({super.key});

  /// The page on show: 0 devices, 1 transfers, 2 settings. Anything may switch it.
  static final page = ValueNotifier<int>(0);

  @override
  Widget build(BuildContext context) {
    final app = AppState.instance;
    return ListenableBuilder(
      listenable: Listenable.merge([app, page]),
      builder: (context, _) {
        final current = page.value;
        final running = app.transfers.values.where((t) => t['state'] == 'running').length;
        final body = switch (current) {
          1 => const TransfersScreen(embedded: true),
          2 => const SettingsScreen(embedded: true),
          _ => const DevicesScreen(),
        };
        // Back on Transfers or Settings goes to Devices first, as in other apps; keyboard shortcuts on PCs
        Widget backToDevices(Widget child) => PopScope(
              canPop: current == 0,
              onPopInvokedWithResult: (didPop, _) {
                if (!didPop) page.value = 0;
              },
              child: CallbackShortcuts(
                bindings: {
                  const SingleActivator(LogicalKeyboardKey.f5): app.refresh,
                  const SingleActivator(LogicalKeyboardKey.keyR, control: true): app.refresh,
                  const SingleActivator(LogicalKeyboardKey.keyN, control: true): () =>
                      Navigator.push(context, MaterialPageRoute(builder: (_) => const AddDeviceScreen())),
                  const SingleActivator(LogicalKeyboardKey.digit1, control: true): () => page.value = 0,
                  const SingleActivator(LogicalKeyboardKey.digit2, control: true): () => page.value = 1,
                  const SingleActivator(LogicalKeyboardKey.digit3, control: true): () => page.value = 2,
                },
                child: Focus(autofocus: true, child: child),
              ),
            );
        if (MediaQuery.sizeOf(context).width >= 860) {
          return backToDevices(Scaffold(
            body: Row(children: [
              _Sidebar(page: current, running: running),
              const VerticalDivider(width: 1),
              Expanded(child: body),
            ]),
          ));
        }
        return backToDevices(Scaffold(
          body: body,
          bottomNavigationBar: NavigationBar(
            selectedIndex: current,
            onDestinationSelected: (i) => page.value = i,
            destinations: [
              const NavigationDestination(
                  icon: Icon(Icons.devices_outlined), selectedIcon: Icon(Icons.devices), label: 'Devices'),
              NavigationDestination(
                icon: Badge(isLabelVisible: running > 0, label: Text('$running'), child: const Icon(Icons.swap_vert)),
                label: 'Transfers',
              ),
              const NavigationDestination(
                  icon: Icon(Icons.settings_outlined), selectedIcon: Icon(Icons.settings), label: 'Settings'),
            ],
          ),
        ));
      },
    );
  }
}

/// The app's mark: a tile and the name.
class BrandMark extends StatelessWidget {
  const BrandMark({super.key, this.size = 30, this.showName = true});
  final double size;
  final bool showName;

  @override
  Widget build(BuildContext context) => Row(mainAxisSize: MainAxisSize.min, children: [
        Container(
          width: size,
          height: size,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(size * 0.28),
            gradient: const LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [Color(0xFF6366F1), Color(0xFF8B5CF6)],
            ),
          ),
          child: Icon(Icons.hub_rounded, color: Colors.white, size: size * 0.6),
        ),
        if (showName) ...[
          const SizedBox(width: 10),
          Text('Ecosystem',
              style: Theme.of(context).textTheme.titleMedium?.copyWith(fontSize: 16, fontWeight: FontWeight.w700)),
        ],
      ]);
}

class _Sidebar extends StatelessWidget {
  const _Sidebar({required this.page, required this.running});
  final int page;
  final int running;

  @override
  Widget build(BuildContext context) {
    void go(int i) => HomeScreen.page.value = i;
    return Container(
      width: 240,
      color: AppColors.surface,
      child: SafeArea(
        right: false,
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const Padding(padding: EdgeInsets.fromLTRB(20, 22, 20, 26), child: BrandMark()),
          _NavItem(icon: Icons.devices_outlined, selectedIcon: Icons.devices, label: 'Devices', selected: page == 0, onTap: () => go(0)),
          _NavItem(icon: Icons.swap_vert, label: 'Transfers', count: running, selected: page == 1, onTap: () => go(1)),
          _NavItem(icon: Icons.settings_outlined, selectedIcon: Icons.settings, label: 'Settings', selected: page == 2, onTap: () => go(2)),
          const Spacer(),
          const Padding(padding: EdgeInsets.all(Space.md), child: _ThisDeviceCard()),
        ]),
      ),
    );
  }
}

class _NavItem extends StatelessWidget {
  const _NavItem({
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
    this.selectedIcon,
    this.count = 0,
  });
  final IconData icon;
  final IconData? selectedIcon;
  final String label;
  final bool selected;
  final VoidCallback onTap;
  final int count;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: Space.md, vertical: 2),
      child: Material(
        color: selected ? AppColors.accentSoft : Colors.transparent,
        borderRadius: BorderRadius.circular(Radii.md),
        child: InkWell(
          borderRadius: BorderRadius.circular(Radii.md),
          onTap: onTap,
          child: SizedBox(
            height: 42,
            child: Row(children: [
              const SizedBox(width: Space.md),
              Icon(selected ? (selectedIcon ?? icon) : icon,
                  size: 20, color: selected ? AppColors.accentBright : AppColors.textMuted),
              const SizedBox(width: Space.md),
              Expanded(
                child: Text(label,
                    style: t.labelLarge?.copyWith(
                      color: selected ? AppColors.text : AppColors.textMuted,
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    )),
              ),
              if (count > 0)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1),
                  decoration: BoxDecoration(color: AppColors.accent, borderRadius: BorderRadius.circular(999)),
                  child: Text('$count', style: t.labelMedium?.copyWith(color: Colors.white, fontWeight: FontWeight.w700)),
                ),
              const SizedBox(width: Space.md),
            ]),
          ),
        ),
      ),
    );
  }
}

/// This device at a glance: its name, how it connects on the chosen connection,
/// and what others may do with it.
class _ThisDeviceCard extends StatefulWidget {
  const _ThisDeviceCard();

  @override
  State<_ThisDeviceCard> createState() => _ThisDeviceCardState();
}

class _ThisDeviceCardState extends State<_ThisDeviceCard> {
  String? _address;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _lookUp();
    _timer = Timer.periodic(const Duration(seconds: 10), (_) => _lookUp());
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _lookUp() async {
    final a = await preferredLanAddress();
    if (mounted && a != _address) setState(() => _address = a);
  }

  @override
  Widget build(BuildContext context) =>
      ListenableBuilder(listenable: AppState.instance, builder: (context, _) => _card(context));

  /// The chosen connection, as this device stands on it.
  (Tone, String) _route(AppState app) {
    final route = app.selectedRoute;
    switch (route) {
      case NetRoute.wireless:
        return _address == null ? (Tone.warning, 'Local · no network') : (Tone.success, 'Local · $_address');
      case NetRoute.wired:
        if (app.platform == 'android') {
          final pc = app.peers.where((p) => app.isWired(p.id)).firstOrNull;
          if (pc != null) return (Tone.success, 'Wired · plugged into ${pc.name}');
          return app.nearby.any((n) => n['usb'] == true)
              ? (Tone.warning, 'Wired · plugged in, not paired')
              : (Tone.neutral, 'Wired · not plugged into a PC');
        }
        if (app.state['adb'] != true) return (Tone.warning, 'Wired · adb not found');
        final n = ((app.state['usbSerials'] as Map?) ?? const {}).length;
        return n == 0
            ? (Tone.neutral, 'Wired · no phone plugged in')
            : (Tone.success, 'Wired · $n phone${n == 1 ? '' : 's'} plugged in');
      case NetRoute.remote:
        if (!app.ui.remote.enabled) return (Tone.neutral, 'Remote · off in Settings');
        return switch (app.remote?.status) {
          'online' => (Tone.success, 'Remote · online'),
          _ => (Tone.warning, 'Remote · connecting…'),
        };
    }
  }

  Widget _card(BuildContext context) {
    final app = AppState.instance;
    final t = Theme.of(context).textTheme;
    final ns = app.nodeSettings;
    final (routeTone, routeText) = _route(app);
    Widget line(Tone tone, String text) => Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Row(children: [
            StatusDot(tone, size: 6),
            const SizedBox(width: Space.sm),
            Expanded(child: Text(text, style: t.bodySmall, maxLines: 1, overflow: TextOverflow.ellipsis)),
          ]),
        );
    return Container(
      padding: const EdgeInsets.all(Space.md),
      decoration: BoxDecoration(
        color: AppColors.bg,
        borderRadius: BorderRadius.circular(Radii.md),
        border: Border.all(color: AppColors.border),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('THIS DEVICE', style: t.labelSmall?.copyWith(color: AppColors.textFaint)),
        const SizedBox(height: 6),
        Row(children: [
          Icon(platformIcon(app.platform), size: 16, color: AppColors.textMuted),
          const SizedBox(width: Space.sm),
          Expanded(child: Text(app.myName, style: t.titleSmall, maxLines: 1, overflow: TextOverflow.ellipsis)),
        ]),
        line(routeTone, routeText),
        line(ns['allowControl'] == true ? Tone.success : Tone.neutral,
            ns['allowControl'] == true ? 'Others can control it' : 'Control off'),
        line(ns['allowBrowse'] == true ? Tone.success : Tone.neutral,
            ns['allowBrowse'] == true ? 'Files shared' : 'Files private'),
      ]),
    );
  }
}

// =========================================================== devices ==

/// Paired devices on the chosen connection: their screens, files and transfers.
class DevicesScreen extends StatefulWidget {
  const DevicesScreen({super.key});

  @override
  State<DevicesScreen> createState() => _DevicesScreenState();
}

class _DevicesScreenState extends State<DevicesScreen> with SingleTickerProviderStateMixin {
  AppState get app => AppState.instance;

  // Swiping the device list sideways moves to the route beside the chosen one, as with tabs:
  // the devices follow the finger, and a long or quick enough swipe switches. Touch only, so
  // a touchpad or mouse on the PC never switches by accident.
  static const _routes = [NetRoute.wireless, NetRoute.wired, NetRoute.remote];
  final _swipe = ValueNotifier<double>(0); // how far the devices are moved sideways
  late final AnimationController _settle;
  double _dragged = 0, _from = 0, _to = 0;
  bool _switching = false;

  @override
  void dispose() {
    _settle.dispose();
    _swipe.dispose();
    super.dispose();
  }

  /// The route [dir] steps along the picker from the chosen one (1: to its right), if any.
  NetRoute? _routeBeside(int dir) {
    final i = _routes.indexOf(app.selectedRoute) + dir;
    return i >= 0 && i < _routes.length ? _routes[i] : null;
  }

  void _swipeStart(DragStartDetails _) {
    if (_switching) return;
    _settle.stop(); // the finger takes over from a list sliding back
    _dragged = _swipe.value * 2;
  }

  void _swipeMove(DragUpdateDetails d) {
    if (_switching) return;
    _dragged += d.delta.dx;
    final width = MediaQuery.sizeOf(context).width;
    final follow = _routeBeside(_dragged < 0 ? 1 : -1) != null ? 0.5 : 0.15; // nothing there: it barely gives
    _swipe.value = (_dragged * follow).clamp(-width / 2, width / 2);
  }

  Future<void> _swipeEnd(DragEndDetails d) async {
    if (_switching) return;
    final width = MediaQuery.sizeOf(context).width;
    final v = d.primaryVelocity ?? 0;
    final fling = v.abs() > 350;
    final dir = (fling ? v : _dragged) < 0 ? 1 : -1;
    final to = fling || _dragged.abs() > width * 0.22 ? _routeBeside(dir) : null;
    _dragged = 0;
    if (to == null) return _slide(0, 180);
    _switching = true;
    unawaited(HapticFeedback.selectionClick());
    await _slide(-dir * width * 0.4, 110); // out, the way it was swiped
    if (!mounted) return;
    _chooseRoute(to);
    _swipe.value = dir * width * 0.4; // and the new route's devices come in from the other side
    await _slide(0, 200);
    _switching = false;
  }

  void _swipeCancel() {
    if (_switching) return;
    _dragged = 0;
    if (_swipe.value != 0) unawaited(_slide(0, 180));
  }

  Future<void> _slide(double to, int ms) {
    _from = _swipe.value;
    _to = to;
    _settle.duration = Duration(milliseconds: ms);
    return _settle.forward(from: 0).orCancel.catchError((Object _) {});
  }

  void _settleTick() => _swipe.value = _from + (_to - _from) * Curves.easeOutCubic.transform(_settle.value);

  @override
  void initState() {
    super.initState();
    _settle = AnimationController(vsync: this)..addListener(_settleTick);
    // after this frame: refresh() tells its listeners at once, and they are being built now
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) app.refresh();
    });
  }

  /// Ticked devices, or else every reachable one.
  List<PeerView> get _targets {
    final sel = app.peers.where((p) => app.selected.contains(p.id)).toList();
    if (sel.isNotEmpty) return sel;
    return app.peers.where((p) => app.available(p.id)).toList();
  }

  Future<void> _sendTo(List<String> paths) async {
    final targets = _targets;
    if (paths.isEmpty) return;
    if (targets.isEmpty) {
      showToast(context, 'No device is reachable on this connection. Pick a device or another connection.');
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

  void _pair() => Navigator.push(context, MaterialPageRoute(builder: (_) => const AddDeviceScreen()));

  String _subtitle(List<PeerView> peers) {
    if (peers.isEmpty) return 'Pair your phone and PC once — then they find each other.';
    final ok = peers.where((p) => app.available(p.id)).length;
    final how = switch (app.selectedRoute) {
      NetRoute.wired => 'by USB',
      NetRoute.wireless => 'on this network',
      NetRoute.remote => 'over the internet',
    };
    return ok == 0 ? 'None of your ${peers.length} devices is reachable $how' : '$ok of ${peers.length} reachable $how';
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: app,
      builder: (context, _) {
        final peers = app.peers;
        final width = MediaQuery.sizeOf(context).width;
        final phone = width < 600;
        final sel = app.selected.length;
        final pad = phone ? Space.lg : Space.xxl;
        final refreshing = app.refreshing;
        final header = PageHeader(
          title: 'Devices',
          subtitle: Text(_subtitle(peers)),
          actions: [
            IconButton(
              tooltip: Plat.windows ? 'Check devices again (F5)' : 'Check devices again',
              onPressed: app.refresh,
              icon: refreshing
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.refresh),
            ),
            IconButton(
              tooltip: 'QuickDrop: share with any device on this network by QR code',
              onPressed: () => openQuickDrop(context),
              icon: const Icon(Icons.qr_code_2_rounded),
            ),
            // Windows has the drop zone (with Browse...) for this
            if (!Plat.windows)
              IconButton(tooltip: 'Send files', onPressed: _pick, icon: const Icon(Icons.upload_file_outlined)),
            if (phone)
              IconButton(tooltip: 'Pair a device', onPressed: _pair, icon: const Icon(Icons.add_link))
            else
              Tooltip(
                message: Plat.windows ? 'Pair a device (Ctrl+N)' : 'Pair a device',
                child: FilledButton.icon(
                    onPressed: _pair, icon: const Icon(Icons.add_link, size: 18), label: const Text('Pair device')),
              ),
          ],
          bottom: const _RoutePicker(),
        );
        final list = RefreshIndicator(
          onRefresh: app.refresh,
          child: CenteredListView(
            maxWidth: 1240,
            padding: EdgeInsets.fromLTRB(pad, phone ? Space.md : 28, pad, sel > 0 ? 110 : 40),
            children: [
              header,
              const _SessionsBanner(),
              if (Plat.phone) const _AndroidSetupCard(),
              if (Plat.windows) ...[
                const SizedBox(height: Space.lg),
                _DropZone(targets: _targets.map((p) => p.name).toList(), selected: sel > 0, onFiles: _sendTo, onPick: _pick),
              ],
              const SizedBox(height: Space.xl),
              ValueListenableBuilder<double>(
                valueListenable: _swipe,
                builder: (context, dx, devices) => Transform.translate(
                  offset: Offset(dx, 0),
                  child: Opacity(opacity: (1 - dx.abs() / 400).clamp(0.3, 1.0), child: devices),
                ),
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  SectionLabel(
                    'My devices · ${peers.length}',
                    trailing: peers.length > 1
                        ? TextButton(
                            style: TextButton.styleFrom(minimumSize: const Size(0, 28), visualDensity: VisualDensity.compact),
                            onPressed: () {
                              if (app.selected.length == peers.length) {
                                app.selected.clear();
                              } else {
                                app.selected.addAll(peers.map((p) => p.id));
                              }
                              setState(() {});
                            },
                            child: Text(app.selected.length == peers.length ? 'Select none' : 'Select all'),
                          )
                        : null,
                  ),
                  if (peers.isEmpty)
                    AppCard(
                      child: EmptyState(
                        icon: Icons.devices_other_outlined,
                        tone: Tone.accent,
                        title: 'No paired devices yet',
                        message: 'Install Ecosystem on your phone and PC, put them on the same Wi-Fi (or connect a USB '
                            'cable) and pair them once. After that they connect from anywhere.',
                        action: FilledButton.icon(
                            onPressed: _pair, icon: const Icon(Icons.add_link, size: 18), label: const Text('Pair a device')),
                      ),
                    )
                  else
                    LayoutBuilder(builder: (context, c) {
                      final cols = math.max(1, (c.maxWidth / 340).floor());
                      final sorted = [...peers]..sort((a, b) {
                          final ra = app.available(a.id) ? 0 : 1, rb = app.available(b.id) ? 0 : 1;
                          return ra != rb ? ra - rb : a.name.toLowerCase().compareTo(b.name.toLowerCase());
                        });
                      final width = (c.maxWidth - (cols - 1) * Space.md) / cols;
                      Widget card(PeerView p) => DeviceCard(key: ValueKey(p.id), peer: p, width: width);
                      if (cols == 1) {
                        return Column(children: [
                          for (var i = 0; i < sorted.length; i++) ...[
                            if (i > 0) const SizedBox(height: Space.md),
                            card(sorted[i]),
                          ],
                        ]);
                      }
                      // rows of cards of one height, so their buttons line up
                      return Column(children: [
                        for (var r = 0; r < sorted.length; r += cols) ...[
                          if (r > 0) const SizedBox(height: Space.md),
                          IntrinsicHeight(
                            child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                              for (var i = r; i < r + cols; i++) ...[
                                if (i > r) const SizedBox(width: Space.md),
                                Expanded(child: i < sorted.length ? card(sorted[i]) : const SizedBox()),
                              ],
                            ]),
                          ),
                        ],
                      ]);
                    }),
                  if (app.ui.mode == 'local' && app.nearby.isNotEmpty) ...[
                    const SizedBox(height: Space.xl),
                    const SectionLabel('Nearby · not paired yet'),
                    SettingsGroup(children: [for (final n in app.nearby) NearbyTile(n: n)]),
                  ],
                ]),
              ),
            ],
          ),
        );
        return SafeArea(
          bottom: false,
          child: Stack(children: [
            Positioned.fill(
              child: GestureDetector(
                supportedDevices: const {PointerDeviceKind.touch, PointerDeviceKind.stylus},
                onHorizontalDragStart: _swipeStart,
                onHorizontalDragUpdate: _swipeMove,
                onHorizontalDragEnd: _swipeEnd,
                onHorizontalDragCancel: _swipeCancel,
                child: list,
              ),
            ),
            if (sel > 0)
              Positioned(
                left: Space.lg,
                right: Space.lg,
                bottom: Space.lg,
                child: Center(
                  child: _SelectionBar(
                    count: sel,
                    onSend: _pick,
                    onScreens: Plat.windows ? _openScreens : null,
                    onClear: () {
                      app.selected.clear();
                      setState(() {});
                    },
                  ),
                ),
              ),
          ]),
        );
      },
    );
  }
}

/// How to reach the devices: Local (Wi-Fi or hotspot), Wired (USB) or Remote (internet), each on its own.
class _RoutePicker extends StatelessWidget {
  const _RoutePicker();

  @override
  Widget build(BuildContext context) {
    final app = AppState.instance;
    return ListenableBuilder(
      listenable: app,
      builder: (context, _) {
        final phone = MediaQuery.sizeOf(context).width < 600;
        String? reachable(NetRoute r) {
          final n = app.peers.where((p) => app.available(p.id, r)).length;
          return n > 0 ? '$n' : null;
        }

        SlideItem<NetRoute> item(NetRoute r, IconData icon) => SlideItem(
              r,
              label: r.title,
              icon: icon,
              caption: phone ? null : r.means,
              badge: phone ? null : reachable(r),
            );
        return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          SlidingSwitch<NetRoute>(
            itemWidth: phone ? null : 200,
            value: app.selectedRoute,
            items: [
              item(NetRoute.wireless, Icons.wifi_rounded),
              item(NetRoute.wired, Icons.usb_rounded),
              item(NetRoute.remote, Icons.public_rounded),
            ],
            onChanged: _chooseRoute,
          ),
          const SizedBox(height: Space.md),
          const _RouteHint(),
        ]);
      },
    );
  }
}

/// Shows the devices of [r] and connects through it, as the picker on the Devices page does.
void _chooseRoute(NetRoute r) {
  final app = AppState.instance;
  switch (r) {
    case NetRoute.wireless:
      app.chooseMode('local', localKind: 'wireless');
    case NetRoute.wired:
      app.chooseMode('local', localKind: 'wired');
    case NetRoute.remote:
      app.chooseMode('remote');
  }
}

/// What the chosen connection needs, and how it's doing.
class _RouteHint extends StatelessWidget {
  const _RouteHint();

  @override
  Widget build(BuildContext context) =>
      ListenableBuilder(listenable: AppState.instance, builder: (context, _) => _hint(context));

  Widget _hint(BuildContext context) {
    final app = AppState.instance;
    var tone = Tone.neutral;
    IconData icon = Icons.info_outline;
    Widget? action;
    final String text;
    switch (app.selectedRoute) {
      case NetRoute.remote:
        final r = app.remote;
        if (!app.ui.remote.enabled) {
          text = 'Remote is turned off on this device.';
          tone = Tone.warning;
          icon = Icons.cloud_off_outlined;
          action = TextButton(onPressed: () => app.setRemoteEnabled(true), child: const Text('Turn on'));
        } else if (r == null || r.brokersUp == 0) {
          text = 'Connecting to the relay… both devices need internet.';
          icon = Icons.cloud_sync_outlined;
        } else {
          text = 'Online. Paired devices with internet show up here, wherever they are.';
          tone = Tone.success;
          icon = Icons.cloud_done_outlined;
        }
      case NetRoute.wired:
        icon = Icons.usb;
        if (Plat.windows) {
          if (app.state['adb'] == true && app.usbUnauthorized > 0) {
            text = 'A phone is plugged in: unlock it and tap “Allow” on “Allow USB debugging?” '
                '(tick “Always allow from this computer”).';
            tone = Tone.warning;
            icon = Icons.phonelink_lock_outlined;
          } else if (app.state['adb'] == true) {
            text = 'Plug in a phone with USB debugging on. Paired phones get direct access: no prompts, '
                'real touch, sound, even with the screen off. It lasts until the phone restarts.';
          } else {
            text = 'Wired needs Android platform-tools (adb) on this PC. Install it, or use Local.';
            tone = Tone.warning;
          }
        } else {
          text = 'Plug this phone into a PC running Ecosystem (USB debugging on) for the lowest latency.';
        }
      case NetRoute.wireless:
        icon = Icons.wifi;
        text = 'Devices on the same Wi-Fi or hotspot show up by themselves. 5 GHz Wi-Fi is fastest.';
    }
    return AnimatedSwitcher(
      duration: const Duration(milliseconds: 180),
      child: Row(key: ValueKey(text), children: [
        Icon(icon, size: 16, color: tone == Tone.neutral ? AppColors.textFaint : tone.color),
        const SizedBox(width: Space.sm),
        Expanded(
          child: Text(text,
              style:
                  Theme.of(context).textTheme.bodySmall?.copyWith(color: tone == Tone.neutral ? AppColors.textMuted : tone.color)),
        ),
        ?action,
      ]),
    );
  }
}

/// Drag files here (or click to choose): they go to the ticked devices, else to every reachable one.
class _DropZone extends StatefulWidget {
  const _DropZone({required this.targets, required this.selected, required this.onFiles, required this.onPick});
  final List<String> targets;
  final bool selected;
  final Future<void> Function(List<String>) onFiles;
  final Future<void> Function() onPick;

  @override
  State<_DropZone> createState() => _DropZoneState();
}

class _DropZoneState extends State<_DropZone> {
  bool _over = false;

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final to = widget.targets.isEmpty
        ? 'No device is reachable right now'
        : '${widget.selected ? 'To the selected devices' : 'To every reachable device'}: '
            '${widget.targets.length <= 3 ? widget.targets.join(', ') : '${widget.targets.length} devices'}';
    return DropTarget(
      onDragEntered: (_) => setState(() => _over = true),
      onDragExited: (_) => setState(() => _over = false),
      onDragDone: (d) {
        setState(() => _over = false);
        widget.onFiles(d.files.map((f) => f.path).toList());
      },
      child: DashedBorder(
        color: _over ? AppColors.accent : AppColors.borderStrong,
        child: Material(
          color: _over ? AppColors.accentSoft : Colors.transparent,
          borderRadius: BorderRadius.circular(Radii.lg),
          child: InkWell(
            borderRadius: BorderRadius.circular(Radii.lg),
            onTap: widget.onPick,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: Space.lg, vertical: 14),
              child: Row(children: [
                IconTile(_over ? Icons.file_download_done_outlined : Icons.upload_file_outlined, size: 40),
                const SizedBox(width: Space.lg),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(_over ? 'Drop to send' : 'Drop files or folders here to send them', style: t.titleSmall),
                    const SizedBox(height: 2),
                    Text(to,
                        style: t.bodySmall?.copyWith(color: widget.targets.isEmpty ? AppColors.warningText : null),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis),
                  ]),
                ),
                const SizedBox(width: Space.md),
                OutlinedButton(onPressed: widget.onPick, child: const Text('Browse…')),
              ]),
            ),
          ),
        ),
      ),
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
  Widget build(BuildContext context) => Container(
        constraints: const BoxConstraints(maxWidth: 560),
        padding: const EdgeInsets.fromLTRB(Space.lg, Space.sm, Space.sm, Space.sm),
        decoration: BoxDecoration(
          color: AppColors.raised,
          borderRadius: BorderRadius.circular(Radii.lg),
          border: Border.all(color: AppColors.borderStrong),
          boxShadow: const [BoxShadow(color: Color(0x80000000), blurRadius: 24, offset: Offset(0, 8))],
        ),
        child: Row(children: [
          Text('$count selected', style: Theme.of(context).textTheme.titleSmall),
          const Spacer(),
          if (onScreens != null) ...[
            OutlinedButton.icon(
                onPressed: onScreens, icon: const Icon(Icons.grid_view_rounded, size: 18), label: const Text('Open screens')),
            const SizedBox(width: Space.sm),
          ],
          FilledButton.icon(onPressed: onSend, icon: const Icon(Icons.send_rounded, size: 18), label: const Text('Send files')),
          IconButton(tooltip: 'Clear selection', onPressed: onClear, icon: const Icon(Icons.close)),
        ]),
      );
}

/// Who is on this device right now: seeing (and controlling) its screen, hearing it, or finding it.
class _SessionsBanner extends StatelessWidget {
  const _SessionsBanner();

  @override
  Widget build(BuildContext context) =>
      ListenableBuilder(listenable: AppState.instance, builder: (context, _) => _banner(context));

  /// A session that's about finding this phone (its location, camera or microphone).
  static bool _finding(Map<String, dynamic> s) =>
      s['ch'] == Ch.find || s['source'] == 'camera' || s['source'] == 'mic';

  static String _names(Iterable<Map<String, dynamic>> list) => list.map((s) => s['peerName']).toSet().join(', ');

  Widget _banner(BuildContext context) {
    final app = AppState.instance;
    final finding = app.sessions.where(_finding).toList();
    final dex = app.sessions.where((s) => s['display'] == 'dex').toList();
    final screen = app.sessions.where((s) => !_finding(s) && s['display'] != 'dex').toList();
    if (finding.isEmpty && screen.isEmpty && dex.isEmpty) return const SizedBox.shrink();
    final seeing = screen.any((s) => s['ch'] == Ch.video);
    final hearing = screen.any((s) => s['ch'] == Ch.audio);
    final control = app.nodeSettings['allowControl'] != false;
    final does = [
      if (seeing) 'see this screen',
      if (seeing && control) 'control it',
      if (hearing) 'hear its sound',
    ];
    final what = [
      if (finding.any((s) => s['ch'] == Ch.find)) 'location',
      if (finding.any((s) => s['source'] == 'camera')) 'camera',
      if (finding.any((s) => s['source'] == 'mic')) 'microphone',
    ];
    return Column(children: [
      if (dex.isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(top: Space.md),
          child: Callout(
            icon: Icons.desktop_windows_outlined,
            title: '${_names(dex)} shows this phone’s desktop',
            message: 'Use this phone as its trackpad, like Samsung DeX’s own.',
            action: FilledButton.tonal(
              onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const DexPadScreen())),
              child: const Text('Trackpad'),
            ),
          ),
        ),
      if (finding.isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(top: Space.md),
          child: Callout(
            icon: Icons.travel_explore,
            tone: Tone.warning,
            title: '${_names(finding)} is finding this phone',
            message: 'Using its ${what.join(', ')}. Turn off Find this phone in Settings to block it.',
            action: TextButton(
              onPressed: () async {
                await AndroidBridge.findStop();
                app.toast('Stopped. Paired devices can still find this phone until you turn it off in Settings.');
              },
              child: const Text('Stop'),
            ),
          ),
        ),
      if (screen.isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(top: Space.md),
          child: Callout(
            icon: Icons.screen_share_outlined,
            title: '${_names(screen)} is connected to this device',
            message: does.isEmpty ? null : 'It can ${does.join(', ').replaceFirst(RegExp(r', (?=[^,]*$)'), ' and ')}.',
            action: TextButton(
              // ends this sharing only: control stays allowed and direct access stays on
              onPressed: () async {
                await app.node.call('endScreenSessions');
                if (Platform.isAndroid) await AndroidBridge.stopScreenCapture();
                app.toast('Stopped. ${_names(screen)} can connect again later.');
              },
              child: const Text('Stop'),
            ),
          ),
        ),
    ]);
  }
}

class _AndroidSetupCard extends StatelessWidget {
  const _AndroidSetupCard();

  @override
  Widget build(BuildContext context) =>
      ListenableBuilder(listenable: AppState.instance, builder: (context, _) => _card(context));

  Widget _card(BuildContext context) {
    final app = AppState.instance;
    final hs = app.hostStatus;
    if (hs.isEmpty) return const SizedBox.shrink();
    final state = hs['directState'] as String?;
    final direct = hs['direct'] == true || state == 'standby';
    final needsControl = !direct && hs['accessibility'] != true && app.nodeSettings['allowControl'] != false;
    final missing = <String>[
      if (needsControl) 'control by PCs (Accessibility)',
      if (hs['allFiles'] != true) 'browsing all files',
      if (hs['battery'] == false) 'running in the background',
    ];
    if (missing.isEmpty) return const SizedBox.shrink();
    // Direct access ended (a restart, an update): say so, rather than ask for setup done long ago.
    final ended = needsControl && const {'restarted', 'updated', 'stopped'}.contains(state);
    return Padding(
      padding: const EdgeInsets.only(top: Space.md),
      child: Callout(
        icon: ended ? Icons.usb_off : Icons.verified_user_outlined,
        tone: Tone.warning,
        title: ended ? 'Direct access ended' : 'Finish setting up this phone',
        message: ended
            ? '${switch (state) {
                'restarted' => 'This phone restarted, and a restart ends it.',
                'updated' => 'Ecosystem was updated.',
                _ => 'Android stopped it.',
              }} Plug it into your PC once to bring it back: no prompts, real touch, sound.'
            : 'Allow ${missing.join(', ')}. Easiest: plug it into your PC once — Ecosystem sets it up.',
        onTap: () => HomeScreen.page.value = 2,
      ),
    );
  }
}

/// A paired device: how it's reachable on the chosen connection, and what to do with it.
/// Clicking it connects and shows its screen.
class DeviceCard extends StatefulWidget {
  const DeviceCard({super.key, required this.peer, this.width});
  final PeerView peer;

  /// How wide the list lays it out (null: as wide as the window).
  final double? width;

  @override
  State<DeviceCard> createState() => _DeviceCardState();
}

class _DeviceCardState extends State<DeviceCard> {
  String? _busy; // the action under way: screen, files, send, ring or clip
  bool _drag = false;
  String? _soundSaid; // the Listen problem last shown

  AppState get app => AppState.instance;
  PeerView get p => widget.peer;

  @override
  void initState() {
    super.initState();
    Listening.instance.addListener(_listening);
  }

  @override
  void dispose() {
    Listening.instance.removeListener(_listening);
    super.dispose();
  }

  /// Says once why Listen can't play (the button's tooltip keeps saying it).
  void _listening() {
    final problem = Listening.instance.problem(p.id);
    if (problem != null && problem != _soundSaid && mounted) showToast(context, problem);
    _soundSaid = problem;
  }

  /// Short status, its tone and the longer explanation.
  (String, Tone, String) _status() {
    final ok = app.available(p.id);
    final checking = app.refreshing;
    return switch (app.selectedRoute) {
      NetRoute.wired => ok
          ? ('Connected by USB', Tone.success, 'On this PC’s USB cable')
          : ('Not plugged in', Tone.neutral, 'Not connected to this device by USB'),
      NetRoute.wireless => ok
          ? ('On this network', Tone.success, 'Reachable on this Wi-Fi / hotspot')
          : checking
              ? ('Checking…', Tone.neutral, 'Looking for it on this network')
              : ('Not on this network', Tone.neutral, 'Not found on this Wi-Fi / hotspot'),
      NetRoute.remote => app.hasTunnel(p.id)
          ? ('Connected', Tone.success, 'Linked over the internet')
          : ok
              ? ('Online', Tone.success, 'Online: reachable over the internet')
              : checking
                  ? ('Checking…', Tone.neutral, 'Asking whether it is online')
                  : ('Offline', Tone.neutral, 'Offline: no internet, or Ecosystem is closed there'),
    };
  }

  /// What it is, and where it is ("Android phone · 192.168.1.20"), or when it was last around.
  String _detail(bool reachable) {
    final kind = switch (p.platform) {
      'android' => 'Android phone',
      'ios' => 'iPhone',
      'windows' => 'Windows PC',
      'macos' => 'Mac',
      'linux' => 'Linux PC',
      _ => 'Device',
    };
    if (reachable) {
      final where = switch (app.selectedRoute) {
        NetRoute.wireless => app.lanAddress(p.id),
        NetRoute.wired => 'USB',
        NetRoute.remote => null,
      };
      return where == null ? kind : '$kind · $where';
    }
    final seen = p.lastSeen;
    return seen == null ? kind : '$kind · seen ${timeAgo(seen)}';
  }

  Future<void> _run(String what, Future<void> Function() f) async {
    if (_busy != null) return;
    setState(() => _busy = what);
    try {
      await f();
    } on TimeoutException {
      if (mounted) showToast(context, '${p.name} didn’t answer. Is Ecosystem running there?');
    } catch (e) {
      if (mounted) showToast(context, e.toString().replaceFirst('Exception: ', ''));
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  /// Connect, and show its screen.
  void _screen() => _run('screen', () async {
        final nav = Navigator.of(context);
        if (Platform.isAndroid) {
          await app.prepare(p.id);
          if (!mounted) return;
          await nav.push(MaterialPageRoute(builder: (_) => RemoteScreen(peer: p)));
        } else {
          DesktopViewerScreen.show(nav, p);
        }
      });

  /// Installs this PC's version of Ecosystem on the phone, over adb.
  void _updateApp() => _run('update', () async {
        final ok = await confirm(
          context,
          'Update Ecosystem on ${p.name}?',
          'This PC installs its own version of the app there, over USB debugging. '
              'Ecosystem on ${p.name} closes for a moment and starts again by itself; '
              'its pairings and settings stay.',
          'Update',
        );
        if (!ok || !mounted) return;
        showToast(context, 'Updating Ecosystem on ${p.name}… (up to a minute)');
        final why = await app.installApp(p.id);
        if (!mounted) return;
        showToast(context, why ?? 'Ecosystem on ${p.name} is up to date');
      });

  /// The phone's desktop (Samsung DeX, or Android's own desktop mode) in a window here,
  /// worked with this PC's mouse and keyboard.
  void _dex() => _run('dex', () async {
        final nav = Navigator.of(context);
        if (!app.isDirect(p.id)) {
          showToast(
              context,
              'The desktop needs direct access on ${p.name}: plug it into this PC once, '
              'with USB debugging on');
          return;
        }
        await app.prepare(p.id);
        if (!mounted) return;
        DesktopViewerScreen.show(nav, p, dex: true);
      });

  /// Control it with a trackpad only: no picture comes over (its own screen is in front of you).
  void _trackpad() => _run('trackpad', () async {
        final nav = Navigator.of(context);
        await app.prepare(p.id);
        if (!mounted) return;
        unawaited(nav.push(MaterialPageRoute(builder: (_) => TrackpadScreen(peer: p))));
      });

  void _files() => _run('files', () async {
        await app.prepare(p.id);
        if (!mounted) return;
        await Navigator.push(context, MaterialPageRoute(builder: (_) => FilesScreen(peer: p)));
      });

  void _send([List<String>? paths]) => _run('send', () async {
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
        final name = await promptText(context, 'Rename device', 'Name', initial: p.name);
        if (name != null && name.trim().isNotEmpty) await app.renamePeer(p.id, name.trim());
      case 'ring':
        await _run('ring', () async {
          await ringDevice(p);
          if (!mounted) return;
          showToast(
            context,
            'Ringing ${p.name} for 20 seconds, even on silent. Its power button stops it.',
            action: SnackBarAction(label: 'Stop', onPressed: () => ringDevice(p, on: false).ignore()),
          );
        });
      case 'find':
        if (!mounted) return;
        await Navigator.push(context, MaterialPageRoute(builder: (_) => FindScreen(peer: p)));
      case 'clip':
        await _run('clip', () async {
          final sent = await sendClipboard(p);
          if (mounted) showToast(context, sent ? 'Clipboard sent to ${p.name}' : 'The clipboard has no text to send');
        });
      case 'unpair':
        if (!mounted) return;
        if (await confirm(context, 'Unpair ${p.name}?', 'You will need to pair them again to connect.', 'Unpair')) {
          await app.unpair(p.id);
        }
      case 'disconnect':
        await app.remote?.disconnect(p.id);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final (status, tone, explain) = _status();
    final selected = app.selected.contains(p.id);
    final reachable = app.available(p.id);
    final direct = app.isDirect(p.id);
    final selecting = app.selected.isNotEmpty;
    final busy = _busy != null;
    final connecting = _busy == 'screen';
    const tight = EdgeInsets.symmetric(horizontal: 12);
    Widget menuItem(IconData icon, String text, {bool danger = false}) => ListTile(
          leading: Icon(icon, color: danger ? AppColors.dangerText : null),
          title: Text(text, style: danger ? const TextStyle(color: AppColors.dangerText) : null),
          dense: true,
          contentPadding: EdgeInsets.zero,
        );
    final connectIcon = connecting
        ? SizedBox(
            width: 16,
            height: 16,
            child: CircularProgressIndicator(strokeWidth: 2, color: reachable ? Colors.white : AppColors.accentBright),
          )
        : Icon(p.isPhone ? Icons.smartphone_rounded : Icons.cast_rounded, size: 18);
    final connectLabel = Text(connecting ? 'Connecting…' : 'Connect', maxLines: 1, overflow: TextOverflow.ellipsis);
    final card = AppCard(
      selected: selected,
      highlight: _drag,
      onTap: selecting ? () => app.toggleSelected(p.id) : (busy ? null : _screen),
      onLongPress: () => app.toggleSelected(p.id),
      padding: const EdgeInsets.fromLTRB(Space.lg, Space.lg, Space.sm, Space.lg),
      // stretched to the tallest card in its row: the room goes above the buttons
      child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Tooltip(
            message: reachable ? 'Click to see and control ${p.name}' : explain,
            child: DeviceGlyph(phone: p.isPhone, lit: reachable, size: 52),
          ),
          const SizedBox(width: Space.md),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const SizedBox(height: 2),
              Text(p.name, style: t.titleMedium, maxLines: 1, overflow: TextOverflow.ellipsis),
              const SizedBox(height: 2),
              Text(_detail(reachable),
                  style: t.bodySmall?.copyWith(color: AppColors.textMuted), maxLines: 1, overflow: TextOverflow.ellipsis),
              const SizedBox(height: Space.sm),
              Wrap(spacing: 6, runSpacing: 4, children: [
                Tooltip(message: explain, child: StatusPill(status, tone: tone)),
                if (app.battery(p.id) case (final level, final charging) when reachable)
                  Tooltip(
                    message: charging ? 'Battery $level%, charging' : 'Battery $level%',
                    child: StatusPill('$level%',
                        tone: level <= 15 && !charging ? Tone.warning : Tone.neutral,
                        icon: _batteryIcon(level, charging)),
                  ),
                if (direct)
                  const Tooltip(
                    message: 'Direct access: no prompts, real touch, its sound, works with the screen off',
                    child: StatusPill('Direct access', tone: Tone.accent, icon: Icons.bolt),
                  )
                else if (p.isPhone && reachable && app.peerDirect(p.id) == 'restarted')
                  Tooltip(
                    message: '${p.name} restarted, which ends direct access. '
                        '${Plat.windows ? 'Plug it into this PC' : 'Plug it into your PC'} once to bring it back.',
                    child: const StatusPill('Direct access ended', icon: Icons.usb_off),
                  ),
                if (app.appOutdated(p.id) != null)
                  Tooltip(
                    message: 'Ecosystem on ${p.name} is older than on this PC (some features need both new). '
                        'Click to install this PC’s version there, over its USB-debugging link.',
                    child: Material(
                      color: Colors.transparent,
                      child: InkWell(
                        borderRadius: BorderRadius.circular(999),
                        onTap: busy ? null : _updateApp,
                        child: StatusPill(_busy == 'update' ? 'Updating…' : 'Update app',
                            tone: Tone.warning, icon: Icons.system_update_alt),
                      ),
                    ),
                  ),
              ]),
            ]),
          ),
          if (busy && !connecting)
            const Padding(
              padding: EdgeInsets.all(10),
              child: SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
            )
          else
            _SelectToggle(selected: selected, onTap: () => app.toggleSelected(p.id)),
          PopupMenuButton<String>(
            tooltip: 'More',
            icon: const Icon(Icons.more_vert, size: 20, color: AppColors.textMuted),
            onSelected: _menu,
            itemBuilder: (_) => [
              PopupMenuItem(value: 'rename', child: menuItem(Icons.edit_outlined, 'Rename')),
              if (p.isPhone) ...[
                PopupMenuItem(value: 'ring', child: menuItem(Icons.notifications_active_outlined, 'Ring phone')),
                PopupMenuItem(value: 'find', child: menuItem(Icons.travel_explore, 'Find device')),
              ],
              PopupMenuItem(value: 'clip', child: menuItem(Icons.content_paste_go, 'Send clipboard')),
              if (app.hasTunnel(p.id))
                PopupMenuItem(value: 'disconnect', child: menuItem(Icons.link_off, 'Close remote link')),
              const PopupMenuDivider(),
              PopupMenuItem(value: 'unpair', child: menuItem(Icons.delete_outline, 'Unpair', danger: true)),
            ],
          ),
        ]),
        Padding(
          padding: const EdgeInsets.only(top: Space.lg, right: Space.sm),
          child: Row(children: [
            Expanded(
              flex: 5,
              child: Row(children: [
                Expanded(
                  child: reachable
                      ? FilledButton.icon(
                          style: FilledButton.styleFrom(padding: tight, shape: _ConnectMenu.leftShape),
                          onPressed: busy ? null : _screen,
                          icon: connectIcon,
                          label: connectLabel)
                      : OutlinedButton.icon(
                          style: OutlinedButton.styleFrom(padding: tight, shape: _ConnectMenu.leftShape),
                          onPressed: busy ? null : _screen,
                          icon: connectIcon,
                          label: connectLabel),
                ),
                const SizedBox(width: 1),
                _ConnectMenu(
                  peer: p,
                  filled: reachable,
                  enabled: !busy,
                  onPick: (mode) => switch (mode) {
                    'trackpad' => _trackpad(),
                    'dex' => _dex(),
                    'webcam' => Navigator.push(
                        context, MaterialPageRoute(builder: (_) => WebcamScreen(peer: widget.peer))),
                    _ => _screen(),
                  },
                ),
              ]),
            ),
            const SizedBox(width: Space.sm),
            // a narrow card (on a phone, or one of several side by side on a PC):
            // Files as an icon, so Connect keeps its word
            if ((widget.width ?? MediaQuery.sizeOf(context).width) < 480)
              IconButton.outlined(
                tooltip: 'Files on ${p.name}',
                style: IconButton.styleFrom(
                  side: const BorderSide(color: AppColors.borderStrong),
                  minimumSize: const Size(40, 40),
                  foregroundColor: AppColors.text,
                ),
                onPressed: busy ? null : _files,
                icon: const Icon(Icons.folder_open_outlined, size: 20),
              )
            else
              Expanded(
                flex: 4,
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(padding: tight),
                  onPressed: busy ? null : _files,
                  icon: const Icon(Icons.folder_open_outlined, size: 18),
                  label: const Text('Files', maxLines: 1, overflow: TextOverflow.ellipsis),
                ),
              ),
            const SizedBox(width: Space.sm),
            ListenableBuilder(listenable: Listening.instance, builder: (_, _) => _ListenButton(peer: p)),
            const SizedBox(width: Space.sm),
            IconButton.outlined(
              tooltip: 'Send files to ${p.name}',
              style: IconButton.styleFrom(
                side: const BorderSide(color: AppColors.borderStrong),
                minimumSize: const Size(40, 40),
                foregroundColor: AppColors.text,
              ),
              onPressed: busy ? null : _send,
              icon: const Icon(Icons.upload_file_outlined, size: 20),
            ),
          ]),
        ),
      ]),
    );
    if (!Plat.windows) return card;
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

/// The other ways to connect, next to Connect (which shows the screen).
class _ConnectMenu extends StatelessWidget {
  const _ConnectMenu({required this.peer, required this.filled, required this.enabled, required this.onPick});
  final PeerView peer;
  final bool filled;
  final bool enabled;
  final ValueChanged<String> onPick;

  static const leftShape = RoundedRectangleBorder(
      borderRadius: BorderRadius.horizontal(left: Radius.circular(Radii.md), right: Radius.circular(3)));
  static const _rightShape = RoundedRectangleBorder(
      borderRadius: BorderRadius.horizontal(left: Radius.circular(3), right: Radius.circular(Radii.md)));

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    Widget item(String mode, IconData icon, String title, String caption) => MenuItemButton(
          leadingIcon: Icon(icon, size: 20),
          onPressed: () => onPick(mode),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 260),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                Text(title, style: t.bodyMedium),
                Text(caption, style: t.bodySmall, softWrap: true),
              ]),
            ),
          ),
        );
    return MenuAnchor(
      alignmentOffset: const Offset(-200, 4),
      menuChildren: [
        item('screen', peer.isPhone ? Icons.smartphone_rounded : Icons.cast_rounded, 'See and control',
            'Its screen here, with touch or mouse and keyboard'),
        item('trackpad', Icons.touch_app_outlined, 'Trackpad only',
            'Control it without its picture: you look at its own screen'),
        // a phone's desktop, in a window on this PC (DeX on Samsung)
        if (peer.platform == 'android' && Plat.windows)
          item('dex', Icons.desktop_windows_outlined, 'Desktop (DeX)',
              'Its desktop in a window, with this mouse and keyboard. Samsung DeX on One UI 8 or later. Needs direct access'),
        // its camera and microphone for sites and apps on this PC
        if (peer.platform == 'android' && Plat.windows)
          item('webcam', Icons.videocam_outlined, 'Webcam & microphone',
              'Its camera as “Ecosystem Camera” in sites and apps; its microphone through a virtual cable'),
      ],
      builder: (context, menu, _) {
        final style = (filled ? FilledButton.styleFrom : OutlinedButton.styleFrom)(
          padding: EdgeInsets.zero,
          minimumSize: const Size(34, 40),
          shape: _rightShape,
        );
        final icon = Icon(menu.isOpen ? Icons.expand_less : Icons.expand_more, size: 20);
        void open() => menu.isOpen ? menu.close() : menu.open();
        return Tooltip(
          message: 'More ways to connect',
          child: SizedBox(
            width: 34,
            child: filled
                ? FilledButton(style: style, onPressed: enabled ? open : null, child: icon)
                : OutlinedButton(style: style, onPressed: enabled ? open : null, child: icon),
          ),
        );
      },
    );
  }
}

/// Hear a device here without its screen ("Listen"), until clicked again.
class _ListenButton extends StatelessWidget {
  const _ListenButton({required this.peer});
  final PeerView peer;

  @override
  Widget build(BuildContext context) {
    final l = Listening.instance;
    final on = l.isOn(peer.id);
    final claimed = on && l.isClaimed(peer.id);
    final playing = l.isPlaying(peer.id) || claimed;
    final problem = l.problem(peer.id);
    final starting = on && !playing && problem == null;
    final color = !on
        ? AppColors.text
        : problem != null
            ? AppColors.warningText
            : AppColors.accentBright;
    return IconButton.outlined(
      tooltip: !on
          ? 'Listen: hear ${peer.name} here, without its screen'
          : problem ??
              (claimed
                  ? 'Its open screen plays the sound now (click to stop listening)'
                  : playing
                      ? 'Hearing ${peer.name} (click to stop)'
                      : 'Starting the sound… (click to cancel)'),
      style: IconButton.styleFrom(
        side: BorderSide(
            color: !on
                ? AppColors.borderStrong
                : problem != null
                    ? AppColors.warning
                    : AppColors.accent),
        backgroundColor: on && problem == null ? AppColors.accentSoft : null,
        minimumSize: const Size(40, 40),
        foregroundColor: color,
      ),
      onPressed: () => l.toggle(peer),
      icon: starting
          ? SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: color))
          : Icon(
              problem != null
                  ? Icons.headset_off_outlined
                  : on
                      ? Icons.headphones
                      : Icons.headphones_outlined,
              size: 20),
    );
  }
}

IconData _batteryIcon(int level, bool charging) {
  if (charging) return Icons.battery_charging_full;
  if (level >= 95) return Icons.battery_full;
  const bars = [
    Icons.battery_0_bar,
    Icons.battery_1_bar,
    Icons.battery_2_bar,
    Icons.battery_3_bar,
    Icons.battery_4_bar,
    Icons.battery_5_bar,
    Icons.battery_6_bar,
  ];
  return bars[(level * 7 ~/ 100).clamp(0, 6)];
}

/// A round tick: picks the device for "send to several" / "open several screens".
class _SelectToggle extends StatelessWidget {
  const _SelectToggle({required this.selected, required this.onTap});
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => IconButton(
        tooltip: selected ? 'Deselect' : 'Select',
        onPressed: onTap,
        icon: AnimatedContainer(
          duration: const Duration(milliseconds: 120),
          width: 20,
          height: 20,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: selected ? AppColors.accent : Colors.transparent,
            border: Border.all(color: selected ? AppColors.accent : AppColors.borderStrong, width: 1.6),
          ),
          child: selected ? const Icon(Icons.check, size: 14, color: Colors.white) : null,
        ),
      );
}

/// An unpaired device found on this network or cable.
class NearbyTile extends StatelessWidget {
  const NearbyTile({super.key, required this.n});
  final Map<String, dynamic> n;

  @override
  Widget build(BuildContext context) {
    final usb = n['usb'] == true;
    final name = n['name'] as String? ?? 'Device';
    return SettingsTile(
      title: name,
      subtitle: usb ? 'USB cable' : '${n['address']}',
      icon: platformIcon(n['platform'] as String? ?? ''),
      iconTone: Tone.neutral,
      trailing: FilledButton.tonal(
        onPressed: () => startPairing(context, n['address'] as String, (n['port'] as num).toInt(), name),
        child: const Text('Pair'),
      ),
    );
  }
}
