import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/infrastructure/terminal/rust_local_terminal_engine.dart';
import 'package:pagashell/src/rust/frb_generated.dart';

import '../test/support/in_memory_binding.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(RustLib.init);
  tearDown(Get.reset);

  testWidgets('原生本地终端从顶栏启动，Flutter 收到 PTY 回显后可关闭', (tester) async {
    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(
          localTerminalEngine: const RustLocalTerminalEngine(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final controller = Get.find<SessionController>();
    addTearDown(controller.closeAll);
    await tester.tap(find.byKey(const ValueKey('open-local-terminal')));

    Future<void> waitFor(bool Function() predicate) async {
      final timeout = Stopwatch()..start();
      while (!predicate() && timeout.elapsed < const Duration(seconds: 8)) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
        await tester.pump();
      }
      expect(predicate(), isTrue);
    }

    await waitFor(() => controller.activeSession?.phase == SessionPhase.ready);
    final session = controller.activeSession!;
    expect(session.kind, SessionKind.localTerminal);
    expect(session.engineSession, isNull);
    session.terminal!.textInput(
      Platform.isWindows
          ? 'echo PAGA_NATIVE_READY\r'
          : "printf 'PAGA_%s\\n' NATIVE_READY\r",
    );
    await waitFor(
      () => session.terminal!.buffer
          .getText()
          .split('\n')
          .any((line) => line.trim() == 'PAGA_NATIVE_READY'),
    );
    session.terminal!.textInput('exit\r');
    await waitFor(() => controller.activeSession?.phase == SessionPhase.closed);
    await controller.close(session.id);
    await tester.pumpAndSettle();
    expect(controller.sessions, isEmpty);
  });
}
