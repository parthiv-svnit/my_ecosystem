import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';

import '../app_state.dart';
import '../core/conn.dart';
import '../core/constants.dart';
import 'components.dart';
import 'theme.dart';
import 'transfers_screen.dart';
import 'viewer/channels.dart';
import 'widgets.dart';

enum MediaKind { image, video, audio }

String _ext(String name) => name.contains('.') ? name.split('.').last.toLowerCase() : '';

/// What a file can be previewed as here, or null (only downloading shows it).
MediaKind? mediaKind(String name) => switch (_ext(name)) {
      'jpg' || 'jpeg' || 'png' || 'gif' || 'webp' || 'bmp' || 'heic' || 'heif' => MediaKind.image,
      'mp4' || 'm4v' || 'mov' || 'mkv' || 'webm' || '3gp' || 'avi' || 'wmv' => MediaKind.video,
      'mp3' || 'm4a' || 'aac' || 'wav' || 'flac' || 'ogg' || 'opus' || 'wma' => MediaKind.audio,
      _ => null,
    };

String _mime(String name) => switch (_ext(name)) {
      'mp4' || 'm4v' => 'video/mp4',
      'mov' => 'video/quicktime',
      'mkv' => 'video/x-matroska',
      'webm' => 'video/webm',
      '3gp' => 'video/3gpp',
      'avi' => 'video/x-msvideo',
      'wmv' => 'video/x-ms-wmv',
      'mp3' => 'audio/mpeg',
      'm4a' => 'audio/mp4',
      'aac' => 'audio/aac',
      'wav' => 'audio/wav',
      'flac' => 'audio/flac',
      'ogg' => 'audio/ogg',
      'opus' => 'audio/opus',
      'wma' => 'audio/x-ms-wma',
      _ => 'application/octet-stream',
    };

/// A file on another device, read in byte ranges over its file channel (`xfer`, `get`).
/// Nothing is written to disk here.
class RemoteFile {
  RemoteFile({required this.peerId, required this.path, required this.name, required this.size});
  final String peerId;
  final String path;
  final String name;
  final int size;

  MediaKind? get kind => mediaKind(name);

  static AppState get _app => AppState.instance;

  Future<Conn> _open() => ViewerChannel.openConn(
        ProxyTarget(port: _app.proxyPort, token: _app.proxyToken, device: peerId, route: _app.routeFor(peerId)),
        Ch.xfer,
        {'op': 'get'},
      );

  /// [len] bytes from [off]. Cancelling the stream drops the connection (a player seeking).
  Stream<Uint8List> range(int off, int len) async* {
    final c = await _open();
    var finished = false;
    try {
      c.writeLine('GET ${jsonEncode({'path': path, 'off': off, 'len': len})}');
      final head = await c.readLine(timeout: const Duration(seconds: 30));
      if (!head.startsWith('F ')) {
        throw Exception(head.startsWith('ERR') ? ChannelError(head).friendly : 'The device sent something unexpected');
      }
      yield* c.readStream(len);
      finished = true;
    } finally {
      if (finished) {
        try {
          c.writeLine('END');
        } catch (_) {}
        unawaited(c.close().catchError((_) {}));
      } else {
        c.destroy();
      }
    }
  }

  /// The whole file in memory (a photo), [progress] from 0 to 1.
  Future<Uint8List> readAll({void Function(double)? progress}) async {
    final b = BytesBuilder(copy: false);
    await for (final chunk in range(0, size)) {
      b.add(chunk);
      progress?.call(size == 0 ? 1 : b.length / size);
    }
    return b.takeBytes();
  }
}

/// Plays other devices' files in this device's player: a loopback HTTP server that answers
/// the player's range requests (seeking) from [RemoteFile.range]. Streams, saves nothing.
class MediaServer {
  MediaServer._();
  static final instance = MediaServer._();

  Future<HttpServer>? _server;
  final Map<String, RemoteFile> _files = {};
  final _rnd = math.Random.secure();

  Future<Uri> url(RemoteFile f) async {
    final s = await (_server ??= _start());
    final key = List.generate(16, (_) => _rnd.nextInt(16).toRadixString(16)).join();
    _files[key] = f;
    return Uri(scheme: 'http', host: '127.0.0.1', port: s.port, pathSegments: ['m', key, f.name]);
  }

