import 'dart:io';

import 'package:flutter/material.dart';

import '../app_state.dart';
import '../core/constants.dart';
import 'components.dart';
import 'device_actions.dart';
import 'quickdrop_screen.dart';
import 'theme.dart';
import 'widgets.dart';

/// Files (or a link) handed to Ecosystem from outside - Android's share sheet,
/// Explorer's "Send with Ecosystem" / "Send to" - go to the devices picked here.
Future<void> chooseAndSend(BuildContext context, SharedContent what) async {
  final app = AppState.instance;
  final wide = MediaQuery.sizeOf(context).width >= 600;
  final Set<String>? ids;
  if (wide) {
    ids = await showDialog<Set<String>>(
      context: context,
      builder: (c) => Dialog(
        insetPadding: const EdgeInsets.all(Space.xl),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 480, maxHeight: 620),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(Space.xl, Space.xl, Space.xl, Space.lg),
            child: _SendPicker(what: what),
          ),
        ),
      ),
    );
  } else {
    ids = await showModalBottomSheet<Set<String>>(
      context: context,
      isScrollControlled: true,
      builder: (c) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(Space.lg, 0, Space.lg, Space.md),
          child: ConstrainedBox(
            constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(c).height * 0.8),
            child: _SendPicker(what: what),
          ),
        ),
      ),
    );
  }
  if (ids == null || ids.isEmpty) return;
  if (ids.contains(_quickDrop)) {
    if (context.mounted) await openQuickDrop(context, paths: what.paths);
    return;
  }
  final peers = app.peers.where((p) => ids!.contains(p.id)).toList();
  if (what.isText) {
    for (final p in peers) {
      try {
        await sendText(p, what.text!);
        app.toast('On ${p.name}’s clipboard: paste it there');
      } catch (e) {
        app.toast('${p.name}: ${e.toString().replaceFirst('Exception: ', '')}');
      }
    }
    return;
  }
  final n = what.paths.length;
  final ok = await app.sendToMany(ids, what.paths);
  if (ok > 0) {
    app.toast(ok == 1
        ? 'Sending ${_items(n)} to ${peers.length == 1 ? peers.first.name : '1 device'}…'
        : 'Sending ${_items(n)} to $ok devices…');
  }
}

/// Picked instead of devices: share through QuickDrop.
const _quickDrop = '\u0000quickdrop';

String _items(int n) => n == 1 ? '1 item' : '$n items';

class _SendPicker extends StatefulWidget {
  const _SendPicker({required this.what});
  final SharedContent what;

  @override
  State<_SendPicker> createState() => _SendPickerState();
}

class _SendPickerState extends State<_SendPicker> {
  final app = AppState.instance;
  final Set<String> _picked = {};

  @override
  void initState() {
    super.initState();
    final reachable = app.peers.where((p) => app.available(p.id)).toList();
    if (reachable.length == 1) _picked.add(reachable.first.id);
  }

