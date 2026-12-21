// Opt-in status comparison with synthetic storage topology and counters.
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/infrastructure/ssh/rust_server_status.dart';
import 'package:pagashell/src/rust/api/server_status.dart' as native;

import '../support/native_operations.dart';

String _sample(int n, int t) => [
  'PAGASHELL_STATUS_OS',
  'Linux',
  'PAGASHELL_STATUS_ARCHITECTURE',
  'x86_64',
  'PAGASHELL_STATUS_UPTIME',
  '${1000 + t} 1000',
  'PAGASHELL_STATUS_LOAD',
  '0.50 0.75 1.25 1/100 1000',
  'PAGASHELL_STATUS_CPU',
  'cpu ${100 + 100 * t} 0 0 ${700 + 100 * t} 0 0 0 0',
  for (var i = 0; i < n; i++)
    'cpu$i ${100 + 100 * t} 0 0 ${700 + 100 * t} 0 0 0 0',
  'PAGASHELL_STATUS_MEMORY',
  'MemTotal: 8388608 kB',
  'MemAvailable: 4194304 kB',
  'PAGASHELL_STATUS_NETWORK',
  for (var i = 0; i < 4; i++)
    'eth$i: ${1024 + t * 2048} 1 0 0 0 0 0 0 2048 1 0 0 0 0 0 0',
  'PAGASHELL_STATUS_DISKS',
  for (var i = 0; i < 4; i++)
    'nvme${i}n1 10 0 ${100 + t} 5 20 0 200 10 0 15 15 0 0 0 0 0 0',
  'PAGASHELL_STATUS_LINUX_STORAGE',
  '{"blockdevices":[',
  [
    for (var i = 0; i < n; i++)
      '{"name":"/dev/d$i","type":"disk","size":1073741824,"children":[{"name":"/dev/d${i}p1","type":"part","uuid":"u$i"}]}',
  ].join(','),
  ']}',
  'PAGASHELL_STATUS_FILESYSTEMS',
  for (var i = 0; i < n; i++) '/dev/d${i}p1 1048576 524288 524288 50% /data/$i',
  'PAGASHELL_STATUS_END',
].join('\n');

Future<void> _measure(String label, int n, Future<int> Function() read) async {
  final timings = <int>[];
  for (var i = 0; i < 36; i++) {
    final sw = Stopwatch()..start();
    final size = await read();
    sw.stop();
    expect(size, n);
    if (i >= 5) timings.add(sw.elapsedMicroseconds);
  }
  timings.sort();
  // ignore: avoid_print
  print('BENCH status_$label n=$n p50_us=${timings[15]} p95_us=${timings[29]}');
}

void main() => nativeOperationTests('Rust 服务状态', _benchmarks);
void _benchmarks() {
  test('native server status with CPU, network and storage', () async {
    for (final n in [16, 512]) {
      final previous = await parseServerStatus(_sample(n, 0));
      final current = utf8.encode(_sample(n, 3));
      await _measure('first', n, () async {
        final status = RustServerStatus.fromNative(
          await native.decodeServerStatus(output: current),
          null,
        );
        expect(status.cpuFraction, isNull);
        return status.storage.length;
      });
      await _measure('refresh', n, () async {
        final status = RustServerStatus.fromNative(
          await native.decodeServerStatus(
            output: current,
            previous: previous.baseline,
          ),
          previous,
        );
        expect(status.cpuFraction, .5);
        expect(status.network['eth0']!.readPerSecond, 2048);
        expect(status.disks['nvme0n1']!.readPerSecond, 512);
        expect(status.storage, same(previous.storage));
        return status.storage.length;
      });
    }
  });
}
