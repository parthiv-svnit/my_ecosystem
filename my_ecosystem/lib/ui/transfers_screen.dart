import 'package:flutter/material.dart';

import '../app_state.dart';
import 'widgets.dart';

class TransfersScreen extends StatelessWidget {
  const TransfersScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final app = AppState.instance;
    return ListenableBuilder(
      listenable: app,
      builder: (context, _) {
        final list = app.transfers.values.toList().reversed.toList();
        return Scaffold(
          appBar: AppBar(
            title: const Text('Transfers'),
            actions: [
              IconButton(
                tooltip: 'Open received files',
                icon: const Icon(Icons.folder_open),
                onPressed: () => openLocal(app.nodeSettings['receiveDir'] as String? ?? '', folder: true),
              ),
              IconButton(tooltip: 'Clear finished', icon: const Icon(Icons.clear_all), onPressed: app.clearTransfers),
            ],
          ),
          body: list.isEmpty
              ? const Center(child: Text('No transfers yet'))
              : ListView.separated(
                  itemCount: list.length,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (_, i) => TransferTile(t: list[i]),
                ),
        );
      },
    );
  }
}
