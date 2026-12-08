import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_state.dart';
import '../core/constants.dart';
import '../core/discovery.dart';
import '../platform/android_bridge.dart';
import 'components.dart';
import 'theme.dart';
import 'widgets.dart';

class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key, this.embedded = false});

  /// A page of the home screen (no app bar of its own) rather than a screen of its own.
  final bool embedded;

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
    if (!Plat.phone) return;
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
        final phone = MediaQuery.sizeOf(context).width < 600;
        final pad = phone ? Space.lg : Space.xxl;
        final content = ListView(
          padding: EdgeInsets.fromLTRB(pad, widget.embedded ? (phone ? Space.md : 28) : Space.sm, pad, 48),
          children: [
            if (widget.embedded) ...[
              const PageHeader(title: 'Settings', subtitle: Text('This device, sharing, connections and the picture.')),
              const SizedBox(height: Space.xl),
            ],
            ..._sections(),
          ],
        );
        final body = Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 780), child: content),
        );
        if (widget.embedded) return SafeArea(bottom: false, child: body);
        return Scaffold(appBar: AppBar(title: const Text('Settings')), body: body);
      },
    );
  }

  List<Widget> _sections() {
    final ns = app.nodeSettings;
    final me = app.me;
    final direct = app.hostStatus['direct'] == true;
    const gap = SizedBox(height: Space.xl);
    return [
      SettingsGroup(title: 'This device', children: [
        SettingsTile(
          icon: platformIcon(app.platform),
          title: app.myName.isEmpty ? 'This device' : app.myName,
          subtitle: 'Device name, as your other devices show it',
          trailing: const Icon(Icons.edit_outlined, size: 18, color: AppColors.textFaint),
          onTap: () async {
            final n = await promptText(context, 'Device name', 'Name', initial: app.myName);
            if (n != null && n.trim().isNotEmpty) await app.renameDevice(n.trim());
          },
        ),
        SettingsTile(
          icon: Icons.lan_outlined,
          title: _ips.isEmpty ? 'No network' : _ips.join(',  '),
          subtitle: 'IP address — type it on the other device to pair by hand',
          trailing: _ips.isEmpty
              ? null
              : IconButton(
                  tooltip: 'Copy',
                  icon: const Icon(Icons.copy_rounded, size: 18),
                  onPressed: () {
                    Clipboard.setData(ClipboardData(text: _ips.first));
                    showToast(context, 'Copied ${_ips.first}');
                  },
                ),
        ),
        SettingsTile(
          icon: Icons.move_to_inbox_outlined,
          title: 'Received files',
          subtitle: ns['receiveDir'] as String? ?? '',
          trailing: Icon(Plat.windows ? Icons.edit_outlined : Icons.open_in_new, size: 18, color: AppColors.textFaint),
          onTap: Plat.windows
              ? () async {
                  // ignore: deprecated_member_use
                  final d = await FilePicker.getDirectoryPath();
                  if (d != null) await _node({'receiveDir': d});
                }
              : () => openLocal(ns['receiveDir'] as String? ?? '', folder: true),
        ),
      ]),
      gap,
      SettingsGroup(title: 'Sharing', children: [
        SettingsSwitch(
          icon: Icons.mouse_outlined,
          title: 'Let paired devices control this device',
          subtitle: Plat.phone ? 'Screen sharing and touch (needs the permissions below)' : 'Screen, mouse and keyboard',
          value: ns['allowControl'] == true,
          onChanged: (v) => _node({'allowControl': v}),
        ),
        SettingsSwitch(
          icon: Icons.folder_shared_outlined,
          title: 'Let paired devices browse my files',
          subtitle: 'Sending files to this device always works',
          value: ns['allowBrowse'] == true,
          onChanged: (v) => _node({'allowBrowse': v}),
        ),
      ]),
      if (Plat.phone) ...[
        gap,
        SettingsGroup(title: 'Direct access', children: [
          SettingsTile(
            icon: Icons.bolt,
            iconTone: direct ? Tone.accent : Tone.neutral,
            title: direct ? 'On — controlled as if it were in your hand' : 'Off',
            subtitle: direct
                ? 'No “Start now” prompt, real touch and keys, works with the screen off. Stays on until the phone restarts.'
                : app.hostStatus['autoConsent'] == true
                    ? 'Screen sharing starts without asking (granted by your PC). Plug the phone into the PC once after '
                        'each restart for full direct access (real touch, screen off).'
                    : 'Plug this phone into your PC once (USB debugging on) with Ecosystem running there: no more '
                        'prompts, and control with the phone’s screen off.',
            trailing: direct ? TextButton(onPressed: AndroidBridge.directStop, child: const Text('Turn off')) : null,
          ),
        ]),
        gap,
        SettingsGroup(
          title: 'Phone permissions',
          children: _perm.isEmpty
              ? [const SettingsTile(title: 'Checking…')]
              : [
                  _permTile(Icons.accessibility_new, 'Control without direct access',
                      'Fallback after a restart: Settings → Accessibility → Ecosystem (greyed out? App info → ⋮ → Allow restricted settings). Your PC turns this on over USB.',
                      _perm['accessibility']!, AndroidBridge.openAccessibilitySettings),
                  _permTile(Icons.sd_storage_outlined, 'All files access', 'Browse and receive files anywhere on the phone',
                      _perm['allFiles']!, AndroidBridge.requestAllFilesAccess),
                  _permTile(Icons.notifications_outlined, 'Notifications', 'Transfer and connection alerts',
                      _perm['notifications']!, AndroidBridge.requestNotifications),
                  _permTile(Icons.battery_charging_full, 'Run in the background', 'Stay reachable when the app is closed',
                      _perm['battery']!, AndroidBridge.requestBatteryUnrestricted),
                  SettingsTile(
                    icon: Icons.screen_share_outlined,
                    title: 'Screen sharing',
                    subtitle: app.hostStatus['projection'] == true
                        ? 'Allowed for this session'
                        : app.hostStatus['autoConsent'] == true
                            ? 'Starts by itself when a paired device opens this screen'
                            : 'Android asks when a PC opens this screen (connect to your PC by USB once to stop that)',
                    trailing: app.hostStatus['projection'] == true
                        ? TextButton(onPressed: AndroidBridge.stopScreenCapture, child: const Text('Stop'))
                        : TextButton(onPressed: AndroidBridge.requestScreenCapture, child: const Text('Allow now')),
                  ),
                ],
        ),
      ],
      gap,
      SettingsGroup(title: 'Remote (over the internet)', children: [
        SettingsSwitch(
          icon: Icons.public,
          title: 'Remote access',
          subtitle: s.remote.enabled
              ? switch (app.remote?.status) {
                  'online' => 'Online · ${app.remote?.brokersUp ?? 0} relay server(s)',
                  'connecting' => 'Connecting…',
                  _ => 'Starting…',
                }
              : 'Off — devices connect only Local (same network) or Wired (USB)',
          value: s.remote.enabled,
          onChanged: (v) async {
            setState(() {});
            await app.setRemoteEnabled(v);
            if (mounted) setState(() {});
          },
        ),
        SettingsTile(
          icon: Icons.dns_outlined,
          title: 'TURN relay (optional)',
          subtitle: s.remote.turnUrl.isEmpty ? 'Only needed if two networks block direct connections' : s.remote.turnUrl,
          trailing: const Icon(Icons.chevron_right, color: AppColors.textFaint),
          onTap: _editTurn,
        ),
      ]),
      gap,
      SettingsGroup(title: 'Picture (when viewing other devices)', children: [
        SettingsTile(
          icon: Icons.aspect_ratio,
          title: 'Resolution',
          below: SizedBox(
            width: double.infinity,
            child: SegmentedButton<int>(
              showSelectedIcon: false,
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
        ),
        SettingsSlider(
          icon: Icons.speed,
          title: 'Frame rate',
          subtitle: 'On Remote the PC sends up to 30 fps, for a sharper picture',
          valueLabel: '${s.fps} fps',
          value: s.fps.toDouble(),
          min: 24,
          max: 144,
          divisions: 20,
          onChanged: (v) => _ui(() => s.fps = v.round()),
        ),
        SettingsSlider(
          icon: Icons.high_quality_outlined,
          title: 'Quality limit',
          subtitle: 'Highest bitrate: the stream adapts below it to what the connection carries',
          valueLabel: '${s.bitrateMbps.toStringAsFixed(0)} Mbps',
          value: s.bitrateMbps,
          min: 2,
          max: 50,
          divisions: 48,
          onChanged: (v) => _ui(() => s.bitrateMbps = v.roundToDouble()),
        ),
        SettingsSwitch(
          icon: Icons.photo_outlined,
          title: 'Compatibility mode (JPEG)',
          subtitle: 'Only if the picture stays black: it needs several times more data for the same sharpness',
          value: s.codec == 'jpeg',
          onChanged: (v) => _ui(() => s.codec = v ? 'jpeg' : 'h264'),
        ),
      ]),
      gap,
      SettingsGroup(title: 'Pointer and touch', children: [
        SettingsTile(
          icon: Icons.touch_app_outlined,
          title: 'Phone controls a PC like a',
          below: SizedBox(
            width: double.infinity,
            child: SegmentedButton<String>(
              showSelectedIcon: false,
              segments: const [
                ButtonSegment(value: 'trackpad', icon: Icon(Icons.mouse_outlined, size: 18), label: Text('Trackpad')),
                ButtonSegment(value: 'direct', icon: Icon(Icons.touch_app_outlined, size: 18), label: Text('Touchscreen')),
              ],
              selected: {s.touchMode},
              onSelectionChanged: (v) => _ui(() => s.touchMode = v.first),
            ),
          ),
        ),
        SettingsSlider(
          icon: Icons.near_me_outlined,
          title: 'Cursor speed',
          valueLabel: '${s.pointerSpeed.toStringAsFixed(1)}×',
          value: s.pointerSpeed,
          min: 0.3,
          max: 4,
          divisions: 37,
          onChanged: (v) => _ui(() => s.pointerSpeed = (v * 10).roundToDouble() / 10),
        ),
        SettingsSwitch(
          icon: Icons.trending_up,
          title: 'Pointer acceleration',
          subtitle: 'Fast swipes travel further',
          value: s.pointerAccel,
          onChanged: (v) => _ui(() => s.pointerAccel = v),
        ),
        SettingsSlider(
          icon: Icons.swap_vert,
          title: 'Scroll speed',
          valueLabel: '${s.scrollSpeed.toStringAsFixed(1)}×',
          value: s.scrollSpeed,
          min: 0.3,
          max: 3,
          divisions: 27,
          onChanged: (v) => _ui(() => s.scrollSpeed = (v * 10).roundToDouble() / 10),
        ),
        SettingsSwitch(
          icon: Icons.unfold_more,
          title: 'Natural scrolling',
          subtitle: 'Content follows your fingers',
          value: s.naturalScroll,
          onChanged: (v) => _ui(() => s.naturalScroll = v),
        ),
        SettingsSwitch(
          icon: Icons.vibration,
          title: 'Vibration feedback',
          value: s.haptics,
          onChanged: (v) => _ui(() => s.haptics = v),
        ),
        SettingsSwitch(
          icon: Icons.light_mode_outlined,
          title: 'Keep the screen on while viewing',
          value: s.keepScreenOn,
          onChanged: (v) => _ui(() => s.keepScreenOn = v),
        ),
        SettingsSwitch(
          icon: Icons.query_stats,
          title: 'Show connection stats',
          subtitle: 'Frame rate, bitrate and latency over the picture',
          value: s.showStats,
          onChanged: (v) => _ui(() => s.showStats = v),
        ),
      ]),
      gap,
      SettingsGroup(title: 'File transfer', children: [
        SettingsSlider(
          icon: Icons.call_split,
          title: 'Parallel connections',
          subtitle: 'More is faster on Wi-Fi',
          valueLabel: '${ns['lanes'] ?? 4}',
          value: ((ns['lanes'] as num?) ?? 4).toDouble(),
          min: 1,
          max: 8,
          divisions: 7,
          onChanged: (v) => _node({'lanes': v.round()}),
        ),
      ]),
      if (Plat.windows) ...[
        gap,
        SettingsGroup(title: 'Windows', children: [
          SettingsTile(
            icon: app.engine?.status == 'running' ? Icons.check_circle_outline : Icons.error_outline,
            iconTone: app.engine?.status == 'running' ? Tone.success : Tone.warning,
            title: 'Screen engine: ${app.engine?.status ?? 'off'}',
            subtitle: app.engine?.status == 'running'
                ? 'Video encoder: ${app.engine?.encoder}'
                : (app.engine?.lastError.isNotEmpty == true ? app.engine!.lastError : 'Starting…'),
          ),
          SettingsSwitch(
            icon: Icons.keyboard_arrow_down,
            title: 'Keep running in the tray when closed',
            subtitle: 'So your phone can reach this PC any time',
            value: s.minimizeToTray,
            onChanged: (v) => _ui(() => s.minimizeToTray = v),
          ),
          SettingsSwitch(
            icon: Icons.power_settings_new,
            title: 'Start with Windows',
            value: s.startWithWindows,
            onChanged: _startWithWindows,
          ),
        ]),
      ],
      gap,
      SettingsGroup(title: 'About', children: [
        SettingsTile(
          icon: Icons.info_outline,
          title: 'Ecosystem 3.0 · protocol v${Eco.protocol}',
          subtitle: 'Device id ${(me['id'] as String? ?? '').padRight(8).substring(0, 8)} · '
              'key ${(me['fp'] as String? ?? '').padRight(16).substring(0, 16)}',
        ),
      ]),
    ];
  }

  Widget _permTile(IconData icon, String title, String sub, bool ok, Future<void> Function() fix) => SettingsTile(
        icon: icon,
        title: title,
        subtitle: sub,
        trailing: ok
            ? const StatusPill('Allowed', tone: Tone.success)
            : FilledButton.tonal(onPressed: () async => fix(), child: const Text('Allow')),
      );

  Future<void> _editTurn() async {
    final url = TextEditingController(text: s.remote.turnUrl);
    final user = TextEditingController(text: s.remote.turnUser);
    final pass = TextEditingController(text: s.remote.turnPass);
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('TURN relay'),
        content: SizedBox(
          width: 420,
          child: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              const Text(
                'Devices connect to each other directly over the internet. A few networks (some mobile carriers, '
                'strict office or campus firewalls) block that; a TURN server relays the traffic instead. '
                'Free ones: Cloudflare Realtime TURN, Metered.ca. Enter the same server on both devices.',
              ),
              const SizedBox(height: Space.lg),
              TextField(controller: url, decoration: const InputDecoration(labelText: 'URL(s)', hintText: 'turn:turn.example.com:3478')),
              const SizedBox(height: Space.md),
              TextField(controller: user, decoration: const InputDecoration(labelText: 'Username')),
              const SizedBox(height: Space.md),
              TextField(controller: pass, decoration: const InputDecoration(labelText: 'Password'), obscureText: true),
            ]),
          ),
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
