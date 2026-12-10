import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../app_state.dart';
import '../core/constants.dart';
import '../core/node/files.dart' show storageRoots;
import '../core/quickdrop.dart';
import '../platform/android_bridge.dart';
import 'components.dart';
import 'theme.dart';
import 'widgets.dart';

/// Opens QuickDrop: [paths] for any device on this network to download from its
/// browser, or (none) this device's storage to browse.
Future<void> openQuickDrop(BuildContext context, {List<String>? paths}) =>
    Navigator.push(context, MaterialPageRoute(builder: (_) => QuickDropScreen(paths: paths)));

/// Shows the QR code and address of what QuickDrop shares, who opened it and what
/// they download. Sharing lasts while this page is open.
class QuickDropScreen extends StatefulWidget {
  const QuickDropScreen({super.key, this.paths});
  final List<String>? paths;

  @override
  State<QuickDropScreen> createState() => _QuickDropScreenState();
}

class _QuickDropScreenState extends State<QuickDropScreen> with WidgetsBindingObserver {
  final qd = QuickDrop.instance;
  AppState get app => AppState.instance;
  List<String>? _paths;
  String? _shown; // the address whose QR code is on show (null: the main one)
  bool _allFiles = true; // Android: may read all of the storage
  Timer? _clock; // "changed a minute ago", "opened 20 s ago"

  @override
  void initState() {
    super.initState();
    _paths = widget.paths;
    WidgetsBinding.instance.addObserver(this);
    qd.addListener(_onDrop);
    _clock = Timer.periodic(const Duration(seconds: 10), (_) => mounted ? setState(() {}) : null);
    _share();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    qd.removeListener(_onDrop);
    _clock?.cancel();
    unawaited(qd.stop());
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // back from Android's "All files access" page
    if (state == AppLifecycleState.resumed && _paths == null) _checkAccess();
  }

  void _onDrop() {
    if (!mounted) return;
    if (_shown != null && !qd.addresses.contains(_shown)) _shown = null;
    setState(() {});
  }

  Future<void> _share() async {
    final paths = _paths;
    if (paths != null) {
      await qd.shareFiles(paths);
    } else {
      final inbox = app.nodeSettings['receiveDir'] as String? ?? '';
      final roots = (await storageRoots(inbox))
          .map((r) => DropRoot(r['name'] as String, r['path'] as String))
          .toList();
      final name = app.myName.isEmpty ? 'This device' : app.myName;
      await qd.start(roots, storage: true, title: name);
      await _checkAccess();
    }
  }

  Future<void> _checkAccess() async {
    if (!Platform.isAndroid) return;
    final ok = await AndroidBridge.allFilesAccess();
    if (mounted && ok != _allFiles) setState(() => _allFiles = ok);
  }

  Future<void> _pickFiles() async {
    final res = await FilePicker.pickFiles();
    final paths = res.map((f) => f.path).whereType<String>().toList();
    if (paths.isEmpty) return;
    setState(() => _paths = paths);
    await _share();
  }

  Future<void> _shareStorage() async {
    setState(() => _paths = null);
    await _share();
  }

  Future<bool> _confirmLeave() async {
    final n = qd.downloads.length;
    if (n == 0) return true;
    return confirm(context, 'Stop sharing?',
        n == 1 ? 'A download is still running. It stops if you leave.' : '$n downloads are still running. They stop if you leave.',
        'Stop sharing');
  }

