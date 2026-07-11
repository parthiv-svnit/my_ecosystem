import 'dart:io';
import 'dart:typed_data';
import 'dart:async';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';

void main() {
  runApp(const EcosystemApp());
}

class EcosystemApp extends StatelessWidget {
  const EcosystemApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark().copyWith(
        scaffoldBackgroundColor: const Color(0xFF1E1E1E),
        appBarTheme: const AppBarTheme(backgroundColor: Color(0xFF2C2C2C)),
      ),
      home: const ConnectionScreen(),
    );
  }
}

class ConnectionScreen extends StatefulWidget {
  const ConnectionScreen({super.key});
  @override
  State<ConnectionScreen> createState() => _ConnectionScreenState();
}

class _ConnectionScreenState extends State<ConnectionScreen> {
  final TextEditingController _ipController = TextEditingController();

  void _connect(String ip) {
    Navigator.push(
      context,
      MaterialPageRoute(builder: (context) => RemoteScreen(ipAddress: ip)),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Center(
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            const Icon(Icons.desktop_windows, size: 80, color: Colors.blueAccent),
            const SizedBox(height: 20),
            const Text("Remote Desktop Smooth", style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold)),
            const SizedBox(height: 30),
            SizedBox(
              width: 250,
              child: TextField(
                controller: _ipController,
                decoration: const InputDecoration(
                  labelText: "PC IP Address", 
                  hintText: "192.168.x.x",
                  border: OutlineInputBorder(),
                  prefixIcon: Icon(Icons.wifi)
                ),
              ),
            ),
            const SizedBox(height: 15),
            ElevatedButton(
              onPressed: () => _connect(_ipController.text), 
              style: ElevatedButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 40, vertical: 15)),
              child: const Text("Connect via Wi-Fi"),
            ),
            const SizedBox(height: 10),
            OutlinedButton.icon(
              onPressed: () => _connect("127.0.0.1"),
              icon: const Icon(Icons.usb),
              label: const Text("Connect via USB (ADB)"),
            ),
          ],
        ),
      ),
    );
  }
}

// CustomPainter that draws the cursor image at the correct position
// without triggering any widget rebuilds on cursor position changes.
class _CursorPainter extends CustomPainter {
  final Offset cursorPos;
  final Offset cursorHotspot;
  final Offset renderOffset;
  final Size renderSize;
  final ui.Image? cursorDecoded;

  _CursorPainter({
    required this.cursorPos,
    required this.cursorHotspot,
    required this.renderOffset,
    required this.renderSize,
    required this.cursorDecoded,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (cursorDecoded == null) return;
    final double left = renderOffset.dx + (cursorPos.dx * renderSize.width) - cursorHotspot.dx;
    final double top = renderOffset.dy + (cursorPos.dy * renderSize.height) - cursorHotspot.dy;
    // Draw scaled by 1.5x
    canvas.drawImage(cursorDecoded!, Offset(left, top), Paint());
  }

  @override
  bool shouldRepaint(covariant _CursorPainter old) {
    return old.cursorPos != cursorPos ||
        old.cursorHotspot != cursorHotspot ||
        old.cursorDecoded != cursorDecoded;
  }
}

class RemoteScreen extends StatefulWidget {
  final String ipAddress;
  const RemoteScreen({super.key, required this.ipAddress});

  @override
  State<RemoteScreen> createState() => _RemoteScreenState();
}

class _RemoteScreenState extends State<RemoteScreen> {
  Socket? _cmdSocket;
  Socket? _videoSocket;

  // Video state — only triggers setState for the video widget
  Uint8List? _currentFrame;

  // Cursor state — uses ValueNotifiers so cursor updates NEVER rebuild video
  final ValueNotifier<Offset> _cursorPosNotifier = ValueNotifier(const Offset(0.5, 0.5));
  final ValueNotifier<Uint8List?> _cursorImageNotifier = ValueNotifier(null);
  final ValueNotifier<Offset> _cursorHotspotNotifier = ValueNotifier(Offset.zero);

  // Cached decoded cursor image (decode once, paint many times)
  ui.Image? _cursorDecodedImage;
  int _cursorImageHash = 0; // Track when cursor image bytes actually change

  bool _isTouchMode = false;
  final TransformationController _transformController = TransformationController();

