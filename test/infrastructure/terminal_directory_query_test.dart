import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/ssh/agent_ops.dart';
import 'package:pagashell/infrastructure/ssh/terminal_directory_query.dart';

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
  const stdout = SshExecEventKind.stdout;
  const exit = SshExecEventKind.exit;
  const success = SshExecEvent(exit, exitCode: 0);

  test('读取分片返回的完整目录路径，保留中文及空格', () async {
    final directory = await queryTerminalDirectory(
      _Exec([
        const SshExecEvent(stdout, data: 'PAGA_TERMINAL_'),
        const SshExecEvent(stdout, data: 'CWD\x00/临时目录/'),
        const SshExecEvent(stdout, data: 'deploy logs \n'),
        success,
      ]),
    );
    expect(directory, '/临时目录/deploy logs ');
  });

  test('退出失败、输出不完整或路径不明确时不进行目录跳转', () async {
    const valid = SshExecEvent(stdout, data: 'PAGA_TERMINAL_CWD\x00/tmp\n');
    for (final events in [
      [valid],
      [valid, const SshExecEvent(exit, exitCode: 1)],
      [valid, const SshExecEvent(exit, exitCode: 0, truncated: true)],
      [const SshExecEvent(stdout, data: '/banner\n'), success],
      [
        const SshExecEvent(stdout, data: 'PAGA_TERMINAL_CWD\x00docs\n'),
        success,
      ],
      [
        const SshExecEvent(stdout, data: 'PAGA_TERMINAL_CWD\x00/tmp\n/var\n'),
        success,
      ],
    ]) {
      expect(await queryTerminalDirectory(_Exec(events)), isNull);
    }
  });
}