  (IconData, Tone, String, String) _summary() {
    final w = widget.what;
    if (w.isText) {
      final t = w.text!;
      final link = Uri.tryParse(t)?.hasScheme == true && !t.contains(' ');
      return (link ? Icons.link_rounded : Icons.notes_rounded, Tone.info, link ? 'Send link' : 'Send text', t);
    }
    final names = w.paths.map((p) => p.split(RegExp(r'[\\/]')).where((s) => s.isNotEmpty).lastOrNull ?? p).toList();
    var bytes = 0;
    var folders = 0;
    for (final p in w.paths) {
      try {
        final type = FileSystemEntity.typeSync(p);
        if (type == FileSystemEntityType.directory) {
          folders++;
        } else {
          bytes += File(p).lengthSync();
        }
      } catch (_) {}
    }
    final size = folders == w.paths.length ? '' : formatBytes(bytes);
    if (names.length == 1) {
      return (
        folders == 1 ? Icons.folder_outlined : fileIcon(names.first),
        folders == 1 ? Tone.warning : fileTone(names.first),
        'Send “${names.first}”',
        folders == 1 ? 'Folder, with everything in it' : size,
      );
    }
    final shown = names.take(3).join(', ');
    final more = names.length > 3 ? ' and ${names.length - 3} more' : '';
    return (Icons.file_copy_outlined, Tone.accent, 'Send ${names.length} items', '$shown$more${size.isEmpty ? '' : ' · $size'}');
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final (icon, tone, title, detail) = _summary();
    final route = app.selectedRoute;
    final peers = app.peers.toList()
      ..sort((a, b) => (app.available(b.id) ? 1 : 0) - (app.available(a.id) ? 1 : 0));
    return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(children: [
        IconTile(icon, tone: tone, size: 44),
        const SizedBox(width: Space.md),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title, style: t.titleLarge, maxLines: 1, overflow: TextOverflow.ellipsis),
            if (detail.isNotEmpty)
              Text(detail, style: t.bodySmall, maxLines: 2, overflow: TextOverflow.ellipsis),
          ]),
        ),
      ]),
      if (widget.what.isText) ...[
        const SizedBox(height: Space.sm),
        Text('It goes to the device’s clipboard: paste it there.', style: t.bodySmall),
      ],
      if (!widget.what.isText) ...[
        const SizedBox(height: Space.lg),
        AppCard(
          padding: const EdgeInsets.fromLTRB(Space.md, Space.md, Space.sm, Space.md),
          onTap: () => Navigator.pop(context, {_quickDrop}),
          child: Row(children: [
            const IconTile(Icons.qr_code_2_rounded, tone: Tone.info, size: 36),
            const SizedBox(width: Space.md),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('QuickDrop', style: Theme.of(context).textTheme.titleSmall),
                Text('Any device on this network: it scans a QR code or types an address in its browser. No app needed.',
                    style: Theme.of(context).textTheme.bodySmall),
              ]),
            ),
            const Icon(Icons.chevron_right, color: AppColors.textFaint),
          ]),
        ),
      ],
      const SizedBox(height: Space.lg),
      SectionLabel(peers.length > 1 ? 'To (pick one or more)' : 'To'),
      if (peers.isEmpty)
        const Padding(
          padding: EdgeInsets.symmetric(vertical: Space.lg),
          child: EmptyState(
            icon: Icons.devices_other_outlined,
            title: 'No paired devices yet',
            message: 'Pair a device in Ecosystem first, then share again.',
          ),
        )
      else
        Flexible(
          child: SingleChildScrollView(
            child: SettingsGroup(children: [
              for (final p in peers) _row(p, route),
            ]),
          ),
        ),
      const SizedBox(height: Space.lg),
      Row(mainAxisAlignment: MainAxisAlignment.end, children: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
        const SizedBox(width: Space.sm),
        FilledButton.icon(
          onPressed: _picked.isEmpty ? null : () => Navigator.pop(context, Set.of(_picked)),
          icon: const Icon(Icons.send_rounded, size: 18),
          label: Text(_picked.length > 1 ? 'Send to ${_picked.length}' : 'Send'),
        ),
      ]),
    ]);
  }

  Widget _row(PeerView p, NetRoute route) {
    final on = app.available(p.id);
    final picked = _picked.contains(p.id);
    void toggle() => setState(() => picked ? _picked.remove(p.id) : _picked.add(p.id));
    return InkWell(
      onTap: toggle,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(Space.md, Space.sm, Space.sm, Space.sm),
        child: Row(children: [
          IconTile(platformIcon(p.platform), tone: on ? Tone.accent : Tone.neutral, size: 36),
          const SizedBox(width: Space.md),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(p.name, style: Theme.of(context).textTheme.titleSmall, maxLines: 1, overflow: TextOverflow.ellipsis),
              Text(on ? 'Reachable · ${route.title}' : 'Not reachable on ${route.title} right now',
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(color: on ? AppColors.successText : null)),
            ]),
          ),
          Checkbox(value: picked, onChanged: (_) => toggle()),
        ]),
      ),
    );
  }
}
