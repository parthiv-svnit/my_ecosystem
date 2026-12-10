// Renders the main screens with sample devices and transfers, at desktop and phone sizes:
// a layout that overflows fails the test.
//
// To look at them, render with real fonts into a folder:
//   ECO_SHOTS=<folder> flutter test test/ui_screens_test.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:my_ecosystem/app_state.dart';
import 'package:my_ecosystem/core/constants.dart';
import 'package:my_ecosystem/core/node/isolate.dart';
import 'package:my_ecosystem/core/quickdrop.dart';
import 'package:my_ecosystem/ui/components.dart';
import 'package:my_ecosystem/ui/files_screen.dart';
import 'package:my_ecosystem/ui/find_screen.dart';
import 'package:my_ecosystem/ui/home_screen.dart';
import 'package:my_ecosystem/ui/media_preview.dart';
import 'package:my_ecosystem/ui/pairing.dart';
import 'package:my_ecosystem/ui/quickdrop_screen.dart';
import 'package:my_ecosystem/ui/theme.dart';
import 'package:my_ecosystem/ui/viewer/desktop_viewer.dart';
import 'package:my_ecosystem/ui/viewer/dex_pad_screen.dart';
import 'package:my_ecosystem/ui/webcam_screen.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Stands in for the node isolate: answers the calls the screens make on their own.
class _FakeNode implements NodeHandle {
  @override
  final Map<String, dynamic> initialState = const {};

  @override
  Stream<NodeEvent> get events => const Stream.empty();

  @override
  Future<dynamic> call(String method, [Map<String, dynamic> args = const {}]) async => switch (method) {
        'probeAll' => {
            'reach': <String, bool>{},
            'status': {
              'p1': {'battery': 76, 'charging': true},
              'p3': {'battery': 12, 'charging': false},
            },
          },
        'files' => _files((args['req'] as Map).cast<String, dynamic>()),
        _ => null,
      };

