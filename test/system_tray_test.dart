import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/ai/agent_controller.dart';
import 'package:pagashell/application/ai/ai_settings_controller.dart';
import 'package:pagashell/application/forward/global_port_forward_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/mcp/mcp_server_controller.dart';
import 'package:pagashell/application/proxy/global_dynamic_proxy_controller.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/application/tray/system_tray_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/proxy/system_proxy.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/domain/ssh/x11_forwarding.dart';
import 'package:pagashell/domain/vault/secret_store.dart';
import 'package:pagashell/presentation/localization/app_translations.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'support/fake_app_window.dart';
import 'support/fake_system_tray.dart';
import 'support/fixture_terminal.dart';
import 'support/in_memory_agent_conversation_repository.dart';
import 'support/in_memory_binding.dart';
import 'support/in_memory_settings_repository.dart';
import 'support/shadcn_test_app.dart';

class _StubEngine extends Fake implements SshEngine {}

class _PendingTraySettings extends InMemorySettingsRepository {
  final saving = Completer<void>();

  @override
  Future<void> saveMinimizeToTrayOnClose(bool enabled) async {
    await saving.future;
    await super.saveMinimizeToTrayOnClose(enabled);
  }
}

class _FailingExitAgent extends AgentController {
  _FailingExitAgent()
    : super(
        connect: Get.find<GetConnect>(tag: 'ai'),
        settings: Get.find<AiSettingsController>(),
        secretStore: Get.find<SecretStore>(),
        sessions: Get.find<SessionController>(),
        conversations: InMemoryAgentConversationRepository(),
      );

  @override
  Future<bool> prepareForExit() async => false;
}

class _ProxyRestoreFailSessions extends SessionController {
  _ProxyRestoreFailSessions() : super(engine: _StubEngine());

  @override
  Future<void> closeAll() async {
    throw const SystemProxyException('恢复系统代理失败，请重试停止代理');
  }
}

class _TrayTestBinding extends InMemoryBinding {
  _TrayTestBinding({
    super.settingsRepository,
    super.appWindow,
    super.systemTray,
    this.failingAgent = false,
    this.sessions,
  });

  final bool failingAgent;
  final SessionController? sessions;

