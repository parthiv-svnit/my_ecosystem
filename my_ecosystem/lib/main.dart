import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:tray_manager/tray_manager.dart';
import 'package:window_manager/window_manager.dart';

import 'app_state.dart';
import 'ui/home_screen.dart';
import 'ui/pairing.dart';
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
      backgroundColor: Color(0xFF0F1115),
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
    if (p != null && app.available(p.id)) {
      navigatorKey.currentState?.push(MaterialPageRoute(builder: (_) => const DevicesScreen()));
      navigatorKey.currentState?.push(MaterialPageRoute(builder: (_) => DesktopViewerScreen(peers: [p])));
      return;
    }
    await Future<void>.delayed(const Duration(milliseconds: 500));
  }
}

class EcosystemApp extends StatelessWidget {
  const EcosystemApp({super.key});

  @override
  Widget build(BuildContext context) {
    final scheme = ColorScheme.fromSeed(
      seedColor: const Color(0xFF6366F1),
      brightness: Brightness.dark,
      surface: const Color(0xFF0F1115),
    );
    return MaterialApp(
      title: 'Ecosystem',
      debugShowCheckedModeBanner: false,
      navigatorKey: navigatorKey,
      scaffoldMessengerKey: messengerKey,
      theme: ThemeData(
        colorScheme: scheme,
        useMaterial3: true,
        scaffoldBackgroundColor: const Color(0xFF0F1115),
        appBarTheme: const AppBarTheme(backgroundColor: Color(0xFF0F1115), surfaceTintColor: Colors.transparent),
        cardTheme: CardThemeData(
          color: const Color(0xFF1C1D24),
          surfaceTintColor: Colors.transparent,
          elevation: 0,
          margin: EdgeInsets.zero,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        ),
        snackBarTheme: const SnackBarThemeData(behavior: SnackBarBehavior.floating),
      ),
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
    }
    super.dispose();
  }

  Future<void> _setupTray() async {
    try {
      await trayManager.setIcon('assets/tray.ico');
      await trayManager.setToolTip('Ecosystem');
      await trayManager.setContextMenu(Menu(items: [
        MenuItem(key: 'show', label: 'Open Ecosystem'),
        MenuItem.separator(),
        MenuItem(key: 'quit', label: 'Quit Ecosystem'),
      ]));
    } catch (_) {}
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
    if (item.key == 'show') {
      await windowManager.show();
      await windowManager.focus();
    } else if (item.key == 'quit') {
      await _quit();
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
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(title: Text('Send ${paths.length} file(s) to…', style: const TextStyle(fontWeight: FontWeight.w600))),
          if (peers.isEmpty) const ListTile(title: Text('No paired devices yet — pair one first.')),
          for (final p in peers)
            ListTile(
              leading: Icon(platformIcon(p.platform)),
              title: Text(p.name),
              subtitle: Text(app.available(p.id) ? 'Available' : 'Not reachable in the current mode'),
              onTap: () => Navigator.pop(c, p.id),
            ),
        ]),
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
            body: Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.error_outline, size: 48, color: Colors.orangeAccent),
                  const SizedBox(height: 14),
                  Text(app.fatal!, textAlign: TextAlign.center),
                ]),
              ),
            ),
          );
        }
        if (!app.ready) {
          return const Scaffold(
            body: Center(
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.hub_outlined, size: 56, color: accent),
                SizedBox(height: 18),
                CircularProgressIndicator(),
                SizedBox(height: 14),
                Text('Starting Ecosystem…'),
              ]),
            ),
          );
        }
        return const HomeScreen();
      },
    );
  }
}
