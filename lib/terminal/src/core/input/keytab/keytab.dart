import 'package:pagashell/terminal/src/core/input/keys.dart';
import 'package:pagashell/terminal/src/core/input/keytab/keytab_default.dart';
import 'package:pagashell/terminal/src/core/input/keytab/keytab_parse.dart';
import 'package:pagashell/terminal/src/core/input/keytab/keytab_record.dart';
import 'package:pagashell/terminal/src/core/input/keytab/keytab_token.dart';

class Keytab({
  required final String? name,
  required final List<KeytabRecord> records,
}) {
  // 先完成词法检查，保持多行输入中词法错误的优先级。
  factory Keytab.parse(String source) =>
      (KeytabParser()..addTokens(tokenize(source).toList())).result;

  static final defaultKeytab = Keytab.parse(kDefaultKeytab);

  KeytabRecord? find(
    TerminalKey key, {
    bool ctrl = false,
    bool alt = false,
    bool shift = false,
    bool newLineMode = false,
    bool appCursorKeys = false,
    bool appKeyPad = false,
    bool keyPad = false,
    bool appScreen = false,
    bool macos = false,
  }) {
    bool matches(bool? expected, bool value) =>
        expected == null || expected == value;
    // records 可以原地编辑。按文件顺序取第一条匹配的规则，未指定即通配。
    for (final rule in records) {
      if (rule.key == key &&
          matches(rule.anyModifier, ctrl || alt || shift) &&
          matches(rule.ctrl, ctrl) &&
          matches(rule.shift, shift) &&
          matches(rule.alt, alt) &&
          matches(rule.newLine, newLineMode) &&
          matches(rule.appCursorKeys, appCursorKeys) &&
          matches(rule.appKeyPad, appKeyPad) &&
          matches(rule.keyPad, keyPad) &&
          matches(rule.appScreen, appScreen) &&
          matches(rule.macos, macos) &&
          rule.ansi != false) {
        return rule;
      }
    }
    return null;
  }

  @override
  String toString() {
    final buffer = StringBuffer()..writeln('keyboard "$name"');
    for (final record in records) {
      buffer.writeln(record);
    }
    return buffer.toString();
  }
}
