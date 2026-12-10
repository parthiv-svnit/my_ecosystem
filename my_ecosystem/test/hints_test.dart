import 'package:flutter_test/flutter_test.dart';
import 'package:my_ecosystem/core/node/node.dart';
import 'package:my_ecosystem/core/node/usb.dart';
import 'package:my_ecosystem/platform/windows_startup.dart';
import 'package:my_ecosystem/ui/find_screen.dart';
import 'package:my_ecosystem/ui/viewer/phone_hints.dart';
import 'package:my_ecosystem/ui/viewer/sound.dart';

void main() {
  group('what a phone says about itself', () {
    test('a line only changes what it carries', () {
      final a = const PhoneAbout().merge({'input': 'none', 'direct_state': 'restarted', 'maker': 'xiaomi'});
      final b = a.merge({'input': 'direct', 'inject_denied': false});
      expect(b.input, 'direct');
      expect(b.directState, 'restarted');
      expect(b.maker, 'xiaomi');
      expect(b.injectDenied, isFalse);
    });

    test('no hint while touch works, or for a PC', () {
      expect(inputHint(const PhoneAbout(input: 'direct'), 'Pixel'), isNull);
      expect(inputHint(const PhoneAbout(input: 'accessibility'), 'Pixel'), isNull);
      expect(inputHint(const PhoneAbout(), 'Office PC'), isNull);
    });

    test('control turned off says where to turn it on', () {
      expect(inputHint(const PhoneAbout(input: 'off'), 'Pixel'), contains('Let paired devices control this device'));
    });

    test('the reason direct access ended is named, not a generic "plug it in"', () {
      final restarted = inputHint(const PhoneAbout(input: 'none', directState: 'restarted'), 'Pixel')!;
      expect(restarted, contains('Pixel restarted'));
      expect(restarted, contains('this PC'));
      expect(inputHint(const PhoneAbout(input: 'none', directState: 'restarted'), 'Pixel', viewerIsPc: false),
          contains('your PC'));
      expect(inputHint(const PhoneAbout(input: 'none', directState: 'updated'), 'Pixel'), contains('updated'));
      expect(inputHint(const PhoneAbout(input: 'none', directState: 'never'), 'Pixel'), contains('USB debugging on'));
    });

    test('touch blocked by the phone names its maker’s developer setting', () {
      expect(inputHint(const PhoneAbout(input: 'none', injectDenied: true, maker: 'xiaomi'), 'Redmi Note'),
          contains('“USB debugging (Security settings)”'));
      expect(inputHint(const PhoneAbout(input: 'none', injectDenied: true, maker: 'realme'), 'realme 12'),
          contains('“Disable permission monitoring”'));
      expect(inputHint(const PhoneAbout(input: 'none', injectDenied: true, maker: 'google'), 'Pixel'),
          contains('Accessibility'));
    });

    test('a phone on this PC’s cable: being set up, or why it didn’t start', () {
      expect(inputHint(const PhoneAbout(input: 'none', directState: 'never'), 'Pixel', pluggedHere: true),
          contains('Setting up direct access'));
      expect(inputHint(const PhoneAbout(input: 'none'), 'Pixel', pluggedHere: true, setupProblem: 'failed'),
          contains('Unplug it and plug it in again'));
      expect(inputHint(const PhoneAbout(input: 'none'), 'Pixel', pluggedHere: true, setupProblem: 'old_app'),
          contains('Update Ecosystem'));
    });

    test('waiting for consent: what to tap, and how to stop the asking', () {
      expect(consentHint('waiting_consent', const PhoneAbout(), 'Pixel'), startsWith('Tap “Start now” on Pixel'));
      expect(consentHint('waiting_consent', const PhoneAbout(directState: 'restarted'), 'Pixel'),
          contains('Pixel restarted'));
      expect(consentHint('waiting_tap', const PhoneAbout(), 'Pixel'), contains('notification'));
      expect(consentHint('starting', const PhoneAbout(), 'Pixel'), isNull);
    });
  });

  test('sound and finding refusals read as sentences', () {
    expect(soundProblem('audio_needs_direct', 'Pixel'), contains('plug it into your PC'));
    expect(soundProblem('audio_no_permission', 'Pixel'), contains('Microphone permission'));
    expect(soundProblem('unknown_channel', 'Pixel'), contains('Update Ecosystem on Pixel'));
    expect(soundProblem('something_new', 'Pixel'), contains('something_new'));
    expect(findProblem('ERR find_disabled', 'Pixel'), contains('turned off on Pixel'));
    expect(findProblem('ERR unreachable timed out', 'Pixel'), contains('Still trying'));
    expect(findProblem('ERR camera_unavailable', 'Pixel'), contains('camera'));
  });

  test('finding is off until turned on, and the setting is kept', () {
    final s = NodeSettings(receiveDir: '/tmp');
    expect(s.allowFind, isFalse);
    s.apply({'allowFind': true});
    expect(s.toJson()['allowFind'], isTrue);
    final again = NodeSettings(receiveDir: '/tmp')..apply(s.toJson());
    expect(again.allowFind, isTrue);
    again.apply({'allowFind': 'yes'}); // not a bool: ignored
    expect(again.allowFind, isTrue);
  });

  test('the direct-access row a phone answers over adb', () {
    final row = parseContentRow('Row: 0 token=abcdef0123456789, apk=/data/app/x/base.apk, pkg=com.example.my_ecosystem, '
        'control=1, a11y=com.example.my_ecosystem/.InputService\n');
    expect(row['token'], 'abcdef0123456789');
    expect(row['apk'], '/data/app/x/base.apk');
    expect(row['control'], '1');
    expect(parseContentRow('No result found.\n'), isEmpty);
  });

  group('starting with Windows', () {
    test('reads a value out of reg query', () {
      const out = '\r\nHKEY_CURRENT_USER\\Software\\Microsoft\\Windows\\CurrentVersion\\Run\r\n'
          '    OneDrive    REG_SZ    "C:\\Users\\me\\OneDrive.exe" /background\r\n'
          '    Ecosystem    REG_SZ    "C:\\Program Files\\Ecosystem\\Ecosystem.exe" --minimized\r\n\r\n';
      expect(parseRegValue(out, 'ecosystem'), '"C:\\Program Files\\Ecosystem\\Ecosystem.exe" --minimized');
      expect(parseRegValue(out, 'Missing'), isNull);
    });

    test('an odd first byte means turned off in Task Manager', () {
      expect(startupApprovedOff('020000000000000000000000'), isFalse);
      expect(startupApprovedOff('030000000000000000000000'), isTrue);
      expect(startupApprovedOff('07000000A1B2C3D4E5F60000'), isTrue);
      expect(startupApprovedOff(null), isFalse);
    });

    test('finds the program a Run command starts', () {
      expect(exeOfCommand('"C:\\Program Files\\Ecosystem\\Ecosystem.exe" --minimized'),
          'C:\\Program Files\\Ecosystem\\Ecosystem.exe');
      expect(exeOfCommand('C:\\Tools\\Ecosystem.exe --minimized'), 'C:\\Tools\\Ecosystem.exe');
      expect(sameExe('C:/Tools/ECOSYSTEM.exe', 'c:\\tools\\Ecosystem.exe'), isTrue);
    });
  });
}
