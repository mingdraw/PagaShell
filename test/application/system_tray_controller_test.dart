import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/ai/ai_settings_controller.dart';
import 'package:pagashell/application/forward/global_port_forward_controller.dart';
import 'package:pagashell/application/gateways/gateway_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/identities/identity_controller.dart';
import 'package:pagashell/application/mcp/mcp_server_controller.dart';
import 'package:pagashell/application/proxy/global_dynamic_proxy_controller.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/application/tray/system_tray_controller.dart';
import 'package:pagashell/domain/entities/forward_port.dart';
import 'package:pagashell/domain/entities/global_dynamic_proxy_config.dart';
import 'package:pagashell/domain/entities/global_port_forward_config.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/proxy_config.dart';
import 'package:pagashell/domain/mcp/mcp_server_transport.dart';
import 'package:pagashell/domain/proxy/dynamic_proxy_engine.dart';
import 'package:pagashell/domain/proxy/proxy_tun.dart';
import 'package:pagashell/domain/proxy/system_proxy.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/domain/ssh/x11_forwarding.dart';
import 'package:pagashell/domain/tray/system_tray.dart';
import 'package:pagashell/infrastructure/db/in_memory_folder_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_tree_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_identity_folder_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_identity_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_identity_tree_repository.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';
import 'package:pagashell/presentation/localization/app_translations.dart';

import '../support/fake_system_tray.dart';
import '../support/in_memory_ai_settings_repository.dart';
import '../support/in_memory_settings_repository.dart';

class _StubEngine extends Fake implements SshEngine {}

class _FakeTrayGatewaySession implements ProxyGatewaySession {
  final _done = Completer<void>();

  @override
  Future<void> get done => _done.future;

  @override
  Future<void> close() async {
    if (!_done.isCompleted) _done.complete();
  }
}

class _FakeTrayGlobalProxySession implements GlobalDynamicProxySession {
  final _done = Completer<void>();

  @override
  Future<void> get done => _done.future;

  @override
  Future<ProxyTrafficSnapshot?> readTraffic() async => null;

  @override
  Future<void> updateRoutes(
    GlobalDynamicProxyConfig config, {
    required List<ProxyGatewayRoute> gateways,
    UpstreamProxyConfig? upstream,
    bool tunActive = false,
    Map<String, List<String>> tunControlAddresses = const {},
  }) async {}

  @override
  Future<void> close() async {
    if (!_done.isCompleted) _done.complete();
  }
}

class _FakeTrayGlobalProxyEngine implements GlobalDynamicProxyEngine {
  @override
  Future<ProxyGatewaySession> connectSshGateway(
    SshGateway gateway, {
    List<String> directAddresses = const [],
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
  }) async => _FakeTrayGatewaySession();

  @override
  Future<GlobalDynamicProxySession> startGlobalProxy(
    GlobalDynamicProxyConfig config, {
    required List<ProxyGatewayRoute> gateways,
    UpstreamProxyConfig? upstream,
    bool tunActive = false,
    Map<String, List<String>> tunControlAddresses = const {},
  }) async => _FakeTrayGlobalProxySession();
}

class _FakeTraySystemProxy implements SystemProxy, SystemProxyLease {
  bool active = false;

  @override
  UpstreamProxyConfig? get chainedUpstream => null;

  @override
  Future<UpstreamProxyConfig?> inspectUpstream(ProxyConfig config) async =>
      null;

  @override
  SystemProxyLease createLease(ProxyConfig config) => this;

  @override
  Future<void> enable() async {
    active = true;
  }

  @override
  Future<void> restore() async {
    active = false;
  }
}

class _FakeTrayTun implements ProxyTun, ProxyTunLease {
  final _done = Completer<void>();
  bool active = false;

  @override
  Future<ProxyTunInstallation> inspectInstallation() async =>
      ProxyTunInstallation.installed;

  @override
  Future<void> install() async {}

  @override
  Future<void> uninstall() async {}

  @override
  Future<ProxyTunLease> prepare(ProxyConfig config) async => this;

  @override
  Future<ProxyTunLease> prepareGlobal(TunRoutingSpec spec) async => this;

