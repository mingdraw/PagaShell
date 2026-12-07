import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/gateways/gateway_controller.dart';
import 'package:pagashell/application/proxy/clash_extension_script.dart';
import 'package:pagashell/application/proxy/global_dynamic_proxy_controller.dart';
import 'package:pagashell/application/proxy/v2ray_extension_config.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/domain/entities/global_dynamic_proxy_config.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/proxy_config.dart';
import 'package:pagashell/domain/proxy/dynamic_proxy_engine.dart';
import 'package:pagashell/domain/proxy/proxy_rule_preview.dart';
import 'package:pagashell/domain/proxy/proxy_tun.dart';
import 'package:pagashell/domain/proxy/system_proxy.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/infrastructure/db/in_memory_folder_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_tree_repository.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';

import '../support/in_memory_settings_repository.dart';

class _FakeGatewaySession implements ProxyGatewaySession {
  _FakeGatewaySession(this.hostId);
  final String hostId;
  final doneCompleter = Completer<void>();
  bool closed = false;

  @override
  Future<void> get done => doneCompleter.future;

  @override
  Future<void> close() async {
    closed = true;
    if (!doneCompleter.isCompleted) doneCompleter.complete();
  }
}

class _FakeGlobalProxySession implements GlobalDynamicProxySession {
  _FakeGlobalProxySession(this.events);
  final List<String> events;
  final doneCompleter = Completer<void>();
  List<ProxyGatewayRoute> latestRoutes = const [];
  GlobalDynamicProxyConfig? latestConfig;
  UpstreamProxyConfig? latestUpstream;
  bool latestTunActive = false;
  Map<String, List<String>> latestTunControls = const {};
  bool closed = false;

  @override
  Future<void> get done => doneCompleter.future;

  @override
  Future<ProxyTrafficSnapshot?> readTraffic() async =>
      const ProxyTrafficSnapshot(
        sent: 1024,
        received: 4096,
        gateways: [
          ProxyGatewayTrafficSnapshot(
            gatewayId: 'gw-a',
            sent: 1024,
            received: 4096,
          ),
        ],
      );

  @override
  Future<void> updateRoutes(
    GlobalDynamicProxyConfig config, {
    required List<ProxyGatewayRoute> gateways,
    UpstreamProxyConfig? upstream,
    bool tunActive = false,
    Map<String, List<String>> tunControlAddresses = const {},
  }) async {
    events.add(
      'updateRoutes:${config.mode.name}:${gateways.map((g) => '${g.gatewayId}=${g.sshSession != null || g.pageGateway != null}').join(',')}:tun=$tunActive',
    );
    latestConfig = config;
    latestRoutes = gateways;
    latestUpstream = upstream;
    latestTunActive = tunActive;
    latestTunControls = tunControlAddresses;
  }

  @override
  Future<void> close() async {
    events.add('proxy.close');
    closed = true;
    if (!doneCompleter.isCompleted) doneCompleter.complete();
  }
}

class _FakeGlobalProxyEngine implements GlobalDynamicProxyEngine {
  final events = <String>[];
  final sessionsByGateway = <String, _FakeGatewaySession>{};
  final connectedGateways = <String, SshGateway>{};
  final directAddressesByGateway = <String, List<String>>{};
  _FakeGlobalProxySession? activeProxy;
  final failGateways = <String>{};

  @override
  Future<ProxyGatewaySession> connectSshGateway(
    SshGateway gateway, {
    List<String> directAddresses = const [],
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
  }) async {
    events.add('connectSsh:${gateway.host.id}');
    connectedGateways[gateway.host.id] = gateway;
    directAddressesByGateway[gateway.host.id] = List.of(directAddresses);
    if (failGateways.contains(gateway.host.id)) {
      throw const SshEngineException('认证失败');
    }
    final session = _FakeGatewaySession(gateway.host.id);
    sessionsByGateway[gateway.host.id] = session;
    return session;
  }

  @override
  Future<GlobalDynamicProxySession> startGlobalProxy(
    GlobalDynamicProxyConfig config, {
    required List<ProxyGatewayRoute> gateways,
    UpstreamProxyConfig? upstream,
    bool tunActive = false,
    Map<String, List<String>> tunControlAddresses = const {},
  }) async {
    events.add('proxy.start:${config.httpPort}:tun=$tunActive');
    final session = _FakeGlobalProxySession(events)
      ..latestConfig = config
      ..latestRoutes = gateways
      ..latestUpstream = upstream
      ..latestTunActive = tunActive
      ..latestTunControls = tunControlAddresses;
    activeProxy = session;
    return session;
  }
}

