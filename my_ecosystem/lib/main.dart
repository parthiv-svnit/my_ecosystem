import 'dart:io';
import 'dart:typed_data';
import 'dart:async';
import 'dart:math';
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
            const Text("Remote Desktop 60 FPS", style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold)),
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

class RemoteScreen extends StatefulWidget {
  final String ipAddress;
  const RemoteScreen({super.key, required this.ipAddress});

  @override
  State<RemoteScreen> createState() => _RemoteScreenState();
}

class _RemoteScreenState extends State<RemoteScreen> {
  Socket? _cmdSocket;
  Socket? _videoSocket;
  
  Uint8List? _currentFrame;
  Uint8List? _cursorImage;
  Offset _cursorPos = const Offset(0.5, 0.5); 
  Offset _cursorHotspot = Offset.zero;
  
  bool _isTouchMode = false;
  final TransformationController _transformController = TransformationController();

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

  void _readStream() async {
    if (_videoSocket == null) return;
    try {
      List<int> buffer = [];
      await for (final chunk in _videoSocket!) {
        buffer.addAll(chunk);
        while (buffer.length > 5) {
          int type = buffer[0];
          ByteData lenData = ByteData.sublistView(Uint8List.fromList(buffer.sublist(1, 5)));
          int length = lenData.getUint32(0, Endian.big);

          if (buffer.length >= 5 + length) {
            Uint8List payload = Uint8List.fromList(buffer.sublist(5, 5 + length));
            buffer.removeRange(0, 5 + length);

            if (type == 1) { // Video
              if (mounted) setState(() => _currentFrame = payload);
            } else if (type == 2) { // Cursor Icon
              ByteData meta = ByteData.sublistView(payload);
              int hx = meta.getUint16(0, Endian.big);
              int hy = meta.getUint16(2, Endian.big);
              if (mounted) {
                setState(() {
                  _cursorHotspot = Offset(hx.toDouble(), hy.toDouble());
                  _cursorImage = payload.sublist(4);
                });
              }
            } else if (type == 3) { // Cursor Pos
              ByteData pos = ByteData.sublistView(payload);
              double nx = pos.getFloat32(0, Endian.big);
              double ny = pos.getFloat32(4, Endian.big);
              if (mounted) setState(() => _cursorPos = Offset(nx, ny));
            }
          } else {
            break;
          }
        }
      }
    } catch (e) { print("Stream Error: $e"); }
  }

  void _sendCommand(String cmd) {
    _cmdSocket?.write("$cmd\n");
  }

  @override
  void dispose() {
    _cmdSocket?.close();
    _videoSocket?.close();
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
                      // Logic assumes server sends aspect ratio info implicitly via image
                      // But we calculate bounds to map cursor correctly.
                      // Defaulting to 16:9 as common PC ratio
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

                      return Stack(
                        alignment: Alignment.center,
                        children: [
                          Image.memory(
                            _currentFrame!,
                            gaplessPlayback: true,
                            fit: BoxFit.contain,
                            width: constraints.maxWidth,
                            height: constraints.maxHeight,
                            filterQuality: FilterQuality.low, // Optimization for high FPS
                          ),

                          if (_cursorImage != null)
                            Positioned(
                              left: offsetX + (_cursorPos.dx * renderW) - _cursorHotspot.dx,
                              top: offsetY + (_cursorPos.dy * renderH) - _cursorHotspot.dy,
                              child: IgnorePointer(
                                child: Image.memory(
                                  _cursorImage!, 
                                  scale: 1.5,
                                  gaplessPlayback: true,
                                ),
                              ),
                            ),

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