  void forget(Uri u) {
    if (u.pathSegments.length > 1) _files.remove(u.pathSegments[1]);
  }

  Future<HttpServer> _start() async {
    final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    s.listen((r) => unawaited(_serve(r).catchError((_) {})));
    return s;
  }

  Future<void> _serve(HttpRequest req) async {
    final res = req.response;
    final seg = req.uri.pathSegments;
    final f = seg.length >= 2 && seg[0] == 'm' ? _files[seg[1]] : null;
    if (f == null) {
      res.statusCode = HttpStatus.notFound;
      return res.close();
    }
    var start = 0, end = f.size - 1;
    final m = RegExp(r'bytes=(\d*)-(\d*)').firstMatch(req.headers.value(HttpHeaders.rangeHeader) ?? '');
    if (m != null) {
      final a = m.group(1)!, b = m.group(2)!;
      if (a.isEmpty && b.isNotEmpty) {
        start = math.max(0, f.size - int.parse(b)); // the last b bytes
      } else {
        start = int.tryParse(a) ?? 0;
        if (b.isNotEmpty) end = math.min(end, int.parse(b));
      }
      if (start >= f.size || start > end) {
        res.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        res.headers.set(HttpHeaders.contentRangeHeader, 'bytes */${f.size}');
        return res.close();
      }
      res.statusCode = HttpStatus.partialContent;
      res.headers.set(HttpHeaders.contentRangeHeader, 'bytes $start-$end/${f.size}');
    }
    final len = end - start + 1;
    res.headers
      ..set(HttpHeaders.acceptRangesHeader, 'bytes')
      ..contentType = ContentType.parse(_mime(f.name))
      ..contentLength = len;
    if (req.method == 'HEAD' || len <= 0) return res.close();
    try {
      await res.addStream(f.range(start, len));
    } catch (_) {}
    try {
      await res.close();
    } catch (_) {}
  }
}

/// Photos, videos and music on another device, shown here straight from it: swipe (or the
/// arrow keys) through the folder's others. Download keeps one.
class MediaPreviewScreen extends StatefulWidget {
  const MediaPreviewScreen({super.key, required this.peer, required this.items, required this.index});
  final PeerView peer;
  final List<RemoteFile> items;
  final int index;

  @override
  State<MediaPreviewScreen> createState() => _MediaPreviewScreenState();
}

class _MediaPreviewScreenState extends State<MediaPreviewScreen> {
  late final PageController _pages = PageController(initialPage: widget.index);
  late int _at = widget.index;
  final FocusNode _focus = FocusNode(debugLabel: 'preview');

  RemoteFile get _file => widget.items[_at];

  @override
  void dispose() {
    _pages.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _go(int d) {
    final to = (_at + d).clamp(0, widget.items.length - 1);
    if (to != _at) _pages.animateToPage(to, duration: const Duration(milliseconds: 220), curve: Curves.easeOut);
  }

  Future<void> _download() async {
    final f = _file;
    try {
      await AppState.instance.download(widget.peer.id, [f.path]);
      if (!mounted) return;
      showToast(context, 'Downloading ${f.name}…',
          action: SnackBarAction(
              label: 'Show',
              onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const TransfersScreen()))));
    } catch (e) {
      if (mounted) showToast(context, e.toString().replaceFirst('Exception: ', ''));
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final n = widget.items.length;
    final desktop = Plat.windows;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () => _go(-1),
        const SingleActivator(LogicalKeyboardKey.arrowRight): () => _go(1),
        const SingleActivator(LogicalKeyboardKey.escape): () => Navigator.maybePop(context),
      },
      child: Focus(
        focusNode: _focus,
        autofocus: true,
        child: Scaffold(
          backgroundColor: Colors.black,
          appBar: AppBar(
            backgroundColor: Colors.black,
            title: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(_file.name, maxLines: 1, overflow: TextOverflow.ellipsis),
              Text(
                '${n > 1 ? '${_at + 1} of $n · ' : ''}${formatBytes(_file.size)} · on ${widget.peer.name}',
                style: t.bodySmall,
              ),
            ]),
            actions: [
              IconButton(tooltip: 'Download', icon: const Icon(Icons.download_outlined), onPressed: _download),
              const SizedBox(width: Space.xs),
            ],
          ),
          body: Stack(children: [
            PageView.builder(
              controller: _pages,
              itemCount: n,
              onPageChanged: (i) => setState(() => _at = i),
              itemBuilder: (_, i) {
                final f = widget.items[i];
                return switch (f.kind) {
                  MediaKind.image => _ImagePage(key: ValueKey(f.path), file: f, onDownload: _download),
                  MediaKind.video || MediaKind.audio => _PlayerPage(key: ValueKey(f.path), file: f, onDownload: _download),
                  null => const SizedBox.shrink(),
                };
              },
            ),
            // a mouse can't swipe: arrows at the sides
            if (desktop && _at > 0)
              Positioned(left: Space.sm, top: 0, bottom: 0, child: Center(child: _arrow(Icons.chevron_left, () => _go(-1)))),
            if (desktop && _at < n - 1)
              Positioned(right: Space.sm, top: 0, bottom: 0, child: Center(child: _arrow(Icons.chevron_right, () => _go(1)))),
          ]),
        ),
      ),
    );
  }

  Widget _arrow(IconData icon, VoidCallback onTap) => IconButton.filledTonal(
        style: IconButton.styleFrom(backgroundColor: AppColors.overlay),
        iconSize: 28,
        onPressed: onTap,
        icon: Icon(icon),
      );
}

