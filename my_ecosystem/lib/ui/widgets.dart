import 'dart:io';

import 'package:flutter/material.dart';

import '../app_state.dart';
import '../core/constants.dart';
import '../platform/android_bridge.dart';

const accent = Color(0xFF818CF8);

void showToast(BuildContext context, String msg, {SnackBarAction? action}) {
  ScaffoldMessenger.maybeOf(context)
    ?..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(msg), action: action, duration: const Duration(seconds: 3)));
}

Future<String?> promptText(BuildContext context, String title, String hint, {String initial = ''}) {
  final c = TextEditingController(text: initial);
  return showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: TextField(
        controller: c,
        autofocus: true,
        decoration: InputDecoration(hintText: hint),
        onSubmitted: (v) => Navigator.pop(ctx, v),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
        FilledButton(onPressed: () => Navigator.pop(ctx, c.text), child: const Text('OK')),
      ],
    ),
  );
}

Future<bool> confirm(BuildContext context, String title, String body, String yes) async {
  final r = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: Text(body),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
        FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(yes)),
      ],
    ),
  );
  return r == true;
}

IconData fileIcon(String name) {
  final ext = name.contains('.') ? name.split('.').last.toLowerCase() : '';
  return switch (ext) {
    'jpg' || 'jpeg' || 'png' || 'gif' || 'webp' || 'heic' || 'bmp' => Icons.image_outlined,
    'mp4' || 'mkv' || 'mov' || 'avi' || 'webm' || '3gp' => Icons.movie_outlined,
    'mp3' || 'wav' || 'flac' || 'm4a' || 'aac' || 'ogg' || 'opus' => Icons.music_note_outlined,
    'pdf' => Icons.picture_as_pdf_outlined,
    'zip' || 'rar' || '7z' || 'tar' || 'gz' => Icons.archive_outlined,
    'apk' || 'exe' || 'msi' => Icons.install_desktop_outlined,
    'doc' || 'docx' || 'txt' || 'md' || 'rtf' || 'odt' => Icons.description_outlined,
    'xls' || 'xlsx' || 'csv' => Icons.table_chart_outlined,
    'ppt' || 'pptx' => Icons.slideshow_outlined,
    _ => Icons.insert_drive_file_outlined,
  };
}

IconData platformIcon(String platform) => switch (platform) {
      'android' => Icons.smartphone,
      'windows' => Icons.desktop_windows_outlined,
      'macos' => Icons.laptop_mac,
      'linux' => Icons.computer,
      _ => Icons.devices_other,
    };

Future<void> openLocal(String path, {bool folder = false}) async {
  if (Platform.isWindows) {
    if (folder) {
      await Process.run('explorer.exe', [path]);
    } else {
      await Process.run('explorer.exe', ['/select,', path]);
    }
  } else if (Platform.isAndroid) {
    if (folder) {
      await AndroidBridge.openFolder(path);
    } else {
      await AndroidBridge.openFile(path);
    }
  }
}

/// One transfer with progress, speed and ETA.
class TransferTile extends StatelessWidget {
  const TransferTile({super.key, required this.t, this.compact = false});
  final Map<String, dynamic> t;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final total = (t['total'] as num?)?.toInt() ?? 0;
    final done = (t['done'] as num?)?.toInt() ?? 0;
    final state = t['state'] as String? ?? 'running';
    final speed = (t['speed'] as num?)?.toDouble() ?? 0;
    final p = total > 0 ? (done / total).clamp(0.0, 1.0) : (state == 'done' ? 1.0 : 0.0);
    final dir = t['direction'] as String? ?? 'send';
    final peer = t['peerName'] as String? ?? '';
    final title = switch (dir) {
      'send' => 'To $peer',
      'receive' => 'From $peer',
      _ => 'From $peer (incoming)',
    };
    final eta = speed > 0 && total > done ? Duration(seconds: ((total - done) / speed).round()) : null;
    final sub = switch (state) {
      'running' =>
        '${formatBytes(done)} of ${formatBytes(total)} · ${formatSpeed(speed)}${eta != null ? ' · ${_eta(eta)} left' : ''}',
      'done' => '${t['files']} file(s) · ${formatBytes(total)} · avg ${formatSpeed(speed)}',
      'cancelled' => 'Cancelled',
      _ => 'Failed: ${t['error'] ?? ''}',
    };
    final icon = switch (state) {
      'done' => const Icon(Icons.check_circle, color: Colors.greenAccent),
      'failed' => const Icon(Icons.error, color: Colors.redAccent),
      'cancelled' => const Icon(Icons.cancel, color: Colors.white38),
      _ => Icon(dir == 'send' ? Icons.upload : Icons.download, color: accent),
    };
    return ListTile(
      dense: compact,
      leading: icon,
      title: Text(title + (t['current'] != null && state == 'running' && !compact ? ' · ${t['current']}' : ''),
          maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (state == 'running') ...[
          const SizedBox(height: 4),
          LinearProgressIndicator(value: total > 0 ? p : null, minHeight: 4, borderRadius: BorderRadius.circular(2)),
          const SizedBox(height: 4),
        ],
        Text(sub, maxLines: 2, overflow: TextOverflow.ellipsis),
      ]),
      trailing: state == 'running'
          ? IconButton(
              tooltip: 'Cancel',
              icon: const Icon(Icons.close),
              onPressed: () => AppState.instance.cancelTransfer(t['id'] as String),
            )
          : (state == 'done' && dir != 'send' && t['dest'] != null)
              ? IconButton(
                  tooltip: 'Open folder',
                  icon: const Icon(Icons.folder_open),
                  onPressed: () => openLocal(t['dest'] as String, folder: true),
                )
              : null,
    );
  }

  String _eta(Duration d) => d.inHours > 0
      ? '${d.inHours}h ${d.inMinutes.remainder(60)}m'
      : d.inMinutes > 0
          ? '${d.inMinutes}m ${d.inSeconds.remainder(60)}s'
          : '${d.inSeconds}s';
}
