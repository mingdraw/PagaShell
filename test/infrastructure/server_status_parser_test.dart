import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show AnyhowException;
import 'package:flutter_test/flutter_test.dart';

import '../support/native_operations.dart';
import '../support/server_status_fixture.dart';

void main() => nativeOperationTests('Rust 服务状态', _tests);

void _tests() {
  test('macOS 使用第二次 CPU 采样，解析页内存、网卡和物理磁盘', () async {
    final sample = await parseServerStatus(macStatusOutput);
    expect(sample.system, 'macOS');
    expect(sample.systemLabel, 'macOS 15.0.1');
    expect(sample.architecture, 'arm64');
    expect(sample.loadAverage, [1.25, 2.5, 3.75]);
    expect(sample.swapTotal, 512 * 1024 * 1024);
    expect(sample.swapUsed, 128 * 1024 * 1024);
    expect(sample.cpuFraction, closeTo(.3, .0001));
    expect(sample.cpuCores.keys, [0, 1]);
    expect(sample.cpuCores.values, everyElement(isNull));
    expect(sample.memoryFraction, .75);
    expect(sample.network.keys, ['en0', 'utun0']);
    expect(sample.network['en0']!.readPerSecond, isNull);
    expect(sample.network['utun0']!.writePerSecond, isNull);
    expect(sample.disks.keys, ['disk0', 'disk4']);
    final next = await parseServerStatus(
      macStatusOutput
          .replaceFirst('\n1000\n', '\n1002\n')
          .replaceFirst('0 4096 20', '0 8192 20')
          .replaceFirst('0 512 0', '0 1024 0')
          .replaceFirst('"Bytes (Read)"=8192', '"Bytes (Read)"=12288')
          .replaceFirst('"Bytes (Write)"=512', '"Bytes (Write)"=768'),
      previous: sample,
    );
    expect(next.network['en0']!.readPerSecond, 2048);
    expect(next.network['utun0']!.writePerSecond, 256);
    expect(next.disks['disk0']!.readPerSecond, 2048);
    expect(next.disks['disk4']!.writePerSecond, 128);
    expect(next.storage, same(sample.storage));
    expect(next.filesystems, same(sample.filesystems));
    expect(sample.filesystems.single.mount, '/');
    expect(sample.filesystems.single.name, 'Macintosh HD');
  });

  test('macOS 保留含空格及中文的磁盘名，名称缺失不影响容量解析', () async {
    final renamed = await parseServerStatus(
      macStatusOutput.replaceFirst('Macintosh HD', '开发磁盘 SSD'),
    );
    expect(renamed.filesystems.single.name, '开发磁盘 SSD');
    final unnamed = await parseServerStatus(
      macStatusOutput.replaceFirst('"Name":"Macintosh HD",', ''),
    );
    expect(unnamed.filesystems.single.name, isNull);
    expect(unnamed.filesystems.single.fraction, .5);
  });

  test('macOS 按物理盘汇总共享空间，展开时保留各卷挂载路径', () async {
    final sample = await parseServerStatus(
      macStatusOutput
          .replaceFirst('"CapacityFree":536870912', '"CapacityFree":268435456')
          .replaceFirst(
            '/dev/disk3s1s1 1048576 524288 524288 50% /',
            '/dev/disk3s6 1048576 4 262144 1% /System/Volumes/VM\n'
                '/dev/disk3s1s1 1048576 65536 262144 20% /\n'
                '/dev/disk3s2 1048576 458752 262144 64% /System/Volumes/Data\n'
                '/dev/disk4s1 2097152 1048576 1048576 50% /Volumes/External',
          ),
    );
    final disk = sample.storage.first;
    expect(disk.devices, ['disk0']);
    expect(disk.total, 1048576 * 1024);
    expect(disk.used, 786432 * 1024);
    expect(disk.available, 262144 * 1024);
    expect(disk.fraction, .75);
    expect(disk.filesystems.map((fs) => fs.mount), [
      '/',
      '/System/Volumes/Data',
    ]);
    expect(sample.filesystems.map((fs) => fs.mount), [
      '/',
      '/System/Volumes/Data',
      '/Volumes/External',
    ]);
    expect(sample.storage.last.name, 'Backup');
    expect(sample.storage.last.fraction, .5);
  });

  test('macOS 系统磁盘数据缺失时不拿辅助卷代替', () async {
    final sample = await parseServerStatus(
      macStatusOutput.replaceFirst(
        '/dev/disk3s1s1 1048576 524288 524288 50% /',
        '/dev/disk3s6 1048576 4 262144 1% /System/Volumes/VM',
      ),
    );
    expect(sample.filesystems, isEmpty);
  });

  const localStatus = bool.fromEnvironment('PAGASHELL_LOCAL_STATUS_TEST');
  test('真实 macOS 脚本样本可解析全部指标', () async {
    final previous = await decodeStatusSample(
      await runLocalCollector('server_status'),
    );
    // macOS 采集脚本按整秒计算 uptime，确保两次计数对应不同的时间。
    await Future<void>.delayed(const Duration(seconds: 2));
    final sample = await decodeStatusSample(
      await runLocalCollector('server_status'),
      previous: previous,
    );
    expect(sample.system, 'macOS');
    expect(sample.memoryTotal, greaterThan(0));
    expect(sample.network, isNotEmpty);
    expect(sample.disks, isNotEmpty);
    expect(sample.filesystems.any((fs) => fs.mount == '/'), isTrue);
    expect(sample.architecture, isNotEmpty);
    expect(sample.loadAverage, hasLength(3));
    expect(sample.swapTotal, isNotNull);
    expect(sample.storage, isNotEmpty);
    expect(sample.storage.first.name, isNotEmpty);
    expect(sample.storage.first.total, greaterThan(0));
    expect(sample.cpuCores, isNotEmpty);
    expect(sample.uptimeSeconds, greaterThan(previous.uptimeSeconds));
    expect(sample.cpuFraction, inInclusiveRange(0, 1));
    final cores = sample.cpuCores.values.whereType<double>();
    expect(cores, isNotEmpty);
    expect(cores, everyElement(inInclusiveRange(0, 1)));
  }, skip: !localStatus || !Platform.isMacOS);

  test('Linux 采样解析内存、挂载点、网卡和整盘扇区，CPU 不重复计算 guest', () async {
    final sample = await parseServerStatus(linuxStatusOutput);
    expect(sample.systemLabel, 'Ubuntu 24.04');
    expect(sample.architecture, 'x86_64');
    expect(sample.loadAverage, [.5, .75, 1.25]);
    expect(sample.swapTotal, 512 * 1024 * 1024);
    expect(sample.swapUsed, 128 * 1024 * 1024);
    expect(sample.swapFraction, .25);
    expect(sample.storage.map((disk) => disk.id), ['sda', 'sdb']);
    expect(sample.uptimeSeconds, 1000.5);
    expect(sample.cpuCores.keys, [0, 1]);
    expect(sample.cpuCores.values, everyElement(isNull));
    expect(sample.memoryTotal, 1024 * 1024 * 1024);
    expect(sample.memoryFraction, .75);
    expect(sample.network.keys, ['eth0']);
    expect(sample.network['eth0']!.readPerSecond, isNull);
    expect(sample.network['eth0']!.writePerSecond, isNull);
    expect(sample.disks['nvme0n1']!.readPerSecond, isNull);
    expect(sample.disks['nvme0n1']!.writePerSecond, isNull);
    expect(sample.filesystems.last.mount, '/data with spaces');
    expect(sample.filesystems.first.device, '/dev/sda1');
    expect(sample.filesystems.first.fraction, closeTo(1 / 1.9, .0001));
  });

  test('系统版本缺失时保留系统名，并兼容发行版引号与转义', () async {
    expect(
      (await parseServerStatus(
        linuxStatusOutput.replaceFirst(
          'NAME="Ubuntu"\nVERSION_ID="24.04"\nPRETTY_NAME="Ubuntu 24.04 LTS"\n',
          '',
        ),
      )).systemLabel,
      'Linux',
    );
    expect(
      (await parseServerStatus(macStatusOutput.replaceFirst('15.0.1\n', '')))
          .systemLabel,
      'macOS',
    );
    expect(
      (await parseServerStatus(
        linuxStatusOutput.replaceFirst(
          'NAME="Ubuntu"',
          "NAME='Debian GNU/Linux'",
        ),
      )).systemLabel,
      'Debian GNU/Linux 24.04',
    );
    expect(
      (await parseServerStatus(
        linuxStatusOutput.replaceFirst(
          'NAME="Ubuntu"\nVERSION_ID="24.04"\n',
          '',
        ),
      )).systemLabel,
      'Ubuntu 24.04 LTS',
    );
    expect(
      (await parseServerStatus(
        linuxStatusOutput.replaceFirst(
          'NAME="Ubuntu"',
          r'NAME="Test \"Linux\""',
        ),
      )).systemLabel,
      'Test "Linux" 24.04',
    );
  });

  test('macOS 核心使用相邻计数计算占用，保持 top 汇总占用独立', () async {
    final first = await parseServerStatus(macStatusOutput);
    final status = await parseServerStatus(
      macStatusOutput
          .replaceFirst('cpu0 1000 800', 'cpu0 1100 820')
          .replaceFirst('cpu1 1200 900', 'cpu1 1300 970')
          .replaceFirst('\n1000\n', '\n1003\n'),
      previous: first,
    );
    expect(status.cpuCores[0], .8);
    expect(status.cpuCores[1], .3);
    expect(status.cpuFraction, closeTo(.3, .0001));
  });

  test('分频 macOS 样本使用独立的内存容量和 Mach CPU 计数', () async {
    final raw = macStatusOutput
        .replaceFirst(
          RegExp(
            r'PAGASHELL_STATUS_MAC_CPU\n[\s\S]*?(?=PAGASHELL_STATUS_MAC_CPU_CORES)',
          ),
          '',
        )
        .replaceFirst(
          'PAGASHELL_STATUS_MAC_MEMORY\n1073741824\n',
          'PAGASHELL_STATUS_MAC_MEMORY_TOTAL\n1073741824\nPAGASHELL_STATUS_MAC_MEMORY\n',
        );
    final first = await parseServerStatus(raw);
    final second = await parseServerStatus(
      raw
          .replaceFirst('cpu0 1000 800', 'cpu0 1100 820')
          .replaceFirst('cpu1 1200 900', 'cpu1 1300 970')
          .replaceFirst('\n1000\n', '\n1003\n'),
      previous: first,
    );
    expect(first.memoryTotal, 1073741824);
    expect(first.cpuFraction, isNull);
    expect(second.cpuFraction, closeTo(.55, .0001));
  });

  test('缺失或异常核心数据不影响汇总和其它指标', () async {
    final legacy = await parseServerStatus(
      linuxStatusOutput.replaceAll(RegExp(r'cpu\d+ [^\n]*\n'), ''),
    );
    expect(legacy.cpuCores, isEmpty);
    expect(legacy.cpuFraction, isNull);
    final linux = await parseServerStatus(
      linuxStatusOutput.replaceFirst(
        'PAGASHELL_STATUS_MEMORY',
        'cpu2 1 2\ncpu3 1 2 x 4\ncpu4 -1 2 3 4\nPAGASHELL_STATUS_MEMORY',
      ),
    );
    expect(linux.cpuCores.keys, [0, 1]);
    final mac = await parseServerStatus(
      macStatusOutput.replaceFirst(
        'cpu0 1000 800\ncpu1 1200 900',
        'cpu0 invalid 800\ncpu1 100 200\ncpu2 -1 0',
      ),
    );
    expect(mac.cpuCores, isEmpty);
    expect(mac.cpuFraction, closeTo(.3, .0001));
    expect(mac.memoryFraction, .75);
    expect(
      (await parseServerStatus(
        macStatusOutput.replaceFirst(
          'PAGASHELL_STATUS_MAC_CPU_CORES\ncpu0 1000 800\ncpu1 1200 900\n',
          '',
        ),
      )).cpuCores,
      isEmpty,
    );
  });

  String cores(String lines, int time) => macStatusOutput
      .replaceFirst('cpu0 1000 800\ncpu1 1200 900', lines)
      .replaceFirst('\n1000\n', '\n$time\n');

  test('核心按编号匹配和排序，新增核心先建立基线，移除核心不保留', () async {
    final first = await parseServerStatus(
      cores('cpu0 1000 800\ncpu1 2000 1500\ncpu2 1000 800', 1000),
    );
    expect(first.cpuCores.values, everyElement(isNull));
    final next = await parseServerStatus(
      cores('cpu1 2200 1550\ncpu0 1100 820\ncpu4 200 100', 1003),
      previous: first,
    );
    expect(next.cpuCores.keys, [0, 1, 4]);
    expect(next.cpuCores[0], .8);
    expect(next.cpuCores[1], .75);
    expect(next.cpuCores[4], isNull);
  });

  test('核心计数重置、零增量和异常 idle 不产生错误占比', () async {
    final first = await parseServerStatus(
      cores(
        [for (var id = 0; id < 6; id++) 'cpu$id 1000 800'].join('\n'),
        1000,
      ),
    );
    const counters =
        'cpu0 1000 800\ncpu1 10 8\ncpu2 1100 700\ncpu3 1100 950\ncpu4 1100 800\ncpu5 1100 900';
    final next = await parseServerStatus(
      cores(counters, 1003),
      previous: first,
    );
    expect(next.cpuCores.values.take(4), everyElement(isNull));
    expect(next.cpuCores[4], 1);
    expect(next.cpuCores[5], 0);
    for (final uptime in [10, 1000]) {
      final invalid = await parseServerStatus(
        cores(counters, uptime),
        previous: first,
      );
      expect(invalid.cpuCores.values, everyElement(isNull));
    }
  });

  test('旧内核缺少 MemAvailable 时扣除可回收缓存，不把全部缓存当成已用', () async {
    final sample = await parseServerStatus(
      linuxStatusOutput.replaceFirst('MemAvailable: 262144 kB\n', ''),
    );
    expect(sample.memoryAvailable, (102400 + 1024 + 4096) * 1024);
  });

  test('不支持的系统及截断输出显示采集错误', () async {
    await expectLater(
      parseServerStatus('PAGASHELL_STATUS_OS\nFreeBSD\n'),
      throwsA(
        isA<AnyhowException>().having(
          (e) => e.message,
          'message',
          '服务状态仅支持 Linux 和 macOS',
        ),
      ),
    );
    await expectLater(
      parseServerStatus(
        linuxStatusOutput.replaceFirst('PAGASHELL_STATUS_END', ''),
      ),
      throwsA(isA<AnyhowException>()),
    );
  });

  test('CPU、网络和磁盘速率按远端采样间隔计算，首次采样为空', () async {
    final initial = await parseServerStatus(linuxStatusOutput);
    expect(initial.cpuFraction, isNull);
    expect(initial.network['eth0']!.readPerSecond, isNull);
    final next = await parseServerStatus(
      linuxStatusOutput
          .replaceFirst('1000.50', '1004.50')
          .replaceFirst('cpu 100 20 30 800', 'cpu 300 20 30 1000')
          .replaceFirst('4096 1 0 0 0 0 0 0 2048', '8192 1 0 0 0 0 0 0 6144')
          .replaceFirst('10 0 100 5', '10 0 116 5'),
      previous: initial,
    );
    expect(next.cpuFraction, .5);
    expect(next.network['eth0']!.readPerSecond, 1024);
    expect(next.network['eth0']!.writePerSecond, 1024);
    expect(next.disks['nvme0n1']!.readPerSecond, 2048);
  });

  test('服务器重启、设备计数回退或新设备不产生负速率', () async {
    final before = await parseServerStatus(linuxStatusOutput);
    final reboot = await parseServerStatus(
      linuxStatusOutput.replaceFirst('1000.50', '10'),
      previous: before,
    );
    expect(reboot.cpuFraction, isNull);
    expect(reboot.disks['nvme0n1']!.readPerSecond, isNull);
    final reset = await parseServerStatus(
      linuxStatusOutput
          .replaceFirst('1000.50', '1003.50')
          .replaceFirst('0 2048 1 0', '0 1 1 0')
          .replaceFirst('nvme0n1', 'nvme1n1'),
      previous: before,
    );
    expect(reset.network['eth0']!.writePerSecond, isNull);
    expect(reset.network['eth0']!.readPerSecond, 0);
    expect(reset.disks['nvme1n1']!.readPerSecond, isNull);
  });
}