  @override
  void dependencies() {
    super.dependencies();
    if (sessions != null) Get.replace<SessionController>(sessions!);
    if (failingAgent) {
      Get.replace<AgentController>(_FailingExitAgent());
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const windowChannel = MethodChannel('pagashell/window');
  final nativeWindowCalls = <String>[];
  late FakeAppWindow appWindow;
  late FakeSystemTray systemTray;

  setUp(() {
    Get.locale = AppTranslations.defaultLocale;
    appWindow = FakeAppWindow();
    systemTray = FakeSystemTray();
    nativeWindowCalls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(windowChannel, (call) async {
          nativeWindowCalls.add(call.method);
          return null;
        });
  });

  tearDown(() {
    Get.reset();
    Get.locale = null;
    Get.fallbackLocale = null;
    Get.clearTranslations();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(windowChannel, null);
  });

  Future<void> pumpShell(
    WidgetTester tester, {
    InMemorySettingsRepository? settingsRepository,
    bool failingAgent = false,
    SessionController? sessions,
    TargetPlatform? platform,
  }) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      PagaShellApp(
        binding: _TrayTestBinding(
          settingsRepository: settingsRepository,
          appWindow: appWindow,
          systemTray: systemTray,
          failingAgent: failingAgent,
          sessions: sessions,
        ),
        platform: platform ?? defaultTargetPlatform,
      ),
    );
    await tester.pumpAndSettle();
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox.shrink());
    });
    nativeWindowCalls.clear();
    appWindow.calls.clear();
  }

  testWidgets('通用设置包含关闭时最小化到托盘开关，默认关闭且支持持久化并同步托盘菜单', (tester) async {
    final repo = InMemorySettingsRepository();
    await pumpShell(tester, settingsRepository: repo);

    await tester.tap(findAppIconButton('设置'));
    await tester.pumpAndSettle();

    final toggleFinder = find.byKey(
      const ValueKey('minimize-to-tray-on-close'),
    );
    expect(toggleFinder.hitTestable(), findsOneWidget);
    expect(find.text('关闭时最小化到托盘'), findsOneWidget);
    expect(tester.widget<shadcn.Switch>(toggleFinder).value, isFalse);

    await tester.tap(toggleFinder);
    await tester.pumpAndSettle();

    expect(tester.widget<shadcn.Switch>(toggleFinder).value, isTrue);
    expect(repo.minimizeToTrayOnClose, isTrue);
    expect(Get.find<SettingsController>().minimizeToTrayOnClose.value, isTrue);

    final menuItem = systemTray.latestState!.items.firstWhere(
      (i) => i.id == SystemTrayController.actionToggleMinimizeToTray,
    );
    expect(menuItem.checked, isTrue);
  });

  testWidgets('通用设置勾选最小化到托盘才显示释放 UI 引擎选项，默认 5 分钟且支持更改持久化', (tester) async {
    final repo = InMemorySettingsRepository();
    await pumpShell(tester, settingsRepository: repo);

    await tester.tap(findAppIconButton('设置'));
    await tester.pumpAndSettle();

    final toggleFinder = find.byKey(
      const ValueKey('minimize-to-tray-on-close'),
    );
    final idleSelectFinder = find.byKey(
      const ValueKey('tray-idle-exit-minutes'),
    );
    expect(idleSelectFinder, findsNothing);
    expect(find.text('最小化后释放 UI 引擎'), findsNothing);

    await tester.ensureVisible(toggleFinder);
    await tester.pumpAndSettle();
    await tester.tap(toggleFinder);
    await tester.pumpAndSettle();

    expect(idleSelectFinder, findsOneWidget);
    expect(find.text('最小化后释放 UI 引擎'), findsOneWidget);
    expect(Get.find<SettingsController>().trayIdleExitMinutes.value, 5);

    await tester.ensureVisible(idleSelectFinder);
    await tester.pumpAndSettle();
    expect(find.text('5 分钟'), findsWidgets);

    await tester.tap(idleSelectFinder);
    await tester.pumpAndSettle();
    await tester.tap(find.text('15 分钟').last);
    await tester.pumpAndSettle();

    expect(repo.trayIdleExitMinutes, 15);
    expect(Get.find<SettingsController>().trayIdleExitMinutes.value, 15);

    await tester.ensureVisible(toggleFinder);
    await tester.pumpAndSettle();
    await tester.tap(toggleFinder);
    await tester.pumpAndSettle();

    expect(idleSelectFinder, findsNothing);
    expect(find.text('最小化后释放 UI 引擎'), findsNothing);
    expect(repo.trayIdleExitMinutes, 15);

    await tester.tap(toggleFinder);
    await tester.pumpAndSettle();
    expect(idleSelectFinder, findsOneWidget);
    expect(find.text('15 分钟'), findsWidgets);
  });

  const closePrompt = ValueKey('window-close-confirmation');
  const enableTray = ValueKey('window-close-enable-tray');
  const quitNow = ValueKey('window-close-quit');

  Future<void> settleMcpExit(WidgetTester tester) async {
    // 内存 MCP 监听流的取消和关闭需要让真实事件队列完成。
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();
  }

  testWidgets('仅 MCP 运行时只提示一次，取消不影响服务，确认保存后才隐藏，后续关闭直接最小化', (tester) async {
    final repo = _PendingTraySettings();
    await pumpShell(tester, settingsRepository: repo);
    final mcp = Get.find<McpServerController>();
    await mcp.setEnabled(true);
    for (var i = 0; i < 3; i++) {
      expect(appWindow.requestClose(), isFalse);
    }
    await tester.pumpAndSettle();
    expect(find.byKey(closePrompt, skipOffstage: false), findsOneWidget);
    expect(find.text('直接退出会停止正在运行的本地 MCP 服务。'), findsOneWidget);
    expect(find.text('直接退出'), findsOneWidget);
    expect(find.text('开启并最小化'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.byKey(closePrompt), findsNothing);
    expect(repo.minimizeToTrayOnClose, isFalse);
    expect(appWindow.visible, isTrue);
    expect(mcp.running.value, isTrue);

    appWindow.requestClose();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(enableTray));
    await tester.pumpAndSettle();
    appWindow.requestClose();
    await tester.pumpAndSettle();
    expect(find.byKey(closePrompt), findsNothing);
    expect(appWindow.visible, isTrue);
    expect(repo.minimizeToTrayOnClose, isFalse);
    repo.saving.complete();
    await tester.pumpAndSettle();
    expect(repo.minimizeToTrayOnClose, isTrue);
    expect(Get.find<SettingsController>().minimizeToTrayOnClose.value, isTrue);
    expect(
      systemTray.latestState!.items
          .firstWhere(
            (item) =>
                item.id == SystemTrayController.actionToggleMinimizeToTray,
          )
          .checked,
      isTrue,
    );
    expect(appWindow.visible, isFalse);
    expect(systemTray.backgroundModes.last, isTrue);
    expect(mcp.running.value, isTrue);

    systemTray.emitIconActivated();
    await tester.pumpAndSettle();
    expect(appWindow.visible, isTrue);
    appWindow.requestClose();
    await tester.pumpAndSettle();
    expect(find.byKey(closePrompt), findsNothing);
    expect(appWindow.visible, isFalse);
    expect(appWindow.calls.where((call) => call == 'hide'), hasLength(2));
    expect(mcp.running.value, isTrue);
    expect(systemTray.disposed, isFalse);
  });

  testWidgets('后台转发和代理无须打开标签，直接退出会清理所有运行服务且不改变托盘设置', (tester) async {
    final repo = InMemorySettingsRepository();
    await pumpShell(tester, settingsRepository: repo);
    const host = Host(id: 'forward', name: 'SSH', hostname: 'ssh.test');
    await Get.find<HostController>().save(host);
    await tester.pumpAndSettle();
    final forward = Get.find<GlobalPortForwardController>();
    await forward.addService(host.id);
    forward.serviceRuntimes[host.id] = const PortForwardServiceRuntime(
      hostId: 'forward',
      phase: PortForwardServicePhase.ready,
    );
    appWindow.requestClose();
    await tester.pumpAndSettle();
    expect(find.text('直接退出会停止正在运行的端口转发。'), findsOneWidget);
    await tester.tapAt(const Offset(32, 200));
    await tester.pumpAndSettle();
    expect(find.byKey(closePrompt), findsNothing);
    expect(forward.runningServiceCount, 1);

    final proxy = Get.find<GlobalDynamicProxyController>();
    proxy.phase.value = GlobalProxyPhase.running;
    final mcp = Get.find<McpServerController>();
    await mcp.setEnabled(true);
    expect(Get.find<SessionController>().sessions, isEmpty);
    appWindow.requestClose();
    await tester.pumpAndSettle();
    expect(find.text('直接退出会停止正在运行的动态代理、端口转发、本地 MCP 服务。'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    final sessions = Get.find<SessionController>();
    for (final id in ['gui-a', 'gui-b']) {
      sessions.sessions.add(
        Session(
          id: id,
          host: Host(id: id, name: id, hostname: '$id.test'),
          phase: SessionPhase.ready,
          x11Status: X11Status.ready,
        ),
      );
    }
    appWindow.requestClose();
    await tester.pumpAndSettle();
    expect(
      find.text('直接退出会停止正在运行的动态代理、端口转发、X11 转发、本地 MCP 服务。'),
      findsOneWidget,
    );
    expect(proxy.isRunning, isTrue);
    expect(forward.runningServiceCount, 1);
    expect(mcp.running.value, isTrue);
    await tester.tap(find.byKey(quitNow));
    await settleMcpExit(tester);
    expect(proxy.isRunning, isFalse);
    expect(forward.runningServiceCount, 0);
    expect(sessions.sessions, isEmpty);
    expect(mcp.running.value, isFalse);
    expect(systemTray.disposed, isTrue);
    expect(nativeWindowCalls, ['destroy']);
    expect(appWindow.calls, isNot(contains('hide')));
    expect(repo.minimizeToTrayOnClose, isFalse);
  }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

  testWidgets('会话代理运行时开启托盘保存失败会保留窗口和代理，可重试关闭', (tester) async {
    final repo = _PendingTraySettings();
    await pumpShell(tester, settingsRepository: repo);
    final sessions = Get.find<SessionController>();
    for (final id in ['proxy-1', 'proxy-2']) {
      sessions.sessions.add(
        Session(
          id: id,
          host: Host(id: id, name: id, hostname: 'proxy.test'),
          kind: SessionKind.dynamicProxy,
          phase: SessionPhase.ready,
        ),
      );
    }
    appWindow.requestClose();
    await tester.pumpAndSettle();
    expect(find.text('直接退出会停止正在运行的动态代理。'), findsOneWidget);
    await tester.tap(find.byKey(enableTray));
    await tester.pump();
    repo.saving.completeError(StateError('failed'));
    await tester.pumpAndSettle();
    expect(find.text('保存失败，请重试'), findsOneWidget);
    expect(appWindow.visible, isTrue);
    expect(repo.minimizeToTrayOnClose, isFalse);
    expect(Get.find<SettingsController>().minimizeToTrayOnClose.value, isFalse);
    expect(sessions.sessions, hasLength(2));
    expect(systemTray.disposed, isFalse);
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    appWindow.requestClose();
    await tester.pumpAndSettle();
    expect(find.byKey(closePrompt), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
  });

  testWidgets('全局代理单独运行时最小化的窗口先恢复，直接退出仍保留退出清理失败提示', (tester) async {
    await pumpShell(tester, failingAgent: true);
    final proxy = Get.find<GlobalDynamicProxyController>();
    proxy.phase.value = GlobalProxyPhase.running;
    appWindow.emitMinimized(true);
    appWindow.requestClose();
    await tester.pumpAndSettle();
    expect(appWindow.calls, contains('show'));
    expect(find.text('直接退出会停止正在运行的动态代理。'), findsOneWidget);
    await tester.tap(find.byKey(quitNow));
    await tester.pumpAndSettle();
    expect(find.byKey(closePrompt), findsNothing);
    expect(find.text('Agent 数据尚未保存'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(proxy.isRunning, isTrue);
    expect(appWindow.calls, isNot(contains('destroy')));
    expect(systemTray.disposed, isFalse);
  });

  testWidgets('仅打开工具页、代理和 X11 转发尚未就绪时关闭不提示', (tester) async {
    await pumpShell(tester);
    final sessions = Get.find<SessionController>();
    sessions.openGlobalPortForward();
    sessions.openGlobalDynamicProxy();
    sessions.openX11Center();
    sessions.sessions.add(
      const Session(
        id: 'gui',
        host: Host(id: 'gui', name: 'GUI', hostname: 'gui.test'),
        phase: SessionPhase.ready,
        x11Status: X11Status.requesting,
      ),
    );
    Get.find<GlobalDynamicProxyController>().phase.value =
        GlobalProxyPhase.starting;
    appWindow.requestClose();
    await tester.pumpAndSettle();
    expect(find.byKey(closePrompt), findsNothing);
    expect(appWindow.calls, contains('destroy'));
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('未开启关闭最小化时，托盘菜单明确退出不再询问是否开启托盘', (tester) async {
    await pumpShell(tester);
    final mcp = Get.find<McpServerController>();
    await mcp.setEnabled(true);
    systemTray.emitMenuItemSelected(SystemTrayController.actionQuit);
    await settleMcpExit(tester);
    expect(find.byKey(closePrompt), findsNothing);
    expect(mcp.running.value, isFalse);
    expect(appWindow.calls, contains('destroy'));
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('开启关闭最小化到托盘后，关闭窗口隐藏到托盘且保留会话与 MCP，可通过托盘恢复或真正退出', (tester) async {
    final repo = InMemorySettingsRepository(minimizeToTrayOnClose: true);
    await pumpShell(tester, settingsRepository: repo);

    final sessions = Get.find<SessionController>();
    final mcp = Get.find<McpServerController>();
    await mcp.setEnabled(true);
    sessions.sessions.add(
      Session(
        id: 'fwd-bg',
        host: const Host(id: 'gw-bg', name: '后台网关', hostname: 'gw.test'),
        kind: SessionKind.portForward,
        phase: SessionPhase.ready,
        terminal: Terminal(),
      ),
    );
    await tester.pumpAndSettle();

    appWindow.requestClose();
    await tester.pumpAndSettle();

    expect(appWindow.visible, isFalse);
    expect(appWindow.calls, contains('hide'));
    expect(appWindow.calls, isNot(contains('destroy')));
    expect(nativeWindowCalls, isNot(contains('destroy')));
    expect(sessions.sessions, hasLength(1));
    expect(mcp.running.value, isTrue);
    expect(systemTray.backgroundModes.last, isTrue);
    expect(
      systemTray.latestState!.items.first.id,
      SystemTrayController.actionShowWindow,
    );

    // 点击托盘图标重新显示主窗口。
    systemTray.emitIconActivated();
    await tester.pumpAndSettle();

    expect(appWindow.visible, isTrue);
    expect(appWindow.calls, contains('show'));
    expect(systemTray.backgroundModes.last, isFalse);
    expect(
      systemTray.latestState!.items.first.id,
      SystemTrayController.actionHideWindow,
    );

    // 再次隐藏后通过托盘菜单「退出 PagaShell」真正退出。
    systemTray.emitMenuItemSelected(SystemTrayController.actionHideWindow);
    await tester.pumpAndSettle();
    expect(appWindow.visible, isFalse);

    systemTray.emitMenuItemSelected(SystemTrayController.actionQuit);
    await settleMcpExit(tester);

    expect(mcp.running.value, isFalse);
    expect(sessions.sessions, isEmpty);
    expect(systemTray.disposed, isTrue);
    expect(appWindow.calls, contains('destroy'));
    expect(tester.takeException(), isNull);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('后台托盘态退出遇 Agent 保存失败或系统代理恢复失败时自动唤起窗口提示', (tester) async {
    final repo = InMemorySettingsRepository(minimizeToTrayOnClose: true);
    await pumpShell(
      tester,
      settingsRepository: repo,
      failingAgent: true,
      platform: TargetPlatform.macOS,
    );

    appWindow.requestClose();
    await tester.pumpAndSettle();
    expect(appWindow.visible, isFalse);

    systemTray.emitMenuItemSelected(SystemTrayController.actionQuit);
    await tester.pumpAndSettle();

    expect(appWindow.visible, isTrue);
    expect(find.text('Agent 数据尚未保存'), findsOneWidget);
    expect(appWindow.calls, isNot(contains('destroy')));

    await tester.tap(find.byKey(const ValueKey('agent-exit-without-saving')));
    await tester.pumpAndSettle();
    expect(appWindow.calls, contains('destroy'));
    expect(systemTray.disposed, isTrue);
  });

  testWidgets('后台托盘态退出遇系统代理恢复失败时唤起窗口，确认后可退出', (tester) async {
    final repo = InMemorySettingsRepository(minimizeToTrayOnClose: true);
    final sessions = _ProxyRestoreFailSessions();
    await pumpShell(
      tester,
      settingsRepository: repo,
      sessions: sessions,
      platform: TargetPlatform.macOS,
    );

    appWindow.requestClose();
    await tester.pumpAndSettle();
    expect(appWindow.visible, isFalse);

    systemTray.emitMenuItemSelected(SystemTrayController.actionQuit);
    await tester.pumpAndSettle();

    expect(appWindow.visible, isTrue);
    expect(find.text('恢复系统代理失败，请重试停止代理'), findsOneWidget);
    expect(find.textContaining('浏览器等应用无法联网'), findsOneWidget);
    expect(appWindow.calls, isNot(contains('destroy')));

    await tester.tap(
      find.byKey(const ValueKey('exit-with-incomplete-cleanup')),
    );
    await tester.pumpAndSettle();
    expect(appWindow.calls, contains('destroy'));
    expect(systemTray.disposed, isTrue);
  });

  testWidgets('macOS Dock 重开事件同步恢复后台托盘状态', (tester) async {
    final repo = InMemorySettingsRepository(minimizeToTrayOnClose: true);
    await pumpShell(
      tester,
      settingsRepository: repo,
      platform: TargetPlatform.macOS,
    );

    appWindow.requestClose();
    await tester.pumpAndSettle();
    expect(Get.find<SystemTrayController>().windowHiddenInTray.value, isTrue);

    const codec = StandardMethodCodec();
    await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .handlePlatformMessage(
          windowChannel.name,
          codec.encodeMethodCall(const MethodCall('windowReopened')),
          (_) {},
        );
    await tester.pumpAndSettle();

    expect(Get.find<SystemTrayController>().windowHiddenInTray.value, isFalse);
    expect(
      systemTray.latestState!.items.first.id,
      SystemTrayController.actionHideWindow,
    );
  });
}
