import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';

import '../../app_state.dart';

/// Another device's sound, played on this one: its `audio` channel through
/// the node's proxy, decoded by the engine (Windows) or natively (Android).
///
/// [source] `output` is what the device plays (screen viewers); `mic` is its
/// microphone (finding a lost phone). While wanted, it reconnects by itself
/// when the link drops; [problem] says why there's no sound.
class DeviceSound extends ChangeNotifier {
  DeviceSound(this.peer, {this.source = 'output', this.ask = false});

  final PeerView peer;
  final String source;

  /// Sound without the screen ("Listen"): a phone without direct access may ask
  /// there for Android's share prompt, the only way it lets an app record its sound.
  final bool ask;
  static int _n = 0;

  AppState get app => AppState.instance;

  bool _wanted = false;

  /// Sound was asked for (it may still be starting, or failing: see [problem]).
  bool get wanted => _wanted;

  /// Sound is coming in.
  bool playing = false;

  /// Why there's no sound, readable; null while it plays or starts.
  String? problem;

  /// The device's own speaker is silent meanwhile (a phone's direct access moves its sound here).
  bool mutesThere = false;

  String? _id; // the listener running now; each start gets a new one, so a late event of an old one is ignored
  StreamSubscription<Map<String, dynamic>>? _sub;
  Timer? _retry;
  int _fails = 0;
  bool _gaveUp = false; // refused for good (until started again)
  bool _disposed = false;

  /// Starts playing (again). Safe to call while it plays: it restarts.
  Future<void> start() => _start(fresh: true);

  /// [fresh]: asked for (not a retry), so it gets a full set of retries again.
  Future<void> _start({required bool fresh}) async {
    if (_disposed) return;
    if (fresh) {
      _fails = 0;
      problem = null; // a retry keeps saying what's wrong until it works
    }
    _wanted = true;
    _gaveUp = false;
    _retry?.cancel();
    _sub ??= app.soundEvents.listen(_onEvent);
    final old = _id;
    final id = _id = 'sound-${_n++}';
    if (old != null) unawaited(app.stopListening(old));
    _notify();
    try {
      await app.listen(id, peer.id, source: source, ask: ask);
    } catch (e) {
      if (id == _id) _failed(e.toString().replaceFirst('Exception: ', ''), again: true);
    }
  }

  Future<void> stop() async {
    _wanted = false;
    _retry?.cancel();
    playing = false;
    problem = null;
    mutesThere = false;
    final id = _id;
    _id = null;
    _notify();
    if (id != null) await app.stopListening(id);
  }

  void _onEvent(Map<String, dynamic> e) {
    if (e['id'] != _id || !_wanted) return;
    switch (e['state']) {
      case 'open':
        final info = _json(e['info']);
        mutesThere = info['direct'] == true; // the phone's helper records its output, which silences its speaker
        problem = null;
      case 'playing':
        playing = true;
        problem = null;
        _fails = 0;
      case 'status':
        problem = switch (e['status']) {
          'silenced' => source == 'mic'
              ? 'Android keeps the microphone of ${peer.name} silent right now: a call or another app may be using it, '
                  'or Ecosystem wasn’t opened there since it restarted.'
              : 'Android muted the sound on ${peer.name}: a call, or an app recording, comes first.',
          'audio_failed' => 'The sound stopped on ${peer.name}.',
          _ => problem,
        };
      case 'error':
        playing = false;
        final msg = '${e['message'] ?? ''}';
        if (msg.startsWith('ERR')) {
          final code = msg.split(' ').elementAtOrNull(1) ?? '';
          _failed(soundProblem(code, peer.name), again: !_final.contains(code));
        } else {
          _failed('The sound from ${peer.name} was cut off.', again: true);
        }
      case 'closed':
        playing = false;
        if (!_gaveUp && _retry?.isActive != true) {
          _failed(problem ?? 'The sound from ${peer.name} was cut off.', again: true);
        }
    }
    _notify();
  }

  /// Codes that won't change by themselves: no point asking again.
  static const _final = {
    'audio_unsupported',
    'audio_denied',
    'audio_no_answer',
    'unknown_channel',
    'unsupported_channel',
    'unpaired',
    'bad_auth',
  };

  void _failed(String? why, {required bool again}) {
    problem = why;
    playing = false;
    _retry?.cancel();
    if (!again) _gaveUp = true;
    if (!again || !_wanted || _disposed) return;
    _fails++;
    if (_fails > 12) return; // the viewer's own reconnect starts it again
    final delay = Duration(milliseconds: math.min(15000, 1000 * (1 << math.min(_fails, 4))));
    _retry = Timer(delay, () {
      if (_wanted && !_disposed) _start(fresh: false);
    });
    _notify();
  }

