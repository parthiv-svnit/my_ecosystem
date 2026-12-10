import 'dart:io';

import 'package:flutter/material.dart';

import '../app_state.dart';
import 'components.dart';
import 'find_screen.dart' show findProblem;
import 'theme.dart';
import 'widgets.dart';

/// Windows: a phone as this PC's camera ("Ecosystem Camera", for sites and apps) and
/// microphone (through a virtual audio cable).
class WebcamScreen extends StatefulWidget {
  const WebcamScreen({super.key, required this.peer});
  final PeerView peer;

  @override
  State<WebcamScreen> createState() => _WebcamScreenState();
}

class _WebcamScreenState extends State<WebcamScreen> {
  AppState get app => AppState.instance;
  PeerView get peer => widget.peer;

  @override
  void initState() {
    super.initState();
    app.checkWebcamInfo();
  }

  String _cameraStatus() {
    final w = app.webcam;
    final msg = w['message'] as String? ?? '';
    return switch (w['state']) {
      'live' => 'Live in an app here · ${w['fps'] ?? 0} fps',
      'starting' || 'wanted' => 'An app is using it: starting the camera on ${peer.name}…',
      'error' when w['fatal'] == true => msg,
      'error' => msg.startsWith('ERR') ? findProblem(msg, peer.name) : msg,
      _ => 'Pick “Ecosystem Camera” in a site or app. ${peer.name}’s camera turns on only while one uses it.',
    };
  }

  Future<void> _mic(bool on) async {
    try {
      on ? await app.startPhoneMic(peer.id) : await app.stopPhoneMic();
    } catch (e) {
      if (mounted) showToast(context, e.toString().replaceFirst('Exception: ', ''));
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: app,
    builder: (context, _) {
      final camOn = app.ui.webcamPeer == peer.id;
      final hasCamera = app.webcamInfo['camera'] != false;
      final cable = app.audioCable;
      final micOn = app.micPeer == peer.id;
      final micErr = app.micState['state'] == 'error' ? app.micState['message'] as String? : null;
      final t = Theme.of(context).textTheme;
      return Scaffold(
        appBar: AppBar(title: Text('${peer.name} as webcam')),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(Space.lg, Space.sm, Space.lg, Space.xxl),
          children: [
            Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 760),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        const IconTile(Icons.video_camera_front_outlined, tone: Tone.accent, size: 44),
                        const SizedBox(width: Space.md),
                        Expanded(
                          child: Text(
                            '${peer.name}’s camera and microphone, for video calls, recordings and streams on this PC.',
                            style: t.bodyMedium?.copyWith(color: AppColors.textMuted),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: Space.xl),
                    SettingsGroup(
                      title: 'Camera',
                      children: [
                        SettingsSwitch(
                          icon: Icons.videocam_outlined,
                          title: 'Use as this PC’s camera',
                          subtitle: !hasCamera
                              ? 'This copy of Ecosystem was built without the virtual camera.'
                              : _cameraStatus(),
                          value: camOn,
                          onChanged: hasCamera ? (v) => app.setWebcam(v ? peer.id : null) : null,
                        ),
                        if (camOn)
                          SettingsTile(
                            title: 'Picture',
                            subtitle: 'Turns upright by itself as the phone is held; turn it more if it’s lying flat.',
                            below: Wrap(
                              spacing: Space.sm,
                              runSpacing: Space.sm,
                              children: [
                                SegmentedButton<String>(
                                  segments: const [
                                    ButtonSegment(
                                      value: 'front',
                                      label: Text('Front'),
                                      icon: Icon(Icons.camera_front_outlined),
                                    ),
                                    ButtonSegment(
                                      value: 'back',
                                      label: Text('Back'),
                                      icon: Icon(Icons.camera_rear_outlined),
                                    ),
                                  ],
                                  showSelectedIcon: false,
                                  selected: {app.ui.webcamFacing},
                                  onSelectionChanged: (s) => app.setWebcamOptions(facing: s.first),
                                ),
                                OutlinedButton.icon(
                                  onPressed: () => app.setWebcamOptions(turn: app.ui.webcamTurn + 90),
                                  icon: const Icon(Icons.rotate_right),
                                  label: Text('Turn (${app.ui.webcamTurn}°)'),
                                ),
                                FilterChip(
                                  avatar: const Icon(Icons.flip, size: 18),
                                  label: const Text('Mirror'),
                                  selected: app.ui.webcamMirror,
                                  showCheckmark: false,
                                  tooltip: 'Flip it left to right (calls usually mirror your own view already)',
                                  onSelected: (v) => app.setWebcamOptions(mirror: v),
                                ),
                              ],
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: Space.xl),
                    SettingsGroup(
                      title: 'Microphone',
                      children: [
                        if (cable == null)
                          Padding(
                            padding: const EdgeInsets.all(Space.md),
                            child: Callout(
                              icon: Icons.cable_outlined,
                              tone: Tone.warning,
                              title: 'Needs a virtual audio cable',
                              message:
                                  'Windows can’t add a microphone without a driver. Install the free VB-CABLE, '
                                  'then check again.',
                              action: Wrap(
                                spacing: Space.xs,
                                children: [
                                  TextButton(
                                    onPressed: () {
                                      if (Platform.isWindows) {
                                        Process.run('rundll32', [
                                          'url.dll,FileProtocolHandler',
                                          'https://vb-audio.com/Cable/',
                                        ]);
                                      }
                                    },
                                    child: const Text('Get VB-CABLE'),
                                  ),
                                  TextButton(onPressed: app.checkWebcamInfo, child: const Text('Check again')),
                                ],
                              ),
                            ),
                          )
                        else
                          SettingsSwitch(
                            icon: Icons.mic_none_outlined,
                            title: 'Use as this PC’s microphone',
                            subtitle: micErr != null
                                ? (micErr.startsWith('ERR') ? findProblem(micErr, peer.name) : micErr)
                                : micOn
                                ? 'On until you turn it off or close Ecosystem: pick “CABLE Output” as the microphone.'
                                : 'Plays ${peer.name}’s microphone into $cable.',
                            value: micOn,
                            onChanged: _mic,
                          ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      );
    },
  );
}
