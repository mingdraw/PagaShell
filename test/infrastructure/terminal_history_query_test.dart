import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/ssh/agent_ops.dart';
import 'package:pagashell/domain/terminal/terminal_history.dart';
import 'package:pagashell/infrastructure/ssh/terminal_history_query.dart';
import 'package:pagashell/infrastructure/terminal/local_terminal_history.dart';
import 'package:pagashell/infrastructure/terminal/shell_history.dart';

class _Exec implements SshExecSource, SshExecHandle {
  _Exec(this.output, {this.onCommand});

  final List<SshExecEvent> output;
  final void Function(String command)? onCommand;

  @override
  SshExecHandle startExec(String command, {required int timeoutSecs}) {
    onCommand?.call(command);
    return this;
  }

  @override
  Stream<SshExecEvent> get events => Stream.fromIterable(output);

  @override
  Future<void> cancel() async {}
}

void main() {
  test('SSH 历史忽略登录提示，保留命令文本并统计频次与去重', () async {
    final payload = base64.encode(utf8.encode('date\n git log\nls 项目\ndate\n'));
    final snapshot = await queryTerminalHistory(
      _Exec([
        const SshExecEvent(SshExecEventKind.stdout, data: '登录提示\nPAGA_'),
        SshExecEvent(
          SshExecEventKind.stdout,
          data: 'TERMINAL_HISTORY\x00bash\n${payload.substring(0, 6)}\n',
        ),
        SshExecEvent(SshExecEventKind.stdout, data: payload.substring(6)),
        const SshExecEvent(SshExecEventKind.exit, exitCode: 0),
      ]),
    );
    expect(snapshot.shell, 'bash');
    expect(snapshot.supported, isTrue);
    expect(snapshot.entries, const [
      TerminalHistoryEntry(command: 'date', count: 2),
      TerminalHistoryEntry(command: 'ls 项目', count: 1),
      TerminalHistoryEntry(command: ' git log', count: 1),
    ]);
  });

  test('SSH 历史脚本支持 ZDOTDIR、ash 与空 HISTFILE 回退', () async {
    String? sentCommand;
    final snapshot = await queryTerminalHistory(
      _Exec([
        const SshExecEvent(
          SshExecEventKind.stdout,
          data: 'PAGA_TERMINAL_HISTORY\x00ash\n',
        ),
        const SshExecEvent(SshExecEventKind.exit, exitCode: 0),
      ], onCommand: (cmd) => sentCommand = cmd),
    );
    expect(sentCommand, contains('ZDOTDIR'));
    expect(sentCommand, contains('bash|ash'));
    expect(sentCommand, contains('HISTFILE:-'));
    expect(snapshot.shell, 'ash');
    expect(snapshot.supported, isTrue);
    expect(snapshot.entries, isEmpty);

    final unsupported = await queryTerminalHistory(
      _Exec([
        const SshExecEvent(
          SshExecEventKind.stdout,
          data: 'PAGA_TERMINAL_HISTORY\x00\n',
        ),
        const SshExecEvent(SshExecEventKind.exit, exitCode: 0),
      ]),
    );
    expect(unsupported.supported, isFalse);
    expect(unsupported.shell, isNull);
    expect(unsupported.entries, isEmpty);
  });

  test('SSH 历史读取超时或输出不完整时不返回残缺指令', () async {
    const output = SshExecEvent(
      SshExecEventKind.stdout,
      data: 'PAGA_TERMINAL_HISTORY\x00bash\ncHdkCg==',
    );
    for (final events in [
      [output],
      [output, const SshExecEvent(SshExecEventKind.exit, timedOut: true)],
      [output, const SshExecEvent(SshExecEventKind.exit, truncated: true)],
    ]) {
      await expectLater(queryTerminalHistory(_Exec(events)), throwsStateError);
    }
  });

  test('Bash 与 Ash 历史保留多行边界、时间戳，过滤控制字符和越界时间戳', () {
    final bytes = utf8.encode(
      '#123\ndate\n#1700000001\nprintf "%s\\n" \\\n  "hello"\n'
      '#1700000002\nbad \x1b[201~\n#1700000003\nunfinished',
    );
    expect(parseShellHistoryEntries(bytes, ShellHistoryFormat.bash), [
      TerminalHistoryEntry(
        command: 'printf "%s\\n" \\\n  "hello"',
        executedAt: DateTime.fromMillisecondsSinceEpoch(
          1700000001 * 1000,
          isUtc: true,
        ),
        count: 1,
      ),
      const TerminalHistoryEntry(command: 'date', executedAt: null, count: 1),
    ]);
    expect(parseShellHistory(bytes, ShellHistoryFormat.ash), [
      'printf "%s\\n" \\\n  "hello"',
      'date',
    ]);
  });

  test('Zsh 历史解码扩展格式、时间戳、转义与旧版 Unicode 字节', () {
    final bytes = Uint8List.fromList([
      ...ascii.encode('\\: comment\n: 1700000000:0;echo '),
      0xe4,
      0xb8,
      0xad,
      0xe6,
      0x83,
      0xb6,
      0x83,
      0xa7,
      ...ascii.encode('\\\n  world\n: 1700000005:0;: comment\n'),
    ]);
    expect(parseShellHistoryEntries(bytes, ShellHistoryFormat.zsh), [
      TerminalHistoryEntry(
        command: ': comment',
        executedAt: DateTime.fromMillisecondsSinceEpoch(
          1700000005 * 1000,
          isUtc: true,
        ),
        count: 2,
      ),
      TerminalHistoryEntry(
        command: 'echo 中文\n  world',
        executedAt: DateTime.fromMillisecondsSinceEpoch(
          1700000000 * 1000,
          isUtc: true,
        ),
        count: 1,
      ),
    ]);
  });

  test('Fish 和 PSReadLine 历史还原多行记录与 Fish 时间戳', () {
    final fish = utf8.encode(
      '- cmd: printf \\\\n\n  when: 1700000000\n'
      '- cmd: begin\\n  pwd\\nend\n  paths:\n    - /tmp\n  when: 1700000001\n',
    );
    expect(parseShellHistoryEntries(fish, ShellHistoryFormat.fish), [
      TerminalHistoryEntry(
        command: 'begin\n  pwd\nend',
        executedAt: DateTime.fromMillisecondsSinceEpoch(
          1700000001 * 1000,
          isUtc: true,
        ),
      ),
      TerminalHistoryEntry(
        command: r'printf \n',
        executedAt: DateTime.fromMillisecondsSinceEpoch(
          1700000000 * 1000,
          isUtc: true,
        ),
      ),
    ]);
    final powershell = utf8.encode('Get-Date\r\nif (1) {`\r\n  pwd`\r\n}\r\n');
    expect(parseShellHistory(powershell, ShellHistoryFormat.powerShell), [
      'if (1) {\n  pwd\n}',
      'Get-Date',
    ]);
  });

  test('历史窗口截入多行命令时丢弃该命令，保留之后的完整记录', () {
    final rest = utf8.encode('\\\n  broken\\\n  command\n: 1700000000:0;pwd\n');
    final bytes = Uint8List(shellHistoryMaxBytes + 1)
      ..fillRange(0, shellHistoryMaxBytes + 1, 0x61)
      ..setAll(shellHistoryMaxBytes + 1 - rest.length, rest);
    expect(parseShellHistory(bytes, ShellHistoryFormat.zsh), ['pwd']);
  });

  test('本机历史读取支持 ZDOTDIR、空 HISTFILE 回退和不支持的 Shell 提示', () async {
    final tempDir = await Directory.systemTemp.createTemp('paga_hist_test_');
    addTearDown(() => tempDir.delete(recursive: true));
    final zdotDir = Directory('${tempDir.path}/zdot')..createSync();
    final zshHist = File('${zdotDir.path}/.zsh_history')
      ..writeAsStringSync(': 1700000010:0;git status\n');

    final snapshot = await readLocalTerminalHistory(
      isWindows: false,
      isMacOS: true,
      environment: {
        'HOME': tempDir.path,
        'SHELL': '/bin/zsh',
        'HISTFILE': '',
        'ZDOTDIR': zdotDir.path,
      },
    );
    expect(zshHist.existsSync(), isTrue);
    expect(snapshot.shell, 'zsh');
    expect(snapshot.supported, isTrue);
    expect(snapshot.entries.single.command, 'git status');

    final unsupported = await readLocalTerminalHistory(
      isWindows: false,
      isMacOS: false,
      environment: {'HOME': tempDir.path, 'SHELL': '/usr/bin/nushell'},
    );
    expect(unsupported.shell, 'nushell');
    expect(unsupported.supported, isFalse);
    expect(unsupported.entries, isEmpty);
  });
}
