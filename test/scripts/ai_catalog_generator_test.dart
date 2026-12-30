import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../scripts/generate_ai_catalog.dart';

void main() {
  final source = Directory('shared/ai');

  Directory copyCatalog() {
    final root = Directory.systemTemp.createTempSync('pagashell-catalog-');
    addTearDown(() => root.deleteSync(recursive: true));
    for (final file in source.listSync(recursive: true).whereType<File>()) {
      final target = File.fromUri(
        root.uri.resolve(file.uri.path.substring(source.uri.path.length)),
      );
      target.parent.createSync(recursive: true);
      target.writeAsStringSync(
        file
            .readAsStringSync()
            .replaceAll('\r\n', '\n')
            .replaceAll('\n', '\r\n'),
      );
    }
    return root;
  }

  test('生成物与源目录完全同步，CRLF 不改变工具定义或 Markdown', () {
    final expected = generateCatalog(source);
    expect(generateCatalog(copyCatalog()), expected);
    for (final file in expected.entries) {
      expect(
        File(file.key).readAsStringSync().replaceAll('\r\n', '\n') ==
            file.value,
        isTrue,
        reason:
            'Regenerate ${file.key} with dart scripts/generate_ai_catalog.dart',
      );
    }
  });

  test('重复标识、错误的权限、引用及必填字段均不得生成', () {
    final root = copyCatalog();
    void invalid(String path, String from, String to) {
      final file = File.fromUri(root.uri.resolve(path));
      final original = file.readAsStringSync();
      expect(original, contains(from));
      file.writeAsStringSync(original.replaceFirst(from, to));
      expect(() => generateCatalog(root), throwsFormatException, reason: path);
      file.writeAsStringSync(original);
    }

    invalid('tools/ssh.yaml', 'agent: 1', 'agent: null');
    invalid('tools/ssh.yaml', 'mcp: 13', 'mcp: 14');
    invalid('tools/ssh.yaml', 'read_skill:', 'list_hosts:');
    invalid('tools/ssh.yaml', 'access: command', 'access: remoteRead');
    invalid('tools/ssh.yaml', 'access: write', 'access: command');
    invalid('tools/ssh.yaml', 'session_id: sshSession', 'session_id: missing');
    invalid('tools/ssh.yaml', 'required: [id]', 'required: [missing]');
    invalid('tools/desktop.yaml', 'access: write', 'access: remoteRead');
    invalid('tools/desktop.yaml', 'frame_id, x, y, action', 'x, y, action');
    invalid('tools/desktop.yaml', 'frame_id, keys, finding', 'keys, finding');
    invalid(
      'tools/desktop.yaml',
      'keys, finding, observe',
      'keys, finding, repeat',
    );
    invalid('tools/project.yaml', 'requires: [code]', 'requires: []');
    invalid('skills/rdp/SKILL.md', 'id: rdp', 'id: ssh');
    invalid('skills/rdp/SKILL.md', 'order: 6', 'order: 1');
    invalid('instructions.yaml', 'section: Computer Use', 'section: missing');
  });
}
