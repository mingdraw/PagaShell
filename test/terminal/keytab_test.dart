import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/terminal/core.dart';
import 'package:pagashell/terminal/src/core/input/keytab/keytab.dart';
import 'package:pagashell/terminal/src/core/input/keytab/keytab_parse.dart';
import 'package:pagashell/terminal/src/core/input/keytab/keytab_token.dart';
import 'package:pagashell/terminal/src/ui/input_map.dart';

void main() {
  test('键表保留首条匹配、重复条件覆盖与运行时编辑', () {
    final table = Keytab.parse(r'''
      keyboard "custom"
      key PgUp -Shift+Shift +AnyMod -Mac : "\E[*~" # note
      key PageUp -Ansi : "vt52"
      key PageUp : fallback
    ''');
    final rule = table.records.first;
    expect(table.name, 'custom');
    expect(rule.toString(), r'PgUp +Shift+AnyMod-Mac : "\E[*~"');
    expect(rule.action.unescapedValue(), '\x1b[*~');
    expect(table.find(.pageUp, shift: true), same(rule));
    expect(
      table.find(.pageUp, shift: true, macos: true),
      same(table.records.last),
    );
    expect(table.find(.pageUp), same(table.records.last));
    rule.shift = false;
    expect(table.find(.pageUp, alt: true), same(rule));
    table.records.removeLast();
    expect(table.find(.pageUp, shift: true), isNull);
  });

  test('保留词法错误优先级、宽松的结尾引号和不支持的键名', () {
    expect(
      () => Keytab.parse('key Unknown : a\nkey Tab'),
      throwsA(isA<TokenizeError>()),
    );
    expect(() => Keytab.parse('key Unknown : a'), throwsA(isA<ParseError>()));
    expect(() => Keytab.parse('key A+Unknown : a'), throwsA(isA<ParseError>()));
    expect(Keytab.parse('key A : "abc').find(.keyA)?.action.value, 'abc');
  });

  test('键段映射、零键与字符别名', () {
    for (final (keyboard, terminal) in <(LogicalKeyboardKey, TerminalKey)>[
      (.keyA, .keyA),
      (.keyZ, .keyZ),
      (.f12, .f12),
      (.f13, .f13),
      (.f24, .f24),
      (.digit0, .digit0),
      (.numpad0, .numpad0),
      (.numpad9, .numpad9),
      (.lang5, .lang5),
      (.gameButtonLeft1, .gameButtonLeft1),
      (.gameButtonZ, .gameButtonZ),
    ]) {
      expect(keyToTerminalKey(keyboard), terminal);
    }
    for (final key in LogicalKeyboardKey.knownLogicalKeys) {
      final label = key.keyLabel;
      if (label.length != 1 || keyToTerminalKey(key) == null) continue;
      expect(charToTerminalKey(label.toLowerCase()), keyToTerminalKey(key));
      expect(charToTerminalKey(label.toUpperCase()), keyToTerminalKey(key));
    }
    for (final input in ['', 'ab', '🤝', '中', 'K', '\u0000']) {
      expect(charToTerminalKey(input), isNull);
    }
  });
}