/// Couldn't show it: why, and the way to keep it.
class _CantShow extends StatelessWidget {
  const _CantShow({required this.why, required this.onDownload});
  final String why;
  final VoidCallback onDownload;

  @override
  Widget build(BuildContext context) => Center(
        child: Padding(
          padding: const EdgeInsets.all(Space.xl),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const IconTile(Icons.visibility_off_outlined, tone: Tone.warning, size: 52),
            const SizedBox(height: Space.md),
            Text(why, textAlign: TextAlign.center, style: Theme.of(context).textTheme.bodyMedium),
            const SizedBox(height: Space.md),
            FilledButton.tonalIcon(onPressed: onDownload, icon: const Icon(Icons.download_outlined), label: const Text('Download')),
          ]),
        ),
      );
}

class _ImagePage extends StatefulWidget {
  const _ImagePage({super.key, required this.file, required this.onDownload});
  final RemoteFile file;
  final VoidCallback onDownload;

  @override
  State<_ImagePage> createState() => _ImagePageState();
}

class _ImagePageState extends State<_ImagePage> {
  static const _maxBytes = 80 << 20; // bigger ones are for downloading
  Uint8List? _bytes;
  double _progress = 0;
  String? _error;
  StreamSubscription<Uint8List>? _sub;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  void _load() {
    final f = widget.file;
    if (f.size > _maxBytes) {
      _error = 'This picture is ${formatBytes(f.size)}: too big to show without downloading it.';
      return;
    }
    final b = BytesBuilder(copy: false);
    _sub = f.range(0, f.size).listen(
      (chunk) {
        b.add(chunk);
        final p = f.size == 0 ? 1.0 : b.length / f.size;
        if (mounted && (p - _progress >= 0.02 || p == 1)) setState(() => _progress = p);
      },
      onDone: () {
        if (mounted) setState(() => _bytes = b.takeBytes());
      },
      onError: (Object e) {
        if (mounted) setState(() => _error = 'Couldn’t load it: ${e.toString().replaceFirst('Exception: ', '')}');
      },
      cancelOnError: true,
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_error != null) return _CantShow(why: _error!, onDownload: widget.onDownload);
    final bytes = _bytes;
    if (bytes == null) {
      return Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          SizedBox(width: 44, height: 44, child: CircularProgressIndicator(value: _progress > 0 ? _progress : null)),
          const SizedBox(height: Space.md),
          Text('${formatBytes(widget.file.size * _progress)} of ${formatBytes(widget.file.size)}',
              style: Theme.of(context).textTheme.bodySmall?.copyWith(fontFeatures: tabular)),
        ]),
      );
    }
    return InteractiveViewer(
      maxScale: 8,
      child: Center(
        child: Image.memory(
          bytes,
          fit: BoxFit.contain,
          gaplessPlayback: true,
          errorBuilder: (_, _, _) => _CantShow(
            why: 'This device can’t show ${_ext(widget.file.name).toUpperCase()} pictures. Download it to open it in another app.',
            onDownload: widget.onDownload,
          ),
        ),
      ),
    );
  }
}

