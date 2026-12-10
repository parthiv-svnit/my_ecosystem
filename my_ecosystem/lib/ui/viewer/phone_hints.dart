/// What a phone says about itself when a viewer connects (in its `OK` and
/// `INFO` lines), and the explanations built from it: why touch doesn't
/// reach it, why it asks before sharing its screen, and what fixes that.
library;

class PhoneAbout {
  const PhoneAbout({
    this.input,
    this.directState,
    this.injectDenied = false,
    this.autoConsent = false,
    this.maker = '',
    this.audio,
  });

  /// How it takes input: `direct`, `accessibility`, `none`, `off` (null: a PC, or an older phone app).
  final String? input;

  /// Its direct access: `on`, `off`, `never`, `restarted`, `updated`, `stopped_here`, `stopped`.
  final String? directState;

  /// The helper runs, but this Android won't let it touch (Xiaomi and others need a developer setting).
  final bool injectDenied;
  final bool autoConsent;
  final String maker;

  /// How its sound can reach a viewer: `direct`, `capture`, `none`.
  final String? audio;

  /// [j] merged over this: lines carry only what they know.
  PhoneAbout merge(Map<String, dynamic> j) => PhoneAbout(
        input: j['input'] is String ? j['input'] as String : input,
        directState: j['direct_state'] is String ? j['direct_state'] as String : directState,
        injectDenied: j['inject_denied'] is bool ? j['inject_denied'] as bool : injectDenied,
        autoConsent: j['auto_consent'] is bool ? j['auto_consent'] as bool : autoConsent,
        maker: j['maker'] is String ? j['maker'] as String : maker,
        audio: j['audio'] is String ? j['audio'] as String : audio,
      );
}

/// Where the viewer is, for "plug it into this PC" versus "your PC".
String _pc(bool viewerIsPc) => viewerIsPc ? 'this PC' : 'your PC';

/// The developer setting that lets the helper touch on [maker]'s phones, if it needs one.
String? injectSetting(String maker) => switch (maker) {
      'xiaomi' || 'redmi' || 'poco' => '“USB debugging (Security settings)”',
      'oppo' || 'realme' || 'oneplus' => '“Disable permission monitoring”',
      _ => null,
    };

/// Why touch and keys don't reach [name] (a phone), and what fixes it; null when they do.
///
/// [pluggedHere]: it's on this PC's cable now, and [setupProblem] says why direct
/// access didn't start on it (`failed`, `old_app`, `control_off`; null: it's starting).
String? inputHint(
  PhoneAbout a,
  String name, {
  bool viewerIsPc = true,
  bool pluggedHere = false,
  String? setupProblem,
}) {
  if (a.input == 'off') return 'Control is turned off on $name: turn on “Let paired devices control this device” there.';
  if (a.input != 'none') return null;
  if (a.injectDenied) {
    final setting = injectSetting(a.maker);
    return setting != null
        ? '$name blocks touch from direct access: turn on $setting in its Developer options, then reconnect.'
        : '$name blocks touch from direct access: allow input from USB debugging in its Developer options, '
            'or turn on Accessibility → Ecosystem there.';
  }
  const accessibility = 'or turn on Accessibility → Ecosystem on it';
  if (pluggedHere) {
    return switch (setupProblem) {
      'failed' => 'Direct access didn’t start on $name. Unplug it and plug it in again, $accessibility.',
      'old_app' => 'Update Ecosystem on $name for direct access, $accessibility.',
      _ => 'Setting up direct access on $name over USB…',
    };
  }
  final pc = _pc(viewerIsPc);
  return switch (a.directState) {
    'restarted' => '$name restarted, and a restart ends direct access. Plug it into $pc once to bring it back, $accessibility.',
    'updated' => 'Ecosystem was updated on $name, which ended direct access. Plug it into $pc once to bring it back, $accessibility.',
    'stopped_here' => 'Direct access was turned off on $name. Plug it into $pc once to bring it back, $accessibility.',
    'stopped' => 'Direct access ended on $name. Plug it into $pc once to bring it back, $accessibility.',
    'on' || 'standby' => 'Reconnecting to direct access on $name…',
    _ => 'For touch, plug $name into $pc once (USB debugging on) for direct access, $accessibility.',
  };
}

/// What to do while [name] waits to share its screen ([status] from its video channel), or null.
String? consentHint(String status, PhoneAbout a, String name, {bool viewerIsPc = true}) {
  final pc = _pc(viewerIsPc);
  return switch (status) {
    'waiting_consent' => 'Tap “Start now” on $name to share its screen.\n'
        '${a.directState == 'restarted' ? '$name restarted since direct access was set up: plug' : 'Plug'}'
        ' it into $pc once (USB debugging on) and it stops asking.',
    'waiting_tap' => 'Tap the Ecosystem notification on $name to start sharing: Android wants a tap this time.\n'
        'With direct access (plug it into $pc once) it never asks.',
    _ => null,
  };
}
