import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pagashell/infrastructure/daemon/rust_daemon_client.dart';
import 'package:pagashell/src/rust/frb_generated.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(RustLib.init);

  test('RustDaemonClient 通过真实 FRB 与守护进程脱离托盘及关闭时快速断开不阻塞', () async {
    // 使用较长 cancelTimeout，确保断连耗时反映 Rust 侧主动释放 StreamSink，而非触发超时兜底。
    final client = RustDaemonClient(cancelTimeout: const Duration(seconds: 4));
    int? daemonPid;
    var daemonShutDown = false;
    addTearDown(() async {
      if (!daemonShutDown) {
        try {
          await client
              .request('daemon.shutdown')
              .timeout(const Duration(seconds: 3));
          daemonShutDown = true;
        } on Object {
          if (daemonPid != null) {
            Process.killPid(daemonPid, ProcessSignal.sigterm);
          }
        }
      }
      await client.dispose();
    });

    daemonPid = await client.ensureStarted();
    expect(daemonPid, greaterThan(0));

    final firstInfo = await client.connect();
    expect(firstInfo.pid, daemonPid);
    expect(firstInfo.uiAlreadyAttached, isFalse);

    final attach = await client.request('ui.attach');
    expect(attach['attached'], isTrue);

    final detach = await client.request('ui.detach_to_tray');
    expect(detach['detached'], isTrue);

    final detachDisconnectWatch = Stopwatch()..start();
    await client.disconnect();
    detachDisconnectWatch.stop();
    expect(
      detachDisconnectWatch.elapsed,
      lessThan(const Duration(milliseconds: 500)),
    );

    // 守护进程在 UI 脱离后继续驻留并接受下一次 UI 连接。
    final stillAlivePid = await client.ensureStarted();
    expect(stillAlivePid, daemonPid);

    // 两个入口同时唤醒 UI 时都应完成握手，并保留可用的同一条连接。
    final reconnects = await Future.wait([client.connect(), client.connect()]);
    for (final info in reconnects) {
      expect(info.pid, daemonPid);
      expect(info.uiAlreadyAttached, isFalse);
    }

    final shutdown = await client.request('daemon.shutdown');
    expect(shutdown['shuttingDown'], isTrue);
    daemonShutDown = true;

    final shutdownDisconnectWatch = Stopwatch()..start();
    await client.disconnect();
    shutdownDisconnectWatch.stop();
    expect(
      shutdownDisconnectWatch.elapsed,
      lessThan(const Duration(milliseconds: 500)),
    );

    // 给守护进程 1.5s 内完成收尾并确认 runtime 文件已被清理。
    final runtimeDir =
        Platform.environment['PAGASHELL_DAEMON_DIR'] ??
        '${Directory.systemTemp.path}/ps-${Process.runSync('id', ['-u']).stdout.toString().trim()}';
    final deadline = DateTime.now().add(const Duration(seconds: 2));
    while (DateTime.now().isBefore(deadline)) {
      final hasSock = File('$runtimeDir/d.sock').existsSync();
      final hasTok = File('$runtimeDir/daemon.token').existsSync();
      if (!hasSock && !hasTok) break;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(File('$runtimeDir/d.sock').existsSync(), isFalse);
    expect(File('$runtimeDir/daemon.token').existsSync(), isFalse);
  }, skip: !(Platform.isMacOS || Platform.isWindows || Platform.isLinux));
}
