import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/forward/global_port_forward_controller.dart';
import 'package:pagashell/application/gateways/gateway_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/domain/entities/forward_port.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';
import 'package:pagashell/presentation/components/app_icon.dart';
import 'package:pagashell/presentation/forward/port_forward_center_panel.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../support/fake_app_window.dart';
import '../support/in_memory_binding.dart';

class _CountingSecretStore extends InMemorySecretStore {
  int reads = 0;

  @override
  Future<String?> read(String ref) {
    reads++;
    return super.read(ref);
  }
}

class _WidgetForwardSession implements SshEngineSession, PortForwardSession {
  bool closed = false;
  List<ForwardPort> startedPorts = const [];
  final events = StreamController<PortForwardEvent>();

  @override
  Stream<PortForwardEvent> startPortForwards(List<ForwardPort> ports) async* {
    startedPorts = List.unmodifiable(ports);
    events.add(const PortForwardEvent(kind: 'ready'));
    await for (final event in events.stream) {
      yield event;
    }
  }

  @override
  void write(String data) {}

  @override
  void resizeTerminal(int width, int height) {}

  @override
  Future<List<SftpDirEntry>> listDir(String path) async => const [];

  @override
  Future<String> canonicalize(String path) async => path;

  @override
  Stream<SftpTransferProgress> download(String remotePath, String localPath) =>
      const Stream.empty();

  @override
  Stream<SftpTransferProgress> upload(String localPath, String remotePath) =>
      const Stream.empty();

  @override
  Future<void> createDir(String path) async {}

  @override
  Future<void> rename(String oldPath, String newPath) async {}

  @override
  Future<void> remove(String path, {required bool isDir}) async {}

  @override
  Future<void> close() async {
    closed = true;
    if (!events.isClosed) unawaited(events.close());
  }
}

class _WidgetForwardEngine implements SshEngine {
  final sessions = <String, _WidgetForwardSession>{};
  final gatewaysUsed = <String, SshGateway?>{};

  @override
  Future<SshEngineSession> connect(
    Host host,
    SshCredentials credentials, {
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
  }) async {
    gatewaysUsed[host.id] = gateway;
    final session = _WidgetForwardSession();
    sessions[host.id] = session;
    return session;
  }
}

