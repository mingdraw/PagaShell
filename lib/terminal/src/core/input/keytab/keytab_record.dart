import 'package:pagashell/terminal/src/core/input/keys.dart';
import 'package:pagashell/terminal/src/core/input/keytab/keytab_escape.dart';

enum KeytabActionType { input, shortcut }

class KeytabAction(final KeytabActionType type, final String value) {
  String unescapedValue() =>
      type == KeytabActionType.input ? keytabUnescape(value) : value;

  @override
  String toString() => type == KeytabActionType.input ? '"$value"' : value;
}

class KeytabRecord {
  KeytabRecord({
    required this.qtKeyName,
    required this.key,
    required this.action,
    required this.alt,
    required this.ctrl,
    required this.shift,
    required this.anyModifier,
    required this.ansi,
    required this.appScreen,
    required this.keyPad,
    required this.appCursorKeys,
    required this.appKeyPad,
    required this.newLine,
    required this.macos,
  });

  String qtKeyName;
  TerminalKey key;
  KeytabAction action;

  bool? alt;
  bool? ctrl;
  bool? shift;
  bool? anyModifier;
  bool? ansi;
  bool? appScreen;
  bool? keyPad;
  bool? appCursorKeys;
  bool? appKeyPad;
  bool? newLine;
  bool? macos;

  @override
  String toString() {
    final buffer = StringBuffer('$qtKeyName ');
    void mode(String name, bool? enabled) {
      if (enabled != null) buffer.write('${enabled ? '+' : '-'}$name');
    }

    mode('Alt', alt);
    mode('Control', ctrl);
    mode('Shift', shift);
    mode('AnyMod', anyModifier);
    mode('Ansi', ansi);
    mode('AppScreen', appScreen);
    mode('KeyPad', keyPad);
    mode('AppCuKeys', appCursorKeys);
    mode('AppKeyPad', appKeyPad);
    mode('NewLine', newLine);
    mode('Mac', macos);
    return '$buffer : $action';
  }
}
