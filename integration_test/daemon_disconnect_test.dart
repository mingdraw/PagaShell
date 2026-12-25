import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pagashell/infrastructure/daemon/rust_daemon_client.dart';
import 'package:pagashell/src/rust/frb_generated.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final dir = Platform.environment['PAGASHELL_DAEMON_DIR'];

  test(
    '隐藏和恢复窗口保持同一进程，退出后清理 MCP 端点并可重新初始化',
    () async {
      final runtime = Directory(dir!);
      expect(runtime.isAbsolute && runtime.listSync().isEmpty, isTrue);
      await RustLib.init();
      final client = RustDaemonClient(
        cancelTimeout: const Duration(seconds: 4),
      );
      addTearDown(() async {
        await client.dispose();
        RustLib.dispose();
      });

      for (var i = 0; i < 2; i++) {
        expect(await client.ensureStarted(), pid);
        final connections = await Future.wait([
          client.connect(),
          client.connect(),
        ]);
        for (final info in connections) {
          expect(info.pid, pid);
          expect(info.uiAlreadyAttached, isFalse);
        }

        final menu = client.events.firstWhere((e) => e.event == 'tray.state');
        final attach = await client.request('ui.attach', {'trayUpdates': true});
        expect(attach['attached'], isTrue);
        expect(
          (await menu.timeout(const Duration(seconds: 2))).data['items'],
          isNotEmpty,
        );
        for (final visible in [false, true]) {
          await client.request('ui.set_visible', {'visible': visible});
          final status = await client.request('daemon.status');
          expect(status['pid'], pid);
          expect(status['uiAttached'], isTrue);
          expect(status['uiVisible'], visible);
          expect(File('$dir/daemon.token').existsSync(), isTrue);
        }

        final shutdown = await client.request('daemon.shutdown');
        expect(shutdown['shuttingDown'], isTrue);
        final watch = Stopwatch()..start();
        await client.disconnect();
        expect(watch.elapsed, lessThan(const Duration(milliseconds: 500)));
        expect(File('$dir/d.sock').existsSync(), isFalse);
        expect(File('$dir/daemon.token').existsSync(), isFalse);
      }
    },
    skip:
        dir == null ||
        !(Platform.isMacOS || Platform.isWindows || Platform.isLinux),
  );
}
