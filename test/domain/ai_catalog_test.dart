import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/application/ai/remote_code_schema.dart';
import 'package:pagashell/domain/ai/agent_skill.dart';
import 'package:pagashell/domain/ai/ai_catalog.dart';
import 'package:pagashell/domain/rdp/desktop_tool.dart';

void main() {
  test('两端的 read_skill 取自同一份有序目录，保留原有标识符', () {
    final ids = AgentSkill.builtIn.map((s) => s.id).toList();
    expect(ids, [
      'pagashell',
      'ssh',
      'linux_tuning',
      'database_ops',
      'service_install',
      'rdp',
    ]);
    final read = OpsTool.skill.spec;
    for (final mcp in [true, false]) {
      final fields =
          read.schema(mcp: mcp)['properties']! as Map<String, Object>;
      expect((fields['id']! as Map<String, Object>)['enum'], ids);
      expect(read.acceptsFields({'id': 'rdp'}, mcp: mcp), isTrue);
      expect(read.acceptsFields({'id': 'missing'}, mcp: mcp), isFalse);
    }
    expect(
      AgentSkill.named('rdp')!.instructions,
      contains(desktopInstructions),
    );
    expect(
      mcpInstructions(remoteCode: false, desktop: true),
      contains(desktopInstructions),
    );
    expect(
      mcpInstructions(remoteCode: false, desktop: false),
      isNot(contains(desktopInstructions)),
    );
    expect(OpsTool.forAgent.first, OpsTool.skill);
    expect(OpsTool.forMcp, isNot(contains(OpsTool.propose)));
    expect(OpsTool.forAgent, isNot(contains(OpsTool.send)));
    expect(OpsTool.forAgent, isNot(contains(OpsTool.rollback)));
  });

  test('命令、文件和终端保持各自调用方的参数约束', () {
    final exec = OpsTool.exec.spec;
    final args = {'command': 'uptime'};
    expect(exec.acceptsFields(args, mcp: true), isTrue);
    expect(exec.acceptsFields(args, mcp: false), isFalse);
    expect(
      exec.acceptsFields({...args, 'purpose': 'check'}, mcp: false),
      isTrue,
    );
    expect(exec.acceptsField('host_id', 'host'), isFalse);
    expect(exec.acceptsField('host_id', 'host', mcp: true), isTrue);
    expect(OpsTool.terminal.spec.acceptsField('wait_ms', 50), isTrue);
    expect(
      OpsTool.terminal.spec.acceptsField('wait_ms', 50, mcp: true),
      isFalse,
    );
    expect(OpsTool.edit.spec.acceptsField('expected_sha256', 'hash'), isFalse);
    expect(
      OpsTool.edit.spec.acceptsField('expected_sha256', 'hash', mcp: true),
      isTrue,
    );
  });

  test('运维目录隔离项目，MCP 只读隐藏写入并允许释放桌面', () {
    for (final readOnly in [true, false]) {
      for (final enabled in [true, false]) {
        final tools = operationDefinitions(
          readOnly: readOnly,
          remoteCode: enabled,
          desktop: enabled,
        );
        final byName = {for (final t in tools) t.name: t};
        expect(byName.length, tools.length);
        expect(byName.keys.any((n) => n.startsWith('project_')), isFalse);
        expect(byName['exec_ssh_command']!.annotations.readOnlyHint, readOnly);
        for (final id in [
          'edit_remote_file',
          'rollback_remote_file',
          'send_terminal_command',
        ]) {
          expect(byName.containsKey(id), !readOnly, reason: id);
        }
        for (final id in [
          'desktop_mouse',
          'desktop_keyboard',
          'desktop_type',
          'run_remote_bash',
          'replace_remote_code',
        ]) {
          expect(byName.containsKey(id), enabled && !readOnly, reason: id);
        }
        for (final id in [
          'desktop_status',
          'desktop_screenshot',
          'desktop_wait',
          'desktop_zoom',
          'desktop_release',
          'read_remote_code',
        ]) {
          expect(byName.containsKey(id), enabled, reason: id);
        }
        if (enabled) {
          expect(byName['desktop_release']!.annotations.readOnlyHint, isFalse);
        }
      }
    }
    expect(
      ProjectTool.values.where((t) => t.writes).map((t) => t.id),
      unorderedEquals([
        'project_apply',
        'project_rollback',
        'project_lsp',
        'project_task_start',
        'project_task_cancel',
      ]),
    );
  });

  test('Computer Use 共用执行参数，仅 Agent 申请跨页记录，MCP 不接受记录字段', () {
    Map<String, Object> execution(Map<String, Object> schema) => {
      ...schema,
      'required': (schema['required']! as List<String>)
          .where((k) => k != 'finding' && k != 'observe')
          .toList(),
      'properties': {
        for (final entry
            in (schema['properties']! as Map<String, Object>).entries)
          if (entry.key != 'finding')
            entry.key: Map.of(entry.value as Map<String, Object>)
              ..remove('description'),
      },
    };
    for (final tool in DesktopTool.values) {
      final agent = tool.declaration['parameters']! as Map<String, Object>;
      expect(tool.mcp.inputSchema, tool.schema());
      expect(execution(tool.schema()), execution(agent));
      expect(tool.schema()['required'], isNot(contains('observe')));
      expect(
        (agent['required']! as List<String>).contains('observe'),
        tool.input,
      );
      for (final mcp in [true, false]) {
        expect(tool.spec.acceptsField('observe', 'none', mcp: mcp), tool.input);
      }
      expect(tool.spec.acceptsField('finding', 'data', mcp: true), isFalse);
      final annotate = const {
        DesktopTool.mouse,
        DesktopTool.keyboard,
        DesktopTool.release,
      }.contains(tool);
      expect(
        tool.acceptsFinding,
        annotate || tool == DesktopTool.wait || tool == DesktopTool.zoom,
      );
      expect(
        (agent['required']! as List<String>).contains('finding'),
        annotate,
      );
      if (tool != DesktopTool.release) {
        expect(tool.mcp.description, tool.declaration['description']);
      }
      expect(
        tool.needsVision,
        tool != DesktopTool.status && tool != DesktopTool.release,
      );
      expect(
        tool.needsFrame,
        tool.input || tool == DesktopTool.wait || tool == DesktopTool.zoom,
      );
      expect(
        tool.input,
        const {
          DesktopTool.mouse,
          DesktopTool.keyboard,
          DesktopTool.type,
        }.contains(tool),
      );
      expect(desktopInstructions, contains(tool.id));
    }
    final mouse = DesktopTool.mouse.spec;
    expect(mouse.acceptsField('finding', 'a' * 161), false);
    expect(DesktopTool.release.spec.acceptsField('finding', 'a' * 1200), true);
    expect(DesktopTool.release.spec.acceptsField('finding', 'a' * 1201), false);
    expect(mouse.acceptsField('ticks', -8), isTrue);
    expect(mouse.acceptsField('ticks', -9), isFalse);
    expect(mouse.acceptsField('x', 1600), isFalse);
    expect(DesktopTool.type.spec.acceptsField('text', '😀' * 513), isFalse);
  });

  test('Agent 和 MCP 均检查远程代码参数互斥、嵌套字段及长度', () {
    for (final mcp in [true, false]) {
      final read = RemoteCodeTool.read;
      final batch = [
        {'path': '/x'},
      ];
      expect(read.accepts({'path': '/x'}, mcp: mcp), isTrue);
      expect(read.accepts({'files': batch}, mcp: mcp), isTrue);
      expect(read.accepts({'path': '/x', 'files': batch}, mcp: mcp), isFalse);
      expect(
        read.accepts({
          'files': [
            {'path': '/x', 'extra': true},
          ],
        }, mcp: mcp),
        isFalse,
      );
      expect(
        read.accepts({'files': List.filled(13, batch.first)}, mcp: mcp),
        isFalse,
      );
      final bash = RemoteCodeTool.bash;
      final args = {'purpose': 'check', 'cwd': '/x', 'command': 'test'};
      expect(bash.accepts(args, mcp: mcp), isTrue);
      expect(bash.accepts({...args, 'output_id': 'id'}, mcp: mcp), isFalse);
      expect(bash.accepts({...args, 'offset': 0}, mcp: mcp), isFalse);
      expect(
        bash.accepts({
          'purpose': 'check',
          'output_id': 'id',
          'offset': 0,
        }, mcp: mcp),
        isTrue,
      );
      expect(bash.accepts({'output_id': 'id'}, mcp: mcp), mcp);
    }
  });
}