  @override
  Future<Map<String, List<String>>> prepareControlHosts(
    Iterable<String> hosts,
  ) async => {
    for (final h in hosts) h: ['192.0.2.1'],
  };

  @override
  Future<void> enable({required Future<void> cancelled}) async {
    active = true;
  }

  @override
  Future<Map<String, List<String>>> reconfigure(
    TunRoutingSpec spec, {
    required Iterable<String> controlHosts,
  }) async => {
    for (final h in controlHosts) h: ['192.0.2.1'],
  };

  @override
  Future<void> get done => _done.future;

  @override
  Future<void> restore() async {
    active = false;
  }
}

class _FakeMcpHandle implements McpServerHandle {
  _FakeMcpHandle(this.port);

  @override
  final int port;

  final clients = StreamController<int>.broadcast();
  int _count = 0;

  void emitClients(int count) {
    _count = count;
    clients.add(count);
  }

  @override
  int get activeSessionCount => _count;

  @override
  Stream<int> get activeSessionCountStream => clients.stream;

  @override
  void notifyToolsListChanged() {}

  @override
  void updateToken(String token) {}

  @override
  Future<void> close() async {
    await clients.close();
  }
}

class _FakeMcpFactory implements McpServerFactory {
  bool failStart = false;
  _FakeMcpHandle? lastHandle;

  @override
  Future<void> changePort(int port, Future<void> Function() save) => save();

  @override
  Future<McpServerHandle> start({
    required int port,
    required String token,
    required McpServerDelegate delegate,
  }) async {
    if (failStart) {
      throw const McpServerException('MCP 服务端口已被占用或无权监听，请更换端口后重试');
    }
    return lastHandle = _FakeMcpHandle(port);
  }
}

class _TrackingSessionController extends SessionController {
  _TrackingSessionController() : super(engine: _StubEngine());

  final stoppedProxies = <String>[];
  final cleanupNeeded = <String>{};

  @override
  bool proxyNeedsCleanup(String id) => cleanupNeeded.contains(id);

  @override
  Future<void> stopProxy(String id) async {
    stoppedProxies.add(id);
    if (cleanupNeeded.contains(id)) return;
    final idx = sessions.indexWhere((s) => s.id == id);
    if (idx >= 0) {
      sessions[idx] = sessions[idx].copyWith(phase: SessionPhase.closed);
    }
  }
}