  @override
  Widget build(BuildContext context) {
    final wide = MediaQuery.sizeOf(context).width >= 760;
    final pad = wide ? Space.xxl : Space.lg;
    final left = [_codeCard(context)];
    final right = [
      ..._notices(context),
      _activity(context),
      const SizedBox(height: Space.lg),
      _what(context),
    ];
    return PopScope(
      canPop: qd.downloads.isEmpty,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        if (await _confirmLeave() && context.mounted) {
          await qd.stop();
          if (context.mounted) Navigator.pop(context);
        }
      },
      child: Scaffold(
        appBar: AppBar(
          title: const Text('QuickDrop'),
          actions: [
            Padding(
              padding: const EdgeInsets.only(right: Space.md),
              child: TextButton.icon(
                onPressed: () => Navigator.maybePop(context),
                icon: const Icon(Icons.stop_circle_outlined, size: 18),
                label: const Text('Stop sharing'),
              ),
            ),
          ],
        ),
        body: CenteredListView(
          maxWidth: 1040,
          padding: EdgeInsets.fromLTRB(pad, Space.md, pad, 40),
          children: [
            if (qd.error != null) ...[
              Callout(icon: Icons.error_outline, tone: Tone.danger, title: qd.error!),
              const SizedBox(height: Space.lg),
            ],
            if (wide)
              Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                SizedBox(width: 380, child: Column(children: left)),
                const SizedBox(width: Space.xl),
                Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: right)),
              ])
            else ...[
              ...left,
              const SizedBox(height: Space.lg),
              ...right,
            ],
          ],
        ),
      ),
    );
  }

  Widget _codeCard(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final addr = _shown ?? qd.addresses.firstOrNull;
    final url = addr == null || !qd.running ? null : 'http://$addr:${qd.port}';
    return AppCard(
      padding: const EdgeInsets.all(Space.xl),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (!qd.running)
          const SizedBox(height: 260, child: Center(child: CircularProgressIndicator()))
        else if (url == null)
          const EmptyState(
            icon: Icons.wifi_off_rounded,
            tone: Tone.warning,
            title: 'Not on a network',
            message: 'Connect to Wi-Fi (or turn on this device’s hotspot). The code shows up as soon as it’s on one.',
          )
        else ...[
          Center(
            child: Container(
              decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(Radii.lg)),
              padding: const EdgeInsets.all(Space.sm),
              child: QrImageView(
                key: ValueKey(url),
                data: url,
                size: 232,
                backgroundColor: Colors.white,
                semanticsLabel: 'QR code for $url',
              ),
            ),
          ),
          const SizedBox(height: Space.lg),
          Text('Scan it with the other device’s camera, or type this in its browser:',
              style: t.bodySmall, textAlign: TextAlign.center),
          const SizedBox(height: Space.sm),
          Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            Flexible(
              child: SelectableText(
                url.replaceFirst('http://', ''),
                style: t.titleLarge?.copyWith(fontFeatures: tabular, color: AppColors.accentBright),
                textAlign: TextAlign.center,
              ),
            ),
            IconButton(
              tooltip: 'Copy the address',
              icon: const Icon(Icons.copy_rounded, size: 18),
              onPressed: () {
                Clipboard.setData(ClipboardData(text: url));
                showToast(context, 'Address copied');
              },
            ),
          ]),
          const SizedBox(height: Space.xs),
          Text('No app needed there. Both must be on the same Wi-Fi, or it on this device’s hotspot.',
              style: t.bodySmall?.copyWith(color: AppColors.textFaint), textAlign: TextAlign.center),
          if (qd.addresses.length > 1) ...[
            const SizedBox(height: Space.lg),
            Text('Not opening? This device is on more than one network. Try:', style: t.bodySmall),
            const SizedBox(height: Space.xs),
            Wrap(spacing: Space.sm, runSpacing: Space.xs, children: [
              for (final a in qd.addresses)
                ChoiceChip(
                  label: Text(a, style: const TextStyle(fontFeatures: tabular)),
                  selected: a == addr,
                  onSelected: (_) => setState(() => _shown = a),
                ),
            ]),
          ],
        ],
      ]),
    );
  }

  List<Widget> _notices(BuildContext context) {
    final out = <Widget>[];
    final changed = qd.addressChangedAt;
    if (changed != null && DateTime.now().difference(changed) < const Duration(minutes: 3)) {
      out.add(Callout(
        icon: Icons.sync_alt_rounded,
        tone: Tone.info,
        title: 'This device’s address changed (it was ${qd.previousAddress})',
        message: 'The code and address above are the new ones. Pages already open find it again by themselves; '
            'a download that was cut off can be started again there.',
      ));
    }
    if (qd.sharesStorage) {
      out.add(Callout(
        icon: Icons.warning_amber_rounded,
        tone: Tone.warning,
        title: 'All of this device’s storage is shared',
        message: 'Anyone on this network who opens the address can browse and download its files, '
            'until you stop sharing or leave this page.',
        action: TextButton(onPressed: _pickFiles, child: const Text('Share files instead')),
      ));
      if (!_allFiles) {
        out.add(Callout(
          icon: Icons.folder_off_outlined,
          tone: Tone.danger,
          title: 'Allow access to all files',
          message: 'Without it Android only lets Ecosystem show its own folders.',
          action: FilledButton(onPressed: AndroidBridge.requestAllFilesAccess, child: const Text('Allow')),
        ));
      }
    }
    return [
      for (final w in out) ...[w, const SizedBox(height: Space.lg)],
    ];
  }

  Widget _activity(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final who = qd.recentClients;
    final rows = <Widget>[
      for (final d in qd.downloads)
        Padding(
          padding: const EdgeInsets.fromLTRB(Space.lg, Space.md, Space.lg, Space.md),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Row(children: [
              Icon(fileIcon(d.name), size: 18, color: AppColors.textMuted),
              const SizedBox(width: Space.sm),
              Expanded(child: Text(d.name, style: t.titleSmall, maxLines: 1, overflow: TextOverflow.ellipsis)),
              Text(
                d.total == null ? formatBytes(d.sent) : '${formatBytes(d.sent)} of ${formatBytes(d.total!)}',
                style: t.bodySmall?.copyWith(fontFeatures: tabular),
              ),
            ]),
            const SizedBox(height: Space.sm),
            LinearProgressIndicator(
              value: d.total == null || d.total == 0 ? null : (d.sent / d.total!).clamp(0.0, 1.0),
              minHeight: 4,
              borderRadius: BorderRadius.circular(2),
            ),
            const SizedBox(height: 2),
            Text('to ${d.client}', style: t.bodySmall?.copyWith(color: AppColors.textFaint)),
          ]),
        ),
    ];
    final summary = qd.bytesSent == 0
        ? (who.isEmpty ? 'Waiting for someone to open it…' : 'Opened by ${who.join(', ')}')
        : '${formatBytes(qd.bytesSent)} sent${qd.filesSent > 0 ? ' · ${qd.filesSent} file${qd.filesSent == 1 ? '' : 's'} done' : ''}'
            '${who.isEmpty ? '' : ' · open on ${who.join(', ')}'}';
    return SettingsGroup(title: 'Activity', children: [
      SettingsTile(
        icon: qd.downloads.isEmpty ? Icons.devices_other_outlined : Icons.downloading_rounded,
        iconTone: qd.downloads.isEmpty ? Tone.neutral : Tone.accent,
        title: qd.downloads.isEmpty
            ? 'Nothing downloading'
            : '${qd.downloads.length} download${qd.downloads.length == 1 ? '' : 's'} running',
        subtitle: summary,
      ),
      ...rows,
    ]);
  }

  Widget _what(BuildContext context) {
    final roots = qd.roots;
    return SettingsGroup(title: qd.sharesStorage ? 'Shared' : 'Shared (${roots.length})', children: [
      if (qd.sharesStorage)
        const SettingsTile(
          icon: Icons.sd_storage_outlined,
          iconTone: Tone.accent,
          title: 'This device’s storage',
          subtitle: 'Its folders and drives, to browse and download from',
        )
      else ...[
        for (final r in roots.take(30))
          SettingsTile(
            icon: r.dir ? Icons.folder_outlined : fileIcon(r.name),
            iconTone: r.dir ? Tone.warning : fileTone(r.name),
            title: r.name,
            subtitle: r.dir ? 'Folder, with everything in it' : _size(r.path),
          ),
        if (roots.length > 30) SettingsTile(title: 'and ${roots.length - 30} more'),
      ],
      SettingsTile(
        icon: qd.sharesStorage ? Icons.file_open_outlined : Icons.sd_storage_outlined,
        title: qd.sharesStorage ? 'Share only some files' : 'Share the whole storage instead',
        subtitle: qd.sharesStorage ? 'Pick the files; the code stays the same' : 'Let them browse all of this device’s folders',
        onTap: qd.sharesStorage ? _pickFiles : _shareStorage,
      ),
    ]);
  }

  static String _size(String path) {
    try {
      return formatBytes(File(path).lengthSync());
    } catch (_) {
      return '';
    }
  }
}