class _PlayerPage extends StatefulWidget {
  const _PlayerPage({super.key, required this.file, required this.onDownload});
  final RemoteFile file;
  final VoidCallback onDownload;

  @override
  State<_PlayerPage> createState() => _PlayerPageState();
}

class _PlayerPageState extends State<_PlayerPage> {
  VideoPlayerController? _player;
  Uri? _uri;
  String? _error;
  bool _disposed = false;

  bool get _audio => widget.file.kind == MediaKind.audio;

  @override
  void initState() {
    super.initState();
    _start();
  }

  Future<void> _start() async {
    try {
      final uri = await MediaServer.instance.url(widget.file);
      _uri = uri;
      if (_disposed) return MediaServer.instance.forget(uri);
      final p = VideoPlayerController.networkUrl(uri);
      _player = p;
      p.addListener(_changed);
      await p.initialize().timeout(const Duration(seconds: 40));
      if (_disposed) return;
      await p.play();
      if (mounted) setState(() {});
    } catch (e) {
      if (mounted && !_disposed) {
        setState(() => _error = e is TimeoutException
            ? 'It didn’t start in time. Over a slow connection, downloading it may work better.'
            : 'This device can’t play it here (${_ext(widget.file.name).toUpperCase()}). Download it to open it in another app.');
      }
    }
  }

  void _changed() {
    final p = _player;
    if (p != null && p.value.hasError && _error == null && mounted) {
      setState(() => _error = 'It stopped: ${p.value.errorDescription ?? 'playback failed'}');
    } else if (mounted) {
      setState(() {});
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _player?.removeListener(_changed);
    _player?.dispose();
    final u = _uri;
    if (u != null) MediaServer.instance.forget(u);
    super.dispose();
  }

  String _time(Duration d) {
    final h = d.inHours, m = d.inMinutes % 60, s = d.inSeconds % 60;
    String two(int v) => v.toString().padLeft(2, '0');
    return h > 0 ? '$h:${two(m)}:${two(s)}' : '$m:${two(s)}';
  }

  @override
  Widget build(BuildContext context) {
    if (_error != null) return _CantShow(why: _error!, onDownload: widget.onDownload);
    final p = _player;
    if (p == null || !p.value.isInitialized) {
      return const Center(child: SizedBox(width: 44, height: 44, child: CircularProgressIndicator()));
    }
    final v = p.value;
    final t = Theme.of(context).textTheme;
    return Column(children: [
      Expanded(
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => v.isPlaying ? p.pause() : p.play(),
          child: Center(
            child: _audio || v.size.isEmpty
                ? Column(mainAxisSize: MainAxisSize.min, children: [
                    const IconTile(Icons.music_note_outlined, tone: Tone.info, size: 96),
                    const SizedBox(height: Space.lg),
                    Text(widget.file.name, textAlign: TextAlign.center, style: t.titleMedium),
                  ])
                : AspectRatio(aspectRatio: v.aspectRatio, child: VideoPlayer(p)),
          ),
        ),
      ),
      SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(Space.sm, Space.xs, Space.md, Space.sm),
          child: Row(children: [
            IconButton(
              tooltip: v.isPlaying ? 'Pause' : 'Play',
              icon: Icon(v.isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded, size: 30),
              onPressed: () => v.isPlaying ? p.pause() : p.play(),
            ),
            Text(_time(v.position), style: t.bodySmall?.copyWith(fontFeatures: tabular)),
            const SizedBox(width: Space.sm),
            Expanded(
              child: SizedBox(
                height: 20,
                child: VideoProgressIndicator(
                  p,
                  allowScrubbing: true,
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  colors: const VideoProgressColors(
                    playedColor: AppColors.accent,
                    bufferedColor: AppColors.borderStrong,
                    backgroundColor: AppColors.border,
                  ),
                ),
              ),
            ),
            const SizedBox(width: Space.sm),
            Text(_time(v.duration), style: t.bodySmall?.copyWith(fontFeatures: tabular)),
          ]),
        ),
      ),
    ]);
  }
}
