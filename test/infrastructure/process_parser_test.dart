import 'dart:convert';
import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show AnyhowException;
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/application/session/process_manager_controller.dart';
import 'package:pagashell/domain/ssh/process_manager.dart';
import 'package:pagashell/infrastructure/ssh/rust_operation_tables.dart';
import 'package:pagashell/src/rust/api/processes.dart' as native;

import '../support/native_operations.dart';
import '../support/process_fixture.dart';

Future<RustProcessSnapshot> parseProcesses(
  String text, [
  RustProcessSnapshot? previous,
]) async => RustProcessSnapshot(
  await native.decodeProcesses(
    output: utf8.encode(text),
    previous: previous?.sample.table,
  ),
);

Future<ProcessDetails> parseProcessDetails(
  String text,
  RemoteProcess expected,
) async => rustProcessDetails(
  await native.decodeProcessDetails(
    output: utf8.encode(text),
    pid: expected.pid,
    startedAt: expected.startedAt,
  ),
);

class _Samples implements ProcessManagerSource {
  _Samples(this.value);
  final ProcessSnapshot value;
  @override
  Future<ProcessSnapshot> readProcesses({ProcessSnapshot? previous}) async =>
      value;
  @override
  Future<ProcessDetails> readProcessDetails(RemoteProcess process) =>
      throw UnimplementedError();
  @override
  Future<void> terminateProcess(RemoteProcess process) =>
      throw UnimplementedError();
}

String _table(
  String rows, {
  String time = '1000.25',
  String memory = '1073741824',
}) =>
    '''
login banner
PAGA_PROCESSES_V1
TIME $time
MEMORY $memory
PROCESSES
$rows
PAGA_PROCESSES_END
''';

String _details({String path = '/usr/bin/worker'}) =>
    'PAGA_PROCESS_DETAILS_V1\n'
    '42 12 rocky 125.5 9.8 102400 2097152 S+ -5 1-02:03:04 3:02.57 '
    'Fri Nov 6 14:20:00 2026 worker\n'
    'PAGA_PROCESS_PATH\x00$path\x00\nPAGA_PROCESS_DETAILS_END\n';

