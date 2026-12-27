import 'package:pagashell/terminal/src/core/input/keys.dart';
import 'package:pagashell/terminal/src/core/input/keytab/keytab.dart';
import 'package:pagashell/terminal/src/core/input/keytab/keytab_record.dart';
import 'package:pagashell/terminal/src/core/platform.dart';
import 'package:pagashell/terminal/src/core/state.dart';

/// The key event received from the keyboard, along with the state of the
/// modifier keys and state of the terminal. Typically consumed by the
/// [TerminalInputHandler] to produce a escape sequence that can be recognized
/// by the terminal.
///
/// See also:
/// - [TerminalInputHandler]
class TerminalKeyboardEvent({
  required final TerminalKey key,
  required final bool shift,
  required final bool ctrl,
  required final bool alt,
  required final TerminalState state,
  required final bool altBuffer,
  required final TerminalTargetPlatform platform,
}) {
  TerminalKeyboardEvent copyWith({
    TerminalKey? key,
    bool? shift,
    bool? ctrl,
    bool? alt,
    TerminalState? state,
    bool? altBuffer,
    TerminalTargetPlatform? platform,
  }) {
    return TerminalKeyboardEvent(
      key: key ?? this.key,
      shift: shift ?? this.shift,
      ctrl: ctrl ?? this.ctrl,
      alt: alt ?? this.alt,
      state: state ?? this.state,
      altBuffer: altBuffer ?? this.altBuffer,
      platform: platform ?? this.platform,
    );
  }

  @override
  String toString() {
    return 'TerminalKeyboardEvent(key: $key, shift: $shift, ctrl: $ctrl, alt: $alt, state: $state, altBuffer: $altBuffer, platform: $platform)';
  }
}

/// TerminalInputHandler contains the logic for translating a [TerminalKeyboardEvent]
/// into escape sequences that can be recognized by the terminal.
abstract class TerminalInputHandler {
  /// Translates a [TerminalKeyboardEvent] into an escape sequence. If the event
  /// cannot be translated, null is returned.
  String? call(TerminalKeyboardEvent event);
}

/// A [TerminalInputHandler] that chains multiple handlers together. If any
/// handler returns a non-null value, it is returned. Otherwise, null is
/// returned.
class const CascadeInputHandler(final List<TerminalInputHandler> _handlers)
    implements TerminalInputHandler {
  @override
  String? call(TerminalKeyboardEvent event) {
    for (var handler in _handlers) {
      final result = handler(event);
      if (result != null) {
        return result;
      }
    }
    return null;
  }
}

/// The default input handler for the terminal. That is composed of a
/// [KeytabInputHandler], a [CtrlInputHandler], and a [AltInputHandler].
///
/// It's possible to override the default input handler behavior by chaining
/// another input handler before or after the default input handler using
/// [CascadeInputHandler].
///
/// See also:
///  * [CascadeInputHandler]
const defaultInputHandler = CascadeInputHandler([
  KeytabInputHandler(),
  CtrlInputHandler(),
  AltInputHandler(),
]);

/// A [TerminalInputHandler] that translates key events according to a keytab
/// file. If no keytab is provided, [Keytab.defaultKeytab] is used.
class const KeytabInputHandler([final Keytab? keytab])
    implements TerminalInputHandler {
  @override
  String? call(TerminalKeyboardEvent event) {
    final keytab = this.keytab ?? Keytab.defaultKeytab;

    final record = keytab.find(
      event.key,
      ctrl: event.ctrl,
      alt: event.alt,
      shift: event.shift,
      newLineMode: event.state.lineFeedMode,
      appCursorKeys: event.state.cursorKeysMode,
      appKeyPad: event.state.appKeypadMode,
      appScreen: event.altBuffer,
      macos: event.platform == TerminalTargetPlatform.macos,
    );

    if (record == null || record.action.type == KeytabActionType.shortcut) {
      return null;
    }

    return insertModifiers(event, record.action.unescapedValue());
  }

  String insertModifiers(TerminalKeyboardEvent event, String action) {
    // xterm 的修饰码从 1 开始，Shift、Alt、Ctrl 分别占一个位。
    final mask =
        (event.shift ? 1 : 0) | (event.alt ? 2 : 0) | (event.ctrl ? 4 : 0);
    return mask == 0 ? action : action.replaceAll('*', '${mask + 1}');
  }
}

/// A [TerminalInputHandler] that translates ctrl + key events into escape
/// sequences. For example, ctrl + a becomes ^A.
class CtrlInputHandler implements TerminalInputHandler {
  const CtrlInputHandler();

  @override
  String? call(TerminalKeyboardEvent event) {
    if (!event.ctrl || event.alt) return null;
    final key = event.key;
    if (event.shift) {
      return switch (key) {
        TerminalKey.digit2 => '\x00', // Ctrl+@
        TerminalKey.digit6 => '\x1e', // Ctrl+^
        TerminalKey.minus => '\x1f', // Ctrl+_
        _ => null,
      };
    }
    if (key.index >= TerminalKey.keyA.index &&
        key.index <= TerminalKey.keyZ.index) {
      return String.fromCharCode(key.index - TerminalKey.keyA.index + 1);
    }
    return switch (key) {
      TerminalKey.bracketLeft => '\x1b',
      TerminalKey.backslash => '\x1c',
      TerminalKey.bracketRight => '\x1d',
      TerminalKey.minus ||
      TerminalKey.numpadSubtract ||
      TerminalKey.slash => '\x1f',
      _ => null,
    };
  }
}

/// A [TerminalInputHandler] that translates alt + key events into escape
/// sequences. For example, alt + a becomes ^[a.
class AltInputHandler implements TerminalInputHandler {
  const AltInputHandler();

  @override
  String? call(TerminalKeyboardEvent event) {
    if (!event.alt ||
        event.ctrl ||
        event.platform == TerminalTargetPlatform.macos) {
      return null;
    }
    final key = event.key;
    if (key.index >= TerminalKey.keyA.index &&
        key.index <= TerminalKey.keyZ.index) {
      final base = event.shift ? 65 : 97;
      return String.fromCharCodes([
        0x1b,
        base + key.index - TerminalKey.keyA.index,
      ]);
    }
    if (event.shift) return null;
    if (key == TerminalKey.period) return '\x1b.';
    if (key == TerminalKey.digit0) return '\x1b0';
    if (key.index >= TerminalKey.digit1.index &&
        key.index <= TerminalKey.digit9.index) {
      return String.fromCharCodes([
        0x1b,
        0x31 + key.index - TerminalKey.digit1.index,
      ]);
    }
    return null;
  }
}
