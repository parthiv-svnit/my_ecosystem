import 'package:flutter/material.dart';

import '../app_state.dart';
import 'components.dart';
import 'theme.dart';
import 'widgets.dart';

class TransfersScreen extends StatelessWidget {
  const TransfersScreen({super.key, this.embedded = false});

  /// A page of the home screen (no app bar of its own) rather than a screen of its own.
  final bool embedded;

  @override
  Widget build(BuildContext context) {
    final app = AppState.instance;
    return ListenableBuilder(
      listenable: app,
      builder: (context, _) {
        final list = app.transfers.values.toList().reversed.toList();
        final running = list.where((t) => t['state'] == 'running').toList();
        final finished = list.where((t) => t['state'] != 'running').toList();
        final phone = MediaQuery.sizeOf(context).width < 600;
        final pad = phone ? Space.lg : Space.xxl;
        void openFolder() => openLocal(app.nodeSettings['receiveDir'] as String? ?? '', folder: true);
        final actions = <Widget>[
          if (phone)
            IconButton(tooltip: 'Open received files', onPressed: openFolder, icon: const Icon(Icons.folder_open_outlined))
          else
            OutlinedButton.icon(
                onPressed: openFolder, icon: const Icon(Icons.folder_open_outlined, size: 18), label: const Text('Received files')),
          if (finished.isNotEmpty)
            phone
                ? IconButton(tooltip: 'Clear finished', onPressed: app.clearTransfers, icon: const Icon(Icons.clear_all))
                : TextButton(onPressed: app.clearTransfers, child: const Text('Clear finished')),
        ];
        final content = ListView(
          padding: EdgeInsets.fromLTRB(pad, embedded ? (phone ? Space.md : 28) : Space.sm, pad, 48),
          children: [
            if (embedded) ...[
              PageHeader(
                title: 'Transfers',
                subtitle: Text(running.isEmpty
                    ? 'Files you send and receive show up here.'
                    : '${running.length} in progress'),
                actions: actions,
              ),
              const SizedBox(height: Space.xl),
            ],
            if (list.isEmpty)
              const AppCard(
                child: EmptyState(
                  icon: Icons.swap_vert,
                  tone: Tone.accent,
                  title: 'No transfers yet',
                  message: 'Drop files on a device, or use “Send files” on its card. Received files land in your '
                      'Downloads › Ecosystem folder.',
                ),
              ),
            if (running.isNotEmpty) ...[
              const SectionLabel('In progress'),
              _group(running),
              const SizedBox(height: Space.xl),
            ],
            if (finished.isNotEmpty) ...[
              const SectionLabel('Recent'),
              _group(finished),
            ],
          ],
        );
        final body = Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 900), child: content),
        );
        if (embedded) return SafeArea(bottom: false, child: body);
        return Scaffold(appBar: AppBar(title: const Text('Transfers'), actions: [...actions, const SizedBox(width: 8)]), body: body);
      },
    );
  }

  Widget _group(List<Map<String, dynamic>> items) => Container(
        decoration: BoxDecoration(
          color: AppColors.surface,
          borderRadius: BorderRadius.circular(Radii.lg),
          border: Border.all(color: AppColors.border),
        ),
        clipBehavior: Clip.antiAlias,
        child: Material(
          type: MaterialType.transparency,
          child: Column(children: [
            for (var i = 0; i < items.length; i++) ...[
              if (i > 0) const Divider(indent: 66),
              TransferTile(t: items[i]),
            ],
          ]),
        ),
      );
}