class _FakeSystemProxy implements SystemProxy, SystemProxyLease {
  _FakeSystemProxy(this.events);
  final List<String> events;
  UpstreamProxyConfig? upstream;
  bool failEnable = false;
  bool failRestore = false;

  @override
  UpstreamProxyConfig? get chainedUpstream => upstream;

  @override
  Future<UpstreamProxyConfig?> inspectUpstream(ProxyConfig config) async =>
      config.chainSystemProxy ? upstream : null;

  @override
  SystemProxyLease createLease(ProxyConfig config) => this;

  @override
  Future<void> enable() async {
    events.add('systemProxy.enable');
    if (failEnable) throw const SystemProxyException('系统代理授权取消');
  }

  @override
  Future<void> restore() async {
    events.add('systemProxy.restore');
    if (failRestore) throw const SystemProxyException('恢复系统代理失败');
  }
}

class _FakeTun implements ProxyTun, ProxyTunLease {
  _FakeTun(this.events);
  final List<String> events;
  final doneCompleter = Completer<void>();
  bool failReconfigure = false;
  bool failRestore = false;
  ProxyTunInstallation installation = ProxyTunInstallation.installed;

  @override
  Future<ProxyTunInstallation> inspectInstallation() async => installation;

  @override
  Future<void> install() async {
    installation = ProxyTunInstallation.installed;
  }

  @override
  Future<void> uninstall() async {
    installation = ProxyTunInstallation.notInstalled;
  }

  @override
  Future<ProxyTunLease> prepare(ProxyConfig config) async => this;

  @override
  Future<ProxyTunLease> prepareGlobal(TunRoutingSpec spec) async {
    events.add(
      'tun.prepareGlobal:${spec.gateways.map((g) => g.gatewayId).join(',')}',
    );
    return this;
  }

  @override
  Future<Map<String, List<String>>> prepareControlHosts(
    Iterable<String> hosts,
  ) async {
    events.add('tun.prepareControls:${hosts.join(',')}');
    return {
      for (final h in hosts) h: ['192.0.2.10'],
    };
  }

  @override
  Future<void> enable({required Future<void> cancelled}) async {
    events.add('tun.enable');
  }

  @override
  Future<Map<String, List<String>>> reconfigure(
    TunRoutingSpec spec, {
    required Iterable<String> controlHosts,
  }) async {
    events.add('tun.reconfigure:${controlHosts.join(',')}');
    if (failReconfigure) {
      throw const SystemProxyException('虚拟网卡与现有路由冲突');
    }
    return {
      for (final h in controlHosts) h: ['192.0.2.10'],
    };
  }

  @override
  Future<void> get done => doneCompleter.future;

  @override
  Future<void> restore() async {
    events.add('tun.restore');
    if (failRestore) throw const SystemProxyException('恢复虚拟网卡失败');
  }
}

Future<
  ({
    GlobalDynamicProxyController controller,
    GatewayController gateways,
    _FakeGlobalProxyEngine engine,
    _FakeSystemProxy systemProxy,
    _FakeTun tun,
    InMemorySettingsRepository settings,
  })
>
_setup({
  List<Host> initialGateways = const [],
  GlobalDynamicProxyConfig? savedConfig,
}) async {
  final settings = InMemorySettingsRepository(
    globalDynamicProxyConfig: savedConfig,
  );
  final secretStore = InMemorySecretStore();
  final gatewayRepo = InMemoryHostRepository();
  final serviceRepo = InMemoryHostRepository();
  final folderRepo = InMemoryFolderRepository();
  final treeRepo = InMemoryHostTreeRepository(
    folders: folderRepo,
    hosts: gatewayRepo,
  );
  for (final gw in initialGateways) {
    await gatewayRepo.upsert(gw);
  }
  final gateways = GatewayController(
    repository: gatewayRepo,
    secretStore: secretStore,
    treeRepository: treeRepo,
    services: serviceRepo,
  );
  for (final gw in initialGateways) {
    await gateways.savePassword(gw.id, 'secret');
  }
  gateways.onInit();
  await Future<void>.delayed(Duration.zero);

  final engine = _FakeGlobalProxyEngine();
  final systemProxy = _FakeSystemProxy(engine.events);
  final tun = _FakeTun(engine.events);
  final controller = GlobalDynamicProxyController(
    engine: engine,
    settingsRepository: settings,
    gateways: gateways,
    systemProxy: systemProxy,
    proxyTun: tun,
  );
  controller.onInit();
  await controller.ready;
  return (
    controller: controller,
    gateways: gateways,
    engine: engine,
    systemProxy: systemProxy,
    tun: tun,
    settings: settings,
  );
}

