import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../app_state.dart';
import '../core/constants.dart';
import '../core/discovery.dart';
import '../platform/android_bridge.dart';
import 'widgets.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> with WidgetsBindingObserver {
  AppState get app => AppState.instance;
  UiSettings get s => app.ui;
  List<String> _ips = [];
  Map<String, bool> _perm = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    lanAddresses().then((v) {
      if (mounted) setState(() => _ips = v);
    });
    _refreshPerms();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _refreshPerms();
  }

  Future<void> _refreshPerms() async {
    if (!Platform.isAndroid) return;
    await app.refreshHostStatus();
    final p = {
      'accessibility': app.hostStatus['accessibility'] == true,
      'allFiles': await AndroidBridge.allFilesAccess(),
      'notifications': await AndroidBridge.notificationsAllowed(),
      'battery': await AndroidBridge.batteryUnrestricted(),
    };
    if (mounted) setState(() => _perm = p);
  }

  void _ui(VoidCallback f) {
    setState(f);
    app.saveUi();
  }

  Future<void> _node(Map<String, dynamic> v) async {
    await app.updateNodeSettings(v);
    if (mounted) setState(() {});
  }

  Future<void> _startWithWindows(bool on) async {
    const key = r'HKCU\Software\Microsoft\Windows\CurrentVersion\Run';
    if (on) {
      await Process.run('reg', ['add', key, '/v', 'Ecosystem', '/t', 'REG_SZ', '/d', '"${Platform.resolvedExecutable}" --minimized', '/f']);
    } else {
      await Process.run('reg', ['delete', key, '/v', 'Ecosystem', '/f']);
    }
    _ui(() => s.startWithWindows = on);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: app,
      builder: (context, _) {
        final ns = app.nodeSettings;
        final me = app.me;
        return Scaffold(
          appBar: AppBar(title: const Text('Settings')),
          body: ListView(
            padding: const EdgeInsets.symmetric(vertical: 8),
            children: [
              _h('This device'),
              ListTile(
                leading: Icon(platformIcon(app.platform)),
                title: Text(app.myName),
                subtitle: const Text('Device name (shown on your other devices)'),
                trailing: const Icon(Icons.edit_outlined),
                onTap: () async {
                  final n = await promptText(context, 'Device name', 'Name', initial: app.myName);
                  if (n != null && n.trim().isNotEmpty) await app.renameDevice(n.trim());
                },
              ),
              ListTile(
                leading: const Icon(Icons.lan_outlined),
                title: Text(_ips.isEmpty ? 'No network' : _ips.join(',  ')),
                subtitle: const Text('IP address — type it on the other device to pair manually'),
              ),
              ListTile(
                leading: const Icon(Icons.move_to_inbox_outlined),
                title: const Text('Received files go to'),
                subtitle: Text(ns['receiveDir'] as String? ?? ''),
                trailing: Platform.isWindows ? const Icon(Icons.folder_open) : null,
                onTap: Platform.isWindows
                    ? () async {
                        // ignore: deprecated_member_use
                        final d = await FilePicker.getDirectoryPath();
                        if (d != null) await _node({'receiveDir': d});
                      }
                    : () => openLocal(ns['receiveDir'] as String? ?? '', folder: true),
              ),
              _h('Sharing'),
              SwitchListTile(
                secondary: const Icon(Icons.mouse_outlined),
                title: const Text('Let paired devices control this device'),
                subtitle: Text(Platform.isAndroid
                    ? 'Screen sharing + touch input (needs the permissions below)'
                    : 'Screen, mouse and keyboard'),
                value: ns['allowControl'] == true,
                onChanged: (v) => _node({'allowControl': v}),
              ),
              SwitchListTile(
                secondary: const Icon(Icons.folder_shared_outlined),
                title: const Text('Let paired devices browse my files'),
                subtitle: const Text('Sending files to this device always works'),
                value: ns['allowBrowse'] == true,
                onChanged: (v) => _node({'allowBrowse': v}),
              ),
              if (Platform.isAndroid) ...[
                _h('Direct access (no prompts)'),
                ListTile(
                  leading: Icon(Icons.bolt, color: app.hostStatus['direct'] == true ? accent : Colors.white38),
                  title: Text(app.hostStatus['direct'] == true ? 'On — controlled like it’s in your hand' : 'Off'),
                  subtitle: Text(app.hostStatus['direct'] == true
                      ? 'No “Start now” prompt, real touch & keys, works with the screen off. '
                          'Stays on until the phone restarts.'
                      : app.hostStatus['autoConsent'] == true
                          ? 'Screen sharing starts without asking (granted by your PC). Plug the phone into the PC '
                              'once after each restart for the full direct mode (real touch, screen-off).'
                          : 'Plug this phone into your PC once (USB debugging on) with Ecosystem running there: '
                              'it turns this on — no more prompts, control with the phone’s screen off.'),
                  isThreeLine: true,
                  trailing: app.hostStatus['direct'] == true
                      ? TextButton(onPressed: AndroidBridge.directStop, child: const Text('Turn off'))
                      : null,
                ),
                _h('Phone permissions'),
                _perm.isEmpty
                    ? const ListTile(title: Text('Checking…'))
                    : Column(children: [
                        _permTile(Icons.accessibility_new, 'Control without direct access',
                            'Fallback after a restart. Settings → Accessibility → Ecosystem → On (greyed out? App info → ⋮ → Allow restricted settings). Your PC turns this on for you over USB.',
                            _perm['accessibility']!, AndroidBridge.openAccessibilitySettings),
                        _permTile(Icons.sd_storage_outlined, 'All files access', 'Browse and receive files anywhere on the phone',
                            _perm['allFiles']!, AndroidBridge.requestAllFilesAccess),
                        _permTile(Icons.notifications_outlined, 'Notifications', 'Transfer and connection alerts',
                            _perm['notifications']!, AndroidBridge.requestNotifications),
                        _permTile(Icons.battery_charging_full, 'Run in background', 'Stay reachable when the app is closed',
                            _perm['battery']!, AndroidBridge.requestBatteryUnrestricted),
                        ListTile(
                          leading: const Icon(Icons.screen_share_outlined),
                          title: const Text('Screen sharing'),
                          subtitle: Text(app.hostStatus['projection'] == true
                              ? 'Allowed for this session'
                              : app.hostStatus['autoConsent'] == true
                                  ? 'Starts automatically when a paired device opens this screen'
                                  : 'Android asks when a PC opens this screen (connect to your PC by USB once to stop that)'),
                          trailing: app.hostStatus['projection'] == true
                              ? TextButton(onPressed: AndroidBridge.stopScreenCapture, child: const Text('Stop'))
                              : TextButton(onPressed: AndroidBridge.requestScreenCapture, child: const Text('Allow now')),
                        ),
                      ]),
              ],
              _h('Remote (over the internet)'),
              SwitchListTile(
                secondary: const Icon(Icons.public),
                title: const Text('Remote access'),
                subtitle: Text(s.remote.enabled
                    ? 'Status: ${app.remote?.status ?? 'off'} · ${app.remote?.brokersUp ?? 0} relay server(s)'
                    : 'Off — devices only connect on the same network / USB'),
                value: s.remote.enabled,
                onChanged: (v) async {
                  setState(() => s.remote.enabled = v);
                  await app.updateRemoteSettings();
                },
              ),
              ListTile(
                leading: const Icon(Icons.dns_outlined),
                title: const Text('TURN relay (optional)'),
                subtitle: Text(s.remote.turnUrl.isEmpty
                    ? 'Only needed if two networks block peer-to-peer connections'
                    : s.remote.turnUrl),
                trailing: const Icon(Icons.chevron_right),
                onTap: _editTurn,
              ),
              _h('Picture (when viewing other devices)'),
              ListTile(
                title: const Text('Resolution'),
                subtitle: SegmentedButton<int>(
                  segments: const [
                    ButtonSegment(value: 720, label: Text('720p')),
                    ButtonSegment(value: 1080, label: Text('1080p')),
                    ButtonSegment(value: 1440, label: Text('1440p')),
                    ButtonSegment(value: 4320, label: Text('Native')),
                  ],
                  selected: {s.maxHeight},
                  onSelectionChanged: (v) => _ui(() => s.maxHeight = v.first),
                ),
              ),
              _slider('Frame rate', '${s.fps} fps', s.fps.toDouble(), 24, 144, 20, (v) => _ui(() => s.fps = v.round())),
              _slider('Quality (bitrate)', '${s.bitrateMbps.toStringAsFixed(0)} Mbps · USB 20–40, Wi-Fi 8–15, Remote 3–6',
                  s.bitrateMbps, 2, 50, 48, (v) => _ui(() => s.bitrateMbps = v.roundToDouble())),
              SwitchListTile(
                title: const Text('Compatibility mode (JPEG)'),
                subtitle: const Text('Only if hardware video doesn’t work'),
                value: s.codec == 'jpeg',
                onChanged: (v) => _ui(() => s.codec = v ? 'jpeg' : 'h264'),
              ),
              _h('Pointer & touch'),
              _slider('Cursor speed', '${s.pointerSpeed.toStringAsFixed(1)}×', s.pointerSpeed, 0.3, 4, 37,
                  (v) => _ui(() => s.pointerSpeed = (v * 10).roundToDouble() / 10)),
              SwitchListTile(
                title: const Text('Pointer acceleration'),
                value: s.pointerAccel,
                onChanged: (v) => _ui(() => s.pointerAccel = v),
              ),
              SwitchListTile(
                title: const Text('Smooth cursor (zero-lag prediction)'),
                value: s.smoothCursor,
                onChanged: (v) => _ui(() => s.smoothCursor = v),
              ),
              _slider('Scroll speed', '${s.scrollSpeed.toStringAsFixed(1)}×', s.scrollSpeed, 0.3, 3, 27,
                  (v) => _ui(() => s.scrollSpeed = (v * 10).roundToDouble() / 10)),
              SwitchListTile(
                title: const Text('Natural scrolling'),
                value: s.naturalScroll,
                onChanged: (v) => _ui(() => s.naturalScroll = v),
              ),
              ListTile(
                title: const Text('Start in'),
                subtitle: SegmentedButton<String>(
                  segments: const [
                    ButtonSegment(value: 'trackpad', icon: Icon(Icons.mouse_outlined), label: Text('Trackpad')),
                    ButtonSegment(value: 'direct', icon: Icon(Icons.touch_app_outlined), label: Text('Touch')),
                  ],
                  selected: {s.touchMode},
                  onSelectionChanged: (v) => _ui(() => s.touchMode = v.first),
                ),
              ),
              SwitchListTile(title: const Text('Vibration feedback'), value: s.haptics, onChanged: (v) => _ui(() => s.haptics = v)),
              SwitchListTile(
                  title: const Text('Keep screen on while viewing'), value: s.keepScreenOn, onChanged: (v) => _ui(() => s.keepScreenOn = v)),
              SwitchListTile(
                  title: const Text('Show stats overlay'), value: s.showStats, onChanged: (v) => _ui(() => s.showStats = v)),
              _h('File transfer'),
              _slider('Parallel connections', '${ns['lanes'] ?? 4}  (more = faster on Wi-Fi)',
                  ((ns['lanes'] as num?) ?? 4).toDouble(), 1, 8, 7, (v) => _node({'lanes': v.round()})),
              if (Platform.isWindows) ...[
                _h('Windows'),
                ListTile(
                  leading: Icon(app.engine?.status == 'running' ? Icons.check_circle : Icons.error_outline,
                      color: app.engine?.status == 'running' ? Colors.greenAccent : Colors.orangeAccent),
                  title: Text('Screen engine: ${app.engine?.status ?? 'off'}'),
                  subtitle: Text(app.engine?.status == 'running'
                      ? 'Video encoder: ${app.engine?.encoder}'
                      : (app.engine?.lastError.isNotEmpty == true ? app.engine!.lastError : 'Starting…')),
                ),
                SwitchListTile(
                  title: const Text('Keep running in the tray when closed'),
                  subtitle: const Text('So your phone can reach this PC any time'),
                  value: s.minimizeToTray,
                  onChanged: (v) => _ui(() => s.minimizeToTray = v),
                ),
                SwitchListTile(
                  title: const Text('Start with Windows'),
                  value: s.startWithWindows,
                  onChanged: _startWithWindows,
                ),
              ],
              _h('About'),
              ListTile(
                leading: const Icon(Icons.info_outline),
                title: const Text('Ecosystem 3.0 · protocol v${Eco.protocol}'),
                subtitle: Text('Device id ${(me['id'] as String? ?? '').padRight(8).substring(0, 8)} · '
                    'key ${(me['fp'] as String? ?? '').padRight(16).substring(0, 16)}'),
              ),
              const SizedBox(height: 30),
            ],
          ),
        );
      },
    );
  }

  Widget _h(String t) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 6),
        child: Text(t, style: Theme.of(context).textTheme.titleSmall?.copyWith(color: accent, fontWeight: FontWeight.w600)),
      );

  Widget _permTile(IconData icon, String title, String sub, bool ok, Future<void> Function() fix) => ListTile(
        leading: Icon(icon),
        title: Text(title),
        subtitle: Text(sub),
        trailing: ok
            ? const Icon(Icons.check_circle, color: Colors.greenAccent)
            : FilledButton.tonal(onPressed: () async => fix(), child: const Text('Allow')),
      );

  Widget _slider(String label, String value, double v, double min, double max, int div, ValueChanged<double> onChanged) =>
      Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const SizedBox(height: 8),
          Row(children: [
            Expanded(child: Text(label)),
            Flexible(child: Text(value, style: const TextStyle(color: Colors.white60), textAlign: TextAlign.end)),
          ]),
          Slider(value: v.clamp(min, max), min: min, max: max, divisions: div, onChanged: onChanged),
        ]),
      );

  Future<void> _editTurn() async {
    final url = TextEditingController(text: s.remote.turnUrl);
    final user = TextEditingController(text: s.remote.turnUser);
    final pass = TextEditingController(text: s.remote.turnPass);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('TURN relay'),
        content: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Text(
              'Remote mode connects devices directly (peer-to-peer). A few networks (some mobile carriers, '
              'strict office / campus firewalls) block that; a TURN server relays the traffic instead. '
              'Free ones: Cloudflare Realtime TURN, Metered.ca. Enter the same server on both devices.',
              style: TextStyle(fontSize: 13, color: Colors.white70),
            ),
            const SizedBox(height: 12),
            TextField(controller: url, decoration: const InputDecoration(labelText: 'URL(s)', hintText: 'turn:turn.example.com:3478')),
            TextField(controller: user, decoration: const InputDecoration(labelText: 'Username')),
            TextField(controller: pass, decoration: const InputDecoration(labelText: 'Password'), obscureText: true),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Save')),
        ],
      ),
    );
    if (ok == true) {
      s.remote.turnUrl = url.text.trim();
      s.remote.turnUser = user.text.trim();
      s.remote.turnPass = pass.text;
      await app.updateRemoteSettings();
      if (mounted) setState(() {});
    }
  }
}
