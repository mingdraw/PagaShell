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
  Future<void> Function()? beforeRouteUpdate;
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
    await beforeRouteUpdate?.call();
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

class _FakeSystemProxy implements SystemProxy, TunAwareSystemProxyLease {
  _FakeSystemProxy(this.events);
  final List<String> events;
  UpstreamProxyConfig? upstream;
  bool failEnable = false;
  ProxyTunLease? pendingTun;
  bool failRestore = false;

  @override
  UpstreamProxyConfig? get chainedUpstream => upstream;

  @override
  Future<UpstreamProxyConfig?> inspectUpstream(ProxyConfig config) async {
    events.add('systemProxy.inspect');
    return config.chainSystemProxy ? upstream : null;
  }

  @override
  SystemProxyLease createLease(ProxyConfig config) => this;

  @override
  Future<void> enableWithTun(ProxyTunLease pendingTun) {
    this.pendingTun = pendingTun;
    return enable();
  }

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
  Future<void> Function()? beforeReconfigure;
  final plans = <TunRoutingSpec>[];
  TunRoutingSpec? initialPlan;
  Future<void> Function()? beforeReady;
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
    initialPlan = spec;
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
    if (beforeReady case final callback?) {
      await Future.any([callback(), cancelled]);
    }
  }

  @override
  Future<Map<String, List<String>>> reconfigure(
    TunRoutingSpec spec, {
    required Iterable<String> controlHosts,
  }) async {
    events.add('tun.reconfigure:${controlHosts.join(',')}');
    plans.add(spec);
    await beforeReconfigure?.call();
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
  gateways.checkRemoval = controller.checkGatewayRemoval;
  gateways.onGatewayRemoving = controller.handleGatewayRemoving;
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

const _page = Host(
  id: 'gw-page',
  name: 'Page',
  hostname: 'gateway.public.test',
  gatewayType: GatewayType.page,
  pageClientId: 'office',
  port: 7443,
  proxyConfig: ProxyConfig(
    mode: ProxyMode.rule,
    tunEnabled: true,
    rules: [
      ProxyRule(type: ProxyRuleType.domainSuffix, value: 'alpha.test'),
      ProxyRule(type: ProxyRuleType.domainSuffix, value: 'beta.test'),
      ProxyRule(type: ProxyRuleType.ip, value: '10.74.20.125'),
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

  test('本地网卡组件更新时忽略并发卸载，卸载完成后同步安装状态并关闭偏好', () async {
    final env = await _setup(initialGateways: const [_gwA]);
    final controller = env.controller;
    addTearDown(controller.onClose);
    await controller.setTunEnabled(true);
    env.tun.installation = ProxyTunInstallation.updateRequired;
    await controller.refreshTunInstallation();
    final update = controller.changeTunInstallation(install: true);
    expect(
      controller.tunInstallationAction.value,
      TunInstallationAction.update,
    );
    await controller.changeTunInstallation(install: false);
    await update;
    expect(controller.tunInstallation.value, ProxyTunInstallation.installed);
    expect(controller.tunInstallationAction.value, isNull);
    expect(controller.config.value.tunEnabled, isTrue);

    await controller.changeTunInstallation(install: false);
    expect(controller.tunInstallation.value, ProxyTunInstallation.notInstalled);
    expect(controller.tunInstallationAction.value, isNull);
    expect(controller.config.value.tunEnabled, isFalse);
    expect(env.settings.globalDynamicProxyConfig!.tunEnabled, isFalse);
  });

  test('联合启动需等待系统代理确认，未生效时按顺序恢复网卡、代理和监听', () async {
    final env = await _setup(initialGateways: const [_gwA]);
    addTearDown(env.controller.onClose);
    await env.controller.setSystemProxyEnabled(true);
    await env.controller.setTunEnabled(true);
    env.tun.beforeReady = () async {
      expect(
        env.controller.systemProxyPhase.value,
        GlobalTakeoverPhase.enabling,
      );
      expect(env.controller.systemProxyActive, isFalse);
      throw const SystemProxyException('系统代理未生效');
    };
    await expectLater(
      env.controller.start(),
      throwsA(isA<SystemProxyException>()),
    );
    expect(env.controller.phase.value, GlobalProxyPhase.stopped);
    expect(env.controller.systemProxyPhase.value, GlobalTakeoverPhase.off);
    expect(env.controller.tunPhase.value, GlobalTakeoverPhase.off);
    expect(
      env.engine.events,
      containsAllInOrder(['tun.restore', 'systemProxy.restore', 'proxy.close']),
    );
  });

  test('虚拟网卡启动与热切换时代理引擎使用实际串联的上游并保留控制地址', () async {
    final env = await _setup(initialGateways: const [_gwA]);
    addTearDown(env.controller.onClose);
    const upstream = UpstreamProxyConfig(
      https: UpstreamProxyEndpoint(
        protocol: UpstreamProxyProtocol.http,
        host: '192.0.2.123',
        port: 3128,
      ),
    );
    env.systemProxy.upstream = upstream;
    await env.controller.setSystemProxyEnabled(true);
    await env.controller.setTunEnabled(true);
    await env.controller.start();
    expect(env.systemProxy.pendingTun, same(env.tun));
    expect(env.tun.initialPlan!.systemProxyEnabled, isTrue);
    final proxy = env.engine.activeProxy!;
    expect(proxy.latestUpstream, upstream);
    expect(proxy.latestTunControls, contains('192.0.2.123'));
    await env.controller.setSystemProxyEnabled(false);
    expect(env.tun.plans.last.systemProxyEnabled, isFalse);
    expect(proxy.latestUpstream, isNull);
    expect(proxy.latestTunControls, isNot(contains('192.0.2.123')));
    env.systemProxy.pendingTun = null;
    env.engine.events.clear();
    await env.controller.setSystemProxyEnabled(true);
    expect(
      env.engine.events,
      containsAllInOrder([
        'tun.reconfigure:${_gwA.hostname}',
        'systemProxy.inspect',
        'systemProxy.enable',
      ]),
    );
    expect(env.tun.plans.last.systemProxyEnabled, isTrue);
    expect(env.systemProxy.pendingTun, isNull);
    expect(proxy.latestUpstream, upstream);
    expect(proxy.latestTunControls, contains('192.0.2.123'));
    await env.controller.setTunEnabled(false);
    await env.controller.setTunEnabled(true);
    expect(proxy.latestUpstream, upstream);
    expect(proxy.latestTunControls, contains('192.0.2.123'));
    await env.controller.stop();
  });

  test('网卡单独启用后系统代理授权取消，恢复原有分流且不保留上游', () async {
    final env = await _setup(initialGateways: const [_page]);
    final controller = env.controller;
    addTearDown(controller.onClose);
    await controller.setSystemProxyEnabled(false);
    await controller.setTunEnabled(true);
    await controller.start();
    expect(env.tun.initialPlan!.systemProxyEnabled, isFalse);
    env.systemProxy.failEnable = true;
    env.systemProxy.upstream = const UpstreamProxyConfig(
      https: UpstreamProxyEndpoint(
        protocol: UpstreamProxyProtocol.http,
        host: '127.0.0.1',
        port: 7897,
      ),
    );
    env.engine.events.clear();
    await expectLater(
      controller.setSystemProxyEnabled(true),
      throwsA(isA<SystemProxyException>()),
    );
    expect(env.tun.plans.map((p) => p.systemProxyEnabled), [true, false]);
    expect(env.tun.plans.first.keepControlAddresses, isTrue);
    expect(
      env.engine.events,
      containsAllInOrder([
        'tun.reconfigure:${_page.hostname}',
        'systemProxy.inspect',
        'systemProxy.enable',
        'systemProxy.restore',
        'tun.reconfigure:${_page.hostname}',
      ]),
    );
    expect(controller.config.value.autoSystemProxy, isFalse);
    expect(controller.systemProxyActive, isFalse);
    expect(controller.tunActive, isTrue);
    expect(env.engine.activeProxy!.latestUpstream, isNull);
    expect(env.engine.activeProxy!.latestRoutes.single.pageGateway, isNotNull);
    await controller.stop();
    expect(
      env.engine.events.where((e) => e == 'systemProxy.restore'),
      hasLength(1),
    );
  });

  test('切换串联后网卡更新失败，撤回新系统代理并恢复独立分流', () async {
    final env = await _setup(initialGateways: const [_page]);
    final controller = env.controller;
    addTearDown(controller.onClose);
    await controller.setSystemProxyEnabled(true);
    await controller.setTunEnabled(true);
    await controller.start();
    env.engine.events.clear();
    env.tun.beforeReconfigure = () async {
      env.tun.beforeReconfigure = null;
      throw const SystemProxyException('网卡配置失败');
    };
    await expectLater(
      controller.setChainSystemProxy(false),
      throwsA(isA<SystemProxyException>()),
    );
    expect(
      env.engine.events,
      containsAllInOrder([
        'systemProxy.restore',
        'systemProxy.enable',
        'systemProxy.restore',
        'tun.reconfigure:${_page.hostname}',
      ]),
    );
    expect(controller.tunActive, isTrue);
    expect(controller.systemProxyActive, isFalse);
    expect(controller.config.value.autoSystemProxy, isFalse);
    expect(env.tun.plans.last.systemProxyEnabled, isFalse);
    await controller.stop();
    expect(
      env.engine.events.where((e) => e == 'systemProxy.restore'),
      hasLength(2),
    );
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

  test('虚拟网卡快速取消并重选唯一的 Page 网关，先绑定代理路由再发布分域 DNS', () async {
    final env = await _setup(initialGateways: const [_page]);
    final controller = env.controller;
    addTearDown(controller.onClose);
    await controller.setTunEnabled(true);
    await controller.start();
    final proxy = env.engine.activeProxy!;
    expect(proxy.latestRoutes.single.pageGateway, isNotNull);
    final phases = <ProxyGatewayPhase>[];
    final routesAtPublish = <List<ProxyGatewayRoute>>[];
    final routesAtRemoval = <List<ProxyGatewayRoute>>[];
    env.tun.beforeReconfigure = () async {
      if (env.tun.plans.last.gateways.isNotEmpty) {
        routesAtPublish.add(proxy.latestRoutes);
        phases.add(controller.runtimeOf(_page.id).phase);
      } else if (!controller.config.value.entryFor(_page.id)!.enabled) {
        routesAtRemoval.add(proxy.latestRoutes);
      }
    };
    proxy.beforeRouteUpdate = () async {
      if (controller.config.value.entryFor(_page.id)!.enabled) {
        phases.add(controller.runtimeOf(_page.id).phase);
      }
    };
    await Future.wait([
      controller.setGatewayEnabled(_page.id, false),
      controller.setGatewayEnabled(_page.id, true),
    ]);
    expect(routesAtRemoval.single.single.pageGateway, isNull);
    expect(routesAtRemoval.single.single.rules, controller.rulesOf(_page.id));
    expect(routesAtPublish, hasLength(1));
    expect(routesAtPublish.single.single.pageGateway?.host.id, _page.id);
    expect(phases, hasLength(2));
    expect(phases, everyElement(ProxyGatewayPhase.connecting));
    expect(env.tun.plans.last.keepControlAddresses, isTrue);
    expect(
      env.tun.plans.last.gateways.single.rules,
      controller.rulesOf(_page.id),
    );
    expect(proxy.latestTunControls.keys, [_page.hostname]);
    expect(controller.connectedGatewayCount, 1);
    expect(controller.tunActive, isTrue);
    await controller.stop();
  });

  test('虚拟网卡撤销失败后保留规则并显示断线，重连后才显示已连接', () async {
    final env = await _setup(initialGateways: const [_page, _gwB]);
    final controller = env.controller;
    addTearDown(controller.onClose);
    await controller.setTunEnabled(true);
    await controller.start();
    final proxy = env.engine.activeProxy!;
    final ssh = env.engine.sessionsByGateway[_gwB.id]!;
    env.tun.beforeReconfigure = () async {
      env.tun.beforeReconfigure = null;
      throw const SystemProxyException('虚拟网卡与现有路由冲突');
    };
    await expectLater(
      controller.setGatewayEnabled(_page.id, false),
      throwsA(isA<SystemProxyException>()),
    );
    expect(controller.config.value.entryFor(_page.id)!.enabled, isTrue);
    expect(controller.runtimeOf(_page.id).phase, ProxyGatewayPhase.failed);
    final unavailable = proxy.latestRoutes.firstWhere(
      (r) => r.gatewayId == _page.id,
    );
    expect(unavailable.pageGateway, isNull);
    expect(unavailable.rules, controller.rulesOf(_page.id));
    await controller.reconnectGateway(_page.id);
    expect(controller.connectedGatewayCount, 2);
    expect(ssh.closed, isFalse);
    expect(env.engine.sessionsByGateway[_gwB.id], same(ssh));
    await controller.stop();
  });

  test('重选网关发布 DNS 期间停止，迟到的网卡确认不恢复已停止的连接', () async {
    final env = await _setup(initialGateways: const [_page]);
    final controller = env.controller;
    addTearDown(controller.onClose);
    await controller.setTunEnabled(true);
    await controller.start();
    await controller.setGatewayEnabled(_page.id, false);
    final publishing = Completer<void>();
    final release = Completer<void>();
    env.tun.beforeReconfigure = () async {
      if (env.tun.plans.last.keepControlAddresses) {
        publishing.complete();
        await release.future;
      }
    };
    final enabling = controller.setGatewayEnabled(_page.id, true);
    await publishing.future.timeout(const Duration(seconds: 2));
    expect(controller.connectedGatewayCount, 0);
    await controller.stop().timeout(const Duration(seconds: 2));
    release.complete();
    await enabling;
    await Future<void>.delayed(Duration.zero);
    expect(controller.phase.value, GlobalProxyPhase.stopped);
    expect(controller.runtimeOf(_page.id).phase, ProxyGatewayPhase.idle);
    expect(controller.tunActive, isFalse);
  });

  for (final failTun in [false, true]) {
    test('重选 Page 网关时${failTun ? '发布网卡规则' : '绑定路由'}失败，恢复停用状态并可再次启用', () async {
      final env = await _setup(initialGateways: const [_page]);
      final controller = env.controller;
      addTearDown(controller.onClose);
      await controller.setTunEnabled(true);
      await controller.start();
      final proxy = env.engine.activeProxy!;
      await controller.setGatewayEnabled(_page.id, false);
      if (failTun) {
        env.tun.beforeReconfigure = () async {
          if (env.tun.plans.last.gateways.isNotEmpty) {
            throw const SystemProxyException('虚拟网卡与现有路由冲突');
          }
        };
      } else {
        proxy.beforeRouteUpdate = () async {
          proxy.beforeRouteUpdate = null;
          throw const SshEngineException('网关配置无效');
        };
      }
      await expectLater(
        controller.setGatewayEnabled(_page.id, true),
        throwsA(
          failTun ? isA<SystemProxyException>() : isA<SshEngineException>(),
        ),
      );
      expect(controller.config.value.entryFor(_page.id)!.enabled, isFalse);
      expect(controller.connectedGatewayCount, 0);
      expect(controller.runtimeOf(_page.id).phase, ProxyGatewayPhase.idle);
      expect(proxy.latestRoutes, isEmpty);
      expect(proxy.latestTunControls, isEmpty);
      expect(env.tun.plans.last.gateways, isEmpty);
      env.tun.beforeReconfigure = null;
      await controller.setGatewayEnabled(_page.id, true);
      expect(controller.connectedGatewayCount, 1);
      expect(proxy.latestRoutes.single.pageGateway?.host.id, _page.id);
      expect(controller.tunActive, isTrue);
      await controller.stop();
    });
  }

  test('编辑规则先更新监听并复用控制地址，任一阶段失败都保留旧分流', () async {
    final env = await _setup(initialGateways: const [_page]);
    final controller = env.controller;
    addTearDown(controller.onClose);
    await controller.setTunEnabled(true);
    await controller.start();
    final proxy = env.engine.activeProxy!;
    final original = controller.rulesOf(_page.id);
    final updated = [
      ...original,
      const ProxyRule(type: ProxyRuleType.ip, value: '192.0.2.17'),
    ];
    proxy.beforeRouteUpdate = () async {
      proxy.beforeRouteUpdate = null;
      throw const SshEngineException('网关配置无效');
    };
    await expectLater(
      controller.updateGatewayRules(_page.id, updated),
      throwsA(isA<SshEngineException>()),
    );
    expect(env.tun.plans, isEmpty);
    expect(controller.rulesOf(_page.id), original);
    env.tun.beforeReconfigure = () async {
      expect(proxy.latestRoutes.single.rules, updated);
      expect(env.tun.plans.last.keepControlAddresses, isTrue);
    };
    env.tun.failReconfigure = true;
    await expectLater(
      controller.updateGatewayRules(_page.id, updated),
      throwsA(isA<SystemProxyException>()),
    );
    expect(proxy.latestRoutes.single.rules, original);
    expect(controller.rulesOf(_page.id), original);
    expect(
      (await env.settings.readGlobalDynamicProxyConfig())!.rulesFor(_page.id),
      original,
    );
    env.tun.failReconfigure = false;
    await controller.updateGatewayRules(_page.id, updated);
    expect(proxy.latestRoutes.single.rules, updated);
    expect(env.tun.plans.last.gateways.single.rules, updated);
    env.tun.beforeReconfigure = null;
    final replacement = [
      ...original,
      const ProxyRule(type: ProxyRuleType.ip, value: '2001:db8:77::/48'),
    ];
    await controller.updateGatewayRules(_page.id, replacement);
    expect(proxy.latestRoutes.single.rules, replacement);
    expect(env.tun.plans.last.gateways.single.rules, replacement);
    expect(env.engine.events.where((e) => e == 'tun.enable'), hasLength(1));
    await controller.stop();
  });

  test('切换全局出口前保持原网卡范围，认证或绑定失败恢复分流且可重试', () async {
    final env = await _setup(initialGateways: const [_gwA, _gwB]);
    final controller = env.controller;
    addTearDown(controller.onClose);
    await controller.setSystemProxyEnabled(false);
    await controller.setTunEnabled(true);
    await controller.setGatewayEnabled(_gwB.id, false);
    await controller.start();
    final proxy = env.engine.activeProxy!;
    final original = env.engine.sessionsByGateway[_gwA.id]!;
    Future<void> switchToGlobal() =>
        controller.setRoutingMode(ProxyMode.global, globalGatewayId: _gwB.id);
    env.engine.failGateways.add(_gwB.id);
    await expectLater(switchToGlobal(), throwsA(isA<SshEngineException>()));
    expect(env.tun.plans, isNotEmpty);
    expect(env.tun.plans.every((p) => !p.global), isTrue);
    expect(controller.config.value.mode, ProxyMode.rule);
    expect(proxy.latestRoutes.single.gatewayId, _gwA.id);
    expect(original.closed, isFalse);

    env.engine.failGateways.clear();
    proxy.beforeRouteUpdate = () async {
      proxy.beforeRouteUpdate = null;
      expect(env.tun.plans.last.global, isTrue);
      expect(controller.config.value.mode, ProxyMode.rule);
      throw const SshEngineException('网关配置无效');
    };
    await expectLater(switchToGlobal(), throwsA(isA<SshEngineException>()));
    expect(env.tun.plans.last.global, isFalse);
    expect(env.tun.plans.last.gateways.single.gatewayId, _gwA.id);
    expect(proxy.latestConfig!.mode, ProxyMode.rule);
    expect(
      (await env.settings.readGlobalDynamicProxyConfig())!.mode,
      ProxyMode.rule,
    );
    expect(env.engine.sessionsByGateway[_gwB.id]!.closed, isTrue);
    expect(original.closed, isFalse);

    await switchToGlobal();
    expect(env.tun.plans.last.global, isTrue);
    expect(controller.runtimeOf(_gwB.id).phase, ProxyGatewayPhase.connected);
    env.tun.beforeReconfigure = () async {
      expect(controller.config.value.mode, ProxyMode.global);
    };
    env.tun.failReconfigure = true;
    await expectLater(
      controller.setRoutingMode(ProxyMode.rule),
      throwsA(isA<SystemProxyException>()),
    );
    expect(controller.config.value.mode, ProxyMode.global);
    expect(proxy.latestConfig!.mode, ProxyMode.global);
    env.tun.failReconfigure = false;
    await controller.setRoutingMode(ProxyMode.rule);
    expect(controller.config.value.mode, ProxyMode.rule);
    expect(env.tun.plans.last.global, isFalse);
    expect(proxy.latestRoutes.single.gatewayId, _gwA.id);
    expect(env.engine.activeProxy, same(proxy));
    expect(env.engine.events.where((e) => e == 'tun.enable'), hasLength(1));
    expect(
      env.engine.events.where((e) => e.startsWith('systemProxy.')),
      isEmpty,
    );
    await controller.stop();
  });

  test('全局路由已发布但监听和回滚均失败时，单独撤销网卡接管', () async {
    final env = await _setup(initialGateways: const [_gwA]);
    final controller = env.controller;
    addTearDown(controller.onClose);
    await controller.setSystemProxyEnabled(false);
    await controller.setTunEnabled(true);
    await controller.start();
    final proxy = env.engine.activeProxy!;
    proxy.beforeRouteUpdate = () async {
      proxy.beforeRouteUpdate = null;
      expect(env.tun.plans.last.global, isTrue);
      env.tun.failReconfigure = true;
      throw const SshEngineException('网关配置无效');
    };
    await expectLater(
      controller.setRoutingMode(ProxyMode.global, globalGatewayId: _gwA.id),
      throwsA(isA<SshEngineException>()),
    );
    expect(controller.tunActive, isFalse);
    expect(controller.config.value.tunEnabled, isFalse);
    expect(controller.config.value.mode, ProxyMode.rule);
    expect(proxy.latestTunActive, isFalse);
    expect(env.engine.events.where((e) => e == 'tun.restore'), hasLength(1));
    expect(
      env.engine.events.where((e) => e.startsWith('systemProxy.')),
      isEmpty,
    );
    await controller.stop();
  });

  test('运行时保护参与分流的网关和规则，停用后可移出且不再重配网卡', () async {
    final env = await _setup(initialGateways: const [_gwA, _gwB]);
    addTearDown(env.controller.onClose);
    final controller = env.controller;
    await controller.setTunEnabled(true);
    await controller.start();
    final original = controller.rulesOf('gw-a');
    expect(original, isNotEmpty);
    env.engine.events.clear();
    await expectLater(controller.removeGateway('gw-a'), throwsStateError);
    await expectLater(
      controller.handleGatewayRemoving('gw-a'),
      throwsStateError,
    );
    await expectLater(
      controller.updateGatewayRules('gw-a', []),
      throwsStateError,
    );
    expect(controller.rulesOf('gw-a'), original);
    expect(env.engine.events, isEmpty);
    await controller.setGatewayEnabled('gw-a', false);
    env.engine.events.clear();
    await controller.updateGatewayRules('gw-a', []);
    await controller.removeGateway('gw-a');
    expect(env.engine.events, isEmpty);
    expect(controller.config.value.hasGateway('gw-a'), isFalse);
    expect(controller.isRunning, isTrue);
    await controller.stop();
    await controller.removeGateway('gw-b');
    expect(controller.orderedGateways, isEmpty);
  });

  test('从侧栏删除包含正在代理的网关的文件夹时，整批拒绝', () async {
    final env = await _setup(
      initialGateways: [
        _gwA.copyWith(folderId: 'folder'),
        _gwB.copyWith(folderId: 'folder'),
      ],
    );
    addTearDown(env.controller.onClose);
    await env.controller.setGatewayEnabled('gw-a', false);
    await env.controller.start();
    await expectLater(
      env.gateways.removeInFolders({'folder'}),
      throwsStateError,
    );
    expect(await env.gateways.findSaved('gw-a'), isNotNull);
    expect(await env.gateways.findSaved('gw-b'), isNotNull);
    expect(env.controller.orderedGateways, hasLength(2));
    await env.controller.stop();
  });

  test('全局模式保护实际出口，允许移出其他网关并释放旧连接', () async {
    final env = await _setup(initialGateways: const [_gwA, _gwB]);
    addTearDown(env.controller.onClose);
    final controller = env.controller;
    await controller.setGatewayEnabled('gw-b', false);
    await controller.start();
    await controller.setRoutingMode(ProxyMode.global, globalGatewayId: 'gw-b');
    await expectLater(controller.removeGateway('gw-b'), throwsStateError);
    await controller.removeGateway('gw-a');
    expect(env.engine.sessionsByGateway['gw-a']!.closed, isTrue);
    expect(controller.isRunning, isTrue);
    expect(controller.config.value.globalGatewayId, 'gw-b');
    await controller.stop();
  });

  test('运行中开启网卡时点击停止，取消启动并按顺序恢复', () async {
    final env = await _setup(initialGateways: const [_gwA]);
    addTearDown(env.controller.onClose);
    await env.controller.setSystemProxyEnabled(true);
    await env.controller.setTunEnabled(false);
    await env.controller.start();
    final opening = Completer<void>();
    final waiting = Completer<void>();
    env.tun.beforeReady = () {
      opening.complete();
      return waiting.future;
    };
    final enable = env.controller.setTunEnabled(true);
    await opening.future.timeout(const Duration(seconds: 1));
    env.engine.events.clear();
    try {
      await Future.wait([enable, env.controller.stop()])
          .timeout(const Duration(seconds: 1));
    } finally {
      waiting.complete();
    }
    expect(env.engine.events, [
      'tun.restore',
      'systemProxy.restore',
      'proxy.close',
    ]);
    expect(env.controller.phase.value, GlobalProxyPhase.stopped);
    expect(env.controller.tunPhase.value, GlobalTakeoverPhase.off);
    expect(env.controller.config.value.tunEnabled, isFalse);
  });

  test('停止恢复失败时保留网关保护与监听，重试完成后才允许移出', () async {
    final env = await _setup(initialGateways: const [_gwA]);
    addTearDown(env.controller.onClose);
    await env.controller.setTunEnabled(true);
    await env.controller.start();
    env.tun.failRestore = true;
    await expectLater(
      env.controller.stop(),
      throwsA(isA<SystemProxyException>()),
    );
    expect(env.controller.tunNeedsRestore, isTrue);
    expect(env.engine.activeProxy!.closed, isFalse);
    await expectLater(env.controller.removeGateway('gw-a'), throwsStateError);
    env.tun.failRestore = false;
    await env.controller.stop();
    await env.controller.removeGateway('gw-a');
    expect(env.controller.orderedGateways, isEmpty);
  });

  for (final waitingForTun in [true, false]) {
    test('更新规则后停止不等待${waitingForTun ? '网卡重配' : '代理路由更新'}，保留修改并只恢复一次', () async {
      final env = await _setup(initialGateways: const [_gwA]);
      addTearDown(env.controller.onClose);
      await env.controller.setSystemProxyEnabled(true);
      await env.controller.setTunEnabled(true);
      await env.controller.start();
      final started = Completer<void>();
      final blocked = Completer<void>();
      Future<void> holdUpdate() {
        started.complete();
        return blocked.future;
      }

      if (waitingForTun) {
        env.tun.beforeReconfigure = holdUpdate;
      } else {
        env.engine.activeProxy!.beforeRouteUpdate = holdUpdate;
      }
      final remaining = [
        ...env.controller.rulesOf('gw-a'),
        const ProxyRule(type: ProxyRuleType.domainSuffix, value: 'added.test'),
      ];
      final editing = env.controller.updateGatewayRules('gw-a', remaining);
      await started.future.timeout(const Duration(seconds: 1));
      env.engine.events.clear();
      final stopping = env.controller.stop();
      final repeated = env.controller.stop();
      try {
        expect(env.controller.phase.value, GlobalProxyPhase.stopping);
        await Future.wait([editing, stopping, repeated])
            .timeout(const Duration(seconds: 1));
        expect(env.controller.phase.value, GlobalProxyPhase.stopped);
        expect(env.engine.events, [
          'tun.restore',
          'systemProxy.restore',
          'proxy.close',
        ]);
      } finally {
        blocked.completeError(const SystemProxyException('迟到的更新失败'));
      }
      await Future<void>.delayed(Duration.zero);
      expect(env.controller.rulesOf('gw-a'), remaining);
      expect(
        (await env.settings.readGlobalDynamicProxyConfig())!.rulesFor('gw-a'),
        remaining,
      );
      expect(env.controller.error.value, isNull);
    });
  }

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