void main() {
  tearDown(Get.reset);

  testWidgets('顶栏直达端口转发中心默认为空，支持添加 SSH 服务、侧栏跳转、跨服务搜索冲突、运行中禁移出、独立启停与关标签保活', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final engine = _WidgetForwardEngine();
    final appWindow = FakeAppWindow();
    final secretStore = InMemorySecretStore();

    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(
          sshEngine: engine,
          appWindow: appWindow,
          secretStore: secretStore,
        ),
      ),
    );
    await tester.pumpAndSettle();

    final gateways = Get.find<GatewayController>();
    const jumpGw = Host(
      id: 'gw-jump',
      name: '研发跳板',
      hostname: 'jump.example.test',
      username: 'jump',
    );
    await gateways.save(jumpGw);
    await gateways.savePassword(jumpGw.id, 'gw-secret');

    final hosts = Get.find<HostController>();
    const svcA = Host(
      id: 'svc-a',
      name: '研发数据库机',
      hostname: 'db-dev.example.test',
      username: 'ops',
      gatewayId: 'gw-jump',
    );
    const svcB = Host(
      id: 'svc-b',
      name: '测试应用机',
      hostname: 'app-qa.example.test',
      username: 'ops',
    );
    const svcRdp = Host(
      id: 'svc-rdp',
      name: 'Windows 桌面',
      hostname: 'win.example.test',
      port: 3389,
      username: 'admin',
      serviceType: ServiceType.rdp,
    );
    await hosts.save(svcA);
    await hosts.savePassword(svcA.id, 'svc-a-secret');
    await hosts.save(svcB);
    await hosts.savePassword(svcB.id, 'svc-b-secret');
    await hosts.save(svcRdp);
    await tester.pumpAndSettle();

    final globalForward = Get.find<GlobalPortForwardController>();
    await globalForward.ready;
    await tester.pumpAndSettle();

    // 侧栏网关悬停不再展示端口转发按钮。
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(
      tester.getCenter(find.byKey(const ValueKey('sidebar-host-row-gw-jump'))),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('gateway-quick-forward-gw-jump')),
      findsNothing,
    );

    // 顶栏端口转发图标应居中对齐，点击直接打开「端口转发中心」页签。
    final forwardButton = find.byKey(
      const ValueKey('global-forward-header-button'),
    );
    final forwardIcon = find.descendant(
      of: forwardButton,
      matching: find.byType(AppIcon),
    );
    final buttonCenter = tester.getCenter(forwardButton);
    final iconCenter = tester.getCenter(forwardIcon);
    expect((iconCenter.dx - buttonCenter.dx).abs(), lessThan(0.5));
    expect((iconCenter.dy - buttonCenter.dy).abs(), lessThan(0.5));

    await tester.tap(forwardButton);
    await tester.pumpAndSettle();
    expect(find.byType(PortForwardCenterPanel), findsOneWidget);
    expect(find.text('端口转发中心'), findsNWidgets(2));
    expect(globalForward.orderedServices, isEmpty);
    expect(find.text('从左侧「服务」栏拖拽 SSH 服务到此处'), findsOneWidget);

    // 点击「添加服务」弹层宽度保持紧凑（不撑满整屏），且不包含远程桌面服务。
    final addButton = find.byKey(const ValueKey('global-forward-add-service'));
    await tester.tap(addButton);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final popover = find.byKey(
      const ValueKey('global-forward-add-service-popover'),
    );
    expect(popover, findsOneWidget);
    expect(tester.getRect(popover).width, inInclusiveRange(200, 280));
    expect(
      find.byKey(const ValueKey('global-forward-pick-svc-svc-rdp')),
      findsNothing,
    );
    await tester.tap(
      find.byKey(const ValueKey('global-forward-pick-svc-svc-a')),
    );
    await tester.pumpAndSettle();
    expect(globalForward.orderedServices.map((h) => h.id), ['svc-a']);
    expect(find.text('经 研发跳板'), findsOneWidget);

    // 从侧栏悬停点击 svc-b 的快捷端口转发按钮，自动加入并定位展开 svc-b。
    await mouse.moveTo(
      tester.getCenter(find.byKey(const ValueKey('sidebar-host-row-svc-b'))),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('host-quick-forward-svc-b')));
    await tester.pumpAndSettle();
    expect(globalForward.orderedServices.map((h) => h.id), ['svc-a', 'svc-b']);

    // 独立配置两服务的映射，检测到 13306 跨服务冲突。
    await globalForward.updateServicePorts('svc-a', const [
      ForwardPort(localPort: 13306, targetPort: 3306, note: '研发 MySQL'),
    ]);
    await globalForward.updateServicePorts('svc-b', const [
      ForwardPort(localPort: 13306, targetPort: 3306, note: '测试 MySQL'),
      ForwardPort(localPort: 16379, targetPort: 6379, note: '测试 Redis'),
    ]);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('global-forward-conflict-summary')),
      findsOneWidget,
    );
    expect(find.text('1 处跨服务端口冲突'), findsOneWidget);

    // 全局搜索按端口/备注跨服务过滤（只保留匹配的测试应用机）。
    await tester.enterText(
      find.byKey(const ValueKey('global-forward-search')),
      '16379',
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('global-forward-svc-svc-b')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('global-forward-svc-svc-a')),
      findsNothing,
    );
    await tester.enterText(
      find.byKey(const ValueKey('global-forward-search')),
      '',
    );
    await tester.pumpAndSettle();

    // 独立启动 svc-a 端口转发（经跳板网关 gw-jump 连接）。
    await tester.tap(
      find.byKey(const ValueKey('global-forward-svc-start-svc-a')),
    );
    await tester.pumpAndSettle();
    expect(globalForward.runningServiceCount, 1);
    expect(globalForward.runningMappingCount, 1);
    expect(engine.gatewaysUsed['svc-a']?.host.id, 'gw-jump');

    // 启用中的服务不允许移出端口转发中心（移出按钮禁用，点击无效果）。
    await tester.tap(
      find.byKey(const ValueKey('global-forward-svc-remove-svc-a')),
    );
    await tester.pumpAndSettle();
    expect(globalForward.orderedServices.map((h) => h.id), ['svc-a', 'svc-b']);
    expect(globalForward.runningServiceCount, 1);

    // 关闭「端口转发中心」页签保持后台运行，不弹关闭确认。
    await tester.tap(
      find.byKey(
        const ValueKey(
          'session-tab-close-${SessionController.globalPortForwardSessionId}',
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(Get.find<SessionController>().sessions, isEmpty);
    expect(globalForward.runningServiceCount, 1);
    expect(engine.sessions['svc-a']!.closed, isFalse);

    // 重新点击顶栏图标回到中心并点击「全部停止」。
    await tester.tap(forwardButton);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('global-forward-stop-all')));
    await tester.pumpAndSettle();
    expect(globalForward.runningServiceCount, 0);
    expect(engine.sessions['svc-a']!.closed, isTrue);

    // 移出 svc-b，侧栏服务保留。
    await tester.tap(
      find.byKey(const ValueKey('global-forward-svc-remove-svc-b')),
    );
    await tester.pumpAndSettle();
    expect(globalForward.orderedServices.map((h) => h.id), ['svc-a']);
    expect(hosts.hosts.map((h) => h.id), ['svc-a', 'svc-b', 'svc-rdp']);
  });

  testWidgets('网关右键无端口转发菜单，SSH 服务右键打开端口转发中心且不读取密文', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final engine = _WidgetForwardEngine();
    final secrets = _CountingSecretStore();
    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(sshEngine: engine, secretStore: secrets),
        platform: TargetPlatform.macOS,
      ),
    );
    await tester.pumpAndSettle();

    const gateway = Host(
      id: 'gw-1',
      name: 'Operations gateway',
      hostname: 'jump.example.test',
    );
    const service = Host(
      id: 'svc-1',
      name: 'Database server',
      hostname: 'db.example.test',
      gatewayId: 'gw-1',
    );
    await Get.find<GatewayController>().save(gateway);
    await Get.find<HostController>().save(service);
    await tester.pumpAndSettle();
    secrets.reads = 0;

    // 网关右键无「端口转发」菜单。
    await tester.tap(find.text(gateway.name), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    expect(find.widgetWithText(shadcn.MenuButton, '端口转发'), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();

    // SSH 服务右键点击「端口转发」打开单例中心页签、加入该服务且不读密文。
    await tester.tap(find.text(service.name), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    expect(find.widgetWithText(shadcn.MenuButton, '端口转发'), findsOneWidget);
    await tester.tap(find.text('端口转发'));
    await tester.pumpAndSettle();

    final sessions = Get.find<SessionController>();
    expect(
      sessions.sessions.single.id,
      SessionController.globalPortForwardSessionId,
    );
    expect(sessions.sessions.single.phase, SessionPhase.closed);
    expect(secrets.reads, 0);
    expect(engine.sessions, isEmpty);
    expect(find.byType(PortForwardCenterPanel), findsOneWidget);
    expect(
      find.byKey(ValueKey('global-forward-svc-${service.id}')),
      findsOneWidget,
    );
  });
}