void main() {
  late FakeSystemTray tray;
  late InMemorySettingsRepository settingsRepo;
  late SettingsController settings;
  late _TrackingSessionController sessions;
  late _FakeMcpFactory mcpFactory;
  late McpServerController mcp;
  late SystemTrayController controller;
  final copied = <String>[];

  setUp(() async {
    Get.addTranslations(AppTranslations().keys);
    Get.locale = AppTranslations.defaultLocale;
    Get.fallbackLocale = AppTranslations.defaultLocale;

    tray = FakeSystemTray();
    settingsRepo = InMemorySettingsRepository();
    settings = SettingsController(repository: settingsRepo);
    await settings.ready;
    sessions = _TrackingSessionController();

    final secretStore = InMemorySecretStore();
    final aiSettings = AiSettingsController(
      repository: InMemoryAiSettingsRepository(),
      secretStore: secretStore,
    );
    await aiSettings.ready;

    final hostRepo = InMemoryHostRepository();
    final gatewayRepo = InMemoryHostRepository();
    final hosts = HostController(
      repository: hostRepo,
      secretStore: secretStore,
      treeRepository: InMemoryHostTreeRepository(
        folders: InMemoryFolderRepository(),
        hosts: hostRepo,
      ),
      sessions: sessions,
    );
    final gateways = GatewayController(
      repository: gatewayRepo,
      secretStore: secretStore,
      treeRepository: InMemoryHostTreeRepository(
        folders: InMemoryFolderRepository(),
        hosts: gatewayRepo,
      ),
      services: hostRepo,
      sessions: sessions,
    );
    final identities = IdentityController(
      repository: InMemoryIdentityRepository(
        services: hostRepo,
        gateways: gatewayRepo,
      ),
      secretStore: secretStore,
      treeRepository: InMemoryIdentityTreeRepository(
        folders: InMemoryIdentityFolderRepository(),
        identities: InMemoryIdentityRepository(
          services: hostRepo,
          gateways: gatewayRepo,
        ),
      ),
    );
    mcpFactory = _FakeMcpFactory();
    mcp = McpServerController(
      aiSettings: aiSettings,
      sessions: sessions,
      hosts: hosts,
      gateways: gateways,
      identities: identities,
      serverFactory: mcpFactory,
      autoStart: false,
    );
    await mcp.ready;
    copied.clear();
    controller = SystemTrayController(
      tray: tray,
      settings: settings,
      sessions: sessions,
      mcp: mcp,
      copyText: (text) async {
        copied.add(text);
        return true;
      },
    );
    controller.onInit();
    await Future<void>.delayed(Duration.zero);
  });

  tearDown(() async {
    await controller.disposeTray();
    mcp.onClose();
    sessions.onClose();
    settings.onClose();
    Get.reset();
    Get.clearTranslations();
  });

  test('空闲态菜单包含隐藏窗口、服务状态、快捷入口、关闭最小化勾选与退出', () {
    final state = controller.buildTrayState();
    expect(state.tooltip, 'PagaShell');
    expect(state.items.first.id, SystemTrayController.actionHideWindow);
    expect(state.items.first.label, '隐藏到托盘');
    expect(state.items.any((i) => i.label == '端口转发：未运行' && !i.enabled), isTrue);
    expect(state.items.any((i) => i.label == '动态代理：未运行' && !i.enabled), isTrue);

    final mcpMenu = state.items.firstWhere((i) => i.label == '本地 MCP 服务（已停止）');
    expect(mcpMenu.kind, SystemTrayMenuItemKind.submenu);
    expect(
      mcpMenu.children.any(
        (c) =>
            c.id == SystemTrayController.actionToggleMcp &&
            c.label == '启动本地 MCP 服务',
      ),
      isTrue,
    );

    final toggle = state.items.firstWhere(
      (i) => i.id == SystemTrayController.actionToggleMinimizeToTray,
    );
    expect(toggle.kind, SystemTrayMenuItemKind.checkbox);
    expect(toggle.checked, isFalse);
    expect(state.items.last.id, SystemTrayController.actionQuit);
  });

  test('任一后台服务就绪即点亮托盘绿点，最后一项停止后熄灭', () async {
    const host = Host(id: 'host', name: 'Host', hostname: 'host.test');
    final liveSessions = sessions.sessions;
    liveSessions.addAll(const [
      Session(id: 'ssh', host: host, phase: SessionPhase.ready),
      Session(id: 'proxy', host: host, kind: SessionKind.dynamicProxy),
    ]);

    Future<bool> badgeVisible() async {
      await Future<void>.delayed(Duration.zero);
      return tray.latestState!.hasActiveServices;
    }

    expect(await badgeVisible(), isFalse);

    liveSessions[1] = liveSessions[1].copyWith(phase: SessionPhase.ready);
    expect(await badgeVisible(), isTrue);

    await sessions.stopProxy('proxy');
    expect(await badgeVisible(), isFalse);

    await mcp.setEnabled(true);
    expect(await badgeVisible(), isTrue);

    await mcp.setEnabled(false);
    expect(await badgeVisible(), isFalse);
  });

  test('托盘绿点和关闭提醒只认已授权的 X11 终端，显示中断时保留授权', () async {
    const host = Host(id: 'x11', name: 'GUI', hostname: 'gui.test');
    sessions.openX11Center();
    const shell = Session(id: 'ssh', host: host, phase: SessionPhase.ready);
    sessions.sessions.add(shell);
    Future<void> check(Session session, bool active) async {
      sessions.sessions.last = session;
      await Future<void>.delayed(Duration.zero);
      expect(
        controller.runningServices.contains(BackgroundService.x11),
        active,
      );
      expect(tray.latestState!.hasActiveServices, active);
      expect(tray.latestState!.tooltip.contains('X11 转发'), active);
    }

    await check(shell, false);
    for (final status in X11Status.values) {
      await check(
        shell.copyWith(x11Status: status),
        status == X11Status.ready || status == X11Status.interrupted,
      );
    }
    final granted = shell.copyWith(x11Status: X11Status.ready);
    for (final phase in SessionPhase.values) {
      await check(granted.copyWith(phase: phase), phase == SessionPhase.ready);
    }
    await check(granted, true);
    await check(granted.copyWith(clearX11: true), false);
  });

  test('后台服务运行中时汇总 Tooltip 并生成动态代理、MCP 与会话子菜单', () async {
    sessions.sessions.addAll([
      const Session(
        id: 'proxy-1',
        host: Host(
          id: 'gw-2',
          name: '办公网关',
          hostname: 'office.example.test',
          proxyConfig: ProxyConfig(
            httpEnabled: true,
            httpPort: 18080,
            socks5Enabled: true,
            socks5Port: 1080,
            autoSystemProxy: true,
          ),
        ),
        kind: SessionKind.dynamicProxy,
        phase: SessionPhase.ready,
      ),
      const Session(
        id: 'sftp-1',
        host: Host(id: 'h-1', name: '日志服务器', hostname: 'logs.example.test'),
        kind: SessionKind.fileTransfer,
        phase: SessionPhase.ready,
      ),
    ]);
    await mcp.setEnabled(true);
    mcpFactory.lastHandle!.emitClients(2);
    await Future<void>.delayed(Duration.zero);
    sessions.openSettings();

    final state = controller.buildTrayState();
    expect(state.tooltip, 'PagaShell · 动态代理 1 · MCP :47321 · 会话 1');

    expect(state.items.any((i) => i.label == '端口转发：未运行' && !i.enabled), isTrue);

    final proxyMenu = state.items.firstWhere((i) => i.label == '动态代理（1 运行中）');
    expect(
      proxyMenu.children.first.label,
      '办公网关 (HTTP :18080 · SOCKS5 :1080 · 系统代理)',
    );
    expect(
      proxyMenu.children.any((c) => c.label == '系统代理：已启用' && !c.enabled),
      isTrue,
    );
    expect(
      proxyMenu.children.any((c) => c.label == '虚拟网卡模式：未启用' && !c.enabled),
      isTrue,
    );

    final mcpMenu = state.items.firstWhere(
      (i) => i.label == '本地 MCP 服务（运行中 :47321）',
    );
    expect(mcpMenu.children.first.label, '状态：运行中 · 2 个客户端');

    final activeMenu = state.items.firstWhere((i) => i.label == '活动会话（1）');
    expect(activeMenu.children.first.label, '日志服务器 (SFTP)');
  });

  test('隐藏到托盘后切换窗口菜单项与后台模式，英文环境完整翻译', () async {
    controller.setWindowHiddenInTray(true);
    await Future<void>.delayed(Duration.zero);
    expect(tray.backgroundModes.last, isTrue);

    final zhState = controller.buildTrayState();
    expect(zhState.tooltip, 'PagaShell · 后台运行中');
    expect(zhState.items.first.id, SystemTrayController.actionShowWindow);
    expect(zhState.items.first.label, '显示 PagaShell');

    Get.locale = AppTranslations.englishLocale;
    final enState = controller.buildTrayState();
    expect(enState.tooltip, 'PagaShell · Running in background');
    expect(enState.items.first.label, 'Show PagaShell');
    expect(enState.items.any((i) => i.label == 'Port Forwards: Idle'), isTrue);
    expect(enState.items.any((i) => i.label == 'Dynamic Proxy: Idle'), isTrue);
    expect(
      enState.items.any((i) => i.label == 'Minimize to tray on close'),
      isTrue,
    );
    expect(enState.items.last.label, 'Quit PagaShell');
  });

  test('托盘菜单操作可启停 MCP、复制地址、停止转发/代理并处理系统代理恢复失败', () async {
    final focused = <String>[];
    final errors = <String>[];
    final successes = <String>[];
    var shown = 0;
    controller.onFocusSession = (id) async => focused.add(id);
    controller.onShowWindow = () async => shown++;
    controller.onNoticeError = errors.add;
    controller.onNoticeSuccess = successes.add;

    await controller.handleMenuAction(SystemTrayController.actionToggleMcp);
    expect(mcp.running.value, isTrue);
    expect(successes, contains('本地 MCP 服务已启动'));

    await controller.handleMenuAction(
      SystemTrayController.actionCopyMcpEndpoint,
    );
    expect(copied, [mcp.endpointUrl]);

    await controller.handleMenuAction(SystemTrayController.actionToggleMcp);
    expect(mcp.running.value, isFalse);

    mcpFactory.failStart = true;
    await controller.handleMenuAction(SystemTrayController.actionToggleMcp);
    expect(shown, 1);
    expect(errors.last, contains('MCP 服务端口已被占用'));

    sessions.sessions.add(
      const Session(
        id: 'p1',
        host: Host(id: 'g2', name: 'GW2', hostname: 'g2.test'),
        kind: SessionKind.dynamicProxy,
        phase: SessionPhase.ready,
      ),
    );

    sessions.cleanupNeeded.add('p1');
    await controller.handleMenuAction(
      SystemTrayController.actionStopAllProxies,
    );
    expect(sessions.stoppedProxies, ['p1']);
    expect(focused, ['p1']);
    expect(errors.last, '恢复系统代理失败，请重试停止代理');

    await controller.handleMenuAction(
      SystemTrayController.actionToggleMinimizeToTray,
    );
    expect(settings.minimizeToTrayOnClose.value, isTrue);
    expect(settingsRepo.minimizeToTrayOnClose, isTrue);
  });

  test('动态代理子菜单展示系统代理与虚拟网卡模式启用状态，支持连接中与英文翻译', () {
    sessions.sessions.add(
      const Session(
        id: 'proxy-tun',
        host: Host(
          id: 'gw-tun',
          name: '华星开发机',
          hostname: 'dev.example.test',
          proxyConfig: ProxyConfig(
            httpEnabled: true,
            httpPort: 18080,
            socks5Enabled: true,
            socks5Port: 1080,
            autoSystemProxy: false,
            tunEnabled: true,
          ),
        ),
        kind: SessionKind.dynamicProxy,
        phase: SessionPhase.connecting,
      ),
    );

    final connectingMenu = controller.buildTrayState().items.firstWhere(
      (i) => i.label == '动态代理（1 运行中）',
    );
    expect(
      connectingMenu.children.first.label,
      '华星开发机 (HTTP :18080 · SOCKS5 :1080 · 虚拟网卡) · 连接中',
    );
    expect(
      connectingMenu.children.any((c) => c.label == '系统代理：未启用' && !c.enabled),
      isTrue,
    );
    expect(
      connectingMenu.children.any((c) => c.label == '虚拟网卡模式：启用中' && !c.enabled),
      isTrue,
    );

    sessions.sessions[0] = sessions.sessions[0].copyWith(
      phase: SessionPhase.ready,
    );
    final readyMenu = controller.buildTrayState().items.firstWhere(
      (i) => i.label == '动态代理（1 运行中）',
    );
    expect(
      readyMenu.children.first.label,
      '华星开发机 (HTTP :18080 · SOCKS5 :1080 · 虚拟网卡)',
    );
    expect(
      readyMenu.children.any((c) => c.label == '系统代理：未启用' && !c.enabled),
      isTrue,
    );
    expect(
      readyMenu.children.any((c) => c.label == '虚拟网卡模式：已启用' && !c.enabled),
      isTrue,
    );

    Get.locale = AppTranslations.englishLocale;
    final enMenu = controller.buildTrayState().items.firstWhere(
      (i) => i.label == 'Dynamic Proxy (1 active)',
    );
    expect(
      enMenu.children.first.label,
      '华星开发机 (HTTP :18080 · SOCKS5 :1080 · Virtual Adapter)',
    );
    expect(
      enMenu.children.any((c) => c.label == 'System Proxy: Off' && !c.enabled),
      isTrue,
    );
    expect(
      enMenu.children.any(
        (c) => c.label == 'Virtual Adapter Mode: Enabled' && !c.enabled,
      ),
      isTrue,
    );
  });

  test('接入全局动态代理控制器后托盘支持交互式启停、实时开关系统代理/虚拟网卡与多网关切换', () async {
    final secretStore = InMemorySecretStore();
    final gatewayRepo = InMemoryHostRepository();
    final hostRepo = InMemoryHostRepository();
    final gwA = const Host(
      id: 'gw-a',
      name: '研发网关',
      hostname: 'dev.example.test',
      gatewayType: GatewayType.page,
      pageClientId: 'dev',
      proxyConfig: ProxyConfig(
        rules: [
          ProxyRule(type: ProxyRuleType.domainSuffix, value: 'dev.local'),
        ],
      ),
    );
    final gwB = const Host(
      id: 'gw-b',
      name: '生产网关',
      hostname: 'prod.example.test',
      gatewayType: GatewayType.page,
      pageClientId: 'prod',
      proxyConfig: ProxyConfig(
        rules: [
          ProxyRule(type: ProxyRuleType.domainSuffix, value: 'prod.local'),
        ],
      ),
    );
    await gatewayRepo.upsert(gwA);
    await gatewayRepo.upsert(gwB);
    final gateways = GatewayController(
      repository: gatewayRepo,
      secretStore: secretStore,
      treeRepository: InMemoryHostTreeRepository(
        folders: InMemoryFolderRepository(),
        hosts: gatewayRepo,
      ),
      services: hostRepo,
      sessions: sessions,
    );
    gateways.onInit();
    await Future<void>.delayed(Duration.zero);

    final fakeSystemProxy = _FakeTraySystemProxy();
    final fakeTun = _FakeTrayTun();
    final globalProxy = GlobalDynamicProxyController(
      engine: _FakeTrayGlobalProxyEngine(),
      settingsRepository: settingsRepo,
      gateways: gateways,
      systemProxy: fakeSystemProxy,
      proxyTun: fakeTun,
    );
    globalProxy.onResolveGatewayCredentials = (host) async =>
        SshGateway.page(host: host, token: 'tok');
    var openedCenter = 0;
    globalProxy.onOpenProxyCenter = ({gatewayId}) async {
      openedCenter++;
    };
    globalProxy.onInit();
    await globalProxy.ready;

    final globalTray = FakeSystemTray();
    final globalController = SystemTrayController(
      tray: globalTray,
      settings: settings,
      sessions: sessions,
      mcp: mcp,
      globalProxy: globalProxy,
    );
    var shown = 0;
    globalController.onShowWindow = () async => shown++;
    globalController.onInit();
    await Future<void>.delayed(Duration.zero);

    try {
      final idleMenu = globalController.buildTrayState().items.firstWhere(
        (i) => i.label == '动态代理（未运行）',
      );
      expect(
        idleMenu.children.any(
          (c) =>
              c.id == SystemTrayController.actionGlobalProxyToggle &&
              c.label == '启动动态代理',
        ),
        isTrue,
      );

      // 首次迁移会自动勾选带规则的 gw-a 与 gw-b；先通过托盘取消勾选 gw-b，再启动全局代理。
      await globalController.handleMenuAction(
        '${SystemTrayController.globalProxyGatewayPrefix}gw-b',
      );
      await globalController.handleMenuAction(
        SystemTrayController.actionGlobalProxyToggle,
      );
      await Future<void>.delayed(Duration.zero);

      expect(globalProxy.isRunning, isTrue);
      final runningState = globalController.buildTrayState();
      expect(runningState.hasActiveServices, isTrue);
      expect(runningState.tooltip, contains('动态代理 · 1 网关'));
      final runningMenu = runningState.items.firstWhere(
        (i) => i.label == '动态代理（运行中 · 1 网关）',
      );
      expect(
        runningMenu.children.any(
          (c) =>
              c.id == SystemTrayController.actionGlobalProxyToggleSystemProxy &&
              c.label == '系统代理：未启用' &&
              c.checked == false &&
              c.enabled,
        ),
        isTrue,
      );

      // 运行中通过托盘勾选系统代理、虚拟网卡与第二个网关。
      await globalController.handleMenuAction(
        SystemTrayController.actionGlobalProxyToggleSystemProxy,
      );
      await globalController.handleMenuAction(
        SystemTrayController.actionGlobalProxyToggleTun,
      );
      await globalController.handleMenuAction(
        '${SystemTrayController.globalProxyGatewayPrefix}gw-b',
      );
      expect(fakeSystemProxy.active, isTrue);
      expect(fakeTun.active, isTrue);
      expect(globalProxy.connectedGatewayCount, 2);

      final activeMenu = globalController.buildTrayState().items.firstWhere(
        (i) => i.label == '动态代理（运行中 · 2 网关）',
      );
      expect(
        activeMenu.children.any(
          (c) =>
              c.id == SystemTrayController.actionGlobalProxyToggleSystemProxy &&
              c.label == '系统代理：已启用' &&
              c.checked == true,
        ),
        isTrue,
      );
      expect(
        activeMenu.children.any(
          (c) =>
              c.id == SystemTrayController.actionGlobalProxyToggleTun &&
              c.label == '虚拟网卡模式：已启用' &&
              c.checked == true,
        ),
        isTrue,
      );

      // 验证英文翻译。
      Get.locale = AppTranslations.englishLocale;
      final enMenu = globalController.buildTrayState().items.firstWhere(
        (i) => i.label == 'Dynamic Proxy (Running · 2 gateways)',
      );
      expect(
        enMenu.children.any((c) => c.label == 'System Proxy: Enabled'),
        isTrue,
      );
      expect(
        enMenu.children.any((c) => c.label == 'Virtual Adapter Mode: Enabled'),
        isTrue,
      );
      Get.locale = AppTranslations.defaultLocale;

      // 打开动态代理中心与停止动态代理。
      await globalController.handleMenuAction(
        SystemTrayController.actionGlobalProxyOpenCenter,
      );
      expect(shown, 1);
      expect(openedCenter, 1);

      await globalController.handleMenuAction(
        SystemTrayController.actionGlobalProxyToggle,
      );
      expect(globalProxy.isRunning, isFalse);
      expect(fakeSystemProxy.active, isFalse);
      expect(fakeTun.active, isFalse);
      expect(globalController.buildTrayState().hasActiveServices, isFalse);
    } finally {
      await globalController.disposeTray();
      globalProxy.onClose();
    }
  });

  test('接入全局端口转发控制器后托盘支持单服务启停、停止全部、打开中心与英文翻译', () async {
    final hostRepo = InMemoryHostRepository();
    final folderRepo = InMemoryFolderRepository();
    final treeRepo = InMemoryHostTreeRepository(
      folders: folderRepo,
      hosts: hostRepo,
    );
    const svcA = Host(
      id: 'svc-a',
      name: '研发数据库机',
      hostname: 'dev.example.test',
    );
    await hostRepo.upsert(svcA);
    final hosts = HostController(
      repository: hostRepo,
      secretStore: InMemorySecretStore(),
      treeRepository: treeRepo,
    );
    hosts.onInit();
    await Future<void>.delayed(Duration.zero);

    final forwardEngine = _FakeTrayForwardEngine();
    final globalForward = GlobalPortForwardController(
      engine: forwardEngine,
      settingsRepository: InMemorySettingsRepository(
        globalPortForwardConfig: const GlobalPortForwardConfig(
          services: [
            GlobalPortForwardServiceEntry(
              hostId: 'svc-a',
              ports: [ForwardPort.local(localPort: 13306, targetPort: 3306)],
            ),
          ],
        ),
      ),
      hosts: hosts,
    );
    var openedCenter = 0;
    globalForward.onOpenForwardCenter = ({String? hostId}) async {
      openedCenter++;
    };
    globalForward.onResolveTarget = (host) async => (
      host: host,
      credentials: const SshCredentials.password('secret'),
      gateway: null,
    );
    globalForward.onInit();
    await globalForward.ready;

    final trayForGlobal = FakeSystemTray();
    final globalController = SystemTrayController(
      tray: trayForGlobal,
      settings: settings,
      sessions: sessions,
      mcp: mcp,
      globalForward: globalForward,
    );
    var shown = 0;
    globalController.onShowWindow = () async => shown++;
    globalController.onInit();
    await Future<void>.delayed(Duration.zero);

    try {
      final idleMenu = globalController.buildTrayState().items.firstWhere(
        (i) => i.label == '端口转发（未运行）',
      );
      expect(
        idleMenu.children.any(
          (c) =>
              c.id ==
                  '${SystemTrayController.globalForwardServicePrefix}svc-a' &&
              c.label == '研发数据库机 (:13306)' &&
              c.checked == false,
        ),
        isTrue,
      );

      await globalController.handleMenuAction(
        '${SystemTrayController.globalForwardServicePrefix}svc-a',
      );
      await Future<void>.delayed(Duration.zero);
      expect(globalForward.runningServiceCount, 1);
      final runningState = globalController.buildTrayState();
      expect(runningState.hasActiveServices, isTrue);
      expect(runningState.tooltip, contains('端口转发 · 1 服务'));
      final runningMenu = runningState.items.firstWhere(
        (i) => i.label == '端口转发（运行中 · 1 服务）',
      );
      expect(
        runningMenu.children.any(
          (c) =>
              c.id ==
                  '${SystemTrayController.globalForwardServicePrefix}svc-a' &&
              c.checked == true,
        ),
        isTrue,
      );

      Get.locale = AppTranslations.englishLocale;
      expect(
        globalController.buildTrayState().items.any(
          (i) => i.label == 'Port Forwarding (Running · 1 services)',
        ),
        isTrue,
      );
      Get.locale = AppTranslations.defaultLocale;

      await globalController.handleMenuAction(
        SystemTrayController.actionGlobalForwardOpenCenter,
      );
      expect(shown, 1);
      expect(openedCenter, 1);

      await globalController.handleMenuAction(
        SystemTrayController.actionStopAllForwards,
      );
      expect(globalForward.runningServiceCount, 0);
      expect(globalController.buildTrayState().hasActiveServices, isFalse);

      // 混合/远程转发在托盘中使用 L: / R: 区分方向。
      await globalForward.updateServicePorts('svc-a', const [
        ForwardPort.local(localPort: 13306, targetPort: 3306),
        ForwardPort.remote(remotePort: 8080, targetPort: 3000),
      ]);
      final mixedMenu = globalController.buildTrayState().items.firstWhere(
        (i) => i.label == '端口转发（未运行）',
      );
      expect(
        mixedMenu.children.any(
          (c) =>
              c.id ==
                  '${SystemTrayController.globalForwardServicePrefix}svc-a' &&
              c.label == '研发数据库机 (L:13306, R:8080)',
        ),
        isTrue,
      );
    } finally {
      await globalController.disposeTray();
      globalForward.onClose();
    }
  });

  test('disposeTray 会等待进行中的 initialize 完成且不再同步托盘内容', () async {
    final initStarted = Completer<void>();
    final finishInit = Completer<void>();
    final slowTray = _SlowInitializeTray(
      initStarted: initStarted,
      finishInit: finishInit,
    );
    final slowController = SystemTrayController(
      tray: slowTray,
      settings: settings,
      sessions: sessions,
    );
    slowController.onInit();
    await initStarted.future;

    final disposeFuture = slowController.disposeTray();
    await Future<void>.delayed(Duration.zero);
    expect(slowTray.calls, isEmpty);

    finishInit.complete();
    await disposeFuture;
    expect(slowTray.calls, [
      'initialize',
      'setBackgroundMode:false',
      'dispose',
    ]);
  });
}

class _FakeTrayForwardSession implements SshEngineSession, PortForwardSession {
  final _events = StreamController<PortForwardEvent>();

  @override
  Stream<PortForwardEvent> startPortForwards(List<ForwardPort> ports) async* {
    _events.add(const PortForwardEvent(kind: 'ready'));
    await for (final event in _events.stream) {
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
    if (!_events.isClosed) unawaited(_events.close());
  }
}

class _FakeTrayForwardEngine implements SshEngine {
  @override
  Future<SshEngineSession> connect(
    Host host,
    SshCredentials credentials, {
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
  }) async => _FakeTrayForwardSession();
}

class _SlowInitializeTray extends FakeSystemTray {
  _SlowInitializeTray({required this.initStarted, required this.finishInit});

  final Completer<void> initStarted;
  final Completer<void> finishInit;

  @override
  Future<void> initialize() async {
    if (!initStarted.isCompleted) initStarted.complete();
    await finishInit.future;
    await super.initialize();
  }
}
