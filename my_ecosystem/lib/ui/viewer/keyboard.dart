import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme.dart';

/// key name (see engine/win32.py VK map), down?
typedef KeyHandler = void Function(String key, bool down);

enum _Kind { normal, modifier, caps, page }

class _K {
  const _K(this.label, this.key, {this.shift, this.w = 1, this.kind = _Kind.normal, this.icon});
  final String label;
  final String key;
  final String? shift;
  final double w;
  final _Kind kind;
  final IconData? icon;
}

enum _Mod { off, latched, locked }

const _mainRows = <List<_K>>[
  [
    _K('Esc', 'esc'), _K('F1', 'f1'), _K('F2', 'f2'), _K('F3', 'f3'), _K('F4', 'f4'), _K('F5', 'f5'), //
    _K('F6', 'f6'), _K('F7', 'f7'), _K('F8', 'f8'), _K('F9', 'f9'), _K('F10', 'f10'), _K('F11', 'f11'),
    _K('F12', 'f12'), _K('PrtSc', 'printscreen'), _K('Del', 'delete'),
  ],
  [
    _K('`', '`', shift: '~'), _K('1', '1', shift: '!'), _K('2', '2', shift: '@'), _K('3', '3', shift: '#'),
    _K('4', '4', shift: r'$'), _K('5', '5', shift: '%'), _K('6', '6', shift: '^'), _K('7', '7', shift: '&'),
    _K('8', '8', shift: '*'), _K('9', '9', shift: '('), _K('0', '0', shift: ')'), _K('-', '-', shift: '_'),
    _K('=', '=', shift: '+'), _K('⌫', 'backspace', w: 2, icon: Icons.backspace_outlined),
  ],
  [
    _K('Tab', 'tab', w: 1.5), _K('q', 'q'), _K('w', 'w'), _K('e', 'e'), _K('r', 'r'), _K('t', 't'), _K('y', 'y'),
    _K('u', 'u'), _K('i', 'i'), _K('o', 'o'), _K('p', 'p'), _K('[', '[', shift: '{'), _K(']', ']', shift: '}'),
    _K(r'\', r'\', shift: '|', w: 1.5),
  ],
  [
    _K('Caps', 'capslock', w: 1.75, kind: _Kind.caps), _K('a', 'a'), _K('s', 's'), _K('d', 'd'), _K('f', 'f'),
    _K('g', 'g'), _K('h', 'h'), _K('j', 'j'), _K('k', 'k'), _K('l', 'l'), _K(';', ';', shift: ':'),
    _K("'", "'", shift: '"'), _K('Enter', 'enter', w: 2.25, icon: Icons.keyboard_return),
  ],
  [
    _K('Shift', 'shift', w: 2.25, kind: _Kind.modifier), _K('z', 'z'), _K('x', 'x'), _K('c', 'c'), _K('v', 'v'),
    _K('b', 'b'), _K('n', 'n'), _K('m', 'm'), _K(',', ',', shift: '<'), _K('.', '.', shift: '>'),
    _K('/', '/', shift: '?'), _K('↑', 'up', icon: Icons.keyboard_arrow_up),
    _K('Shift', 'rshift', w: 1.75, kind: _Kind.modifier),
  ],
  [
    _K('Ctrl', 'ctrl', w: 1.25, kind: _Kind.modifier), _K('Win', 'win', w: 1.25, kind: _Kind.modifier, icon: Icons.window),
    _K('Alt', 'alt', w: 1.25, kind: _Kind.modifier), _K('', 'space', w: 5.25), _K('Alt', 'ralt', kind: _Kind.modifier),
    _K('Fn', 'page', kind: _Kind.page), _K('←', 'left', icon: Icons.keyboard_arrow_left),
    _K('↓', 'down', icon: Icons.keyboard_arrow_down), _K('→', 'right', icon: Icons.keyboard_arrow_right),
    _K('Ctrl', 'rctrl', kind: _Kind.modifier),
  ],
];

const _navRows = <List<_K>>[
  [
    _K('Esc', 'esc'), _K('Ins', 'insert'), _K('Home', 'home'), _K('PgUp', 'pgup'), _K('Num', 'numlock'),
    _K('/', 'numdiv'), _K('*', 'nummul'), _K('−', 'numsub'),
  ],
  [
    _K('Tab', 'tab'), _K('Del', 'delete'), _K('End', 'end'), _K('PgDn', 'pgdn'), _K('7', 'num7'), _K('8', 'num8'),
    _K('9', 'num9'), _K('+', 'numadd'),
  ],
  [
    _K('Mute', 'volumemute', icon: Icons.volume_off), _K('Vol−', 'volumedown', icon: Icons.volume_down),
    _K('Vol+', 'volumeup', icon: Icons.volume_up), _K('Play', 'mediaplaypause', icon: Icons.play_arrow),
    _K('4', 'num4'), _K('5', 'num5'), _K('6', 'num6'), _K('⌫', 'backspace', icon: Icons.backspace_outlined),
  ],
  [
    _K('Prev', 'mediaprev', icon: Icons.skip_previous), _K('Next', 'medianext', icon: Icons.skip_next),
    _K('↑', 'up', icon: Icons.keyboard_arrow_up), _K('Pause', 'pause'), _K('1', 'num1'), _K('2', 'num2'),
    _K('3', 'num3'), _K('Enter', 'numenter', icon: Icons.keyboard_return),
  ],
  [
    _K('ABC', 'page', kind: _Kind.page), _K('←', 'left', icon: Icons.keyboard_arrow_left),
    _K('↓', 'down', icon: Icons.keyboard_arrow_down), _K('→', 'right', icon: Icons.keyboard_arrow_right),
    _K('0', 'num0', w: 2), _K('.', 'numdec'), _K('Menu', 'menu', icon: Icons.menu),
  ],
];

/// A full PC keyboard. Every key sends a real key-down on press and key-up on
/// release, so holding keys, shortcuts and games work like on a physical
/// keyboard. Shift / Ctrl / Alt / Win can be held, tapped (applies to the next
/// key) or double-tapped (locks).
class PcKeyboard extends StatefulWidget {
  const PcKeyboard({super.key, required this.onKey, this.haptics = true, this.height = 260});

  final KeyHandler onKey;
  final bool haptics;
  final double height;

  @override
  State<PcKeyboard> createState() => _PcKeyboardState();
}

class _PcKeyboardState extends State<PcKeyboard> {
  final Map<String, _Mod> _mods = {};
  final Map<String, bool> _usedWhileHeld = {};
  final Set<String> _held = {}; // modifiers physically held right now
  final Map<int, String> _pointerKey = {};
  final Set<String> _pressed = {};
  final Map<String, Timer> _repeat = {};
  bool _caps = false;
  bool _nav = false;

  bool get _shift => (_mods['shift'] ?? _Mod.off) != _Mod.off || (_mods['rshift'] ?? _Mod.off) != _Mod.off;

  @override
  void dispose() {
    for (final t in _repeat.values) {
      t.cancel();
    }
    // never leave anything stuck down on the PC
    for (final k in _pressed) {
      widget.onKey(k, false);
    }
    for (final e in _mods.entries) {
      if (e.value != _Mod.off) widget.onKey(e.key, false);
    }
    super.dispose();
  }

  void _down(int pointer, _K k) {
    if (widget.haptics) HapticFeedback.selectionClick();
    switch (k.kind) {
      case _Kind.page:
        setState(() => _nav = !_nav);
        return;
      case _Kind.modifier:
        final st = _mods[k.key] ?? _Mod.off;
        _pointerKey[pointer] = k.key;
        _held.add(k.key);
        _usedWhileHeld[k.key] = false;
        if (st == _Mod.off) {
          widget.onKey(k.key, true);
          setState(() => _mods[k.key] = _Mod.latched);
        }
        return;
      case _Kind.caps:
      case _Kind.normal:
        _pointerKey[pointer] = k.key;
        _pressed.add(k.key);
        for (final m in _held) {
          _usedWhileHeld[m] = true;
        }
        widget.onKey(k.key, true);
        if (k.kind == _Kind.caps) setState(() => _caps = !_caps);
        _repeat[k.key]?.cancel();
        if (k.kind == _Kind.normal) {
          _repeat[k.key] = Timer(const Duration(milliseconds: 450), () {
            _repeat[k.key] = Timer.periodic(const Duration(milliseconds: 40), (_) => widget.onKey(k.key, true));
          });
        }
        setState(() {});
    }
  }

  void _up(int pointer, _K k) {
    final key = _pointerKey.remove(pointer) ?? k.key;
    if (k.kind == _Kind.page) return;
    if (k.kind == _Kind.modifier) {
      _held.remove(key);
      final st = _mods[key] ?? _Mod.off;
      if (_usedWhileHeld[key] == true) {
        // used as a held modifier (e.g. Ctrl held + C): release now
        widget.onKey(key, false);
        setState(() => _mods[key] = _Mod.off);
      } else if (st == _Mod.latched && _wasLatchedBefore.remove(key)) {
        setState(() => _mods[key] = _Mod.locked);
      } else if (st == _Mod.locked) {
        widget.onKey(key, false);
        setState(() => _mods[key] = _Mod.off);
      } else {
        _wasLatchedBefore.add(key); // a second tap will lock it
      }
      return;
    }
    _repeat.remove(key)?.cancel();
    _pressed.remove(key);
    widget.onKey(key, false);
    // one-shot (latched, not held, not locked) modifiers apply to one key only
    final release = _mods.entries.where((e) => e.value == _Mod.latched && !_held.contains(e.key)).map((e) => e.key).toList();
    for (final m in release) {
      widget.onKey(m, false);
      _mods[m] = _Mod.off;
      _wasLatchedBefore.remove(m);
    }
    setState(() {});
  }

  final Set<String> _wasLatchedBefore = {};

  String _label(_K k) {
    if (k.shift != null) return _shift ? k.shift! : k.label;
    if (k.label.length == 1 && RegExp('[a-z]').hasMatch(k.label)) {
      return (_shift != _caps) ? k.label.toUpperCase() : k.label;
    }
    return k.label;
  }

  @override
  Widget build(BuildContext context) {
    final rows = _nav ? _navRows : _mainRows;
    return Container(
      height: widget.height,
      decoration: const BoxDecoration(
        color: AppColors.surface,
        border: Border(top: BorderSide(color: AppColors.border)),
      ),
      padding: const EdgeInsets.fromLTRB(3, 4, 3, 4),
      child: Column(
        children: [
          for (var r = 0; r < rows.length; r++)
            Expanded(
              flex: (!_nav && r == 0) ? 8 : 10,
              child: Row(
                children: [for (final k in rows[r]) _key(k, small: !_nav && r == 0)],
              ),
            ),
        ],
      ),
    );
  }

  Widget _key(_K k, {bool small = false}) {
    final mod = _mods[k.key] ?? _Mod.off;
    final pressed = _pressed.contains(k.key) || mod != _Mod.off || (k.kind == _Kind.caps && _caps);
    final Color bg;
    if (mod == _Mod.locked) {
      bg = AppColors.accent;
    } else if (pressed) {
      bg = const Color(0xFF4F46E5);
    } else if (k.kind != _Kind.normal || k.label.length > 1 || k.icon != null) {
      bg = AppColors.field;
    } else {
      bg = const Color(0xFF2A3040);
    }
    final label = _label(k);
    return Expanded(
      flex: (k.w * 100).round(),
      child: Padding(
        padding: const EdgeInsets.all(2),
        child: Listener(
          onPointerDown: (e) => _down(e.pointer, k),
          onPointerUp: (e) => _up(e.pointer, k),
          onPointerCancel: (e) => _up(e.pointer, k),
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 60),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: BorderRadius.circular(6),
              boxShadow: pressed ? null : const [BoxShadow(color: Color(0x66000000), offset: Offset(0, 1.5))],
            ),
            alignment: Alignment.center,
            child: k.icon != null && (k.label.length > 1 || k.label.isEmpty || k.icon == Icons.window)
                ? Icon(k.icon, size: small ? 14 : 18, color: Colors.white)
                : FittedBox(
                    fit: BoxFit.scaleDown,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 3),
                      child: Text(
                        label,
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: small ? 11 : (label.length > 2 ? 12.5 : 16),
                          fontWeight: label.length == 1 ? FontWeight.w500 : FontWeight.w400,
                        ),
                      ),
                    ),
                  ),
          ),
        ),
      ),
    );
  }
}