  Map<String, dynamic> _json(Object? s) {
    try {
      return (jsonDecode(s as String) as Map).cast<String, dynamic>();
    } catch (_) {
      return const {};
    }
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _wanted = false;
    _retry?.cancel();
    _sub?.cancel();
    final id = _id;
    _id = null;
    if (id != null) unawaited(app.stopListening(id));
    super.dispose();
  }
}

/// Why [name] sends no sound, from the code it refused with.
String soundProblem(String code, String name) => switch (code) {
      'audio_unsupported' => '$name can’t share its sound: that needs Android 10 or newer.',
      'audio_no_permission' =>
        'Allow the Microphone permission for Ecosystem on $name: Android asks for it to share sound.',
      'audio_needs_direct' => 'To hear $name, plug it into your PC once for direct access, or share its screen.',
      'audio_needs_screen' => '$name (Android 10) shares its sound only while it shares its screen with a prompt.',
      'audio_unavailable' => '$name couldn’t capture its sound right now.',
      'audio_denied' => '$name didn’t allow sharing its sound (Android asked there, and it was declined).',
      'audio_no_answer' =>
        'No answer on $name: Android asks there before it shares its sound. Plugged into your PC once, it won’t ask.',
      'unknown_channel' || 'unsupported_channel' => 'Update Ecosystem on $name to hear it here.',
      'find_disabled' => 'Find this phone is turned off on $name.',
      'find_no_mic' => 'Ecosystem isn’t allowed to use the microphone on $name.',
      'mic_unavailable' => 'The microphone on $name is busy (a call, or another app recording).',
      'no_engine' => 'Ecosystem isn’t fully running on $name.',
      'unreachable' => 'Can’t reach $name right now.',
      'unpaired' => '$name isn’t paired anymore.',
      _ => 'No sound from $name ($code).',
    };

/// Devices heard here without their screen ("Listen" on a device's card). It
/// keeps going while the app runs, until turned off. While a viewer of the
/// same device plays the sound itself ([claim] / [release]), this one waits.
class Listening extends ChangeNotifier {
  Listening._();
  static final Listening instance = Listening._();

  final Map<String, DeviceSound> _sounds = {};
  final Map<String, int> _claims = {}; // viewers playing a device's sound themselves

  /// The sound of [peerId], when listened to.
  DeviceSound? of(String peerId) => _sounds[peerId];

  /// Asked for (it may be starting, retrying, or waiting for a viewer to close).
  bool isOn(String peerId) => _sounds.containsKey(peerId);

  /// Heard now.
  bool isPlaying(String peerId) => _sounds[peerId]?.playing == true;

  /// An open screen of it plays its sound meanwhile.
  bool isClaimed(String peerId) => _claims.containsKey(peerId);

  /// Why it can't be heard, or null.
  String? problem(String peerId) => isClaimed(peerId) ? null : _sounds[peerId]?.problem;

  Future<void> toggle(PeerView p) => isOn(p.id) ? stop(p.id) : start(p);

  Future<void> start(PeerView p) async {
    if (_sounds.containsKey(p.id)) return;
    final s = DeviceSound(p, ask: true)..addListener(notifyListeners);
    _sounds[p.id] = s;
    notifyListeners();
    if (!isClaimed(p.id)) await s.start();
  }

  Future<void> stop(String peerId) async {
    final s = _sounds.remove(peerId);
    notifyListeners();
    if (s == null) return;
    s.removeListener(notifyListeners);
    await s.stop();
    s.dispose();
  }

  /// A viewer plays [peerId]'s sound itself from now: this one waits.
  void claim(String peerId) {
    _claims.update(peerId, (n) => n + 1, ifAbsent: () => 1);
    final s = _sounds[peerId];
    if (s != null && s.wanted) unawaited(s.stop());
    _changedSafely();
  }

  bool _changeQueued = false;

  /// Viewers claim and release the sound while they're being built and disposed, when
  /// widgets may not be told to rebuild: then the others hear of it after that frame.
  void _changedSafely() {
    final phase = SchedulerBinding.instance.schedulerPhase;
    if (phase != SchedulerPhase.persistentCallbacks && phase != SchedulerPhase.midFrameMicrotasks) {
      notifyListeners();
      return;
    }
    if (_changeQueued) return;
    _changeQueued = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _changeQueued = false;
      notifyListeners();
    });
  }

  /// ... and doesn't anymore: listen again.
  void release(String peerId) {
    final n = (_claims[peerId] ?? 0) - 1;
    if (n > 0) {
      _claims[peerId] = n;
      return;
    }
    _claims.remove(peerId);
    final s = _sounds[peerId];
    if (s != null && !s.wanted) unawaited(s.start());
    _changedSafely();
  }
}
