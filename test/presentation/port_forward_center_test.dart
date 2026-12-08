import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/folders/folder_controller.dart';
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
import 'package:pagashell/presentation/localization/app_translations.dart';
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
    final folder = await Get.find<FolderController>().create(name: '研发服务目录');
    final svcA = Host(
      id: 'svc-a',
      name: '研发数据库机',
      hostname: 'db-dev.example.test',
      username: 'ops',
      gatewayId: 'gw-jump',
      folderId: folder.id,
    );
    const svcB = Host(
      id: 'svc-b',
      name: '测试应用机',
      hostname: 'app-qa.example.test',
      username: 'ops',
    );
    final svcRdp = Host(
      id: 'svc-rdp',
      name: 'Windows 桌面',
      hostname: 'win.example.test',
      port: 3389,
      username: 'admin',
      serviceType: ServiceType.rdp,
      folderId: folder.id,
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
    expect(find.text('端口转发'), findsNWidgets(2));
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
    final folderRow = find.byKey(
      ValueKey('global-forward-add-service-folder-${folder.id}'),
    );
    final svcAOption = find.byKey(
      const ValueKey('global-forward-pick-svc-svc-a'),
    );
    expect(svcAOption, findsNothing);
    await tester.tap(folderRow);
    await tester.pump();
    expect(
      find.byKey(const ValueKey('global-forward-pick-svc-svc-rdp')),
      findsNothing,
    );
    await tester.tap(svcAOption);
    await tester.pumpAndSettle();
    expect(globalForward.orderedServices.map((h) => h.id), ['svc-a']);
    expect(find.text('经 研发跳板'), findsOneWidget);
    await tester.tap(addButton);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(folderRow, findsNothing);
    await tester.tap(addButton);
    await tester.pumpAndSettle();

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
      ForwardPort.local(localPort: 13306, targetPort: 3306, note: '研发 MySQL'),
    ]);
    await globalForward.updateServicePorts('svc-b', const [
      ForwardPort.local(localPort: 13306, targetPort: 3306, note: '测试 MySQL'),
      ForwardPort.local(localPort: 16379, targetPort: 6379, note: '测试 Redis'),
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

  testWidgets(
    '端口转发中心清晰区分本地转发 (-L) 与远程转发 (-R)、支持同号独立配置、方向筛选、GatewayPorts 提示及复制地址',
    (tester) async {
      tester.view.physicalSize = const Size(1440, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      String? copiedText;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              final args = call.arguments as Map<Object?, Object?>;
              copiedText = args['text'] as String?;
            }
            return null;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null),
      );

      final engine = _WidgetForwardEngine();
      await tester.pumpWidget(
        PagaShellApp(
          binding: InMemoryBinding(
            sshEngine: engine,
            secretStore: InMemorySecretStore(),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final hosts = Get.find<HostController>();
      const svcA = Host(
        id: 'svc-a',
        name: '研发应用机',
        hostname: '2001:db8::1',
        username: 'ops',
      );
      const svcB = Host(
        id: 'svc-b',
        name: '纯本地库',
        hostname: 'db-only.example.test',
        username: 'ops',
      );
      const svcC = Host(id: 'svc-c', name: '新服务', hostname: 'new.example.test');
      await hosts.save(svcA);
      await hosts.savePassword(svcA.id, 'secret-a');
      await hosts.save(svcB);
      await hosts.savePassword(svcB.id, 'secret-b');
      await hosts.save(svcC);

      final globalForward = Get.find<GlobalPortForwardController>();
      await globalForward.ready;
      await globalForward.addService(svcA.id);
      await globalForward.addService(svcB.id);
      // svcA 同时配置相同端口 8080 的本地转发与远程转发，且远程转发监听 0.0.0.0；
      // svcB 仅配置本地转发 5432。
      await globalForward.updateServicePorts(svcA.id, const [
        ForwardPort.local(localPort: 8080, targetPort: 80, note: '本地看远端'),
        ForwardPort.remote(
          remotePort: 8080,
          bindHost: ForwardPort.anyBindHost,
          targetPort: 3000,
          note: '远端连本机',
        ),
      ]);
      await globalForward.updateServicePorts(svcB.id, const [
        ForwardPort.local(localPort: 5432, targetPort: 5432),
      ]);

      final sessions = Get.find<SessionController>();
      sessions.openGlobalPortForward();
      await tester.pumpAndSettle();

      // 默认展开单一或全部检查：先展开 svcA。
      await tester.tap(
        find.byKey(const ValueKey('global-forward-svc-expand-svc-a')),
      );
      await tester.pumpAndSettle();

      // 卡片头区分显示「本地 1」「远程 1」徽章，无跨服务冲突。
      expect(find.text('本地 1'), findsWidgets);
      expect(find.text('远程 1'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('global-forward-conflict-summary')),
        findsNothing,
      );

      // 两个独立分区均可见，含各自的流量方向说明、GatewayPorts 提示与添加按钮。
      expect(
        find.byKey(const ValueKey('global-forward-section-local-svc-a')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('global-forward-section-remote-svc-a')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('global-forward-add-local-svc-a')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('global-forward-add-remote-svc-a')),
        findsOneWidget,
      );
      expect(
        find.textContaining('GatewayPorts yes/clientspecified'),
        findsOneWidget,
      );
      expect(find.textContaining('远端监听地址是请求值'), findsOneWidget);

      // 本地地址仍为回环地址，远端 IPv6 地址带方括号。
      await tester.tap(
        find.byKey(const ValueKey('global-forward-copy-svc-a-8080')),
      );
      await tester.pump();
      expect(copiedText, '127.0.0.1:8080');
      await tester.pump(const Duration(seconds: 2));

      await tester.tap(
        find.byKey(const ValueKey('global-forward-copy-remote-svc-a-8080')),
      );
      await tester.pump();
      expect(copiedText, '[2001:db8::1]:8080');
      await tester.pump(const Duration(seconds: 2));

      // 通过界面按钮在 svcA 再新增一条远程转发（19000 -> 9000），验证持久化且不与本地冲突。
      await tester.tap(
        find.byKey(const ValueKey('global-forward-add-remote-svc-a')),
      );
      await tester.pumpAndSettle();
      // 新增的远程行位于 _rows index 2。
      await tester.enterText(
        find.byKey(const ValueKey('global-forward-local-svc-a-2')),
        '19000',
      );
      await tester.enterText(
        find.byKey(const ValueKey('global-forward-target-svc-a-2')),
        '9000',
      );
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      expect(globalForward.portsOf('svc-a').where((p) => p.isRemote).length, 2);

      // 切换顶部「远程 -R」筛选：仅保留含远程转发的 svcA，隐藏只有本地转发的 svcB 与本地分区。
      await tester.tap(
        find.byKey(const ValueKey('global-forward-filter-remote')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('global-forward-svc-svc-a')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('global-forward-svc-svc-b')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('global-forward-section-local-svc-a')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('global-forward-section-remote-svc-a')),
        findsOneWidget,
      );

      // 添加服务时保留远程筛选和搜索，仍能在新卡片中创建第一条远程规则。
      final search = find.byKey(const ValueKey('global-forward-search'));
      await tester.enterText(search, '19000');
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('global-forward-add-service')),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(
        find.byKey(const ValueKey('global-forward-pick-svc-svc-c')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('global-forward-section-local-svc-c')),
        findsNothing,
      );
      final addRemote = find.byKey(
        const ValueKey('global-forward-add-remote-svc-c'),
      );
      expect(addRemote, findsOneWidget);
      await tester.ensureVisible(addRemote);
      await tester.tap(addRemote);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('global-forward-local-svc-c-0')),
        '19001',
      );
      await tester.enterText(
        find.byKey(const ValueKey('global-forward-target-svc-c-0')),
        '9001',
      );
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pumpAndSettle();
      expect(globalForward.portsOf(svcC.id), const [
        ForwardPort.remote(remotePort: 19001, targetPort: 9001),
      ]);
      await tester.enterText(search, '');
      await tester.pumpAndSettle();

      // 切换为「本地 -L」筛选：svcA 与 svcB 均出现，仅显示本地分区。
      await tester.tap(
        find.byKey(const ValueKey('global-forward-filter-local')),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('global-forward-svc-svc-a')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('global-forward-svc-svc-b')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('global-forward-section-remote-svc-a')),
        findsNothing,
      );

      // 切换回「全部」并确认界面不显示 -L / -R，再切英文语言验证核心本地化文案。
      await tester.tap(find.byKey(const ValueKey('global-forward-filter-all')));
      await tester.pumpAndSettle();
      expect(find.textContaining('-L'), findsNothing);
      expect(find.textContaining('-R'), findsNothing);
      unawaited(Get.updateLocale(AppTranslations.englishLocale));
      await tester.pumpAndSettle();
      expect(find.text('Local Forward'), findsWidgets);
      expect(find.text('Remote Forward'), findsWidgets);
      expect(find.textContaining('-L'), findsNothing);
      expect(find.textContaining('-R'), findsNothing);
      expect(find.text('Add Local Forward'), findsWidgets);
      expect(find.text('Add Remote Forward'), findsWidgets);
      unawaited(Get.updateLocale(AppTranslations.defaultLocale));
      await tester.pumpAndSettle();
    },
  );

  testWidgets('端口转发中心卡片展示多级跳板完整链路标签并通过嵌套网关建立转发', (tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final engine = _WidgetForwardEngine();
    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(
          sshEngine: engine,
          secretStore: InMemorySecretStore(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final gateways = Get.find<GatewayController>();
    const outerGw = Host(
      id: 'gw-page',
      name: 'Page 入口',
      hostname: 'relay.example.test',
      port: 7443,
      gatewayType: GatewayType.page,
      pageClientId: 'office',
    );
    const innerGw = Host(
      id: 'gw-inner',
      name: '研发跳板',
      hostname: '10.0.0.2',
      username: 'jump',
      gatewayId: 'gw-page',
    );
    await gateways.save(outerGw);
    await gateways.savePassword(outerGw.id, 'page-token');
    await gateways.save(innerGw);
    await gateways.savePassword(innerGw.id, 'inner-secret');

    final hosts = Get.find<HostController>();
    const svc = Host(
      id: 'svc-chained',
      name: '内网数据库',
      hostname: '10.0.0.10',
      username: 'ops',
      gatewayId: 'gw-inner',
    );
    await hosts.save(svc);
    await hosts.savePassword(svc.id, 'svc-secret');

    final globalForward = Get.find<GlobalPortForwardController>();
    await globalForward.ready;
    await globalForward.addService(svc.id);
    await globalForward.updateServicePorts(svc.id, const [
      ForwardPort.local(localPort: 15432, targetPort: 5432),
    ]);
    Get.find<SessionController>().openGlobalPortForward();
    await tester.pumpAndSettle();

    expect(find.text('经 Page 入口 → 研发跳板'), findsOneWidget);

    await tester.tap(
      find.byKey(const ValueKey('global-forward-svc-start-svc-chained')),
    );
    await tester.pumpAndSettle();

    expect(globalForward.runningServiceCount, 1);
    final usedGateway = engine.gatewaysUsed[svc.id];
    expect(usedGateway, isNotNull);
    expect(usedGateway!.chain.map((g) => g.host.id).toList(), [
      'gw-page',
      'gw-inner',
    ]);
    expect(usedGateway.chain.first.host.gatewayType, GatewayType.page);
    expect(usedGateway.chain.first.credentials.password, 'page-token');
    expect(usedGateway.chain.last.credentials.password, 'inner-secret');
  });
}
