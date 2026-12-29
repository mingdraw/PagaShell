part of 'desktop_tools.dart';

/// Each gesture includes its releases in the same engine batch. The model
/// cannot leave a key/button held between calls or drive the local clipboard.
class DesktopInput._(
  final List<RdpInputEvent> events,
  final String? text,
  final String preview,
) {
  static DesktopInput _parse(
    DesktopTool tool,
    _Arguments args,
    _Snapshot frame,
    bool vnc,
  ) {
    switch (tool) {
      case DesktopTool.type:
        final text = args.string('text', trim: false);
        if (containsSensitiveOutput(text) ||
            DesktopTools._unsafeLabel.hasMatch(text)) {
          throw const _Denied('unsafe_text');
        }
        return DesktopInput._(const [], text, text);
      case DesktopTool.keyboard:
        return _keyboard(args.take('keys'), vnc);
      case DesktopTool.mouse:
        return _pointer(args, frame, vnc);
      default:
        throw const FormatException();
    }
  }

  static DesktopInput _pointer(_Arguments args, _Snapshot frame, bool vnc) {
    final action = args.string('action', maxLength: 16);
    final (x, y) = frame.point(args.integer('x'), args.integer('y'));
    final events = [RdpPointerInput(x, y, 0x0800)];
    var preview = '$action ($x, $y)';
    switch (action) {
      case 'move':
        break;
      case 'click':
      case 'double_click':
      case 'drag':
        final button = args.optional('button', 'left');
        final flags = switch (button) {
          'left' => 0x1000,
          'right' => 0x2000,
          'middle' => 0x4000,
          _ => throw const FormatException(),
        };
        preview += ' · $button';
        for (var i = 0; i < (action == 'double_click' ? 2 : 1); i++) {
          events.add(RdpPointerInput(x, y, flags | 0x8000));
          if (action == 'drag') {
            final (dx, dy) = frame.point(
              args.integer('end_x'),
              args.integer('end_y'),
            );
            preview += ' → ($dx, $dy)';
            for (var step = 1; step <= 8; step++) {
              events.add(
                RdpPointerInput(
                  x + ((dx - x) * step / 8).round(),
                  y + ((dy - y) * step / 8).round(),
                  0x0800,
                ),
              );
            }
            events.add(RdpPointerInput(dx, dy, flags));
          } else {
            events.add(RdpPointerInput(x, y, flags));
          }
        }
      case 'scroll':
        final horizontal = args.optional('horizontal', false);
        final ticks = args.integer('ticks');
        if (ticks == 0) throw const FormatException();
        preview += ' · ${horizontal ? "↔" : "↕"} $ticks';
        // Match the viewer's wheel direction and packet limits.
        final flags = (horizontal ? 0x0400 : 0x0200) | (ticks > 0 ? 0x0100 : 0);
        for (var remaining = ticks.abs() * 120; remaining > 0;) {
          final amount = min(remaining, vnc ? 960 : 255);
          events.add(RdpPointerInput(x, y, flags, wheel: amount));
          remaining -= amount;
        }
      default:
        throw const FormatException();
    }
    return DesktopInput._(events, null, preview);
  }

  // HID keyboard usage and the corresponding X11 keysym. The existing
  // keyboard layout maps the HID usage to the Windows extended scan code.
  static const _special = <String, (int, int)>{
    'ctrl': (224, 0xffe3),
    'shift': (225, 0xffe1),
    'alt': (226, 0xffe9),
    'meta': (227, 0xffeb),
    'enter': (40, 0xff0d),
    'esc': (41, 0xff1b),
    'backspace': (42, 0xff08),
    'tab': (43, 0xff09),
    'space': (44, 0x20),
    'capslock': (57, 0xffe5),
    'insert': (73, 0xff63),
    'home': (74, 0xff50),
    'pageup': (75, 0xff55),
    'delete': (76, 0xffff),
    'end': (77, 0xff57),
    'pagedown': (78, 0xff56),
    'right': (79, 0xff53),
    'left': (80, 0xff51),
    'down': (81, 0xff54),
    'up': (82, 0xff52),
    'menu': (101, 0xff67),
  };

  static (int, int) _codes(String key) {
    if (_special[key] case final pair?) return pair;
    if (key.length == 1) {
      final c = key.codeUnitAt(0);
      if (c >= 97 && c <= 122) return (4 + c - 97, c);
      if (c >= 48 && c <= 57) return (c == 48 ? 39 : 30 + c - 49, c);
      const symbols = "-=[]\\#;'`,./";
      final index = symbols.indexOf(key);
      if (index >= 0 && key != '#') return (45 + index, c);
    }
    if (RegExp(r'^f([1-9]|1[0-2])$').hasMatch(key)) {
      final n = int.parse(key.substring(1));
      return (57 + n, 0xffbd + n);
    }
    throw const FormatException();
  }

  static DesktopInput _keyboard(Object? raw, bool vnc) {
    if (raw is! List || raw.isEmpty || raw.length > 5) {
      throw const FormatException();
    }
    final names = <String>[];
    for (final value in raw) {
      if (value is! String || value.length > 16) throw const FormatException();
      final name = switch (value.trim().toLowerCase()) {
        'control' => 'ctrl',
        'option' => 'alt',
        'win' || 'super' || 'command' || 'cmd' => 'meta',
        'escape' => 'esc',
        'return' => 'enter',
        'del' => 'delete',
        'arrowleft' => 'left',
        'arrowright' => 'right',
        'arrowup' => 'up',
        'arrowdown' => 'down',
        final other => other,
      };
      if (names.contains(name) ||
          (names.length + 1 < raw.length &&
              !const {'ctrl', 'alt', 'shift', 'meta'}.contains(name))) {
        throw const FormatException();
      }
      names.add(name);
    }
    if ((names.last == 'v' &&
            (names.contains('ctrl') || names.contains('meta'))) ||
        (names.last == 'insert' && names.contains('shift')) ||
        (names.last == 'delete' &&
            names.contains('ctrl') &&
            names.contains('alt'))) {
      throw const _Denied('manual_input_required');
    }
    final pressed = <RdpKeyInput>[];
    for (final name in names) {
      final (hid, symbol) = _codes(name);
      if (vnc) {
        final uppercase =
            names.contains('shift') && symbol >= 97 && symbol <= 122;
        pressed.add(RdpKeyInput(uppercase ? symbol - 32 : symbol, down: true));
      } else {
        final code = rdpScanCode(PhysicalKeyboardKey(0x70000 | hid));
        if (code == null) throw const FormatException();
        pressed.add(RdpKeyInput(code & 255, extended: code > 255, down: true));
      }
    }
    return DesktopInput._(
      [
        ...pressed,
        for (final key in pressed.reversed)
          RdpKeyInput(key.scanCode, down: false, extended: key.extended),
      ],
      null,
      names.join(' + '),
    );
  }
}