const _gwA = Host(
  id: 'gw-a',
  name: '华星开发机',
  hostname: '198.51.100.1',
  username: 'ops',
  proxyConfig: ProxyConfig(
    mode: ProxyMode.rule,
    httpPort: 18080,
    socks5Enabled: true,
    socks5Port: 1080,
    autoSystemProxy: true,
    tunEnabled: true,
    rules: [
      ProxyRule(type: ProxyRuleType.domainSuffix, value: 'csot.test'),
      ProxyRule(type: ProxyRuleType.ip, value: '10.74.0.0/16'),
    ],
  ),
);

const _gwB = Host(
  id: 'gw-b',
  name: '格创武汉UAT',
  hostname: '198.51.100.2',
  username: 'ops',
  proxyConfig: ProxyConfig(
    mode: ProxyMode.rule,
    rules: [
      ProxyRule(type: ProxyRuleType.domainExact, value: 'api.csot.test'),
      ProxyRule(type: ProxyRuleType.domainSuffix, value: 'uat.test'),
      ProxyRule(type: ProxyRuleType.ip, value: '10.74.20.125'),
      ProxyRule(type: ProxyRuleType.ip, value: '10.200.0.0/16'),
    ],
  ),
);

const _gwPlain = Host(
  id: 'gw-plain',
  name: '普通运维网关',
  hostname: '198.51.100.3',
  username: 'ops',
);

