import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import 'app_state.dart';
import 'core/constants.dart';
import 'ui/components.dart';
import 'ui/home_screen.dart';
import 'ui/pairing.dart';
import 'ui/theme.dart';
import 'ui/viewer/desktop_viewer.dart';
import 'ui/widgets.dart';

final navigatorKey = GlobalKey<NavigatorState>();
final messengerKey = GlobalKey<ScaffoldMessengerState>();

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  final startHidden = args.contains('--minimized');
  if (Platform.isWindows) {
    await windowManager.ensureInitialized();
    const opts = WindowOptions(
      size: Size(1060, 780),
      minimumSize: Size(420, 560),
      center: true,
      title: 'Ecosystem',
      backgroundColor: AppColors.bg,
    );
    unawaited(windowManager.waitUntilReadyToShow(opts, () async {
      if (!startHidden) {
        await windowManager.show();
        if (await windowManager.isMinimized()) await windowManager.restore();
        await windowManager.focus();
      }
    }));
    await windowManager.setPreventClose(true);
    // Files from Explorer's "Send to -> Ecosystem" while we're already running.
    const MethodChannel('ecosystem/windows').setMethodCallHandler((call) async {
      if (call.method == 'openFiles') {
        await windowManager.show();
        await windowManager.focus();
        AppState.instance.offerFiles((call.arguments as String).split('\n'));
      }
      return null;
    });
  }
  runApp(const EcosystemApp());
  unawaited(AppState.instance.init().then((_) {
    // ...or the files we were started with.
    AppState.instance.offerFiles(args.where((a) => !a.startsWith('--')).toList());
    // --open=<device name or id> [--mode=wired|wireless|remote]: straight to that screen (desktop shortcuts).
    final open = args.where((a) => a.startsWith('--open=')).map((a) => a.substring(7)).firstOrNull;
    if (open != null && Platform.isWindows) unawaited(_openAtStart(open, args));
  }));
}

Future<void> _openAtStart(String who, List<String> args) async {
  final app = AppState.instance;
  final mode = args.where((a) => a.startsWith('--mode=')).map((a) => a.substring(7)).firstOrNull;
  if (mode == 'remote') {
    app.chooseMode('remote');
  } else if (mode == 'wired' || mode == 'wireless') {
    app.chooseMode('local', localKind: mode);
  }
  for (var i = 0; i < 40; i++) {
    final p = app.peers.where((p) => p.id == who || p.name.toLowerCase() == who.toLowerCase()).firstOrNull;
    final nav = navigatorKey.currentState;
    if (p != null && nav != null && app.available(p.id)) {
      HomeScreen.page.value = 0;
      DesktopViewerScreen.show(nav, p);
      return;
    }
    await Future<void>.delayed(const Duration(milliseconds: 500));
  }
}

class EcosystemApp extends StatelessWidget {
  const EcosystemApp({super.key});

  static final _theme = buildAppTheme();

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Ecosystem',
      debugShowCheckedModeBanner: false,
      navigatorKey: navigatorKey,
      scaffoldMessengerKey: messengerKey,
      theme: _theme,
      darkTheme: _theme,
      themeMode: ThemeMode.dark,
      home: const _Root(),
    );
  }
}

class _Root extends StatefulWidget {
  const _Root();

  @override
  State<_Root> createState() => _RootState();
}

class _RootState extends State<_Root> with WindowListener, TrayListener {
  final app = AppState.instance;
  final _subs = <StreamSubscription<dynamic>>[];

