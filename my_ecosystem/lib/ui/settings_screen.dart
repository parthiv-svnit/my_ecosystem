import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_state.dart';
import '../core/constants.dart';
import '../core/discovery.dart';
import '../platform/android_bridge.dart';
import '../platform/windows_startup.dart';
import 'components.dart';
import 'viewer/phone_hints.dart';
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
  List<Map<String, dynamic>> _findLog = const [];
  final Set<String> _asked = {}; // permissions asked for here: asked again, Android stays silent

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
      'recordAudio': app.hostStatus['recordAudio'] == true,
    };
    final log = await AndroidBridge.findLog();
    if (mounted) {
      setState(() {
        _perm = p;
        _findLog = log;
      });
    }
  }

  /// Asks Android for a permission; when it won't ask again (denied before), opens the app's settings.
  Future<void> _ask(String name) async {
    final again = !_asked.add(name);
    final asked = await AndroidBridge.requestPermissions([name]);
    if (!asked || again) {
      await AndroidBridge.openAppSettings();
      if (mounted) showToast(context, 'Allow it under Permissions, then come back.');
    }
  }

  Future<void> _setFind(bool on) async {
    await app.setAllowFind(on);
    if (on && app.hostStatus['find'] is Map) {
      final can = (app.hostStatus['find'] as Map).cast<String, dynamic>();
      // location first (background location can only be asked for after it)
      final need = [
        if (can['location'] != true) 'location',
        if (can['notifications'] != true) 'notifications',
      ];
      if (need.isNotEmpty) await AndroidBridge.requestPermissions(need);
    }
    await _refreshPerms();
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
    final ok = await app.setStartWithWindows(on);
    if (!mounted) return;
    setState(() {});
    if (!ok) showToast(context, 'Windows didn’t accept the change. Try again, or use Task Manager → Startup apps.');
  }

  String _startupSubtitle() {
    final st = app.startup;
    if (!WindowsStartup.supported) {
      return st.on
          ? 'This development build can’t change it: it starts ${_shortExe(st.command)}'
          : 'Only the built app (dist folder or installed) can start with Windows';
    }
    if (st.registered && st.disabled) return 'Turned off in Task Manager → Startup apps. Switch on to allow it again.';
    if (st.on) return 'Starts hidden in the tray when you sign in, so your devices can always reach this PC';
    return 'Off: devices can reach this PC only while Ecosystem is open';
  }

  static String _shortExe(String cmd) {
    final exe = exeOfCommand(cmd);
    final parts = exe.split(r'\');
    return parts.length > 3 ? '…\\${parts.sublist(parts.length - 3).join(r'\')}' : exe;
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: app,
      builder: (context, _) {
        final phone = MediaQuery.sizeOf(context).width < 600;
        final pad = phone ? Space.lg : Space.xxl;
        final body = CenteredListView(
          maxWidth: 780,
          padding: EdgeInsets.fromLTRB(pad, widget.embedded ? (phone ? Space.md : 28) : Space.sm, pad, 48),
          children: [
            if (widget.embedded) ...[
              const PageHeader(title: 'Settings', subtitle: Text('This device, sharing, connections and the picture.')),
              const SizedBox(height: Space.xl),
            ],
            ..._sections(),
          ],
        );
        if (widget.embedded) return SafeArea(bottom: false, child: body);
        return Scaffold(appBar: AppBar(title: const Text('Settings')), body: body);
      },
    );
  }

  /// What direct access is doing on this phone, and what brings it back.
  (String, String) _directText() {
    final hs = app.hostStatus;
    final direct = hs['direct'] == true;
    if (direct) {
      final touch = hs['directInput'] != false;
      final setting = injectSetting((hs['maker'] as String? ?? '').toLowerCase());
      return (
        'On — controlled as if it were in your hand',
        touch
            ? 'No “Start now” prompt, real touch and keys, its sound on the PC, works with the screen off. '
                'It lasts until the phone restarts.'
            : 'On, but this phone blocks touch from it: turn on ${setting ?? 'input from USB debugging'} in '
                'Developer options.',
      );
    }
    final auto = hs['autoConsent'] == true;
    final after = auto
        ? 'Screen sharing still starts without asking (your PC allowed it). Plug the phone into your PC once to bring '
            'back real touch, sound and screen-off control.'
        : 'Plug the phone into your PC once (USB debugging on, Ecosystem running there) to bring it back.';
    return switch (hs['directState']) {
      'standby' => (
          'On — resting',
          'Unplugging closed it; it starts again by itself as soon as one of your devices connects. '
              'It lasts until the phone restarts.',
        ),
      'restarted' => ('Ended when the phone restarted', 'Android ends it at every restart. $after'),
      'updated' => ('Ended when Ecosystem was updated', after),
      'stopped_here' => ('Turned off', after),
      'stopped' => ('Stopped', 'Android stopped it. $after'),
      'off' => ('Off', 'Turn on “Let paired devices control this device” above first.'),
      _ => (
          'Not set up yet',
          'Plug this phone into your PC once (USB debugging on) with Ecosystem running there: no more prompts, '
              'real touch, its sound on the PC, and control with the phone’s screen off.',
        ),
    };
  }

  /// Keep direct access after unplugging: what it does, and the one step it may still need.
  Widget _keepDirectTile() {
    final hs = app.hostStatus;
    final keep = hs['keepUnplugged'] != false;
    final allowed = hs['adbAllowed'] == true;
    final String sub;
    Widget? step;
    if (!keep) {
      // Turning it off can't close what a PC turned on earlier without restarting adbd (that would
      // end direct access right now): say how long it stays.
      final open = hs['adbTcp'] == true
          ? ' USB debugging stays reachable on your network until this phone restarts '
              '(any computer still needs your OK on this phone).'
          : '';
      sub = 'Off: on many phones unplugging ends direct access, until the phone is plugged in again.$open';
    } else if (allowed) {
      sub = 'If unplugging ends it, this phone starts it again by itself, until it restarts. Meanwhile '
          'USB debugging also listens on your network; any other computer still needs your OK on this phone.';
    } else if (hs['adbTcp'] == true) {
      sub = 'One step left: tap Allow, then in Android’s prompt tick “Always allow” and tap Allow.';
      step = Align(
        alignment: Alignment.centerLeft,
        child: FilledButton.tonal(onPressed: AndroidBridge.allowDirectRestart, child: const Text('Allow')),
      );
    } else {
      sub = 'Set up the next time this phone is plugged into your PC (it asks you to allow it once).';
    }
    return SettingsSwitch(
      icon: Icons.usb_off_outlined,
      title: 'Keep it after unplugging',
      subtitle: sub,
      value: keep,
      below: step,
      onChanged: (v) async {
        await AndroidBridge.setKeepDirect(v);
        await app.refreshHostStatus();
      },
    );
  }

  List<Widget> _findSection() {
    final hs = app.hostStatus;
    final can = (hs['find'] as Map?)?.cast<String, dynamic>() ?? const {};
    final on = app.allowFind;
    final t = Theme.of(context).textTheme;
    Widget perm(IconData icon, String title, String sub, bool ok, String name, {bool enabled = true}) => SettingsTile(
          icon: icon,
          title: title,
          subtitle: sub,
          trailing: ok
              ? const StatusPill('Allowed', tone: Tone.success)
              : FilledButton.tonal(onPressed: enabled ? () => _ask(name) : null, child: const Text('Allow')),
        );
    return [
      SettingsGroup(title: 'Find this phone', children: [
        SettingsSwitch(
          icon: Icons.travel_explore,
          title: 'Let my paired devices find this phone',
          subtitle: 'If it’s lost: its live location, ringing, and its camera and microphone, also while it’s locked. '
              'This phone shows a notification each time, and keeps a log.',
          value: on,
          onChanged: _setFind,
        ),
        if (on) ...[
          perm(Icons.my_location, 'Location', can['precise'] == false && can['location'] == true
              ? 'Approximate only: allow precise location for an exact spot'
              : 'Where it is', can['precise'] == true, 'location'),
          perm(Icons.share_location, 'Location all the time', 'So it can answer after a restart, before Ecosystem is opened',
              can['background'] == true, 'background_location', enabled: can['location'] == true),
          perm(Icons.photo_camera_outlined, 'Camera', 'See what’s around it', can['camera'] == true, 'camera'),
          perm(Icons.mic_none_outlined, 'Microphone', 'Hear what’s around it (also lets PCs hear this phone’s sound)',
              can['mic'] == true || hs['recordAudio'] == true, 'microphone'),
          perm(Icons.notifications_outlined, 'Notifications', 'Shows when a device is finding this phone',
              can['notifications'] == true, 'notifications'),
          if (can['location_on'] == false)
            const SettingsTile(
              icon: Icons.location_off_outlined,
              iconTone: Tone.warning,
              title: 'Location is off on this phone',
              subtitle: 'Turn it on in quick settings. With direct access, the device finding it can turn it on.',
            ),
        ],
      ]),
      if (on || _findLog.isNotEmpty) ...[
        const SizedBox(height: Space.md),
        SettingsGroup(title: 'Who found this phone', children: [
          if (_findLog.isEmpty)
            const SettingsTile(title: 'Nobody yet', subtitle: 'Every time a device finds this phone, it’s listed here.')
          else ...[
            for (final e in _findLog.reversed.take(20))
              SettingsTile(
                icon: switch (e['what']) {
                  'camera' => Icons.photo_camera_outlined,
                  'microphone' => Icons.mic_none_outlined,
                  _ => Icons.location_on_outlined,
                },
                title: '${e['peer'] ?? 'A device'} · ${e['what'] ?? 'location'}',
                subtitle: e['t'] is num ? _when(DateTime.fromMillisecondsSinceEpoch((e['t'] as num).toInt())) : null,
              ),
            SettingsTile(
              title: _findLog.length > 20 ? 'And ${_findLog.length - 20} earlier' : '',
              trailing: TextButton(
                onPressed: () async {
                  await AndroidBridge.clearFindLog();
                  await _refreshPerms();
                },
                child: const Text('Clear'),
              ),
            ),
          ],
        ]),
      ],
      if (!on)
        Padding(
          padding: const EdgeInsets.only(top: Space.sm, left: Space.xs, right: Space.xs),
          child: Text('Off: nobody can find this phone. Turn it on before it’s lost: it can’t be turned on from afar.',
              style: t.bodySmall),
        ),
    ];
  }

  static String _when(DateTime t) {
    String two(int n) => n.toString().padLeft(2, '0');
    return '${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)} · ${timeAgo(t)}';
  }

  List<Widget> _sections() {
    final ns = app.nodeSettings;
    final me = app.me;
    final direct = app.hostStatus['direct'] == true || app.hostStatus['directState'] == 'standby';
    final (directTitle, directSub) = _directText();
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
            title: directTitle,
            subtitle: directSub,
            trailing: direct ? TextButton(onPressed: AndroidBridge.directStop, child: const Text('Turn off')) : null,
          ),
          _keepDirectTile(),
        ]),
        gap,
        SettingsGroup(title: 'Battery', children: [
          SettingsSwitch(
            icon: Icons.nights_stay_outlined,
            title: 'Stay reachable with the screen off',
            subtitle: app.hostStatus['stayAwake'] == true
                ? 'On: answers at once, and Remote reaches it while it sleeps. Uses more battery; it lets go '
                    'below 10%.'
                : 'Off: asleep on battery, it still answers your devices on the same network (after a moment), '
                    'but not over Remote. Always on while charging.',
            value: app.hostStatus['stayAwake'] == true,
            onChanged: (v) async {
              await app.setStayAwake(v);
              if (mounted) setState(() {});
            },
          ),
        ]),
        gap,
        ..._findSection(),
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
                  if ((app.hostStatus['sdk'] as num? ?? 0) >= 29)
                    _permTile(
                        Icons.volume_up_outlined,
                        'Sound without direct access',
                        'Lets your devices hear this phone while it shares its screen. Android calls it “Microphone”; '
                            'direct access doesn’t need it.',
                        _perm['recordAudio'] ?? false,
                        () => _ask('microphone')),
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
      SettingsGroup(title: 'Picture and sound (when viewing other devices)', children: [
        SettingsSwitch(
          icon: Icons.volume_up_outlined,
          title: 'Play the sound of the device on show',
          subtitle: 'PCs, and phones with direct access (or Android 10+ while sharing its screen)',
          value: s.sound,
          onChanged: (v) => _ui(() => s.sound = v),
        ),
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
            subtitle: _startupSubtitle(),
            value: app.startup.on,
            onChanged: WindowsStartup.supported ? _startWithWindows : null,
          ),
          SettingsSwitch(
            icon: Icons.ios_share_rounded,
            title: 'Send with Ecosystem from Explorer',
            subtitle: WindowsStartup.supported
                ? 'Right-click files or folders → Send with Ecosystem (on Windows 11 under “Show more options”), '
                    'and Send to → Ecosystem'
                : 'Only the built app (dist folder or installed) adds this',
            value: app.explorerMenu,
            onChanged: WindowsStartup.supported
                ? (v) async {
                    final ok = await app.setExplorerMenu(v);
                    if (mounted && !ok) showToast(context, 'Windows didn’t accept the change. Try again.');
                  }
                : null,
          ),
        ]),
      ],
      gap,
      SettingsGroup(title: 'About', children: [
        SettingsTile(
          icon: Icons.info_outline,
          title: app.appVersion.isEmpty ? 'Ecosystem' : 'Ecosystem ${app.appVersion}',
          subtitle: 'Device id ${(me['id'] as String? ?? '').padRight(8).substring(0, 8)} · '
              'key ${(me['fp'] as String? ?? '').padRight(16).substring(0, 16)} · protocol ${Eco.protocol}',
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
