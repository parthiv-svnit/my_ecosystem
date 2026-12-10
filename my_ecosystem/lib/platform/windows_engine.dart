import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../core/constants.dart';

/// Runs the PC engine: screen capture + hardware encode + input for devices
/// that view this PC (viewing others happens in the app window itself; the
/// engine's SDL viewer window is only a fallback).
///
/// Release builds ship it next to the app as `engine\ecosystem-engine.exe`;
/// during development the repo's `python -m engine` is used instead.
class WindowsEngine {
  WindowsEngine({required this.onEvent});

  final void Function(Map<String, dynamic> event) onEvent;

  Process? _proc;
  final String token = randomHex(16);
  int? hostPort;
  String encoder = '';
  String status = 'starting';
  String lastError = '';
  int _restarts = 0;
  bool _stopping = false;
  final _ready = Completer<void>();
  final _viewerEvents = StreamController<Map<String, dynamic>>.broadcast();

  /// viewer_opened / viewer_closed events (by viewer id).
  Stream<Map<String, dynamic>> get viewerEvents => _viewerEvents.stream;

  Future<void> get ready => _ready.future;

  static (String, List<String>, String?)? locate() {
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final bundled = '$exeDir\\engine\\ecosystem-engine.exe';
    if (File(bundled).existsSync()) return (bundled, <String>[], null);
    // Development: walk up to the repo that contains engine/__main__.py
    for (final start in [exeDir, Directory.current.path]) {
      var dir = Directory(start);
      for (var i = 0; i < 10; i++) {
        if (File('${dir.path}\\engine\\__main__.py').existsSync()) {
          return ('pythonw', ['-m', 'engine'], dir.path); // no console window
        }
        final parent = dir.parent;
        if (parent.path == dir.path) break;
        dir = parent;
      }
    }
    return null;
  }

  Future<void> start() async {
    final loc = locate();
    if (loc == null) {
      status = 'missing';
      lastError = 'Screen engine not found (engine\\ecosystem-engine.exe)';
      onEvent({'event': 'engine_status'});
      return;
    }
    final (exe, args, cwd) = loc;
    try {
      final p = await Process.start(exe, [...args, '--token', token],
          workingDirectory: cwd, runInShell: false, mode: ProcessStartMode.normal);
      _proc = p;
      status = 'starting';
      p.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen(_onLine);
      p.stderr.transform(utf8.decoder).transform(const LineSplitter()).listen((l) {
        if (l.contains(' E ') || l.contains('Traceback') || l.contains('Error')) lastError = l;
      });
      unawaited(p.exitCode.then(_onExit));
    } catch (e) {
      status = 'failed';
      lastError = e.toString();
      onEvent({'event': 'engine_status'});
    }
  }

  void _onLine(String line) {
    if (!line.startsWith('{')) return;
    Map<String, dynamic> ev;
    try {
      ev = decodeJsonObject(line);
    } catch (_) {
      return;
    }
    if (ev['event'] == 'ready') {
      hostPort = (ev['host_port'] as num).toInt();
      encoder = ev['encoder'] as String? ?? '';
      status = 'running';
      _restarts = 0;
      if (!_ready.isCompleted) _ready.complete();
    }
    if (ev['event'] == 'viewer_opened' || ev['event'] == 'viewer_closed') _viewerEvents.add(ev);
    onEvent(ev);
  }

  void _onExit(int code) {
    _proc = null;
    hostPort = null;
    if (_stopping) return;
    status = 'crashed';
    onEvent({'event': 'engine_status'});
    if (_restarts++ < 5) {
      Timer(Duration(seconds: 1 + _restarts * 2), start);
    }
  }

  void send(Map<String, dynamic> cmd) {
    try {
      _proc?.stdin.writeln(jsonEncode(cmd));
    } catch (_) {}
  }

  void openViewer({
    required String id,
    required String device,
    String? route,
    required String name,
    required String platform,
    required int proxyPort,
    required String proxyToken,
    required Map<String, dynamic> settings,
  }) {
    send({
      'cmd': 'view',
      'id': id,
      'device': device,
      'route': route,
      'name': name,
      'platform': platform,
      'port': proxyPort,
      'token': proxyToken,
      'settings': settings,
    });
  }

  void closeView(String id) => send({'cmd': 'close_view', 'id': id});

  /// Plays a device's sound here: the engine opens its audio channel through the
  /// node's proxy with [hello] (events: `audio` with this [id]), on the output whose
  /// name contains [device] (a virtual audio cable), or the default one.
  void listen(String id, int proxyPort, Map<String, dynamic> hello, {String? device}) =>
      send({'cmd': 'listen', 'id': id, 'port': proxyPort, 'hello': hello, if (device != null) 'device': device});

  /// A phone as this PC's camera, "Ecosystem Camera" (engine/webcam.py): present while on;
  /// the phone's camera is opened (`wanted` -> [webcamOpen]) only while an app uses it.
  void webcam({required String id, required String name, required bool mirror, required int turn}) =>
      send({'cmd': 'webcam', 'id': id, 'name': name, 'mirror': mirror, 'turn': turn});

  void webcamOpen(int proxyPort, Map<String, dynamic> hello) =>
      send({'cmd': 'webcam_open', 'port': proxyPort, 'hello': hello});

  void webcamFailed(String message) => send({'cmd': 'webcam_failed', 'message': message});

  /// Reopens the phone's camera (another of its cameras was chosen).
  void webcamRestart() => send({'cmd': 'webcam_restart'});

  /// [forget]: also out of apps' camera lists.
  void stopWebcam({bool forget = false}) => send({'cmd': 'stop_webcam', 'forget': forget});

  /// Answers `webcam_info`: whether this build has the camera, and the audio cable's name.
  void webcamInfo() => send({'cmd': 'webcam_info'});

  void stopListening(String id) => send({'cmd': 'stop_listen', 'id': id});

  Future<void> stop() async {
    _stopping = true;
    send({'cmd': 'quit'});
    final p = _proc;
    if (p == null) return;
    await p.exitCode.timeout(const Duration(seconds: 2), onTimeout: () {
      p.kill();
      return -1;
    });
  }
}
