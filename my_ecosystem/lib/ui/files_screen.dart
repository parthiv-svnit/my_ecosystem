import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../app_state.dart';
import '../core/constants.dart';
import 'components.dart';
import 'media_preview.dart';
import 'theme.dart';
import 'transfers_screen.dart';
import 'widgets.dart';

/// How a folder's entries are ordered (folders always come first).
enum _Sort {
  name('Name'),
  newest('Newest'),
  largest('Largest');

  const _Sort(this.label);
  final String label;
}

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
  final List<String> _stack = []; // folders opened, in order (empty = the roots)
  final List<String> _names = []; // ... and what to call them
  List<Map<String, dynamic>> _entries = [];
  List<Map<String, dynamic>> _shown = []; // _entries filtered and sorted
  List<Map<String, dynamic>> _roots = [];
  final Set<String> _selected = {};
  bool _loading = true;
  String? _error;
  bool _dragging = false;
  int _loadGen = 0; // the newest listing asked for: answers to older ones are dropped
  _Sort _sort = _Sort.name;
  bool _searching = false;
  final _filter = TextEditingController();
  final _keys = FocusNode(debugLabel: 'files'); // the page's keyboard shortcuts listen here
  Set<String> _sendsEnded = {}; // transfers to this device that had ended when last looked

  String? get _path => _stack.isEmpty ? null : _stack.last;

  @override
  void initState() {
    super.initState();
    _sendsEnded = _endedSends();
    app.addListener(_onApp);
    _loadRoots();
  }

  @override
  void dispose() {
    app.removeListener(_onApp);
    _filter.dispose();
    _keys.dispose();
    super.dispose();
  }

  Set<String> _endedSends() => {
        for (final t in app.transfers.values)
          if (t['peer'] == widget.peer.id && t['direction'] == 'send' && t['state'] != 'running') t['id'] as String,
      };

  void _onApp() {
    if (!mounted) return;
    // Files sent to this device have arrived (or stopped): show what they added.
    final ended = _endedSends();
    final fresh = ended.difference(_sendsEnded).isNotEmpty;
    _sendsEnded = ended;
    if (fresh && _path != null && !_loading) _refresh(quiet: true);
    setState(() {});
  }

  /// Applies the filter and the sort order to the folder's entries.
  void _reshape() {
    final q = _filter.text.trim().toLowerCase();
    final list = q.isEmpty ? List.of(_entries) : _entries.where((e) => (e['name'] as String).toLowerCase().contains(q)).toList();
    final keys = {for (final e in list) e: (e['name'] as String).toLowerCase()};
    list.sort((a, b) {
      if (a['dir'] != b['dir']) return a['dir'] == true ? -1 : 1;
      final c = switch (_sort) {
        _Sort.name => 0,
        _Sort.newest => (b['mtime'] as num).compareTo(a['mtime'] as num),
        _Sort.largest => (b['size'] as num).compareTo(a['size'] as num),
      };
      return c != 0 ? c : keys[a]!.compareTo(keys[b]!);
    });
    _shown = list;
  }

  void _setSearching(bool on) {
    setState(() {
      _searching = on;
      if (!on) _filter.clear();
      _reshape();
    });
    if (!on) _keys.requestFocus(); // the filter field had it
  }

  Future<void> _loadRoots() async {
    final gen = ++_loadGen;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final r = await app.files(widget.peer.id, {'op': 'roots'});
      if (gen != _loadGen) return;
      if (r['ok'] != true) throw Exception(r['error']);
      _roots = (r['roots'] as List).map((e) => (e as Map).cast<String, dynamic>()).toList();
    } catch (e) {
      if (gen != _loadGen) return;
      _error = _friendly(e);
    }
    if (mounted) setState(() => _loading = false);
  }

  /// Back to the drives / roots (listed already).
  void _showRoots() {
    _loadGen++; // a folder still loading lands nowhere
    setState(() {
      _loading = false;
      _error = null;
    });
  }

  /// Lists [path]: a folder opened ([push]), or the current one again. A [quiet]
  /// reload keeps the listing on screen until the new one arrives, and what's
  /// still there stays selected.
  Future<void> _open(String path, {bool push = true, String? name, bool quiet = false}) async {
    void remember() {
      _stack.add(path);
      _names.add(name ?? _baseName(path));
    }

    final gen = ++_loadGen;
    setState(() {
      if (!quiet) _loading = true;
      _error = null;
      if (!quiet) _selected.clear();
      if (push && _searching) {
        _searching = false;
        _filter.clear();
        _keys.requestFocus();
      }
    });
    try {
      final r = await app.files(widget.peer.id, {'op': 'list', 'path': path});
      if (gen != _loadGen || !mounted) return;
      if (r['ok'] != true) throw Exception(r['error']);
      _entries = (r['entries'] as List).map((e) => (e as Map).cast<String, dynamic>()).toList();
      if (push) remember();
      final paths = {for (final e in _entries) e['path']};
      _selected.removeWhere((p) => !paths.contains(p));
    } catch (e) {
      if (gen != _loadGen || !mounted) return;
      if (quiet && !push) {
        // a refresh in the background: keep what's shown, and say why it's not newer
        showToast(context, _friendly(e));
        return;
      }
      _error = _friendly(e);
      if (push) remember();
      _entries = [];
      _selected.clear();
    }
    _reshape();
    if (mounted) setState(() => _loading = false);
  }

  Future<void> _refresh({bool quiet = false}) async {
    final p = _path;
    if (p == null) {
      await _loadRoots();
    } else {
      await _open(p, push: false, quiet: quiet);
    }
  }

  void _up() {
    if (_stack.isEmpty) return;
    _stack.removeLast();
    _names.removeLast();
    _selected.clear();
    if (_stack.isEmpty) {
      _showRoots();
    } else {
      _open(_stack.last, push: false);
    }
  }

  /// Back to the drives / roots, or to the [depth]-th folder opened.
  void _jump(int depth) {
    if (depth >= _stack.length) return;
    _stack.removeRange(depth, _stack.length);
    _names.removeRange(depth, _names.length);
    _selected.clear();
    if (_stack.isEmpty) {
      _showRoots();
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
    if (s.contains('not_found')) return 'Not found. It may have been moved or deleted.';
    if (s.contains('exists')) return 'Something with that name is already there.';
    if (s.contains('TimeoutException')) return '${widget.peer.name} didn’t answer in time. Try again.';
    if (s.contains('SocketException') || s.contains('Connection refused')) {
      return 'Lost the connection to ${widget.peer.name}.';
    }
    return s;
  }

  /// Runs a file operation on the device; a failure is shown, never thrown.
  Future<bool> _op(Map<String, dynamic> req) async {
    try {
      final r = await app.files(widget.peer.id, req);
      if (r['ok'] == true) return true;
      if (mounted) showToast(context, _friendly(Exception(r['error'])));
    } catch (e) {
      if (mounted) showToast(context, _friendly(e));
    }
    return false;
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
      // the listing refreshes itself when the transfer ends (see _onApp)
      await app.sendFiles(widget.peer.id, files, dest: _path);
      if (mounted) showToast(context, 'Sending ${_count(files.length, 'item')} to ${widget.peer.name}…');
    } catch (e) {
      if (mounted) showToast(context, _friendly(e));
    }
  }

  /// Shows a photo, video or song straight from the device, and lets the folder's other
  /// ones be swiped to (in the order and filter on show).
  void _preview(List<Map<String, dynamic>> shown, Map<String, dynamic> tapped) {
    final items = <RemoteFile>[];
    var index = 0;
    for (final e in shown) {
      final name = e['name'] as String;
      if (e['dir'] == true || mediaKind(name) == null) continue;
      if (identical(e, tapped)) index = items.length;
      items.add(RemoteFile(
          peerId: widget.peer.id, path: e['path'] as String, name: name, size: (e['size'] as num).toInt()));
    }
    if (items.isEmpty) return;
    Navigator.push(
        context, MaterialPageRoute(builder: (_) => MediaPreviewScreen(peer: widget.peer, items: items, index: index)));
  }

  Future<void> _download() async {
    final paths = _selected.toList();
    if (paths.isEmpty) return;
    try {
      await app.download(widget.peer.id, paths);
      if (!mounted) return;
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
    final dir = _path;
    if (dir == null) return;
    final name = (await promptText(context, 'New folder', 'Folder name'))?.trim();
    if (name == null || name.isEmpty || !mounted) return;
    final sep = dir.contains('\\') ? '\\' : '/';
    final base = dir.endsWith(sep) ? dir : '$dir$sep';
    if (await _op({'op': 'mkdir', 'path': '$base$name'}) && mounted) _refresh(quiet: true);
  }

  Future<void> _rename() async {
    if (_selected.length != 1) return;
    final path = _selected.first;
    final old = _entries.firstWhere((e) => e['path'] == path, orElse: () => {'name': ''})['name'] as String;
    final name = (await promptText(context, 'Rename', 'New name', initial: old))?.trim();
    if (name == null || name.isEmpty || name == old || !mounted) return;
    if (await _op({'op': 'rename', 'path': path, 'name': name}) && mounted) {
      _selected.clear();
      _refresh(quiet: true);
    }
  }

  Future<void> _delete() async {
    final paths = _selected.toList();
    if (paths.isEmpty) return;
    final what = paths.length == 1 ? '“${_baseName(paths.first)}”' : _count(paths.length, 'item');
    final ok = await confirm(context, 'Delete $what on ${widget.peer.name}?', 'This can’t be undone.', 'Delete');
    if (!ok || !mounted) return;
    var failed = 0;
    String? why;
    for (final p in paths) {
      try {
        final r = await app.files(widget.peer.id, {'op': 'delete', 'path': p});
        if (r['ok'] != true) {
          failed++;
          why ??= _friendly(Exception(r['error']));
        }
      } catch (e) {
        failed++;
        why ??= _friendly(e);
      }
    }
    if (!mounted) return;
    if (failed > 0) {
      showToast(context, failed == paths.length ? why! : 'Couldn’t delete $failed of ${paths.length}: $why');
    } else {
      showToast(context, 'Deleted $what');
    }
    _selected.clear();
    _refresh(quiet: true);
  }

  /// "3 selected · 12.4 MB" (folders count without their size: it isn't known here).
  String _selectionSummary() {
    final picked = _entries.where((e) => _selected.contains(e['path'])).toList();
    final bytes = picked.fold<num>(0, (sum, e) => sum + (e['dir'] == true ? 0 : e['size'] as num));
    final files = picked.where((e) => e['dir'] != true).length;
    return '${_selected.length} selected${files > 0 ? ' · ${formatBytes(bytes)}' : ''}';
  }

  void _toggle(String path) => setState(() => _selected.contains(path) ? _selected.remove(path) : _selected.add(path));

  void _selectAll() => setState(() => _selected.addAll(_shown.map((e) => e['path'] as String)));

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final running = app.transfers.values.where((t) => t['state'] == 'running' && t['peer'] == widget.peer.id).toList();
    final title = _path == null ? widget.peer.name : _names.last;
    final wide = MediaQuery.sizeOf(context).width >= 720;
    Widget body = _loading
        ? const Center(child: CircularProgressIndicator())
        : _error != null
            ? EmptyState(
                icon: Icons.error_outline,
                tone: Tone.warning,
                title: 'Couldn’t open this',
                message: _error,
                action: FilledButton.tonal(onPressed: _refresh, child: const Text('Try again')),
              )
            : (_path == null ? _rootsList() : _entriesList());
    if (Plat.windows) {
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
              child: IgnorePointer(
                child: Container(
                  margin: const EdgeInsets.all(Space.md),
                  decoration: BoxDecoration(
                    color: AppColors.accentSoft,
                    borderRadius: BorderRadius.circular(Radii.lg),
                    border: Border.all(color: AppColors.accent, width: 1.5),
                  ),
                  alignment: Alignment.center,
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    const IconTile(Icons.file_download_done_outlined, size: 56),
                    const SizedBox(height: Space.md),
                    Text('Drop to send to ${_path == null ? 'Received files' : title}', style: t.titleMedium),
                  ]),
                ),
              ),
            ),
        ]),
      );
    }
    final inFolder = _path != null && _error == null;
    final shortcuts = <ShortcutActivator, VoidCallback>{
      const SingleActivator(LogicalKeyboardKey.f5): () => _refresh(quiet: true),
      const SingleActivator(LogicalKeyboardKey.keyR, control: true): () => _refresh(quiet: true),
      if (inFolder) const SingleActivator(LogicalKeyboardKey.keyF, control: true): () => _setSearching(true),
      const SingleActivator(LogicalKeyboardKey.escape): () {
        if (_selected.isNotEmpty) {
          setState(_selected.clear);
        } else if (_searching) {
          _setSearching(false);
        } else if (_stack.isNotEmpty) {
          _up();
        } else {
          Navigator.maybePop(context);
        }
      },
      // keys a text field needs only while no filter is being typed
      if (!_searching) ...{
        const SingleActivator(LogicalKeyboardKey.backspace): _up,
        const SingleActivator(LogicalKeyboardKey.arrowLeft, alt: true): _up,
        if (inFolder) const SingleActivator(LogicalKeyboardKey.keyA, control: true): _selectAll,
        if (_selected.isNotEmpty) const SingleActivator(LogicalKeyboardKey.delete): _delete,
        if (_selected.length == 1) const SingleActivator(LogicalKeyboardKey.f2): _rename,
      },
    };
    return PopScope(
      canPop: _stack.isEmpty && _selected.isEmpty && !_searching,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_selected.isNotEmpty) {
          setState(_selected.clear);
        } else if (_searching) {
          _setSearching(false);
        } else {
          _up();
        }
      },
      child: CallbackShortcuts(
        bindings: shortcuts,
        child: Focus(
          focusNode: _keys,
          autofocus: true,
          child: Scaffold(
            appBar: AppBar(
              title: _searching
                  ? TextField(
                      controller: _filter,
                      autofocus: true,
                      textInputAction: TextInputAction.search,
                      style: t.titleMedium,
                      decoration: const InputDecoration(
                        hintText: 'Filter this folder',
                        filled: false,
                        border: InputBorder.none,
                        enabledBorder: InputBorder.none,
                        focusedBorder: InputBorder.none,
                        contentPadding: EdgeInsets.zero,
                      ),
                      onChanged: (_) => setState(_reshape),
                    )
                  : Text(_selected.isEmpty ? title : '${_selected.length} selected', overflow: TextOverflow.ellipsis),
              // (at the top the trail would only repeat the title)
              bottom: _selected.isEmpty && _names.isNotEmpty
                  ? _Breadcrumbs(root: widget.peer.name, names: _names, onJump: _jump)
                  : null,
              actions: [
                if (_searching)
                  IconButton(tooltip: 'Close filter', icon: const Icon(Icons.close), onPressed: () => _setSearching(false))
                else if (_selected.isEmpty) ...[
                  if (inFolder)
                    IconButton(tooltip: 'Filter (Ctrl+F)', icon: const Icon(Icons.search), onPressed: () => _setSearching(true)),
                  IconButton(tooltip: 'Send files here', icon: const Icon(Icons.upload_file_outlined), onPressed: _upload),
                  if (Plat.windows)
                    IconButton(
                        tooltip: 'Send a folder here',
                        icon: const Icon(Icons.drive_folder_upload_outlined),
                        onPressed: () => _upload(folder: true)),
                  if (inFolder)
                    IconButton(tooltip: 'New folder', icon: const Icon(Icons.create_new_folder_outlined), onPressed: _mkdir),
                  if (Plat.windows) // phones pull the list down instead
                    IconButton(tooltip: 'Refresh (F5)', icon: const Icon(Icons.refresh), onPressed: _refresh),
                ] else ...[
                  IconButton(tooltip: 'Select all', icon: const Icon(Icons.select_all), onPressed: _selectAll),
                  IconButton(tooltip: 'Clear selection', icon: const Icon(Icons.close), onPressed: () => setState(_selected.clear)),
                ],
                const SizedBox(width: Space.sm),
              ],
            ),
            body: body,
            bottomNavigationBar: (_selected.isEmpty && running.isEmpty)
                ? null
                : Container(
                    decoration: const BoxDecoration(
                      color: AppColors.surface,
                      border: Border(top: BorderSide(color: AppColors.border)),
                    ),
                    child: SafeArea(
                      child: Column(mainAxisSize: MainAxisSize.min, children: [
                        for (final t in running.take(2)) TransferTile(t: t, compact: true),
                        if (_selected.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.fromLTRB(Space.lg, Space.sm, Space.lg, Space.md),
                            child: Row(children: [
                              if (wide) ...[
                                Expanded(child: Text(_selectionSummary(), style: t.bodyMedium)),
                                FilledButton.icon(
                                  onPressed: _download,
                                  icon: const Icon(Icons.download_rounded, size: 18),
                                  label: Text('Download ${_selected.length}'),
                                ),
                              ] else
                                Expanded(
                                  child: FilledButton.icon(
                                    onPressed: _download,
                                    icon: const Icon(Icons.download_rounded, size: 18),
                                    label: Text('Download ${_selected.length}'),
                                  ),
                                ),
                              const SizedBox(width: Space.sm),
                              if (_selected.length == 1) ...[
                                OutlinedButton.icon(
                                  onPressed: _rename,
                                  icon: const Icon(Icons.edit_outlined, size: 18),
                                  label: const Text('Rename'),
                                ),
                                const SizedBox(width: Space.sm),
                              ],
                              OutlinedButton.icon(
                                style: OutlinedButton.styleFrom(foregroundColor: AppColors.dangerText),
                                onPressed: _delete,
                                icon: const Icon(Icons.delete_outline, size: 18),
                                label: const Text('Delete'),
                              ),
                            ]),
                          ),
                      ]),
                    ),
                  ),
          ),
        ),
      ),
    );
  }

  Widget _rootsList() {
    return ListView(
      padding: const EdgeInsets.fromLTRB(Space.lg, Space.sm, Space.lg, Space.xl),
      children: [
        SettingsGroup(children: [
          for (final r in _roots)
            SettingsTile(
              icon: switch (r['kind']) {
                'inbox' => Icons.move_to_inbox_outlined,
                'drive' => Icons.storage_outlined,
                _ => Icons.folder_outlined,
              },
              iconTone: r['kind'] == 'inbox' ? Tone.accent : Tone.neutral,
              title: r['name'] as String,
              subtitle: r['path'] as String,
              trailing: const Icon(Icons.chevron_right, color: AppColors.textFaint),
              onTap: () => _open(r['path'] as String, name: r['name'] as String?),
            ),
        ]),
      ],
    );
  }

  Widget _entriesList() {
    if (_entries.isEmpty) {
      return RefreshIndicator(
        onRefresh: () => _refresh(quiet: true),
        child: ListView(children: const [
          SizedBox(height: 80),
          EmptyState(
            icon: Icons.folder_open_outlined,
            title: 'This folder is empty',
            message: 'Drop files here or use “Send files here” to add some.',
          ),
        ]),
      );
    }
    final t = Theme.of(context).textTheme;
    final shown = _shown;
    // A wide window gets columns, as in Explorer: date and size line up, and their headers sort.
    final wide = MediaQuery.sizeOf(context).width >= 720;
    return RefreshIndicator(
      onRefresh: () => _refresh(quiet: true),
      child: ListView.builder(
        padding: const EdgeInsets.only(bottom: Space.lg),
        itemCount: shown.length + 1,
        itemBuilder: (_, i) {
          if (i == 0) return _listHeader(shown, wide: wide);
          final e = shown[i - 1];
          final path = e['path'] as String;
          final name = e['name'] as String;
          final dir = e['dir'] == true;
          final sel = _selected.contains(path);
          final mtime = DateTime.fromMillisecondsSinceEpoch((e['mtime'] as num).toInt());
          return Material(
            color: sel ? AppColors.accentSoft : Colors.transparent,
            child: InkWell(
              onTap: () {
                if (_selected.isEmpty && !dir && mediaKind(name) != null) {
                  _preview(shown, e);
                } else if (_selected.isNotEmpty || !dir) {
                  _toggle(path);
                } else {
                  _open(path, name: name);
                }
              },
              onLongPress: () => _toggle(path),
              child: Padding(
                padding: wide
                    ? const EdgeInsets.fromLTRB(Space.lg, Space.xs, Space.sm, Space.xs)
                    : const EdgeInsets.fromLTRB(Space.lg, Space.sm, Space.sm, Space.sm),
                child: Row(children: [
                  IconTile(dir ? Icons.folder_rounded : fileIcon(name),
                      tone: dir ? Tone.warning : fileTone(name), size: wide ? 32 : 38),
                  const SizedBox(width: Space.md),
                  if (wide) ...[
                    Expanded(
                      child: Text(name,
                          style: t.bodyMedium?.copyWith(color: AppColors.text, fontWeight: FontWeight.w500),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis),
                    ),
                    SizedBox(
                      width: _dateCol,
                      child: Text(_date(mtime), style: t.bodySmall?.copyWith(fontFeatures: tabular)),
                    ),
                    SizedBox(
                      width: _sizeCol,
                      child: Text(dir ? '' : formatBytes(e['size'] as num),
                          textAlign: TextAlign.right, style: t.bodySmall?.copyWith(fontFeatures: tabular)),
                    ),
                    const SizedBox(width: Space.md),
                  ] else
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(name, style: t.bodyLarge?.copyWith(fontWeight: FontWeight.w500), maxLines: 1, overflow: TextOverflow.ellipsis),
                        const SizedBox(height: 2),
                        Text(dir ? _date(mtime) : '${formatBytes(e['size'] as num)} · ${_date(mtime)}',
                            style: t.bodySmall?.copyWith(fontFeatures: tabular)),
                      ]),
                    ),
                  SizedBox(
                    width: 48,
                    child: Checkbox(
                      value: sel,
                      onChanged: (v) => setState(() => v == true ? _selected.add(path) : _selected.remove(path)),
                    ),
                  ),
                ]),
              ),
            ),
          );
        },
      ),
    );
  }

  static const _dateCol = 150.0, _sizeCol = 90.0; // the wide layout's columns

  /// What the folder holds (or how much of it matches the filter), and the sort order:
  /// a menu, or on a wide window, column headers to click.
  Widget _listHeader(List<Map<String, dynamic>> shown, {required bool wide}) {
    final t = Theme.of(context).textTheme;
    final dirs = shown.where((e) => e['dir'] == true).length;
    final files = shown.length - dirs;
    final bytes = shown.fold<num>(0, (sum, e) => sum + (e['dir'] == true ? 0 : e['size'] as num));
    final String summary;
    if (_filter.text.trim().isNotEmpty) {
      summary = shown.isEmpty ? 'Nothing here matches “${_filter.text.trim()}”' : '${shown.length} of ${_entries.length} match';
    } else {
      summary = [
        if (dirs > 0) _count(dirs, 'folder'),
        if (files > 0) '${_count(files, 'file')} · ${formatBytes(bytes)}',
      ].join(' · ');
    }
    if (wide) {
      Widget column(String label, _Sort sort, {bool end = false}) {
        final on = _sort == sort;
        final style = t.labelMedium?.copyWith(color: on ? AppColors.text : AppColors.textMuted);
        return InkWell(
          borderRadius: BorderRadius.circular(6),
          onTap: () => setState(() {
            _sort = sort;
            _reshape();
          }),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Row(mainAxisAlignment: end ? MainAxisAlignment.end : MainAxisAlignment.start, children: [
              Text(label, style: style),
              if (on) ...[
                const SizedBox(width: 4),
                Icon(sort == _Sort.name ? Icons.arrow_upward_rounded : Icons.arrow_downward_rounded,
                    size: 14, color: AppColors.text),
              ],
            ]),
          ),
        );
      }

      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(Space.lg, Space.md, Space.lg, Space.xs),
          child: Text(summary, style: t.bodySmall?.copyWith(color: AppColors.textMuted, fontFeatures: tabular)),
        ),
        Container(
          padding: const EdgeInsets.fromLTRB(Space.lg + 32 + Space.md, 0, Space.sm + 48, 0),
          decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: AppColors.border))),
          child: Row(children: [
            Expanded(child: Align(alignment: Alignment.centerLeft, child: column('Name', _Sort.name))),
            SizedBox(width: _dateCol, child: Align(alignment: Alignment.centerLeft, child: column('Modified', _Sort.newest))),
            SizedBox(width: _sizeCol, child: column('Size', _Sort.largest, end: true)),
            const SizedBox(width: Space.md),
          ]),
        ),
        const SizedBox(height: Space.xs),
      ]);
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(Space.lg, Space.xs, Space.xs, Space.xs),
      child: Row(children: [
        Expanded(
          child: Text(summary,
              style: t.bodySmall?.copyWith(color: AppColors.textMuted, fontFeatures: tabular),
              maxLines: 1,
              overflow: TextOverflow.ellipsis),
        ),
        PopupMenuButton<_Sort>(
          tooltip: 'Sort',
          initialValue: _sort,
          onSelected: (v) => setState(() {
            _sort = v;
            _reshape();
          }),
          itemBuilder: (_) => [
            for (final v in _Sort.values) CheckedPopupMenuItem(value: v, checked: v == _sort, child: Text(v.label)),
          ],
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: Space.sm, vertical: 6),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              const Icon(Icons.sort_rounded, size: 18, color: AppColors.textMuted),
              const SizedBox(width: 6),
              Text(_sort.label, style: t.labelMedium?.copyWith(color: AppColors.textMuted)),
              const Icon(Icons.arrow_drop_down, size: 18, color: AppColors.textMuted),
            ]),
          ),
        ),
      ]),
    );
  }

  String _date(DateTime d) =>
      '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')} ${d.hour.toString().padLeft(2, '0')}:${d.minute.toString().padLeft(2, '0')}';

  static String _count(int n, String what) => '$n $what${n == 1 ? '' : 's'}';

  String _baseName(String p) {
    final t = p.replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '');
    final i = t.lastIndexOf('/');
    return i < 0 ? t : t.substring(i + 1);
  }
}