void main() {
  nativeOperationTests('Rust 进程表桥接', () {
    if (const bool.fromEnvironment('PAGASHELL_LOCAL_PROCESSES_TEST') &&
        (Platform.isMacOS || Platform.isLinux)) {
      test('本机 ps 输出通过原生索引定位测试进程，详情与启动时间一致', () async {
        final table = RustProcessSnapshot(
          await native.decodeProcesses(
            output: await runLocalCollector('processes'),
          ),
        );
        final current = table.lookup(pid)!;
        expect(current.name, isNotEmpty);
        final details = await native.decodeProcessDetails(
          output: await runLocalCollector('process_details', [
            pid.toString(),
            current.startedAt,
          ]),
          pid: pid,
          startedAt: current.startedAt,
        );
        expect(details.process.pid, pid);
        expect(details.process.startedAt, current.startedAt);
        expect(details.process.name, current.name);
      });
    }

    test('单进程详情解析资源、父进程、状态和路径，路径不混入列表', () async {
      for (final path in [
        '/usr/bin/worker (deleted)',
        '/Applications/My App.app/Contents/MacOS/My\nApp\tFile',
      ]) {
        final details = await parseProcessDetails(
          _details(path: path),
          remoteProcess(),
        );
        expect(details.process.pid, 42);
        expect(details.process.name, 'worker');
        expect(details.process.cpuPercent, 125.5);
        expect(details.process.cpuSeconds, closeTo(182.57, .001));
        expect(details.process.memoryBytes, 104857600);
        expect(details.parentPid, 12);
        expect(details.state, 'S+');
        expect(details.nice, -5);
        expect(details.elapsed, '1-02:03:04');
        expect(details.memoryPercent, 9.8);
        expect(details.virtualMemoryBytes, 2147483648);
        expect(
          details.executablePath,
          path.replaceAll('\n', '�').replaceAll('\t', '�'),
        );
      }
    });

    test('单进程路径不可读仍展示详情，拒绝截断、非法数据及PID复用', () async {
      for (final path in ['', 'worker']) {
        expect(
          (await parseProcessDetails(
            _details(path: path),
            remoteProcess(),
          )).executablePath,
          isNull,
        );
      }
      for (final output in [
        '',
        _details().replaceAll('PAGA_PROCESS_DETAILS_END', ''),
        _details().replaceAll(
          '\x00\nPAGA_PROCESS_DETAILS_END',
          '\nPAGA_PROCESS_DETAILS_END',
        ),
        _details().replaceAll('125.5', 'NaN'),
        _details(path: '/usr/bin/worker\x00junk'),
      ]) {
        await expectLater(
          parseProcessDetails(output, remoteProcess()),
          throwsA(isA<AnyhowException>()),
        );
      }
      for (final expected in [
        remoteProcess(pid: 81),
        remoteProcess(startedAt: 'Fri Nov 6 14:21:00 2026'),
      ]) {
        await expectLater(
          parseProcessDetails(_details(), expected),
          throwsA(
            isA<AnyhowException>().having(
              (e) => e.message,
              'message',
              '进程已变化，请刷新后重试',
            ),
          ),
        );
      }
    });

    test('解析 Linux 的天数 CPU 时间、RSS 字节及带空格的名称', () async {
      final snapshot = await parseProcesses(
        _table('''
   42 rocky 125.5 102400 2-01:02:03 Fri Nov  6 14:20:00 2026 /usr/bin/CPU Worker
   81 root 0.0 0 00:00:00 Fri Nov  6 14:21:00 2026 [kernel]
'''),
      );
      expect(snapshot.sampledAtSeconds, 1000.25);
      expect(snapshot.memoryTotal, 1073741824);
      final first = snapshot.processes.first;
      expect(first.pid, 42);
      expect(first.name, '/usr/bin/CPU Worker');
      expect(first.user, 'rocky');
      expect(first.startedAt, 'Fri Nov 6 14:20:00 2026');
      expect(first.memoryBytes, 104857600);
      expect(first.cpuSeconds, 176523);
      expect(first.cpuPercent, 125.5);
    });

    test('解析 macOS 的小数 CPU 时间、长进程路径和百分比', () async {
      final snapshot = await parseProcesses(
        _table('''
42 user 12.3 2048 3:02.57 Fri Nov  6 14:20:00 2026 /Applications/My App.app/Contents/MacOS/My App
81 user 0.0 1024 10:01:02.10 Fri Nov  6 14:21:00 2026 launchd
'''),
      );
      expect(snapshot.processes.first.cpuSeconds, closeTo(182.57, .001));
      expect(snapshot.processes.last.cpuSeconds, closeTo(36062.1, .001));
      expect(snapshot.processes.first.name, endsWith('/My App'));
    });

    test('不完整的行和重复 PID 不阻断有效数据，拒绝截断和错误协议', () async {
      const row = '42 rocky 1.0 1024 0:01.00 Fri Nov 6 14:20:00 2026 worker';
      expect(
        (await parseProcesses(_table('broken\n$row\n$row'))).processes,
        hasLength(1),
      );
      expect((await parseProcesses(_table(''))).processes, isEmpty);
      for (final output in [
        '',
        _table(row).replaceAll('PAGA_PROCESSES_END', ''),
        _table('broken'),
        _table(row, time: 'NaN'),
        _table(row, memory: '0'),
      ]) {
        await expectLater(
          parseProcesses(output),
          throwsA(isA<AnyhowException>()),
        );
      }
      await expectLater(
        parseProcesses('PAGA_PROCESSES_V1\nUNSUPPORTED\nPAGA_PROCESSES_END\n'),
        throwsA(
          isA<AnyhowException>().having(
            (e) => e.message,
            'message',
            '进程管理仅支持 Linux 和 macOS',
          ),
        ),
      );
    });

    test('CPU 用相邻样本增量，多核可超过 100%，PID 复用及计数重置重新取基线', () async {
      final a = _table(
        '42 rocky 1 102400 0:10 Fri Nov 6 14:20:00 2026 worker',
        time: '1000',
      );
      final b = _table(
        '42 rocky 2 102400 0:16 Fri Nov 6 14:20:00 2026 worker',
        time: '1003',
      );
      final first = await parseProcesses(a);
      final next = await parseProcesses(b, first);
      final usage = next.rows().single;
      expect(usage.cpuPercent, 200);
      expect(usage.memoryPercent, closeTo(9.765625, .001));
      expect((await parseProcesses(b)).rows().single.cpuPercent, 2);
      final reused = await parseProcesses(
        _table(
          '42 rocky 3 102400 0:20 Fri Nov 6 14:22:00 2026 worker',
          time: '1006',
        ),
        next,
      );
      expect(reused.rows().single.cpuPercent, 3);
      expect((await parseProcesses(a, next)).rows().single.cpuPercent, 1);
    });

    test('面板按页显示排序和过滤结果，跳转 PID 直接查找，越界不可读', () async {
      final sample = await parseProcesses(
        _table(
          [
            for (var i = 1; i <= 513; i++)
              '$i User $i ${1000 - i} 0:10 Fri Nov 6 14:20:00 2026 worker $i',
          ].join('\n'),
        ),
      );
      final controller = ProcessManagerController(source: _Samples(sample));
      addTearDown(controller.onClose);
      controller.applySample(sample, null);
      expect(controller.processes, hasLength(513));
      expect(controller.visibleProcesses.last.process.pid, 513);
      controller.sort.value = ProcessSort.cpu;
      final ordered = controller.visibleProcesses;
      expect(identical(controller.visibleProcesses, ordered), isTrue);
      expect(ordered[64].process.pid, 449);
      expect(ordered[512].process.pid, 1);
      controller.query.value = 'WORKER 2';
      await controller.search.ready;
      final selected = controller.visibleProcesses;
      expect(selected, hasLength(111));
      expect(selected.first.process.pid, 299);
      expect(selected[64].process.pid, 235);
      expect(selected.last.process.pid, 2);
      expect(sample.lookup(500)?.name, 'worker 500');
      expect(sample.lookup(600), isNull);
      expect(() => sample.processes[513], throwsRangeError);
      expect(() => selected.clear(), throwsUnsupportedError);
    });
  });
}
