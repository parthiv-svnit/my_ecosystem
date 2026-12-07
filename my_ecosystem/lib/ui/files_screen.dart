import 'dart:async';
import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../app_state.dart';
import '../core/constants.dart';
import 'transfers_screen.dart';
import 'widgets.dart';

/// Browse the other device's storage: open folders, download, upload,
/// create / rename / delete. Transfers use parallel connections.
class FilesScreen extends StatefulWidget {
  const FilesScreen({super.key, required this.peer});
  final PeerView peer;

  @override
  State<FilesScreen> createState() => _FilesScreenState();
}

class _FilesScreenState extends State<FilesScreen> {
  AppState get app => AppState.instance;
  final List<String> _stack = []; // folder history ('' = roots)
  List<Map<String, dynamic>> _entries = [];
  List<Map<String, dynamic>> _roots = [];
  final Set<String> _selected = {};
  bool _loading = true;
  String? _error;
  bool _dragging = false;

  String? get _path => _stack.isEmpty ? null : _stack.last;

  @override
  void initState() {
    super.initState();
    app.addListener(_onApp);
    _loadRoots();
  }

  @override
  void dispose() {
    app.removeListener(_onApp);
    super.dispose();
  }

  void _onApp() {
    if (mounted) setState(() {});
  }

  Future<void> _loadRoots() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final r = await app.files(widget.peer.id, {'op': 'roots'});
      if (r['ok'] != true) throw Exception(r['error']);
      _roots = (r['roots'] as List).map((e) => (e as Map).cast<String, dynamic>()).toList();
    } catch (e) {
      _error = _friendly(e);
    }
    if (mounted) setState(() => _loading = false);
  }

  Future<void> _open(String path, {bool push = true}) async {
    setState(() {
      _loading = true;
      _error = null;
      _selected.clear();
    });
    try {
      final r = await app.files(widget.peer.id, {'op': 'list', 'path': path});
      if (r['ok'] != true) throw Exception(r['error']);
      _entries = (r['entries'] as List).map((e) => (e as Map).cast<String, dynamic>()).toList();
      if (push) _stack.add(path);
    } catch (e) {
      _error = _friendly(e);
      if (push) _stack.add(path);
      _entries = [];
    }
    if (mounted) setState(() => _loading = false);
  }

  Future<void> _refresh() async {
    final p = _path;
    if (p == null) {
      await _loadRoots();
    } else {
      await _open(p, push: false);
    }
  }

  void _up() {
    if (_stack.isEmpty) return;
    _stack.removeLast();
    _selected.clear();
    if (_stack.isEmpty) {
      setState(() {});
    } else {
      _open(_stack.last, push: false);
    }
  }

  String _friendly(Object e) {
    final s = e.toString().replaceFirst('Exception: ', '');
    if (s.contains('permission_denied')) {
      return widget.peer.isPhone
          ? 'Permission denied. On ${widget.peer.name}: Ecosystem → Settings → allow “All files access”.'
          : 'Permission denied for this folder.';
    }
    if (s.contains('browse_disabled')) return 'File browsing is turned off on ${widget.peer.name}.';
    if (s.contains('unreachable')) return 'Can’t reach ${widget.peer.name}. Is it on and connected?';
    if (s.contains('not_found')) return 'Folder not found.';
    return s;
  }

  Future<void> _upload({List<String>? paths, bool folder = false}) async {
    var files = paths;
    if (files == null) {
      if (folder) {
        // ignore: deprecated_member_use
        final dir = await FilePicker.getDirectoryPath();
        if (dir == null) return;
        files = [dir];
      } else {
        final res = await FilePicker.pickFiles();
        files = res.map((f) => f.path).whereType<String>().toList();
      }
    }
    if (files.isEmpty) return;
    try {
      await app.sendFiles(widget.peer.id, files, dest: _path);
      if (mounted) showToast(context, 'Sending ${files.length} item(s) to ${widget.peer.name}…');
      // refresh the listing once the transfer is done
      Timer(const Duration(seconds: 2), () {
        if (mounted) _refresh();
      });
    } catch (e) {
      if (mounted) showToast(context, _friendly(e));
    }
  }

  Future<void> _download() async {
    final paths = _selected.toList();
    if (paths.isEmpty) return;
    try {
      await app.download(widget.peer.id, paths);
      setState(_selected.clear);
      if (mounted) {
        showToast(context, 'Downloading to ${app.nodeSettings['receiveDir']}',
            action: SnackBarAction(
                label: 'Show',
                onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const TransfersScreen()))));
      }
    } catch (e) {
      if (mounted) showToast(context, _friendly(e));
    }
  }

  Future<void> _mkdir() async {
    final name = await promptText(context, 'New folder', 'Folder name');
    if (name == null || name.trim().isEmpty || _path == null) return;
    final sep = _path!.contains('\\') ? '\\' : '/';
    final base = _path!.endsWith(sep) ? _path! : '$_path$sep';
    final r = await app.files(widget.peer.id, {'op': 'mkdir', 'path': '$base${name.trim()}'});
    if (r['ok'] != true && mounted) showToast(context, _friendly(Exception(r['error'])));
    _refresh();
  }

  Future<void> _rename() async {
    if (_selected.length != 1) return;
    final path = _selected.first;
    final old = _entries.firstWhere((e) => e['path'] == path, orElse: () => {'name': ''})['name'] as String;
    final name = await promptText(context, 'Rename', 'New name', initial: old);
    if (name == null || name.trim().isEmpty || name == old) return;
    final r = await app.files(widget.peer.id, {'op': 'rename', 'path': path, 'name': name.trim()});
    if (r['ok'] != true && mounted) showToast(context, _friendly(Exception(r['error'])));
    _selected.clear();
    _refresh();
  }

  Future<void> _delete() async {
    final n = _selected.length;
    final ok = await confirm(context, 'Delete $n item(s) on ${widget.peer.name}?', 'This can’t be undone.', 'Delete');
    if (!ok) return;
    for (final p in _selected.toList()) {
      final r = await app.files(widget.peer.id, {'op': 'delete', 'path': p});
      if (r['ok'] != true && mounted) showToast(context, _friendly(Exception(r['error'])));
    }
    _selected.clear();
    _refresh();
  }

  @override
  Widget build(BuildContext context) {
    final running = app.transfers.values.where((t) => t['state'] == 'running' && t['peer'] == widget.peer.id).toList();
    final title = _path == null ? widget.peer.name : _baseName(_path!);
    Widget body = _loading
        ? const Center(child: CircularProgressIndicator())
        : _error != null
            ? Center(
                child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  const Icon(Icons.error_outline, size: 40, color: Colors.orangeAccent),
                  const SizedBox(height: 12),
                  Text(_error!, textAlign: TextAlign.center),
                  const SizedBox(height: 16),
                  FilledButton.tonal(onPressed: _refresh, child: const Text('Try again')),
                ]),
              ))
            : (_path == null ? _rootsList() : _entriesList());
    if (Platform.isWindows) {
      body = DropTarget(
        onDragEntered: (_) => setState(() => _dragging = true),
        onDragExited: (_) => setState(() => _dragging = false),
        onDragDone: (d) {
          setState(() => _dragging = false);
          _upload(paths: d.files.map((f) => f.path).toList());
        },
        child: Stack(children: [
          Positioned.fill(child: body),
          if (_dragging)
            Positioned.fill(
              child: Container(
                color: const Color(0x334F46E5),
                alignment: Alignment.center,
                child: Text('Drop to send to ${_path == null ? 'Received files' : title}',
                    style: Theme.of(context).textTheme.titleLarge),
              ),
            ),
        ]),
      );
    }
    return PopScope(
      canPop: _stack.isEmpty && _selected.isEmpty,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_selected.isNotEmpty) {
          setState(_selected.clear);
        } else {
          _up();
        }
      },
      child: Scaffold(
        appBar: AppBar(
          title: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(_selected.isEmpty ? title : '${_selected.length} selected', overflow: TextOverflow.ellipsis),
            if (_path != null && _selected.isEmpty)
              Text(_path!, style: Theme.of(context).textTheme.bodySmall, overflow: TextOverflow.ellipsis),
          ]),
          actions: [
            if (_selected.isEmpty) ...[
              IconButton(tooltip: 'Send files here', icon: const Icon(Icons.upload_file), onPressed: _upload),
              if (Platform.isWindows)
                IconButton(
                    tooltip: 'Send a folder here', icon: const Icon(Icons.drive_folder_upload), onPressed: () => _upload(folder: true)),
              if (_path != null)
                IconButton(tooltip: 'New folder', icon: const Icon(Icons.create_new_folder_outlined), onPressed: _mkdir),
              IconButton(tooltip: 'Refresh', icon: const Icon(Icons.refresh), onPressed: _refresh),
            ] else ...[
              IconButton(tooltip: 'Select all', icon: const Icon(Icons.select_all), onPressed: () {
                setState(() => _selected.addAll(_entries.map((e) => e['path'] as String)));
              }),
              IconButton(tooltip: 'Clear selection', icon: const Icon(Icons.close), onPressed: () => setState(_selected.clear)),
            ],
          ],
        ),
        body: body,
        bottomNavigationBar: (_selected.isEmpty && running.isEmpty)
            ? null
            : SafeArea(
                child: Column(mainAxisSize: MainAxisSize.min, children: [
                  for (final t in running.take(2)) TransferTile(t: t, compact: true),
                  if (_selected.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
                      child: Row(children: [
                        Expanded(
                          child: FilledButton.icon(
                            onPressed: _download,
                            icon: const Icon(Icons.download),
                            label: Text('Download (${_selected.length})'),
                          ),
                        ),
                        const SizedBox(width: 8),
                        if (_selected.length == 1)
                          IconButton.filledTonal(tooltip: 'Rename', onPressed: _rename, icon: const Icon(Icons.edit_outlined)),
                        const SizedBox(width: 4),
                        IconButton.filledTonal(tooltip: 'Delete', onPressed: _delete, icon: const Icon(Icons.delete_outline)),
                      ]),
                    ),
                ]),
              ),
      ),
    );
  }

  Widget _rootsList() {
    return ListView(
      padding: const EdgeInsets.symmetric(vertical: 8),
      children: [
        for (final r in _roots)
          ListTile(
            leading: Icon(switch (r['kind']) {
              'inbox' => Icons.move_to_inbox_outlined,
              'drive' => Icons.storage_outlined,
              _ => Icons.folder_outlined,
            }, color: const Color(0xFF818CF8)),
            title: Text(r['name'] as String),
            subtitle: Text(r['path'] as String, overflow: TextOverflow.ellipsis),
            onTap: () => _open(r['path'] as String),
          ),
      ],
    );
  }

  Widget _entriesList() {
    if (_entries.isEmpty) return const Center(child: Text('This folder is empty'));
    return RefreshIndicator(
      onRefresh: _refresh,
      child: ListView.builder(
        itemCount: _entries.length,
        itemBuilder: (_, i) {
          final e = _entries[i];
          final path = e['path'] as String;
          final dir = e['dir'] == true;
          final sel = _selected.contains(path);
          final mtime = DateTime.fromMillisecondsSinceEpoch((e['mtime'] as num).toInt());
          return ListTile(
            selected: sel,
            selectedTileColor: const Color(0x224F46E5),
            leading: Icon(dir ? Icons.folder : fileIcon(e['name'] as String),
                color: dir ? const Color(0xFFFBBF24) : const Color(0xFF94A3B8)),
            title: Text(e['name'] as String, overflow: TextOverflow.ellipsis),
            subtitle: Text(dir ? _date(mtime) : '${formatBytes(e['size'] as num)} · ${_date(mtime)}'),
            trailing: Checkbox(
              value: sel,
              onChanged: (v) => setState(() => v == true ? _selected.add(path) : _selected.remove(path)),
            ),
            onTap: () {
              if (_selected.isNotEmpty || !dir) {
                setState(() => sel ? _selected.remove(path) : _selected.add(path));
              } else {
                _open(path);
              }
            },
            onLongPress: () => setState(() => sel ? _selected.remove(path) : _selected.add(path)),
          );
        },
      ),
    );
  }

  String _date(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')} ${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';

  String _baseName(String p) {
    final t = p.replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '');
    final i = t.lastIndexOf('/');
    return i < 0 ? t : t.substring(i + 1);
  }
}