  // Frame dropping: track last render time to skip stale frames
  DateTime _lastFrameRendered = DateTime.fromMillisecondsSinceEpoch(0);
  static const _minFrameInterval = Duration(milliseconds: 8); // ~120 FPS max render

  @override
  void initState() {
    super.initState();
    _connect();
  }

  Future<void> _connect() async {
    try {
      _cmdSocket = await Socket.connect(widget.ipAddress, 5000);
      _videoSocket = await Socket.connect(widget.ipAddress, 5001);
      _videoSocket!.setOption(SocketOption.tcpNoDelay, true);
      _readStream();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text("Connection Failed: $e")));
        Navigator.pop(context);
      }
    }
  }

  /// Decode a cursor PNG image to a ui.Image for efficient painting.
  /// Only called when the cursor image bytes actually change.
  Future<void> _decodeCursorImage(Uint8List bytes) async {
    final hashCode = bytes.hashCode;
    if (hashCode == _cursorImageHash) return; // Same image, skip decode
    _cursorImageHash = hashCode;

    final codec = await ui.instantiateImageCodec(bytes);
    final frame = await codec.getNextFrame();
    final oldImage = _cursorDecodedImage;
    _cursorDecodedImage = frame.image;
    _cursorImageNotifier.value = bytes; // Notify overlay to rebuild with new image
    // Dispose old image to free GPU memory
    oldImage?.dispose();
    codec.dispose();
  }

  void _readStream() async {
    if (_videoSocket == null) return;
    try {
      // Efficient buffer: use BytesBuilder with typed data views
      final buffer = BytesBuilder(copy: false);
      await for (final chunk in _videoSocket!) {
        buffer.add(chunk);

        // Parse all complete packets from the buffer
        while (buffer.length > 5) {
          final bytes = buffer.toBytes();
          final type = bytes[0];
          final length = ByteData.sublistView(bytes, 1, 5).getUint32(0, Endian.big);

          if (bytes.length >= 5 + length) {
            final payload = Uint8List.sublistView(bytes, 5, 5 + length);
            // Remove consumed bytes by taking the remainder
            final remaining = bytes.length - 5 - length;
            if (remaining > 0) {
              final newBuffer = BytesBuilder(copy: false);
              newBuffer.add(Uint8List.sublistView(bytes, 5 + length));
              // We need to reset the outer buffer - clear and add remaining
              buffer.clear();
              buffer.add(Uint8List.sublistView(bytes, 5 + length));
            } else {
              buffer.clear();
            }

            if (type == 1) {
              // Video frame — drop stale frames to prevent UI backlog
              final now = DateTime.now();
              if (now.difference(_lastFrameRendered) < _minFrameInterval) {
                continue; // Skip this frame, too soon after last render
              }
              if (mounted) {
                _lastFrameRendered = now;
                setState(() => _currentFrame = payload);
              }
            } else if (type == 2) {
              // Cursor icon changed — decode once
              final meta = ByteData.sublistView(payload);
              final hx = meta.getUint16(0, Endian.big);
              final hy = meta.getUint16(2, Endian.big);
              _cursorHotspotNotifier.value = Offset(hx.toDouble() * 1.5, hy.toDouble() * 1.5);
              final imgBytes = Uint8List.sublistView(payload, 4);
              _decodeCursorImage(imgBytes);
            } else if (type == 3) {
              // Cursor position — update ValueNotifier only (NO setState!)
              final pos = ByteData.sublistView(payload);
              final nx = pos.getFloat32(0, Endian.big);
              final ny = pos.getFloat32(4, Endian.big);
              _cursorPosNotifier.value = Offset(nx, ny);
            }
          } else {
            break; // Incomplete packet, wait for more data
          }
        }
      }
    } catch (e) {
      print("Stream Error: $e");
    }
  }

  void _sendCommand(String cmd) {
    _cmdSocket?.write("$cmd\n");
  }

  @override
  void dispose() {
    _cmdSocket?.close();
    _videoSocket?.close();
    _cursorPosNotifier.dispose();
    _cursorImageNotifier.dispose();
    _cursorHotspotNotifier.dispose();
    _cursorDecodedImage?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: Stack(
        children: [
          InteractiveViewer(
            transformationController: _transformController,
            minScale: 1.0,
            maxScale: 5.0,
            child: Center(
              child: _currentFrame == null
                  ? const CircularProgressIndicator()
                  : LayoutBuilder(
                      builder: (context, constraints) {
                        double videoRatio = 16 / 9;
                        double screenRatio = constraints.maxWidth / constraints.maxHeight;

                        double renderW, renderH, offsetX, offsetY;

                        if (screenRatio > videoRatio) {
                          renderH = constraints.maxHeight;
                          renderW = renderH * videoRatio;
                          offsetX = (constraints.maxWidth - renderW) / 2;
                          offsetY = 0;
                        } else {
                          renderW = constraints.maxWidth;
                          renderH = renderW / videoRatio;
                          offsetX = 0;
                          offsetY = (constraints.maxHeight - renderH) / 2;
                        }

                        final videoSize = Size(renderW, renderH);
                        final videoOffset = Offset(offsetX, offsetY);

                        return Stack(
                          alignment: Alignment.center,
                          clipBehavior: Clip.hardEdge,
                          children: [
                            // Video frame — isolated with RepaintBoundary
                            RepaintBoundary(
                              child: Image.memory(
                                _currentFrame!,
                                gaplessPlayback: true,
                                fit: BoxFit.contain,
                                width: constraints.maxWidth,
                                height: constraints.maxHeight,
                                filterQuality: FilterQuality.high,
                              ),
                            ),

                            // Cursor painted via CustomPainter — NO widget rebuild on position change
                            ValueListenableBuilder<Offset>(
                              valueListenable: _cursorPosNotifier,
                              builder: (_, pos, __) {
                                return CustomPaint(
                                  size: Size(constraints.maxWidth, constraints.maxHeight),
                                  painter: _CursorPainter(
                                    cursorPos: pos,
                                    cursorHotspot: _cursorHotspotNotifier.value,
                                    renderOffset: videoOffset,
                                    renderSize: videoSize,
                                    cursorDecoded: _cursorDecodedImage,
                                  ),
                                );
                              },
                            ),

                            // Gesture detector — never rebuilds on cursor or video updates
                            Positioned.fill(
                              child: GestureDetector(
                                behavior: HitTestBehavior.translucent,
                                onPanUpdate: _isTouchMode ? null : (details) {
                                  _sendCommand("MOVE:${details.delta.dx},${details.delta.dy}");
                                },
                                onTapUp: !_isTouchMode ? null : (details) {
                                  double localX = details.localPosition.dx - offsetX;
                                  double localY = details.localPosition.dy - offsetY;
                                  double normX = (localX / renderW).clamp(0.0, 1.0);
                                  double normY = (localY / renderH).clamp(0.0, 1.0);
                                  _sendCommand("MOVETO:$normX,$normY");
                                  _sendCommand("CLICK:LEFT");
                                },
                                onTap: _isTouchMode ? null : () => _sendCommand("CLICK:LEFT"),
                                onDoubleTap: () => _sendCommand("CLICK:RIGHT"),
                              ),
                            ),
                          ],
                        );
                      },
                    ),
            ),
          ),

          Positioned(
            bottom: 30,
            left: 20,
            right: 20,
            child: Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                FloatingActionButton.extended(
                  heroTag: "mode",
                  onPressed: () => setState(() => _isTouchMode = !_isTouchMode),
                  icon: Icon(_isTouchMode ? Icons.touch_app : Icons.mouse),
                  label: Text(_isTouchMode ? "Touch Mode" : "Trackpad Mode"),
                  backgroundColor: _isTouchMode ? Colors.orange : Colors.blue,
                ),
                FloatingActionButton(
                  heroTag: "kb",
                  child: const Icon(Icons.keyboard),
                  onPressed: () {
                    showDialog(context: context, builder: (c) {
                      final txt = TextEditingController();
                      return AlertDialog(
                        title: const Text("Type on PC"),
                        content: TextField(controller: txt, autofocus: true),
                        actions: [
                          TextButton(
                            onPressed: () {
                              _sendCommand("TYPE:${txt.text}");
                              Navigator.pop(c);
                            },
                            child: const Text("SEND"),
                          )
                        ],
                      );
                    });
                  },
                ),
              ],
            ),
          )
        ],
      ),
    );
  }
}
