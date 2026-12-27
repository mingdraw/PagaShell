import 'package:pagashell/terminal/src/core/input/keytab/keytab.dart';
import 'package:pagashell/terminal/src/core/input/keytab/keytab_record.dart';
import 'package:pagashell/terminal/src/core/input/keytab/keytab_token.dart';
import 'package:pagashell/terminal/src/core/input/keytab/qt_keyname.dart';

class ParseError {}

class TokensReader(final List<KeytabToken> tokens) {
  var _pos = 0;

  bool get done => _pos >= tokens.length;

  KeytabToken? take() {
    final result = peek();
    _pos += 1;
    return result;
  }

  KeytabToken? peek() => done ? null : tokens[_pos];
}

class KeytabParser {
  String? _name;
  final _records = <KeytabRecord>[];

  Keytab get result => Keytab(name: _name, records: _records);

  void addTokens(List<KeytabToken> tokens) {
    final reader = TokensReader(tokens);
    while (!reader.done) {
      switch (reader.take()!.type) {
        case KeytabTokenType.keyboard:
          _name = _read(reader, .input);
        case KeytabTokenType.keyDefine:
          _records.add(_readRule(reader));
        default:
          throw ParseError();
      }
    }
  }

  static String _read(TokensReader reader, KeytabTokenType type) {
    final token = reader.take()!;
    if (token.type != type) throw ParseError();
    return token.value;
  }

  static KeytabRecord _readRule(TokensReader reader) {
    final name = _read(reader, .keyName);
    final key = qtKeynameMap[name] ?? (throw ParseError());
    final modes = <String, bool>{};
    while (reader.peek()!.type == KeytabTokenType.modeStatus) {
      final enabled = switch (reader.take()!.value) {
        '+' => true,
        '-' => false,
        _ => throw ParseError(),
      };
      final mode = _read(reader, .mode);
      if (!_knownModes.contains(mode)) throw ParseError();
      modes[mode] = enabled;
    }
    _read(reader, .colon);
    final token = reader.take()!;
    final action = switch (token.type) {
      KeytabTokenType.input => KeytabActionType.input,
      KeytabTokenType.shortcut => KeytabActionType.shortcut,
      _ => throw ParseError(),
    };
    return KeytabRecord(
      qtKeyName: name,
      key: key,
      action: KeytabAction(action, token.value),
      alt: modes['Alt'],
      ctrl: modes['Control'],
      shift: modes['Shift'],
      anyModifier: modes['AnyMod'],
      ansi: modes['Ansi'],
      appScreen: modes['AppScreen'],
      keyPad: modes['KeyPad'],
      appCursorKeys: modes['AppCuKeys'],
      appKeyPad: modes['AppKeyPad'],
      newLine: modes['NewLine'],
      macos: modes['Mac'],
    );
  }

  static const _knownModes = {
    'Alt',
    'Control',
    'Shift',
    'AnyMod',
    'Ansi',
    'AppScreen',
    'KeyPad',
    'AppCuKeys',
    'AppKeyPad',
    'NewLine',
    'Mac',
  };
}