  @override
  void initState() {
    super.initState();
    _subs.add(app.toasts.listen((m) => messengerKey.currentState
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(m)))));
    _subs.add(app.pairEvents.listen((e) async {
      if (e['type'] != 'request') return;
      if (Platform.isWindows) {
        await windowManager.show();
        await windowManager.focus();
      }
      final ctx = navigatorKey.currentContext;
      if (ctx != null && ctx.mounted) await showPairRequest(ctx, e);
    }));
    _subs.add(app.sharedFiles.listen(_chooseTarget));
    if (Platform.isWindows) {
      windowManager.addListener(this);
      trayManager.addListener(this);
      _setupTray();
      app.addListener(_trayChanged);
    }
  }

  @override
  void dispose() {
    for (final s in _subs) {
      s.cancel();
    }
    if (Platform.isWindows) {
      windowManager.removeListener(this);
      trayManager.removeListener(this);
      app.removeListener(_trayChanged);
    }
    super.dispose();
  }

  Future<void> _setupTray() async {
    try {
      await trayManager.setIcon('assets/tray.ico');
      await trayManager.setToolTip('Ecosystem');
    } catch (_) {}
    _traySig = '';
    _trayChanged();
  }

  String _traySig = '';

  /// The tray menu lists the devices reachable right now: rebuilt when they change.
  void _trayChanged() {
    final route = app.selectedRoute;
    final reachable = app.peers.where((p) => app.available(p.id)).toList();
    final sig = '${route.name}|${reachable.map((p) => '${p.id}=${p.name}').join(',')}';
    if (sig == _traySig) return;
    _traySig = sig;
    final menu = Menu(items: [
      MenuItem(key: 'show', label: 'Open Ecosystem'),
      MenuItem.separator(),
      if (reachable.isEmpty)
        MenuItem(label: 'No device reachable (${route.title})', disabled: true)
      else
        for (final p in reachable) MenuItem(key: 'connect:${p.id}', label: 'Connect to ${p.name}'),
      MenuItem.submenu(
        label: 'Connection: ${route.title}',
        submenu: Menu(items: [
          for (final r in const [NetRoute.wireless, NetRoute.wired, NetRoute.remote])
            MenuItem.checkbox(key: 'route:${r.name}', label: '${r.title} (${r.means})', checked: r == route),
        ]),
      ),
      MenuItem.separator(),
      MenuItem(key: 'quit', label: 'Quit Ecosystem'),
    ]);
    final n = reachable.length;
    unawaited(() async {
      try {
        await trayManager.setContextMenu(menu);
        await trayManager.setToolTip(
            n == 0 ? 'Ecosystem' : 'Ecosystem · $n device${n == 1 ? '' : 's'} reachable (${route.title})');
      } catch (_) {}
    }());
  }

  Future<void> _quit() async {
    await app.shutdown();
    await trayManager.destroy();
    await windowManager.setPreventClose(false);
    await windowManager.destroy();
    exit(0);
  }

  @override
  void onWindowClose() async {
    if (app.ui.minimizeToTray) {
      await windowManager.hide();
      if (!_hintShown) {
        _hintShown = true;
        app.toast('Ecosystem keeps running in the tray so your devices can connect');
      }
    } else {
      await _quit();
    }
  }

  bool _hintShown = false;

  @override
  void onTrayIconMouseDown() async {
    await windowManager.show();
    await windowManager.focus();
  }

  @override
  void onTrayIconRightMouseDown() => trayManager.popUpContextMenu();

  @override
  void onTrayMenuItemClick(MenuItem item) async {
    final key = item.key ?? '';
    if (key == 'show') {
      await windowManager.show();
      await windowManager.focus();
    } else if (key == 'quit') {
      await _quit();
    } else if (key.startsWith('connect:')) {
      final p = app.peers.where((p) => p.id == key.substring(8)).firstOrNull;
      final nav = navigatorKey.currentState;
      if (p == null || nav == null) return;
      await windowManager.show();
      await windowManager.focus();
      HomeScreen.page.value = 0;
      DesktopViewerScreen.show(nav, p);
    } else if (key.startsWith('route:')) {
      switch (key.substring(6)) {
        case 'wireless':
          app.chooseMode('local', localKind: 'wireless');
        case 'wired':
          app.chooseMode('local', localKind: 'wired');
        case 'remote':
          app.chooseMode('remote');
      }
    }
  }

  /// Files shared to Ecosystem from another Android app: pick a device.
  Future<void> _chooseTarget(List<String> paths) async {
    for (var i = 0; i < 50 && !app.ready; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    final ctx = navigatorKey.currentContext;
    if (ctx == null || !ctx.mounted || paths.isEmpty) return;
    final peers = app.peers;
    final id = await showModalBottomSheet<String>(
      context: ctx,
      builder: (c) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(Space.lg, 0, Space.lg, Space.lg),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Text('Send ${paths.length} file(s) to…', style: Theme.of(c).textTheme.titleLarge),
            const SizedBox(height: Space.md),
            if (peers.isEmpty)
              const EmptyState(icon: Icons.devices_other_outlined, title: 'No paired devices yet', message: 'Pair one first.')
            else
              SettingsGroup(children: [
                for (final p in peers)
                  SettingsTile(
                    icon: platformIcon(p.platform),
                    iconTone: app.available(p.id) ? Tone.accent : Tone.neutral,
                    title: p.name,
                    subtitle: app.available(p.id) ? 'Reachable now' : 'Not reachable on the current connection',
                    trailing: const Icon(Icons.chevron_right, color: AppColors.textFaint),
                    onTap: () => Navigator.pop(c, p.id),
                  ),
              ]),
          ]),
        ),
      ),
    );
    if (id == null) return;
    try {
      await app.sendFiles(id, paths);
      app.toast('Sending ${paths.length} file(s)…');
    } catch (e) {
      app.toast(e.toString().replaceFirst('Exception: ', ''));
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: app,
      builder: (context, _) {
        if (app.fatal != null) {
          return Scaffold(
            body: EmptyState(
              icon: Icons.error_outline,
              tone: Tone.warning,
              title: 'Ecosystem couldn’t start',
              message: app.fatal!,
            ),
          );
        }
        if (!app.ready) {
          return Scaffold(
            body: Center(
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                const BrandMark(size: 56, showName: false),
                const SizedBox(height: Space.xl),
                const SizedBox(width: 140, child: LinearProgressIndicator(minHeight: 3)),
                const SizedBox(height: Space.lg),
                Text('Starting Ecosystem…', style: Theme.of(context).textTheme.bodyMedium?.copyWith(color: AppColors.textMuted)),
              ]),
            ),
          );
        }
        return const HomeScreen();
      },
    );
  }
}
