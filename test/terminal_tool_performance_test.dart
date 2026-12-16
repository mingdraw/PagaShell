import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/application/session/crontab_controller.dart';
import 'package:pagashell/application/session/firewall_controller.dart';
import 'package:pagashell/application/session/process_manager_controller.dart';
import 'package:pagashell/application/settings/app_shortcuts.dart';
import 'package:pagashell/domain/ssh/crontab.dart';
import 'package:pagashell/domain/ssh/firewall.dart';
import 'package:pagashell/domain/ssh/process_manager.dart';
import 'package:pagashell/presentation/terminal/terminal_bottom_panel.dart';
import 'package:pagashell/presentation/terminal/terminal_side_panel.dart';

import 'support/shadcn_test_app.dart';

class _Source extends Fake
    implements CrontabSource, FirewallSource, ProcessManagerSource {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // Timing is opt-in. The ordinary suite only verifies deterministic build counts.
  if (const bool.fromEnvironment('PAGASHELL_BENCH_SSH_TOOLS')) {
    test('SSH 工具万行筛选与按键匹配基准', () {
      final source = _Source();
      final cron = CrontabController(source, endpoint: 'test');
      final fw = FirewallController(source: source);
      final proc = ProcessManagerController(source: source);
      const n = 10000;
      cron.snapshot.value = CrontabSnapshot(
        content: List.generate(
          n,
          (i) => '0 2 * * * /Jobs/Backup${i % 10}/archive-$i',
        ).join('\n'),
        login: 'test',
        serverTime: DateTime.utc(2026),
        zone: 'UTC',
      );
      fw.snapshot.value = FirewallSnapshot(
        backend: FirewallBackend.ufw,
        state: FirewallServiceState.active,
        rules: List.generate(
          n,
          (i) => FirewallRule(
            id: '$i',
            backend: FirewallBackend.ufw,
            action: FirewallAction.allow,
            protocol: FirewallProtocol.tcp,
            port: '${i + 3000}',
            source: '::/0',
            family: FirewallAddressFamily.ipv6,
            comment: 'Backup${i % 10} Archive-$i',
          ),
        ),
      );
      proc.processes.value = List.generate(
        n,
        (i) => ProcessUsage(
          process: RemoteProcess(
            pid: i + 2,
            user: 'root',
            name: 'Backup${i % 10} Worker-$i',
            startedAt: 'mock',
            cpuSeconds: 0,
            cpuPercent: 0,
            memoryBytes: (i * 7819) % 9991,
          ),
          cpuPercent: 0,
          memoryPercent: 0,
        ),
      );
      void measure(String name, int expected, int Function() work) {
        final times = <int>[];
        var checksum = 0;
        for (var i = 0; i < 10; i++) {
          final watch = Stopwatch()..start();
          checksum = work();
          watch.stop();
          expect(checksum, expected, reason: name);
          if (i >= 3) times.add(watch.elapsedMicroseconds);
        }
        times.sort();
        debugPrint('BENCH $name median=${times[3]} us sum=$checksum');
      }

      void filters(
        String name,
        void Function(String) set,
        int Function() read,
      ) {
        measure('$name pair x10', 20000, () {
          int count = 0;
          for (int i = 0; i < 10; i++) {
            set('backup$i');
            count += read() + read();
          }
          return count;
        });
        set('backup1');
        read();
        measure('$name repeated x30', 30000, () {
          int count = 0;
          for (var i = 0; i < 30; i++) {
            count += read();
          }
          return count;
        });
        measure('$name incremental prefix', 142000, () {
          int count = 0;
          for (final term in [
            '',
            'b',
            'ba',
            'bac',
            'back',
            'backu',
            'backup',
            'backup1',
          ]) {
            set(term);
            count += read() + read();
          }
          return count;
        });
      }

      filters(
        'cron',
        (v) => cron.query.value = v,
        () => cron.visibleJobs.length,
      );
      filters(
        'firewall',
        (v) => fw.query.value = v,
        () => fw.visibleRules.length,
      );
      filters(
        'process',
        (v) => proc.query.value = v,
        () => proc.visibleProcesses.length,
      );
      const bindings = AppShortcutBindings(TargetPlatform.windows);
      const key = KeyDownEvent(
        physicalKey: PhysicalKeyboardKey.keyX,
        logicalKey: LogicalKeyboardKey.keyX,
        timeStamp: Duration.zero,
      );
      measure('workspace nonmatch x10000', 0, () {
        int count = 0;
        for (var i = 0; i < 10000; i++) {
          if (bindings.match(
                key,
                ShortcutScope.terminal,
                includeWorkspace: true,
              ) !=
              null) {
            count++;
          }
        }
        return count;
      });
      cron.onClose();
      fw.onClose();
      proc.onClose();
    });
  }
  testWidgets('SSH 侧板和常用指令展开或收起时，工具栏和面板内容不随动画逐帧构建', (tester) async {
    final side = GlobalKey<TerminalSidePanelState>();
    int toolbar = 0, panel = 0, drawer = 0;
    bool open = false;
    late StateSetter update;
    await tester.pumpWidget(
      ShadcnTestApp(
        home: StatefulBuilder(
          builder: (_, set) {
            update = set;
            return TerminalSidePanel(
              key: side,
              availableWidth: 800,
              availableHeight: 550,
              toolbarBuilder: (_, a, b, c) {
                toolbar++;
                return const SizedBox(height: 36);
              },
              panelBuilder: (_, a, b) {
                panel++;
                return const SizedBox.expand();
              },
              terminal: TerminalBottomPanel(
                availableHeight: 550,
                expanded: open,
                terminal: const SizedBox.expand(),
                panelBuilder: (_, a) {
                  drawer++;
                  return const SizedBox.expand();
                },
              ),
            );
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    toolbar = 0;
    side.currentState!.toggle(TerminalSidePanelKind.status);
    await tester.pumpAndSettle(const Duration(milliseconds: 16));
    expect((toolbar, panel), (1, 1));
    update(() => open = true);
    await tester.pumpAndSettle(const Duration(milliseconds: 16));
    expect(drawer, 1);
    toolbar = panel = drawer = 0;
    side.currentState!.toggle(TerminalSidePanelKind.status);
    await tester.pumpAndSettle(const Duration(milliseconds: 16));
    expect((toolbar, panel), (1, 1));
    update(() => open = false);
    await tester.pumpAndSettle(const Duration(milliseconds: 16));
    expect(drawer, 1);
  });
}
