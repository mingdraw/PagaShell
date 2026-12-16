import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/mcp/mcp_server_controller.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/application/tray/system_tray_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/ssh/x11_forwarding.dart';
import 'package:pagashell/infrastructure/tray/native_system_tray.dart';
import 'package:pagashell/infrastructure/window/native_app_window.dart';

import '../test/support/in_memory_binding.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  tearDown(Get.reset);

  testWidgets('MCP 和 X11 各自运行时，原生关闭可开启托盘、隐藏和恢复窗口', (tester) async {
    final appWindow = NativeAppWindow();
    final systemTray = NativeSystemTray();
    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(appWindow: appWindow, systemTray: systemTray),
      ),
    );
    await tester.pumpAndSettle();

    final settings = Get.find<SettingsController>();
    final tray = Get.find<SystemTrayController>();
    final mcp = Get.find<McpServerController>();
    addTearDown(tray.disposeTray);

    Future<void> checkHiddenAndRestore() async {
      // 等待原生异步关闭回调、隐藏窗口及 AppKit 生命周期通知全部落定。
      await Future<void>.delayed(const Duration(milliseconds: 600));
      await tester.pump();
      expect(tray.windowHiddenInTray.value, isTrue);
      expect(await appWindow.isVisible(), isFalse);

      await tray.handleMenuAction(SystemTrayController.actionShowWindow);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();
      expect(tray.windowHiddenInTray.value, isFalse);
      expect(await appWindow.isVisible(), isTrue);
    }

    await mcp.setEnabled(true);
    expect(settings.minimizeToTrayOnClose.value, isFalse);
    await appWindow.close();
    await tester.pumpAndSettle();
    expect(await appWindow.isVisible(), isTrue);
    expect(
      find.byKey(const ValueKey('window-close-confirmation')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('window-close-enable-tray')));
    await checkHiddenAndRestore();
    expect(settings.minimizeToTrayOnClose.value, isTrue);
    expect(mcp.running.value, isTrue);

    await mcp.setEnabled(false);
    await appWindow.close();
    await checkHiddenAndRestore();

    // 只模拟专用终端的授权状态，关闭、隐藏、恢复与托盘通道使用真实宿主。
    await settings.setMinimizeToTrayOnClose(false);
    final sessions = Get.find<SessionController>();
    sessions.sessions.add(
      const Session(
        id: 'x11-test',
        host: Host(id: 'gui', name: 'GUI', hostname: 'gui.test'),
        phase: SessionPhase.ready,
        x11Status: X11Status.ready,
      ),
    );
    await tester.pumpAndSettle();
    expect(tray.runningServices, {BackgroundService.x11});
    await appWindow.close();
    await tester.pumpAndSettle();
    expect(await appWindow.isVisible(), isTrue);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('window-close-confirmation')),
        matching: find.textContaining('X11 转发'.tr),
      ),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('window-close-enable-tray')));
    await checkHiddenAndRestore();
    expect(settings.minimizeToTrayOnClose.value, isTrue);
    expect(tray.buildTrayState().hasActiveServices, isTrue);
    await tray.handleMenuAction(SystemTrayController.actionStopAllX11);
    await tester.pumpAndSettle();
    expect(tray.buildTrayState().hasActiveServices, isFalse);
    expect(sessions.sessionById('x11-test')?.phase, SessionPhase.ready);
  }, skip: !Platform.isMacOS);
}