/// Where you are: the device, then each folder opened; tap one to go back there.
class _Breadcrumbs extends StatelessWidget implements PreferredSizeWidget {
  const _Breadcrumbs({required this.root, required this.names, required this.onJump});
  final String root;
  final List<String> names;
  final void Function(int depth) onJump;

  @override
  Size get preferredSize => const Size.fromHeight(40);

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final crumbs = <Widget>[];
    Widget crumb(String label, int depth, {bool last = false}) => InkWell(
          borderRadius: BorderRadius.circular(6),
          onTap: last ? null : () => onJump(depth),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
            child: Text(label,
                style: t.labelMedium?.copyWith(
                  color: last ? AppColors.text : AppColors.textMuted,
                  fontWeight: last ? FontWeight.w600 : FontWeight.w500,
                )),
          ),
        );
    crumbs.add(crumb(root, 0, last: names.isEmpty));
    for (var i = 0; i < names.length; i++) {
      crumbs.add(const Icon(Icons.chevron_right, size: 16, color: AppColors.textFaint));
      crumbs.add(crumb(names[i], i + 1, last: i == names.length - 1));
    }
    return Container(
      height: 40,
      alignment: Alignment.centerLeft,
      decoration: const BoxDecoration(border: Border(bottom: BorderSide(color: AppColors.border))),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        reverse: true,
        padding: const EdgeInsets.symmetric(horizontal: Space.sm),
        child: Row(children: crumbs),
      ),
    );
  }
}