  /// A phone's storage, as the Files screen asks for it.
  static Map<String, dynamic> _files(Map<String, dynamic> req) {
    const root = '/storage/emulated/0';
    final t = DateTime(2026, 12, 7, 18, 15).millisecondsSinceEpoch;
    Map<String, dynamic> e(String name, {int size = 0, bool dir = false, int ago = 0}) =>
        {'name': name, 'path': '$root/DCIM/$name', 'dir': dir, 'size': size, 'mtime': t - ago * 3600000};
    return switch (req['op']) {
      'roots' => {
          'ok': true,
          'roots': [
            {'kind': 'inbox', 'name': 'Received files', 'path': '$root/Download/Ecosystem'},
            {'kind': 'drive', 'name': 'Internal storage', 'path': root},
            {'kind': 'folder', 'name': 'Camera', 'path': '$root/DCIM/Camera'},
          ],
        },
      'list' => {
          'ok': true,
          'path': req['path'],
          'entries': [
            e('Camera', dir: true, ago: 2),
            e('Screenshots', dir: true, ago: 30),
            e('IMG_20261207_181512.jpg', size: 4400000, ago: 1),
            e('Trip to Goa.mp4', size: 1300000000, ago: 90),
            e('Invoice-2026-11.pdf', size: 230000, ago: 400),
            e('notes.txt', size: 2100, ago: 5),
            e('Presentation final v3.pptx', size: 12600000, ago: 48),
          ],
        },
      _ => {'ok': true},
    };
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A file on "the phone", read from memory (what a preview asks for is noted).
class _MemFile extends RemoteFile {
  _MemFile(String path, this.data) : super(peerId: 'p1', path: path, name: path.split('/').last, size: data.length);
  final Uint8List data;
  final asked = <(int, int)>[];

  @override
  Stream<Uint8List> range(int off, int len) async* {
    asked.add((off, len));
    yield Uint8List.sublistView(data, off, off + len);
  }
}

const _shotKey = ValueKey('shot');
final _shots = Platform.environment['ECO_SHOTS'] ?? '';

Future<void> _seed({bool sessions = false}) async {
  SharedPreferences.setMockInitialValues({});
  final app = AppState.instance
    ..node = _FakeNode()
    ..ready = true
    ..appVersion = '1.0.0'
    ..debugPrefs = await SharedPreferences.getInstance();
  app.ui
    ..mode = 'local'
    ..localKind = 'wireless';
  app.reach.clear();
  app.selected.clear();
  app.hostStatus = {};
  app.ui
    ..webcamPeer = null
    ..webcamFacing = 'front'
    ..webcamMirror = false
    ..webcamTurn = 0;
  app.webcam = const {'state': 'off'};
  app.webcamInfo = const {};
  app.micPeer = null;
  app.micState = const {};
  app.state = {
    'me': {'id': 'me', 'name': 'Studio PC', 'platform': 'windows', 'fp': 'ab12cd34ef56'},
    'peers': [
      {'id': 'p1', 'name': 'Pixel 8 Pro', 'platform': 'android'},
      {
        'id': 'p2',
        'name': 'Office laptop',
        'platform': 'windows',
        'lastSeen': DateTime.now().subtract(const Duration(hours: 3)).millisecondsSinceEpoch,
      },
      {'id': 'p3', 'name': 'Galaxy Tab S9 Ultra (living room)', 'platform': 'android'},
    ],
    'wireless': {'p1': '192.168.1.20', 'p3': '192.168.1.23'},
    'wired': ['p1'],
    'direct': ['p1'],
    'nearby': [
      {'name': 'Moto G Power', 'platform': 'android', 'address': '192.168.1.31', 'port': 47800},
    ],
    'settings': {
      'name': 'Studio PC',
      'receiveDir': r'C:\Users\me\Downloads\Ecosystem',
      'allowControl': true,
      'allowBrowse': true,
      'lanes': 4,
    },
    'sessions': [
      if (sessions) {'peer': 'p2', 'peerName': 'Office laptop', 'kind': 'control'},
    ],
  };
  app.transfers
    ..clear()
    ..addAll({
      't1': {
        'id': 't1',
        'state': 'running',
        'direction': 'receive',
        'peerName': 'Pixel 8 Pro',
        'files': 3,
        'current': 'IMG_20261207_181512.jpg',
        'done': 41000000,
        'total': 96000000,
        'speed': 11800000,
      },
      't2': {
        'id': 't2',
        'state': 'done',
        'direction': 'send',
        'peerName': 'Office laptop',
        'files': 1,
        'done': 2400000000,
        'total': 2400000000,
        'speed': 54000000,
      },
      't3': {
        'id': 't3',
        'state': 'failed',
        'direction': 'send',
        'peer': 'p3',
        'sources': ['C:/Users/me/Videos/Trip to Goa.mp4', 'C:/Users/me/Videos/Trip to Goa (2).mp4'],
        'peerName': 'Galaxy Tab S9 Ultra (living room)',
        'files': 2,
        'done': 0,
        'total': 5300000,
        'error': 'connection lost',
      },
    });
}

Future<void> _loadFonts() async {
  final root = Platform.environment['FLUTTER_ROOT'] ?? 'C:/src/flutter';
  final m = '$root/bin/cache/artifacts/material_fonts';
  Future<void> family(String name, List<String> files) async {
    final loader = FontLoader(name);
    for (final f in files) {
      if (File(f).existsSync()) loader.addFont(File(f).readAsBytes().then((b) => ByteData.sublistView(b)));
    }
    await loader.load();
  }

  await family('Roboto', ['$m/roboto-regular.ttf', '$m/roboto-medium.ttf', '$m/roboto-bold.ttf']);
  await family('MaterialIcons', ['$m/materialicons-regular.otf']);
  await family('Segoe UI', ['C:/Windows/Fonts/segoeui.ttf', 'C:/Windows/Fonts/seguisb.ttf', 'C:/Windows/Fonts/segoeuib.ttf']);
}

Future<void> _save(WidgetTester tester, String name) async {
  if (_shots.isEmpty) return;
  final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(_shotKey));
  await tester.runAsync(() async {
    final image = await boundary.toImage();
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    await File('$_shots/$name.png').writeAsBytes(png!.buffer.asUint8List());
  });
}

enum _Form {
  desktop(Size(1280, 800), onPhone: false),
  smallWindow(Size(760, 640), onPhone: false),
  phone(Size(412, 915), onPhone: true),
  phoneLandscape(Size(915, 412), onPhone: true);

