import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/forward/global_port_forward_controller.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/tray/system_tray_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/infrastructure/daemon/daemon_system_tray.dart';
import 'package:pagashell/presentation/shell/widgets/workspace.dart';
import 'package:pagashell/presentation/shell/workspace_visibility.dart';

import '../../support/fake_app_window.dart';
import '../../support/fake_system_tray.dart';
import '../../support/in_memory_binding.dart';
import '../../support/in_memory_daemon_client.dart';
import '../../support/in_memory_settings_repository.dart';

void main() {
  tearDown(() {
    Get.reset();
    Get.locale = null;
    Get.fallbackLocale = null;
    Get.clearTranslations();
  });

  Future<void> settle(WidgetTester tester) async {
    await tester.pumpAndSettle();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();
  }

  Future<
    ({
      InMemoryDaemonClient services,
      FakeAppWindow window,
      FakeSystemTray tray,
      SessionController sessions,
    })
  >
  mountApp(WidgetTester tester, {bool minimize = true}) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final window = FakeAppWindow();
    final tray = FakeSystemTray();
    final services = InMemoryDaemonClient(
      onRequest: (method, params) async {
        switch (method) {
          case 'proxy.status':
          case 'proxy.sync_config':
          case 'proxy.tun_inspect':
            return const {
              'phase': 'stopped',
              'systemProxyPhase': 'off',
              'tunPhase': 'off',
              'tunInstallation': 'installed',
            };
          case 'forward.status':
          case 'forward.sync_config':
          case 'forward.stop_all':
            return const {'runtimes': <String, Object?>{}};
          case 'x11.sync_config':
            return const {
              'serviceIds': <String>[],
              'tunnels': <String, Object?>{},
            };
          case 'mcp.status':
            return const {'accessMode': 'readOnly', 'auditLogs': <Object>[]};
          case 'projects.sync':
            return const {'enabled': true, 'runtimes': <String, Object?>{}};
        }
        return const {'ok': true};
      },
    );
    await services.connect();
    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(
          settingsRepository: InMemorySettingsRepository(
            minimizeToTrayOnClose: minimize,
          ),
          appWindow: window,
          systemTray: DaemonSystemTray(services, tray),
          daemon: services,
        ),
        platform: TargetPlatform.macOS,
      ),
    );
    await settle(tester);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    });
    return (
      services: services,
      window: window,
      tray: tray,
      sessions: Get.find<SessionController>(),
    );
  }

  testWidgets('隐藏一小时仍保留工具页和托盘，再次启动可恢复原窗口', (tester) async {
    final env = await mountApp(tester);
    env.sessions.openGlobalDynamicProxy();
    env.sessions.openSettings();
    await settle(tester);
    final tabs = env.sessions.sessions.map((s) => s.id).toList();
    final active = env.sessions.activeSessionId.value;
    expect(env.tray.initialized, isTrue);
    expect(env.window.requestClose(), isFalse);
    await settle(tester);
    expect(env.window.calls, contains('hide'));
    expect(env.tray.backgroundModes.last, isTrue);
    await tester.pump(const Duration(hours: 1));
    await settle(tester);
    expect(env.window.calls, isNot(contains('destroy')));
    expect(env.tray.disposed, isFalse);
    expect(env.services.connected, isTrue);
    expect(
      env.services.requests.map((r) => r.method),
      isNot(contains('daemon.shutdown')),
    );
    env.services.emitEvent('ui.command', {
      'action': SystemTrayController.actionShowWindow,
    });
    await settle(tester);
    expect(env.window.calls, contains('show'));
    expect(env.tray.backgroundModes.last, isFalse);
    expect(Get.find<SessionController>(), same(env.sessions));
    expect(env.sessions.sessions.map((s) => s.id), tabs);
    expect(env.sessions.activeSessionId.value, active);
    expect(
      env.services.requests.where((r) => r.method == 'ui.attach'),
      hasLength(1),
    );
  });

  testWidgets('最后一个会话结束后仍可从托盘恢复，退出才停止转发和移除图标', (tester) async {
    final env = await mountApp(tester);
    env.sessions.sessions.add(
      const Session(
        id: 'live-ssh',
        host: Host(
          id: 'h1',
          name: 'Test',
          hostname: 'test.invalid',
          username: 'test',
        ),
        kind: SessionKind.terminal,
        phase: SessionPhase.ready,
      ),
    );
    env.services.emitEvent('forward.state', {
      'runtimes': {
        'h1': {'phase': 'ready'},
      },
    });
    await settle(tester);
    expect(env.window.requestClose(), isFalse);
    await settle(tester);
    env.sessions.sessions.clear();
    await tester.pump(const Duration(minutes: 31));
    await settle(tester);
    expect(env.services.connected, isTrue);
    expect(
      Get.find<GlobalPortForwardController>().isServiceAlive('h1'),
      isTrue,
    );
    expect(
      env.services.requests.map((r) => r.method),
      isNot(contains('forward.stop_all')),
    );
    env.tray.emitIconActivated();
    await settle(tester);
    expect(env.window.calls, contains('show'));
    env.tray.emitMenuItemSelected(SystemTrayController.actionHideWindow);
    await settle(tester);
    env.tray.emitMenuItemSelected(SystemTrayController.actionQuit);
    await settle(tester);
    final calls = env.services.requests.map((r) => r.method);
    expect(calls, containsAllInOrder(['forward.stop_all', 'daemon.shutdown']));
    expect(env.services.connected, isFalse);
    expect(env.tray.calls.where((call) => call == 'dispose'), hasLength(1));
    expect(env.window.calls, contains('destroy'));
  });

  testWidgets('未启用最小化到托盘时关闭空窗口会直接退出', (tester) async {
    final env = await mountApp(tester, minimize: false);
    expect(env.window.requestClose(), isFalse);
    await settle(tester);
    expect(env.window.calls, contains('destroy'));
    expect(env.tray.disposed, isTrue);
    expect(env.services.connected, isFalse);
    expect(
      env.services.requests.map((r) => r.method),
      isNot(contains('mcp.stop')),
    );
    expect(
      find.byKey(const ValueKey('window-close-confirmation')),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('应用、最小化和托盘分别恢复后才重新采样，隐藏状态下无需等待绘制', (tester) async {
    final env = await mountApp(tester);
    final visible = tester
        .widget<WorkspaceVisibility>(find.byType(WorkspaceVisibility))
        .notifier;
    final lifecycle = tester.binding.handleAppLifecycleStateChanged;
    addTearDown(() => lifecycle(AppLifecycleState.resumed));
    expect(visible.value, isTrue);
    lifecycle(AppLifecycleState.inactive);
    lifecycle(AppLifecycleState.hidden);
    expect(visible.value, isFalse);
    env.window.emitMinimized(true);
    lifecycle(AppLifecycleState.inactive);
    lifecycle(AppLifecycleState.resumed);
    expect(visible.value, isFalse);
    env.window.emitMinimized(false);
    expect(visible.value, isTrue);

    await Get.find<SystemTrayController>().onHideWindow!();
    lifecycle(AppLifecycleState.inactive);
    lifecycle(AppLifecycleState.hidden);
    await Get.find<SystemTrayController>().onShowWindow!();
    expect(visible.value, isFalse);
    lifecycle(AppLifecycleState.inactive);
    expect(visible.value, isTrue);
    lifecycle(AppLifecycleState.resumed);
    await settle(tester);
  });

  testWidgets('隐藏到托盘时暂停工作区 Ticker 并在恢复后继续', (tester) async {
    final env = await mountApp(tester);
    final workspaceElement = tester.element(find.byType(Workspace));
    expect(TickerMode.valuesOf(workspaceElement).enabled, isTrue);

    expect(env.window.requestClose(), isFalse);
    await settle(tester);
    expect(env.window.calls, contains('hide'));
    expect(
      TickerMode.valuesOf(tester.element(find.byType(Workspace))).enabled,
      isFalse,
    );

    env.services.emitEvent('ui.command', {
      'action': SystemTrayController.actionShowWindow,
    });
    await settle(tester);
    expect(
      TickerMode.valuesOf(tester.element(find.byType(Workspace))).enabled,
      isTrue,
    );
  });
}
