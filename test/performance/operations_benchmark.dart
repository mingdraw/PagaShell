// Opt-in parser comparison, using synthetic input and no SSH servers.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/ssh/network_ports.dart';
import 'package:pagashell/domain/ssh/process_manager.dart';
import 'package:pagashell/infrastructure/ssh/rust_operation_tables.dart';
import 'package:pagashell/src/rust/api/port_table.dart' as ports;
import 'package:pagashell/src/rust/api/processes.dart' as processes;
import 'package:pagashell/src/rust/frb_generated.dart';

Future<void> _measure(
  String label,
  Future<int> Function() action,
  int expected,
) async {
  final times = <int>[];
  for (var i = 0; i < 26; i++) {
    final timer = Stopwatch()..start();
    final length = await action();
    timer.stop();
    expect(length, expected);
    if (i >= 5) times.add(timer.elapsedMicroseconds);
  }
  times.sort();
  // ignore: avoid_print
  print(
    'BENCH $label samples=${times.length} check=$expected p50_us=${times[10]} p95_us=${times[19]}',
  );
}

void main() {
  test('process usage and dual-stack listening ports', () async {
    const lib = String.fromEnvironment('PAGASHELL_NATIVE_LIBRARY');
    await RustLib.init(externalLibrary: ExternalLibrary.open(lib));
    addTearDown(RustLib.dispose);
    final n = int.parse(Platform.environment['PAGASHELL_PERF_ROWS'] ?? '4096');
    String table(int offset) => [
      'PAGA_PROCESSES_V1',
      'TIME ${1000 + offset}',
      'MEMORY 34359738368',
      'PROCESSES',
      for (var i = 1; i <= n; i++)
        '$i user${i % 8} ${i % 37}.5 ${(7919 * i) % 100000} 00:00:${10 + offset * (i % 6)} Fri Nov  6 14:20:00 2026 /opt/Worker $i',
      'PAGA_PROCESSES_END',
    ].join('\n');
    final rawFirst = table(0);
    final rawNext = table(3);
    final rawPorts = [
      'PAGA_NETWORK_PORTS_V1',
      'ACCESS FULL',
      for (final family in ['SS4', 'SS6']) ...[
        family,
        for (var i = 1; i <= n; i++)
          'tcp LISTEN 0 128 *:${10000 + i} *:* users:(("test daemon",pid=$i,fd=4))',
      ],
      'END_PORTS',
    ].join('\n');
    final first = await processes.decodeProcesses(
      output: utf8.encode(rawFirst),
    );
    final next = utf8.encode(rawNext);
    final input = utf8.encode(rawPorts);
    await _measure('process_panel', () async {
      final current = RustProcessSnapshot(
        await processes.decodeProcesses(output: next, previous: first.table),
      );
      final rows = current.rows(order: ProcessSort.memory);
      expect(rows.first.cpuPercent, rows.first.process.pid % 6 * 100.0);
      return rows.length;
    }, n);
    await _measure('network_ports', () async {
      final result = rustNetworkPorts(
        await ports.decodeNetworkPorts(output: input),
      );
      expect(result.ports.first.addresses, hasLength(2));
      return result.ports.length;
    }, n);

    // A new view forces a cold page fetch without repeating the parser.
    final indexed = RustProcessSnapshot(first);
    final portSample = await ports.decodeNetworkPorts(output: input);
    final portRows = rustNetworkPorts(portSample).ports as IndexedNetworkPorts;
    final processMatches = [
      for (var i = 1; i <= n; i++)
        if ('$i'.startsWith('2')) i,
    ];
    final portMatches = [
      for (var i = 1; i <= n; i++)
        if ('${10000 + i}'.contains('12')) i,
    ];
    await _measure('process_first_page', () async {
      final rows = RustProcessSnapshot(first).rows(order: ProcessSort.memory);
      return rows.first.process.pid;
    }, indexed.rows(order: ProcessSort.memory).first.process.pid);
    await _measure('ports_first_page', () async {
      return rustNetworkPorts(portSample).ports.first.port;
    }, 10001);
    await _measure('process_search_first_page', () async {
      final rows = await indexed.search(ProcessSort.memory, 'worker 2');
      if (rows.isNotEmpty) {
        expect(rows.first.process.name, contains('Worker 2'));
      }
      return rows.length;
    }, processMatches.length);
    await _measure('ports_search_first_page', () async {
      final rows = await portRows.select(NetworkPortProtocol.tcp, '12');
      if (rows.isNotEmpty) {
        expect('${rows.first.port}', contains('12'));
      }
      return rows.length;
    }, portMatches.length);
    await _measure('process_all_pages', () async {
      final rows = RustProcessSnapshot(first).rows(order: ProcessSort.memory);
      return rows.fold<int>(0, (total, p) => total + p.process.pid);
    }, n * (n + 1) ~/ 2);
    await _measure('ports_all_pages', () async {
      final rows = rustNetworkPorts(portSample).ports;
      return rows.fold<int>(0, (total, p) => total + p.port - 10000);
    }, n * (n + 1) ~/ 2);
  });
}
