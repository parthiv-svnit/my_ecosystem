import 'dart:io';

import 'package:flutter/material.dart';

import '../app_state.dart';
import '../core/constants.dart';
import '../platform/android_bridge.dart';
import 'components.dart';
import 'theme.dart';

/// Accent for icons and text on dark backgrounds.
const accent = AppColors.accentBright;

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
      content: SizedBox(
        width: 360,
        child: TextField(
          controller: c,
          autofocus: true,
          decoration: InputDecoration(hintText: hint),
          onSubmitted: (v) => Navigator.pop(ctx, v),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('Cancel')),
        FilledButton(onPressed: () => Navigator.pop(ctx, c.text), child: const Text('Save')),
      ],
    ),
  );
}

Future<bool> confirm(BuildContext context, String title, String body, String yes, {bool destructive = true}) async {
  final r = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: SizedBox(width: 360, child: Text(body)),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
        FilledButton(
          style: destructive ? FilledButton.styleFrom(backgroundColor: AppColors.danger) : null,
          onPressed: () => Navigator.pop(ctx, true),
          child: Text(yes),
        ),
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

/// Colour family of a file type, so lists are easy to scan.
Tone fileTone(String name) {
  final ext = name.contains('.') ? name.split('.').last.toLowerCase() : '';
  return switch (ext) {
    'jpg' || 'jpeg' || 'png' || 'gif' || 'webp' || 'heic' || 'bmp' => Tone.success,
    'mp4' || 'mkv' || 'mov' || 'avi' || 'webm' || '3gp' => Tone.danger,
    'mp3' || 'wav' || 'flac' || 'm4a' || 'aac' || 'ogg' || 'opus' => Tone.info,
    'pdf' => Tone.danger,
    'zip' || 'rar' || '7z' || 'tar' || 'gz' || 'apk' || 'exe' || 'msi' => Tone.warning,
    _ => Tone.neutral,
  };
}

/// "just now", "5 min ago", "3 h ago", "yesterday", "4 days ago", or the date.
String timeAgo(DateTime t, {DateTime? now}) {
  final d = (now ?? DateTime.now()).difference(t);
  if (d.inMinutes < 1) return 'just now';
  if (d.inHours < 1) return '${d.inMinutes} min ago';
  if (d.inDays < 1) return '${d.inHours} h ago';
  if (d.inDays == 1) return 'yesterday';
  if (d.inDays < 7) return '${d.inDays} days ago';
  const months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];
  return 'on ${t.day} ${months[t.month - 1]}';
}

IconData platformIcon(String platform) => switch (platform) {
      'android' => Icons.smartphone_outlined,
      'windows' => Icons.desktop_windows_outlined,
      'macos' => Icons.laptop_mac_outlined,
      'linux' => Icons.computer_outlined,
      _ => Icons.devices_other_outlined,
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
    final text = Theme.of(context).textTheme;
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
    final (IconData icon, Tone tone) = switch (state) {
      'done' => (Icons.check_rounded, Tone.success),
      'failed' => (Icons.error_outline, Tone.danger),
      'cancelled' => (Icons.block, Tone.neutral),
      _ => (dir == 'send' ? Icons.north_rounded : Icons.south_rounded, Tone.accent),
    };
    final current = t['current'] as String?;
    final Widget? trailing = state == 'running'
        ? IconButton(
            tooltip: 'Cancel',
            icon: const Icon(Icons.close, size: 20),
            onPressed: () => AppState.instance.cancelTransfer(t['id'] as String),
          )
        : (state == 'done' && dir != 'send' && t['dest'] != null)
            ? IconButton(
                tooltip: 'Show in folder',
                icon: const Icon(Icons.folder_open_outlined, size: 20),
                onPressed: () => openLocal(t['dest'] as String, folder: true),
              )
            : AppState.canRetry(t)
                ? IconButton(
                    tooltip: 'Try again',
                    icon: const Icon(Icons.refresh_rounded, size: 20),
                    onPressed: () async {
                      try {
                        await AppState.instance.retryTransfer(t);
                      } catch (e) {
                        if (context.mounted) showToast(context, e.toString().replaceFirst('Exception: ', ''));
                      }
                    },
                  )
                : null;
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: Space.lg, vertical: compact ? Space.sm : Space.md),
      child: Row(children: [
        IconTile(icon, tone: tone, size: compact ? 32 : 38),
        const SizedBox(width: Space.md),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Flexible(child: Text(title, style: text.titleSmall, maxLines: 1, overflow: TextOverflow.ellipsis)),
              if (current != null && state == 'running' && !compact) ...[
                const SizedBox(width: 6),
                Expanded(
                  child: Text('· $current',
                      style: text.bodySmall, maxLines: 1, overflow: TextOverflow.ellipsis),
                ),
              ],
            ]),
            if (state == 'running') ...[
              const SizedBox(height: 6),
              LinearProgressIndicator(value: total > 0 ? p : null, minHeight: 4, borderRadius: BorderRadius.circular(2)),
            ],
            const SizedBox(height: 4),
            Text(sub,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: text.bodySmall?.copyWith(
                  fontFeatures: tabular,
                  color: state == 'failed' ? AppColors.dangerText : AppColors.textMuted,
                )),
          ]),
        ),
        if (trailing != null) ...[const SizedBox(width: Space.xs), trailing],
      ]),
    );
  }

  String _eta(Duration d) => d.inHours > 0
      ? '${d.inHours}h ${d.inMinutes.remainder(60)}m'
      : d.inMinutes > 0
          ? '${d.inMinutes}m ${d.inSeconds.remainder(60)}s'
          : '${d.inSeconds}s';
}
