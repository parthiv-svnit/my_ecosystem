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
            const Icon(Icons.monitor, size: 80, color: Colors.blueAccent),
            const SizedBox(height: 20),
            SizedBox(
              width: 250,
              child: TextField(
                controller: _ipController,
                decoration: const InputDecoration(labelText: "PC IP (e.g. 192.168.1.5)", border: OutlineInputBorder()),
              ),
            ),
            const SizedBox(height: 10),
            ElevatedButton(onPressed: () => _connect(_ipController.text), child: const Text("Connect Wi-Fi")),
            const SizedBox(height: 10),
            ElevatedButton.icon(
              onPressed: () => _connect("127.0.0.1"),
              icon: const Icon(Icons.usb),
              label: const Text("Connect via USB (ADB)"),
              style: ElevatedButton.styleFrom(backgroundColor: Colors.white, foregroundColor: Colors.black),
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
  
  // State for Video
  Uint8List? _currentFrame;
  
  // State for Cursor
  Uint8List? _cursorImage;
  Offset _cursorPos = Offset.zero; // Normalized 0.0 - 1.0
  Offset _cursorHotspot = Offset.zero;
  
  bool _isConnected = false;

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
      
      setState(() => _isConnected = true);
      _readStream();
    } catch (e) {
      if (mounted) Navigator.pop(context);
    }
  }

  // Improved Protocol Reader: [Type 1B][Length 4B][Data]
  void _readStream() async {
    if (_videoSocket == null) return;
    
    try {
      // Create a buffered reader logic
      await for (final chunk in _videoSocket!) {
        _buffer.addAll(chunk);
        _processBuffer();
      }
    } catch (e) {
      print("Stream Error: $e");
    }
  }

  final List<int> _buffer = [];

  void _processBuffer() {
    while (_buffer.length > 5) { // Min header size (1 + 4)
      int type = _buffer[0];
      
      ByteData lenData = ByteData.sublistView(Uint8List.fromList(_buffer.sublist(1, 5)));
      int length = lenData.getUint32(0, Endian.big);

      if (_buffer.length >= 5 + length) {
        // We have a full packet
        Uint8List payload = Uint8List.fromList(_buffer.sublist(5, 5 + length));
        
        // Remove processed data
        _buffer.removeRange(0, 5 + length);

        // Handle Packet
        if (type == 1) {
          // Type 1: Video Frame (JPEG)
          if (mounted) setState(() => _currentFrame = payload);
        } 
        else if (type == 2) {
          // Type 2: Cursor Icon (Metadata + PNG)
          // Payload: [HotspotX 2B][HotspotY 2B][PNG Data...]
          ByteData meta = ByteData.sublistView(payload);
          int hx = meta.getUint16(0, Endian.big);
          int hy = meta.getUint16(2, Endian.big);
          Uint8List png = payload.sublist(4);
          
          if (mounted) {
            setState(() {
              _cursorHotspot = Offset(hx.toDouble(), hy.toDouble());
              _cursorImage = png;
            });
          }
        }
        else if (type == 3) {
          // Type 3: Cursor Position (Normalized Floats)
          // Payload: [X 4B][Y 4B]
          ByteData pos = ByteData.sublistView(payload);
          double nx = pos.getFloat32(0, Endian.big);
          double ny = pos.getFloat32(4, Endian.big);
          
          if (mounted) setState(() => _cursorPos = Offset(nx, ny));
        }

      } else {
        // Wait for more data
        break; 
      }
    }
  }

  void _sendCommand(String cmd) {
    if (_cmdSocket != null) {
      try { _cmdSocket!.write("$cmd\n"); } catch (_) {}
    }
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
        fit: StackFit.expand,
        children: [
          // 1. Video Layer
          Center(
            child: _currentFrame == null 
              ? const CircularProgressIndicator()
              : LayoutBuilder(
                  builder: (context, constraints) {
                    return Image.memory(
                      _currentFrame!,
                      gaplessPlayback: true,
                      fit: BoxFit.contain,
                    );
                  },
                ),
          ),

          // 2. Cursor Layer (Zero Latency)
          if (_cursorImage != null)
            LayoutBuilder(
              builder: (context, constraints) {
                // Determine the actual rect of the video image
                double videoAspect = 1920 / 1080;
                double screenAspect = constraints.maxWidth / constraints.maxHeight;
                
                double renderW, renderH, offsetX, offsetY;
                
                if (screenAspect > videoAspect) {
                  renderH = constraints.maxHeight;
                  renderW = renderH * videoAspect;
                  offsetX = (constraints.maxWidth - renderW) / 2;
                  offsetY = 0;
                } else {
                  renderW = constraints.maxWidth;
                  renderH = renderW / videoAspect;
                  offsetX = 0;
                  offsetY = (constraints.maxHeight - renderH) / 2;
                }

                double finalX = offsetX + (_cursorPos.dx * renderW) - _cursorHotspot.dx;
                double finalY = offsetY + (_cursorPos.dy * renderH) - _cursorHotspot.dy;

                return Positioned(
                  left: finalX,
                  top: finalY,
                  child: IgnorePointer( // Allow touches to pass through cursor
                    child: Image.memory(_cursorImage!, scale: 1.0),
                  ),
                );
              },
            ),

          // 3. Touch Layer
          GestureDetector(
            onPanUpdate: (details) {
              _sendCommand("MOVE:${details.delta.dx},${details.delta.dy}");
            },
            onTap: () => _sendCommand("CLICK:LEFT"),
            onDoubleTap: () => _sendCommand("CLICK:RIGHT"),
            behavior: HitTestBehavior.translucent,
            child: Container(color: Colors.transparent),
          ),
          
          // UI Buttons
          Positioned(
            bottom: 30, 
            right: 20,
            child: FloatingActionButton(
              child: const Icon(Icons.keyboard),
              onPressed: () => _sendCommand("TYPE:Hello"),
            ),
          )
        ],
      ),
    );
  }
}