  const _Form(this.size, {required this.onPhone});
  final Size size;
  final bool onPhone;
}

/// Pumps [home] in the app's theme at [form]'s size, saves a picture, then runs [then].
Future<void> _render(
  WidgetTester tester,
  String name,
  _Form form,
  Widget Function() home, {
  Future<void> Function()? then,
}) async {
  Plat.debugPhone = form.onPhone;
  debugDefaultTargetPlatformOverride = form.onPhone ? TargetPlatform.android : TargetPlatform.windows;
  tester.view.physicalSize = form.size;
  tester.view.devicePixelRatio = 1;
  try {
    await tester.pumpWidget(RepaintBoundary(
      key: _shotKey,
      child: MaterialApp(debugShowCheckedModeBanner: false, theme: buildAppTheme(), home: home()),
    ));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await _save(tester, name);
    if (then != null) await then();
  } finally {
    // dispose the screens (and their timers) before the checks at the end of the test
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    debugDefaultTargetPlatformOverride = null;
    Plat.debugPhone = null;
    tester.view.reset();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    if (_shots.isNotEmpty) await _loadFonts();
  });
  setUp(_seed);

  for (final form in _Form.values) {
    final tag = form.name;
    testWidgets('devices ($tag)', (tester) async {
      HomeScreen.page.value = 0;
      await _render(tester, '${tag}_devices', form, () => const HomeScreen(), then: () async {
        expect(find.text('Pixel 8 Pro'), findsWidgets);
        // every card's Connect button shows its whole word, not "Conn…" (measured with
        // the real fonts only: the test font's square letters are far wider)
        final connect = find.text('Connect');
        expect(connect, findsWidgets);
        if (_shots.isNotEmpty) {
          for (final e in connect.evaluate()) {
            expect((e.renderObject! as RenderParagraph).didExceedMaxLines, isFalse);
          }
        }
      });
    });

    testWidgets('transfers ($tag)', (tester) async {
      HomeScreen.page.value = 1;
      await _render(tester, '${tag}_transfers', form, () => const HomeScreen(), then: () async {
        expect(find.textContaining('IMG_20261207'), findsOneWidget);
      });
    });

    testWidgets('settings ($tag)', (tester) async {
      HomeScreen.page.value = 2;
      await _render(tester, '${tag}_settings', form, () => const HomeScreen(), then: () async {
        // the whole page lays out, down to the bottom
        await tester.scrollUntilVisible(find.text('Ecosystem 1.0.0'), 300,
            scrollable: find.byType(Scrollable).last);
        await tester.pump(const Duration(milliseconds: 500));
        await _save(tester, '${tag}_settings_end');
      });
    });

    testWidgets('pair a device ($tag)', (tester) async {
      await _render(tester, '${tag}_pair', form, () => const AddDeviceScreen(), then: () async {
        // this device's own address comes from the system: let that real lookup finish
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 500)));
        await tester.pump();
        await _save(tester, '${tag}_pair_own_address');
      });
    });
  }

  testWidgets('a device asks to pair (desktop)', (tester) async {
    HomeScreen.page.value = 0;
    await _render(tester, 'desktop_pair_request', _Form.desktop, () => const HomeScreen(), then: () async {
      unawaited(showPairRequest(tester.element(find.byType(DevicesScreen)), {
        'req': 'r1',
        'name': 'Pixel 8 Pro',
        'platform': 'android',
        'code': '482 913',
      }));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await _save(tester, 'desktop_pair_request');
      await tester.tap(find.text('Decline'));
      await tester.pump(const Duration(milliseconds: 400));
    });
  });

  testWidgets('the Local / Wired / Remote switch follows a click (desktop)', (tester) async {
    HomeScreen.page.value = 0;
    final app = AppState.instance;
    Future<void> pick(String label) async {
      await tester.tap(find.text(label));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
    }

    await _render(tester, 'desktop_switch', _Form.desktop, () => const HomeScreen(), then: () async {
      await pick('Wired');
      expect(app.selectedRoute, NetRoute.wired);
      expect(find.text('Connected by USB'), findsOneWidget);
      expect(find.text('Not plugged in'), findsNWidgets(2));
      await _save(tester, 'desktop_wired');
      await pick('Remote');
      expect(app.selectedRoute, NetRoute.remote);
      expect(find.text('Offline'), findsNWidgets(3));
      await _save(tester, 'desktop_remote');
      await pick('Local');
      expect(app.selectedRoute, NetRoute.wireless);
      expect(find.text('On this network'), findsNWidgets(2));
    });
  });

  testWidgets('the switch on a phone (phone)', (tester) async {
    HomeScreen.page.value = 0;
    await _render(tester, 'phone_switch', _Form.phone, () => const HomeScreen(), then: () async {
      await tester.tap(find.text('Wired'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(AppState.instance.selectedRoute, NetRoute.wired);
      await _save(tester, 'phone_wired');
    });
  });

  testWidgets('clicking a device opens its screen (desktop)', (tester) async {
    HomeScreen.page.value = 0;
    await _render(tester, 'desktop_click', _Form.desktop, () => const HomeScreen(), then: () async {
      await tester.tap(find.text('Galaxy Tab S9 Ultra (living room)'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(DesktopViewerScreen), findsOneWidget);
      await _save(tester, 'desktop_viewer_connecting');
    });
  });

  testWidgets('F11 leaves DeX full screen, even with the keyboard on the picture (desktop viewer)', (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    const window = MethodChannel('window_manager');
    final full = <Object?>[];
    messenger.setMockMethodCallHandler(window, (call) async {
      if (call.method == 'setFullScreen') full.add((call.arguments as Map)['isFullScreen']);
      return null;
    });
    try {
      final peer = AppState.instance.peers.firstWhere((p) => p.id == 'p1');
      await _render(tester, 'desktop_dex_fullscreen', _Form.desktop,
          () => DesktopViewerScreen(peers: [peer], dex: true), then: () async {
        await tester.tap(find.byTooltip('Full screen (F11)'));
        await tester.pump();
        expect(full, [true]);
        expect(find.byTooltip('Back to devices'), findsNothing); // the picture only

        // F11 isn't sent to the phone: it leaves full screen, and enters it again
        await tester.sendKeyEvent(LogicalKeyboardKey.f11);
        await tester.pump();
        expect(full, [true, false]);
        expect(find.byTooltip('Back to devices'), findsOneWidget);
        await tester.sendKeyEvent(LogicalKeyboardKey.f11);
        await tester.pump();
        expect(full, [true, false, true]);
      });
    } finally {
      messenger.setMockMethodCallHandler(window, null);
    }
  });

  testWidgets('a phone screen is shown as a phone (desktop viewer)', (tester) async {
    final s = ScreenSession(PeerView({'id': 'p1', 'name': 'Pixel 8 Pro', 'platform': 'android'}))
      ..status = 'Tap “Start now” on Pixel 8 Pro to share its screen.';
    await _render(tester, 'desktop_phone_frame', _Form.desktop,
        () => Scaffold(body: SessionView(session: s, compact: false)));
    await _render(tester, 'desktop_phone_frame_grid', _Form.smallWindow,
        () => Scaffold(body: SessionView(session: s, compact: true)));
  });

  testWidgets('someone is connected to this device (phone)', (tester) async {
    await _seed(sessions: true);
    HomeScreen.page.value = 0;
    await _render(tester, 'phone_session', _Form.phone, () => const HomeScreen());
  });

  testWidgets('Back on Settings goes to Devices first (phone)', (tester) async {
    HomeScreen.page.value = 2;
    await _render(tester, 'phone_back', _Form.phone, () => const HomeScreen(), then: () async {
      await tester.binding.handlePopRoute();
      await tester.pump();
      expect(HomeScreen.page.value, 0);
      expect(find.text('Pixel 8 Pro'), findsWidgets);
    });
  });

  for (final form in [_Form.desktop, _Form.phone]) {
    testWidgets('files: drives, a folder, sort, filter, select (${form.name})', (tester) async {
      final peer = AppState.instance.peers.firstWhere((p) => p.id == 'p1');
      await _render(tester, '${form.name}_files_roots', form, () => FilesScreen(peer: peer), then: () async {
        expect(find.text('Internal storage'), findsOneWidget);
        await tester.tap(find.text('Camera'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        // folders first, then by name; the summary counts what's there
        expect(find.text('Trip to Goa.mp4'), findsOneWidget);
        expect(find.textContaining('2 folders · 5 files'), findsOneWidget);
        await _save(tester, '${form.name}_files_folder');

        if (form.onPhone) {
          await tester.tap(find.byTooltip('Sort'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          await tester.tap(find.byWidgetPredicate((w) => w is CheckedPopupMenuItem && (w.child as Text).data == 'Largest'));
        } else {
          await tester.tap(find.text('Size')); // a wide window sorts by its column headers
        }
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        final big = tester.getTopLeft(find.text('Trip to Goa.mp4')).dy;
        final small = tester.getTopLeft(find.text('notes.txt')).dy;
        expect(big, lessThan(small));

        await tester.tap(find.byIcon(Icons.search));
        await tester.pump();
        await tester.enterText(find.byType(TextField), 'pdf');
        await tester.pump();
        expect(find.text('Invoice-2026-11.pdf'), findsOneWidget);
        expect(find.text('notes.txt'), findsNothing);
        expect(find.text('1 of 7 match'), findsOneWidget);
        await _save(tester, '${form.name}_files_filter');

        await tester.tap(find.byTooltip('Close filter'));
        await tester.pump();
        await tester.longPress(find.text('notes.txt'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300)); // the checkbox animates in
        expect(find.text('1 selected'), findsOneWidget);
        expect(find.text('Download 1'), findsOneWidget);
        await _save(tester, '${form.name}_files_selected');
      });
    });
  }

  for (final form in [_Form.desktop, _Form.phone]) {
    testWidgets('find a phone: its last known place while it is out of reach (${form.name})', (tester) async {
      final app = AppState.instance;
      await app.saveLastLocation('p1', {
        'lat': 23.0225,
        'lng': 72.5714,
        'acc': 12.0,
        'time': DateTime.now().subtract(const Duration(minutes: 7)).millisecondsSinceEpoch,
        'provider': 'gps',
      });
      final peer = app.peers.firstWhere((p) => p.id == 'p1');
      await _render(tester, '${form.name}_find', form, () => FindScreen(peer: peer), then: () async {
        expect(find.text('Find Pixel 8 Pro'), findsOneWidget);
        expect(find.text('23.022500, 72.571400'), findsOneWidget);
        expect(find.text('Last known'), findsOneWidget);
        expect(find.text('Open in Maps'), findsOneWidget);
        await tester.scrollUntilVisible(find.text('Microphone'), 300, scrollable: find.byType(Scrollable).last);
        await tester.pump();
        await _save(tester, '${form.name}_find_end');
      });
    });
  }

  for (final form in [_Form.desktop, _Form.phone]) {
    testWidgets('QuickDrop: a QR code and address for any browser on the network (${form.name})', (tester) async {
      final dir = (await tester.runAsync(() => Directory.systemTemp.createTemp('qd_ui')))!;
      final photo = File('${dir.path}/IMG_20261207_181512.jpg');
      final notes = File('${dir.path}/notes.txt');
      await tester.runAsync(() async {
        await photo.writeAsBytes(List.filled(4096, 7));
        await notes.writeAsString('hello');
      });
      try {
        await _render(tester, '${form.name}_quickdrop', form, () => QuickDropScreen(paths: [photo.path, notes.path]),
            then: () async {
          // the server starts and this device's addresses are looked up for real
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 800)));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 300));
          expect(QuickDrop.instance.running, isTrue);
          expect(find.text('IMG_20261207_181512.jpg'), findsOneWidget);
          expect(find.text('SHARED (2)'), findsOneWidget);
          if (QuickDrop.instance.addresses.isNotEmpty) {
            expect(find.byType(QrImageView), findsOneWidget);
            expect(find.text('${QuickDrop.instance.addresses.first}:${QuickDrop.instance.port}'), findsOneWidget);
          }
          await _save(tester, '${form.name}_quickdrop');
        });
        expect(QuickDrop.instance.running, isFalse); // leaving the page stops sharing
      } finally {
        await tester.runAsync(() => dir.delete(recursive: true));
      }
    });
  }

  testWidgets('swiping the device list sideways switches Local / Wired / Remote (phone)', (tester) async {
    final app = AppState.instance;
    HomeScreen.page.value = 0;
    await _render(tester, 'phone_swipe', _Form.phone, () => const HomeScreen(), then: () async {
      Future<void> swipe(double dx) async {
        await tester.fling(find.textContaining('MY DEVICES'), Offset(dx, 0), 1200);
        for (var i = 0; i < 12; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
      }

      expect(app.selectedRoute, NetRoute.wireless);
      await swipe(-260); // to the left: the next route
      expect(app.selectedRoute, NetRoute.wired);
      await swipe(-260);
      expect(app.selectedRoute, NetRoute.remote);
      await swipe(-260); // nothing after Remote: stays
      expect(app.selectedRoute, NetRoute.remote);
      await swipe(260); // and back
      expect(app.selectedRoute, NetRoute.wired);
      // a short slow nudge springs back
      final g = await tester.startGesture(tester.getCenter(find.textContaining('MY DEVICES')));
      for (var i = 0; i < 6; i++) {
        await g.moveBy(const Offset(-8, 0));
        await tester.pump(const Duration(milliseconds: 60));
      }
      await g.up();
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(app.selectedRoute, NetRoute.wired);
      expect(tester.getTopLeft(find.textContaining('MY DEVICES')).dx, lessThan(40)); // back in place
    });
    app.chooseMode('local', localKind: 'wireless');
  });

  testWidgets('a mouse drag on the device list doesn’t switch the route (desktop)', (tester) async {
    final app = AppState.instance;
    HomeScreen.page.value = 0;
    await _render(tester, 'desktop_swipe', _Form.desktop, () => const HomeScreen(), then: () async {
      final g = await tester.startGesture(tester.getCenter(find.textContaining('MY DEVICES')),
          kind: ui.PointerDeviceKind.mouse);
      for (var i = 0; i < 10; i++) {
        await g.moveBy(const Offset(-40, 0));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await g.up();
      await tester.pump(const Duration(milliseconds: 400));
      expect(app.selectedRoute, NetRoute.wireless);
    });
  });

  testWidgets('the mouse wheel scrolls a centred page from its side margins (desktop)', (tester) async {
    HomeScreen.page.value = 2;
    await _render(tester, 'desktop_settings_margin', _Form.desktop, () => const HomeScreen(), then: () async {
      final header = find.text('This device, sharing, connections and the picture.');
      final area = tester.getRect(find.ancestor(of: header, matching: find.byType(CenteredListView)));
      final pos = tester.state<ScrollableState>(find.ancestor(of: header, matching: find.byType(Scrollable)).first).position;
      expect(pos.pixels, 0);
      // beside the 780-wide column, not on it
      final margin = Offset(area.right - 20, area.center.dy);
      expect(margin.dx, greaterThan(area.center.dx + 780 / 2));
      final mouse = TestPointer(1, ui.PointerDeviceKind.mouse);
      await tester.sendEventToBinding(mouse.hover(margin));
      await tester.sendEventToBinding(mouse.scroll(const Offset(0, 240)));
      await tester.pump();
      expect(pos.pixels, greaterThan(0));
    });
    HomeScreen.page.value = 0;
  });

  for (final form in [_Form.desktop, _Form.smallWindow]) {
    testWidgets('a phone as this PC’s webcam and microphone (${form.name})', (tester) async {
      final app = AppState.instance;
      final peer = app.peers.firstWhere((p) => p.id == 'p1');
      await _render(tester, '${form.name}_webcam', form, () => WebcamScreen(peer: peer), then: () async {
        expect(find.text('Pixel 8 Pro as webcam'), findsOneWidget);
        expect(find.text('Needs a virtual audio cable'), findsOneWidget); // no VB-CABLE on this PC
        expect(find.text('Front'), findsNothing);

        await tester.tap(find.text('Use as this PC’s camera'));
        await tester.pump();
        await tester.pump();
        expect(app.ui.webcamPeer, 'p1');
        expect(find.textContaining('Pick “Ecosystem Camera” in a site or app'), findsOneWidget);
        expect(find.text('Front'), findsOneWidget);

        app.webcam = {'state': 'live', 'fps': 30};
        app.webcamInfo = {'camera': true, 'cable': 'CABLE Input (VB-Audio Virtual Cable)'};
        await app.saveUi(); // tells the screen
        await tester.pump();
        expect(find.text('Live in an app here · 30 fps'), findsOneWidget);
        expect(find.text('Use as this PC’s microphone'), findsOneWidget);
        expect(find.textContaining('into CABLE Input (VB-Audio Virtual Cable)'), findsOneWidget);
        await tester.pump(const Duration(milliseconds: 400)); // the switch slides over
        await _save(tester, '${form.name}_webcam_on');

        await tester.tap(find.text('Turn (0°)'));
        await tester.pump();
        await tester.pump();
        expect(app.ui.webcamTurn, 90);
        expect(find.text('Turn (90°)'), findsOneWidget);
      });
    });
  }

  testWidgets('a photo straight from the phone, without downloading it (desktop)', (tester) async {
    final peer = AppState.instance.peers.firstWhere((p) => p.id == 'p1');
    final png = base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==');
    final items = [
      _MemFile('/storage/emulated/0/DCIM/IMG_20261207_181512.jpg', png),
      _MemFile('/storage/emulated/0/DCIM/Trip to Goa.mp4', Uint8List(16)),
    ];
    await _render(tester, 'desktop_preview', _Form.desktop,
        () => MediaPreviewScreen(peer: peer, items: items, index: 0), then: () async {
      expect(find.text('IMG_20261207_181512.jpg'), findsOneWidget);
      expect(find.textContaining('1 of 2 · '), findsOneWidget);
      expect(find.byTooltip('Download'), findsOneWidget);
      // a mouse can't swipe: arrows to the next one (none back from the first)
      expect(find.byIcon(Icons.chevron_right), findsOneWidget);
      expect(find.byIcon(Icons.chevron_left), findsNothing);
      // read straight from the phone, whole and once; the video next to it isn't touched yet
      expect(items[0].asked, [(0, png.length)]);
      expect(items[1].asked, isEmpty);
    });
  });

  testWidgets('the phone as the trackpad of its own desktop on the PC (phone)', (tester) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    const native = MethodChannel('ecosystem/native');
    const nativeEvents = EventChannel('ecosystem/native/events');
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(native, (call) async {
      calls.add(call);
      return null; // dexPadOpen: connected
    });
    messenger.setMockStreamHandler(nativeEvents, MockStreamHandler.inline(onListen: (_, _) {}));
    try {
      await _render(tester, 'phone_dex_pad', _Form.phone, () => const DexPadScreen(), then: () async {
        expect(calls.map((c) => c.method), contains('dexPadOpen'));
        await tester.tapAt(const Offset(206, 420));
        await tester.pump(const Duration(milliseconds: 600));
        expect(calls.where((c) => c.method == 'dexPadSend').map((c) => c.arguments), contains('CLICK:LEFT'));
      });
    } finally {
      messenger.setMockMethodCallHandler(native, null);
      messenger.setMockStreamHandler(nativeEvents, null);
    }
  });

  testWidgets('settings: find this phone, and why direct access ended (phone)', (tester) async {
    final app = AppState.instance;
    app.state['settings'] = {...(app.state['settings'] as Map), 'allowFind': true};
    app.hostStatus = {
      'direct': false,
      'directState': 'restarted',
      'autoConsent': true,
      'stayAwake': true,
      'accessibility': true,
      'find': {
        'enabled': true,
        'location': true,
        'precise': true,
        'background': false,
        'location_on': true,
        'camera': true,
        'mic': false,
        'notifications': true,
      },
    };
    HomeScreen.page.value = 2;
    await _render(tester, 'phone_settings_find', _Form.phone, () => const HomeScreen(), then: () async {
      await tester.scrollUntilVisible(find.text('Ended when the phone restarted'), 300,
          scrollable: find.byType(Scrollable).last);
      expect(find.text('Keep it after unplugging'), findsOneWidget);
      await tester.scrollUntilVisible(find.text('Stay reachable with the screen off'), 300,
          scrollable: find.byType(Scrollable).last);
      await tester.drag(find.byType(Scrollable).last, const Offset(0, 420));
      await tester.pumpAndSettle();
      await _save(tester, 'phone_settings_direct');
      await tester.scrollUntilVisible(find.text('Location all the time'), 300, scrollable: find.byType(Scrollable).last);
      await tester.pump();
      expect(find.text('Let my paired devices find this phone'), findsOneWidget);
      await tester.scrollUntilVisible(find.text('Nobody yet'), 300, scrollable: find.byType(Scrollable).last);
      await tester.pump();
      await _save(tester, 'phone_settings_find');
    });
  });

  testWidgets('viewer controls', (tester) async {
    await _render(tester, 'viewer_controls', _Form.phone, () => const _ViewerControls());
  });
}

/// The building blocks of the remote viewer's controls over a picture.
class _ViewerControls extends StatelessWidget {
  const _ViewerControls();

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Stack(children: [
          Positioned.fill(
            child: Container(
              margin: const EdgeInsets.symmetric(vertical: 140),
              decoration: const BoxDecoration(
                gradient: LinearGradient(colors: [Color(0xFF1D4ED8), Color(0xFF0EA5E9)]),
              ),
            ),
          ),
          Positioned(
            right: 10,
            top: 10,
            child: FloatingToolbar(children: [
              ToolbarButton(icon: Icons.mouse_outlined, tooltip: 'Trackpad', onPressed: () {}),
              ToolbarButton(icon: Icons.keyboard_alt_outlined, tooltip: 'Keyboard', active: true, onPressed: () {}),
              ToolbarButton(icon: Icons.text_fields, tooltip: 'Type', onPressed: () {}),
              ToolbarButton(icon: Icons.tune, tooltip: 'More', onPressed: () {}),
              const ToolbarDivider(),
              ToolbarButton(icon: Icons.close, tooltip: 'Disconnect', onPressed: () {}),
              ToolbarButton(icon: Icons.chevron_right, tooltip: 'Hide', onPressed: () {}),
            ]),
          ),
          Positioned(
            left: 10,
            top: 70,
            child: Container(
              padding: const EdgeInsets.fromLTRB(10, 7, 12, 8),
              decoration: BoxDecoration(
                color: AppColors.scrim,
                borderRadius: BorderRadius.circular(Radii.md),
                border: Border.all(color: AppColors.border),
              ),
              child: const Row(mainAxisSize: MainAxisSize.min, children: [
                StatusDot(Tone.warning, size: 7),
                SizedBox(width: 6),
                Text('214 ms  ·  30 fps  ·  2.4 Mbps  ·  Remote', style: TextStyle(fontSize: 11.5)),
              ]),
            ),
          ),
          const Positioned(
            left: 16,
            right: 16,
            top: 130,
            child: Wrap(spacing: 6, runSpacing: 6, children: [
              StatusPill('Online', tone: Tone.success),
              StatusPill('Direct access', tone: Tone.accent, icon: Icons.bolt),
              StatusPill('Not reachable', tone: Tone.danger),
              StatusPill('Remote', tone: Tone.info),
            ]),
          ),
          Positioned(
            left: 0,
            right: 0,
            bottom: 12,
            child: Center(
              child: FloatingToolbar(children: [
                ToolbarButton(icon: Icons.arrow_back_ios_new, tooltip: 'Back', onPressed: () {}),
                ToolbarButton(icon: Icons.circle_outlined, tooltip: 'Home', onPressed: () {}),
                ToolbarButton(icon: Icons.crop_square, tooltip: 'Recents', onPressed: () {}),
              ]),
            ),
          ),
        ]),
      ),
    );
  }
}