void main() {
  tearDown(Get.reset);

  test('全新网关默认不自动加入动态代理中心，保持空白状态', () async {
    final env = await _setup(initialGateways: const [_gwPlain]);
    addTearDown(env.controller.onClose);

    expect(env.controller.config.value.gateways, isEmpty);
    expect(env.controller.orderedGateways, isEmpty);
    expect(env.controller.availableGatewaysToAdd.map((h) => h.id), [
      'gw-plain',
    ]);
  });

  test('首次升级仅迁移旧版已配置规则/代理的网关及其规则，未配置普通网关不自动加入', () async {
    final env = await _setup(initialGateways: const [_gwA, _gwB, _gwPlain]);
    addTearDown(env.controller.onClose);

    final cfg = env.controller.config.value;
    expect(cfg.mode, ProxyMode.rule);
    expect(cfg.httpPort, 18080);
    expect(cfg.socks5Enabled, isTrue);
    expect(cfg.autoSystemProxy, isTrue);
    expect(cfg.tunEnabled, isTrue);
    expect(cfg.gatewayOrder, ['gw-a', 'gw-b']);
    expect(cfg.enabledGatewayIds, ['gw-a', 'gw-b']);
    expect(cfg.rulesFor('gw-a'), _gwA.proxyConfig.rules);
    expect(cfg.rulesFor('gw-b'), _gwB.proxyConfig.rules);
    expect(cfg.hasGateway('gw-plain'), isFalse);
    expect(env.controller.availableGatewaysToAdd.map((h) => h.id), [
      'gw-plain',
    ]);
    await env.controller.configSaved;
    expect(env.settings.globalDynamicProxyConfig, isNotNull);
  });

  test('中间版配置（仅 gatewayOrder/enabledGatewayIds）自动升级并迁入旧规则', () async {
    final legacy = GlobalDynamicProxyConfig.fromJson(const {
      'mode': 'rule',
      'httpEnabled': true,
      'httpPort': 19090,
      'gatewayOrder': ['gw-b', 'gw-a', 'gw-plain'],
      'enabledGatewayIds': ['gw-b'],
    });
    expect(legacy.needsLegacyRuleMigration, isTrue);
    final upgraded = legacy.upgradeLegacySchema(const [_gwA, _gwB, _gwPlain]);
    expect(upgraded.needsLegacyRuleMigration, isFalse);
    expect(upgraded.httpPort, 19090);
    expect(upgraded.gatewayOrder, ['gw-b', 'gw-a']);
    expect(upgraded.enabledGatewayIds, ['gw-b']);
    expect(upgraded.rulesFor('gw-b'), _gwB.proxyConfig.rules);
    expect(upgraded.rulesFor('gw-a'), _gwA.proxyConfig.rules);
    expect(upgraded.hasGateway('gw-plain'), isFalse);
  });

  test('动态代理中心可独立添加、编辑规则与移出网关，不修改原网关实体配置', () async {
    final env = await _setup(initialGateways: const [_gwPlain]);
    addTearDown(env.controller.onClose);

    expect(env.controller.orderedGateways, isEmpty);
    await env.controller.addGateway('gw-plain');
    expect(env.controller.orderedGateways.map((h) => h.id), ['gw-plain']);

    const newRules = [
      ProxyRule(type: ProxyRuleType.domainSuffix, value: 'corp.internal'),
    ];
    await env.controller.updateGatewayRules('gw-plain', newRules);
    expect(env.controller.rulesOf('gw-plain'), newRules);
    // 规则只保存在全局动态代理中心，不回写到网关实体的 proxyConfig。
    final hostInRepo = env.gateways.hosts.singleWhere(
      (h) => h.id == 'gw-plain',
    );
    expect(hostInRepo.proxyConfig.rules, isEmpty);

    await env.controller.removeGateway('gw-plain');
    expect(env.controller.orderedGateways, isEmpty);
    // 移出代理中心不会删除侧栏网关本身。
    expect(env.gateways.hosts.map((h) => h.id), ['gw-plain']);
  });

  test('网关列表刷新（assignAll 触发瞬态空列表）不会清空动态代理中心已保存网关与规则', () async {
    final env = await _setup(initialGateways: const [_gwA, _gwPlain]);
    addTearDown(env.controller.onClose);

    expect(env.controller.orderedGateways.map((h) => h.id), ['gw-a']);
    expect(env.controller.rulesOf('gw-a'), _gwA.proxyConfig.rules);

    // 模拟数据库 watchAll 重新推送（内部调用 RxList.assignAll -> clear() + addAll()）。
    env.gateways.hosts.assignAll([_gwA, _gwPlain]);
    await env.controller.configSaved;

    expect(env.controller.orderedGateways.map((h) => h.id), ['gw-a']);
    expect(env.controller.rulesOf('gw-a'), _gwA.proxyConfig.rules);
    expect(
      env.settings.globalDynamicProxyConfig!.rulesFor('gw-a'),
      _gwA.proxyConfig.rules,
    );
  });

  test('schemaVersion 2 空网关配置自动从旧网关恢复规则并升级为 v3，v3 主动清空后不再回填', () async {
    final v2Empty = GlobalDynamicProxyConfig.fromJson(const {
      'schemaVersion': 2,
      'mode': 'rule',
      'httpEnabled': true,
      'httpPort': 18080,
      'socks5Enabled': true,
      'socks5Port': 1080,
      'gateways': <Object>[],
    });
    expect(v2Empty.needsLegacyRuleMigration, isTrue);

    final recoveredEnv = await _setup(
      initialGateways: const [_gwA, _gwPlain],
      savedConfig: v2Empty,
    );
    addTearDown(recoveredEnv.controller.onClose);
    expect(recoveredEnv.controller.orderedGateways.map((h) => h.id), ['gw-a']);
    expect(recoveredEnv.controller.rulesOf('gw-a'), _gwA.proxyConfig.rules);
    expect(recoveredEnv.controller.config.value.socks5Enabled, isTrue);
    await recoveredEnv.controller.configSaved;
    expect(
      recoveredEnv.settings.globalDynamicProxyConfig!.toJson()['schemaVersion'],
      3,
    );

    // schemaVersion 3 中用户主动清空后重启，应保持空白不再回填旧规则。
    final v3Empty = GlobalDynamicProxyConfig.fromJson(const {
      'schemaVersion': 3,
      'mode': 'rule',
      'httpEnabled': true,
      'httpPort': 18080,
      'gateways': <Object>[],
    });
    expect(v3Empty.needsLegacyRuleMigration, isFalse);
    final keptEmptyEnv = await _setup(
      initialGateways: const [_gwA, _gwPlain],
      savedConfig: v3Empty,
    );
    addTearDown(keptEmptyEnv.controller.onClose);
    expect(keptEmptyEnv.controller.orderedGateways, isEmpty);
  });

  test('多网关规则冲突检测、联合预览与联合 Clash/v2rayN 导出按优先级工作', () {
    final gateways = [
      GlobalProxyGatewayRules(
        gatewayId: _gwA.id,
        gatewayName: _gwA.name,
        rules: _gwA.proxyConfig.rules,
      ),
      GlobalProxyGatewayRules(
        gatewayId: _gwB.id,
        gatewayName: _gwB.name,
        rules: _gwB.proxyConfig.rules,
      ),
    ];
    final conflicts = detectGlobalProxyRuleConflicts(gateways);
    // api.csot.test shadowed by csot.test suffix; 10.74.20.125 shadowed by 10.74.0.0/16.
    expect(conflicts, hasLength(2));
    expect(conflicts.first.gatewayId, 'gw-b');
    expect(conflicts.first.shadowedByGatewayId, 'gw-a');

    final hitA = previewGlobalProxyRules(
      mode: ProxyMode.rule,
      gateways: gateways,
      target: 'api.csot.test',
    );
    expect(hitA.route, ProxyPreviewRoute.gateway);
    expect(hitA.gatewayId, 'gw-a');

    final hitB = previewGlobalProxyRules(
      mode: ProxyMode.rule,
      gateways: gateways,
      target: 'portal.uat.test',
    );
    expect(hitB.route, ProxyPreviewRoute.gateway);
    expect(hitB.gatewayId, 'gw-b');

    final globalCfg = GlobalDynamicProxyConfig(
      mode: ProxyMode.rule,
      httpEnabled: true,
      httpPort: 18080,
      socks5Enabled: true,
      socks5Port: 1080,
      gateways: [
        GlobalProxyGatewayEntry(
          gatewayId: _gwA.id,
          rules: _gwA.proxyConfig.rules,
        ),
        GlobalProxyGatewayEntry(
          gatewayId: _gwB.id,
          rules: _gwB.proxyConfig.rules,
        ),
      ],
    );
    final clash = ClashExtensionScript.fromGlobalConfig(globalCfg);
    expect(clash.node['name'], 'PagaShell');
    expect(clash.node['port'], 18080);
    expect(clash.rules, contains('DOMAIN-SUFFIX,csot.test,PagaShell'));
    expect(clash.rules, contains('DOMAIN-SUFFIX,uat.test,PagaShell'));

    final v2ray = V2RayExtensionConfig.fromGlobalConfig(globalCfg);
    final decoded = jsonDecode(v2ray.source) as Map<String, Object?>;
    expect(decoded['remarks'], 'PagaShell');
    expect(v2ray.hasRules, isTrue);
  });

  test('运行中独立开关系统代理与虚拟网卡、防回环热增网关、断线失败封闭并支持重连', () async {
    final env = await _setup(initialGateways: const [_gwA, _gwB]);
    addTearDown(env.controller.onClose);

    // Start with only gw-a enabled and takeovers initially OFF.
    await env.controller.setSystemProxyEnabled(false);
    await env.controller.setTunEnabled(false);
    await env.controller.setGatewayEnabled('gw-b', false);
    await env.controller.start();

    expect(env.controller.isRunning, isTrue);
    expect(env.controller.connectedGatewayCount, 1);
    expect(env.controller.systemProxyActive, isFalse);
    expect(env.controller.tunActive, isFalse);

    // 1. Live-enable System Proxy and TUN while running (no restart!).
    await env.controller.setSystemProxyEnabled(true);
    expect(env.controller.systemProxyActive, isTrue);
    await env.controller.setTunEnabled(true);
    expect(env.controller.tunActive, isTrue);

    // 2. Live-enable gw-b while TUN is active: anti-loop invariant requires
    //    tun.reconfigure BEFORE connectSsh:gw-b!
    env.engine.events.clear();
    await env.controller.setGatewayEnabled('gw-b', true);
    final reconfigureIndex = env.engine.events.indexWhere(
      (e) => e.startsWith('tun.reconfigure:') && e.contains('198.51.100.2'),
    );
    final connectIndex = env.engine.events.indexOf('connectSsh:gw-b');
    expect(reconfigureIndex, greaterThanOrEqualTo(0));
    expect(connectIndex, greaterThan(reconfigureIndex));
    expect(env.controller.connectedGatewayCount, 2);

    // 3. Unexpected SSH disconnect on gw-b keeps gw-a alive and marks gw-b
    //    unavailable in Rust (fail-closed: rules kept, sshSession == null).
    env.engine.sessionsByGateway['gw-b']!.doneCompleter.complete();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(env.controller.isRunning, isTrue);
    expect(env.controller.runtimeOf('gw-a').phase, ProxyGatewayPhase.connected);
    expect(env.controller.runtimeOf('gw-b').phase, ProxyGatewayPhase.failed);
    final gwBRoute = env.engine.activeProxy!.latestRoutes.firstWhere(
      (r) => r.gatewayId == 'gw-b',
    );
    expect(gwBRoute.sshSession, isNull);
    expect(gwBRoute.rules, isNotEmpty);

    // 4. Reconnect gw-b restores live binding without restarting TUN/systemProxy.
    await env.controller.reconnectGateway('gw-b');
    expect(env.controller.runtimeOf('gw-b').phase, ProxyGatewayPhase.connected);
    expect(env.controller.connectedGatewayCount, 2);

    // 5. Stop restores TUN first, then System Proxy, then closes listener & SSH.
    env.engine.events.clear();
    await env.controller.stop();
    expect(env.controller.phase.value, GlobalProxyPhase.stopped);
    expect(env.controller.systemProxyActive, isFalse);
    expect(env.controller.tunActive, isFalse);
    expect(
      env.engine.events,
      containsAllInOrder(['tun.restore', 'systemProxy.restore', 'proxy.close']),
    );
  });

  test('单例动态代理中心标签关闭后保持全局代理后台运行', () async {
    final env = await _setup(initialGateways: const [_gwA]);
    addTearDown(env.controller.onClose);

    await env.controller.setSystemProxyEnabled(false);
    await env.controller.setTunEnabled(false);
    await env.controller.start();

    final sessions = SessionController(engine: _NoopSshEngine());
    final tabId = sessions.openGlobalDynamicProxy();
    expect(tabId, SessionController.globalDynamicProxySessionId);
    expect(sessions.sessions, hasLength(1));

    // Closing the singleton tab requires no confirmation and keeps proxy alive.
    var prompted = false;
    await sessions.requestTabClose(
      [tabId],
      confirm: (_) async {
        prompted = true;
        return false;
      },
    );
    expect(prompted, isFalse);
    expect(sessions.sessions, isEmpty);
    expect(env.controller.isRunning, isTrue);
  });

  test('三级代理改父链时保留正在使用的首跳，重连后移除旧放行', () async {
    const outerPage = Host(
      id: 'gw-outer',
      name: 'Page 入口',
      hostname: 'outer.public.test',
      port: 7443,
      gatewayType: GatewayType.page,
      pageClientId: 'office',
    );
    const innerSsh = Host(
      id: 'gw-inner',
      name: '内网代理跳板',
      hostname: '10.20.30.40',
      username: 'ops',
      gatewayId: 'gw-outer',
    );
    const leafSsh = Host(
      id: 'gw-leaf',
      name: '三级跳板',
      hostname: '10.20.30.50',
      username: 'ops',
      gatewayId: 'gw-inner',
    );
    const nextOuter = Host(
      id: 'gw-next',
      name: '备用入口',
      hostname: 'next.public.test',
      port: 7443,
      gatewayType: GatewayType.page,
      pageClientId: 'backup',
    );
    expect(
      resolveTunControlHostname(leafSsh, const [outerPage, innerSsh, leafSsh]),
      'outer.public.test',
    );
    expect(
      resolveTunControlHostname(innerSsh, const [innerSsh]),
      '10.20.30.40',
    );

    final env = await _setup(
      initialGateways: const [outerPage, innerSsh, leafSsh, nextOuter],
    );
    addTearDown(env.controller.onClose);

    await env.controller.addGateway(leafSsh.id);
    await env.controller.setSystemProxyEnabled(false);
    await env.controller.setTunEnabled(true);
    await env.controller.start();

    expect(
      env.engine.events,
      contains('tun.prepareControls:outer.public.test'),
    );
    expect(env.engine.events.any((e) => e.contains('10.20.30.40')), isFalse);
    final connected = env.engine.connectedGateways[leafSsh.id];
    expect(connected, isNotNull);
    expect(connected!.chain.map((g) => g.host.id).toList(), [
      'gw-outer',
      'gw-inner',
      'gw-leaf',
    ]);
    expect(env.engine.directAddressesByGateway[leafSsh.id], ['192.0.2.10']);
    expect(env.controller.upstreamChainOf(leafSsh)?.label, 'Page 入口 → 内网代理跳板');

    final oldSession = env.engine.sessionsByGateway[leafSsh.id]!;
    await env.gateways.save(innerSsh.copyWith(gatewayId: nextOuter.id));
    await Future<void>.delayed(Duration.zero);
    expect(oldSession.closed, isFalse);
    expect(
      env.engine.activeProxy!.latestTunControls.keys,
      unorderedEquals([outerPage.hostname, nextOuter.hostname]),
    );
    expect(
      env.engine.connectedGateways[leafSsh.id]!.chain.first.host.id,
      outerPage.id,
    );

    env.engine.events.clear();
    await env.controller.reconnectGateway(leafSsh.id);
    expect(oldSession.closed, isTrue);
    expect(env.engine.events, contains('tun.reconfigure:next.public.test'));
    expect(env.engine.events.any((e) => e.contains('10.20.30.40')), isFalse);
    expect(env.engine.activeProxy!.latestTunControls.keys, [
      nextOuter.hostname,
    ]);
    expect(
      env.engine.connectedGateways[leafSsh.id]!.chain.map((hop) => hop.host.id),
      [nextOuter.id, innerSsh.id, leafSsh.id],
    );
    await env.controller.stop();
  });

  test('准备凭据期间更换上游时放行实际使用的首跳', () async {
    const original = Host(
      id: 'original',
      name: '原入口',
      hostname: 'original.test',
    );
    const replacement = Host(
      id: 'replacement',
      name: '新入口',
      hostname: 'replacement.test',
    );
    const leaf = Host(
      id: 'leaf',
      name: '代理网关',
      hostname: 'internal.test',
      gatewayId: 'original',
    );
    final env = await _setup(
      initialGateways: const [original, replacement, leaf],
    );
    addTearDown(env.controller.onClose);

    Future<SshGateway> switchUpstream(Host upstream) async {
      final updated = leaf.copyWith(gatewayId: upstream.id);
      await env.gateways.save(updated);
      await Future<void>.delayed(Duration.zero);
      return SshGateway(
        host: updated,
        credentials: const SshCredentials.password('test-only'),
        gateway: SshGateway(
          host: upstream,
          credentials: const SshCredentials.password('test-only'),
        ),
      );
    }

    await env.controller.addGateway(leaf.id);
    await env.controller.setSystemProxyEnabled(false);
    await env.controller.setTunEnabled(true);
    await env.controller.start(
      resolveCredentials: (_) => switchUpstream(replacement),
    );
    expect(
      env.engine.events,
      containsAllInOrder([
        'tun.prepareControls:original.test',
        'connectSsh:leaf',
        'tun.prepareControls:original.test,replacement.test',
        'tun.enable',
      ]),
    );
    expect(
      env.engine.activeProxy!.latestTunControls,
      contains(replacement.hostname),
    );

    env.engine.events.clear();
    await env.controller.reconnectGateway(
      leaf.id,
      resolveCredentials: (_) => switchUpstream(original),
    );
    expect(
      env.engine.events,
      containsAllInOrder([
        'tun.reconfigure:replacement.test',
        'tun.reconfigure:original.test',
        'connectSsh:leaf',
      ]),
    );
    expect(env.engine.directAddressesByGateway[leaf.id], ['192.0.2.10']);
    await env.controller.stop();
  });
}

class _NoopSshEngine implements SshEngine {
  @override
  Future<SshEngineSession> connect(
    Host host,
    SshCredentials credentials, {
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
  }) => throw UnimplementedError();
}
