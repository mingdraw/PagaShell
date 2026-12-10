import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/ssh/agent_ops.dart';
import 'package:pagashell/infrastructure/ssh/terminal_history_query.dart';
import 'package:pagashell/infrastructure/terminal/shell_history.dart';

class _Exec implements SshExecSource, SshExecHandle {
  _Exec(this.output);

  final List<SshExecEvent> output;

  @override
  SshExecHandle startExec(String command, {required int timeoutSecs}) => this;

  @override
  Stream<SshExecEvent> get events => Stream.fromIterable(output);

  @override
  Future<void> cancel() async {}
}

void main() {
  test('SSH 历史忽略登录提示，保留命令文本并按最近记录去重', () async {
    final payload = base64.encode(utf8.encode('date\n git log\nls 项目\ndate\n'));
    final history = await queryTerminalHistory(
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
    expect(history, ['date', 'ls 项目', ' git log']);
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

  test('Bash 历史保留多行边界，过滤控制字符和未写完的记录', () {
    final bytes = utf8.encode(
      'date\n#1700000001\nprintf "%s\\n" \\\n  "hello"\n'
      '#1700000002\nbad \x1b[201~\n#1700000003\nunfinished',
    );
    expect(parseShellHistory(bytes, ShellHistoryFormat.bash), [
      'printf "%s\\n" \\\n  "hello"',
      'date',
    ]);
  });

  test('Zsh 历史解码扩展格式、转义与旧版 Unicode 字节', () {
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
      ...ascii.encode('\\\n  world\n'),
    ]);
    expect(parseShellHistory(bytes, ShellHistoryFormat.zsh), [
      'echo 中文\n  world',
      ': comment',
    ]);
  });

  test('Fish 和 PSReadLine 历史还原多行记录', () {
    final fish = utf8.encode(
      '- cmd: printf \\\\n\n  when: 1700000000\n'
      '- cmd: begin\\n  pwd\\nend\n  when: 1700000001\n',
    );
    expect(parseShellHistory(fish, ShellHistoryFormat.fish), [
      'begin\n  pwd\nend',
      r'printf \n',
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
}
