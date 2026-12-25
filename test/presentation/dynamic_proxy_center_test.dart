import 'dart:async';
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/gateways/gateway_controller.dart';
import 'package:pagashell/application/proxy/global_dynamic_proxy_controller.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/domain/entities/global_dynamic_proxy_config.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/proxy_config.dart';
import 'package:pagashell/domain/proxy/dynamic_proxy_engine.dart';
import 'package:pagashell/domain/proxy/proxy_tun.dart';
import 'package:pagashell/domain/proxy/system_proxy.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';
import 'package:pagashell/presentation/components/app_icon.dart';
import 'package:pagashell/presentation/components/app_text_form_field.dart';
import 'package:pagashell/presentation/proxy/dynamic_proxy_center_panel.dart';
import 'package:pagashell/presentation/theme/app_theme.dart';

import '../support/fake_app_window.dart';
import '../support/in_memory_binding.dart';

class _FakeWidgetGatewaySession implements ProxyGatewaySession {
  final _done = Completer<void>();

  @override
  Future<void> get done => _done.future;

  @override
  Future<void> close() async {
    if (!_done.isCompleted) _done.complete();
  }
}

class _FakeWidgetGlobalProxySession implements GlobalDynamicProxySession {
  final _done = Completer<void>();
  List<ProxyGatewayRoute> latestRoutes = const [];
  bool latestTunActive = false;
  bool closed = false;

  @override
  Future<void> get done => _done.future;

  ProxyTrafficSnapshot? traffic;
  @override
  Future<ProxyTrafficSnapshot?> readTraffic() async => traffic;

  @override
  Future<void> updateRoutes(
    GlobalDynamicProxyConfig config, {
    required List<ProxyGatewayRoute> gateways,
    UpstreamProxyConfig? upstream,
    bool tunActive = false,
    Map<String, List<String>> tunControlAddresses = const {},
  }) async {
    latestRoutes = gateways;
    latestTunActive = tunActive;
  }

  @override
  Future<void> close() async {
    closed = true;
    if (!_done.isCompleted) _done.complete();
  }
}

class _FakeWidgetGlobalProxyEngine implements GlobalDynamicProxyEngine {
  _FakeWidgetGlobalProxySession? activeSession;
  final connectedGateways = <String, SshGateway>{};
  final directAddressesByGateway = <String, List<String>>{};

  @override
  Future<ProxyGatewaySession> connectSshGateway(
    SshGateway gateway, {
    List<String> directAddresses = const [],
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
  }) async {
    connectedGateways[gateway.host.id] = gateway;
    directAddressesByGateway[gateway.host.id] = List.of(directAddresses);
    return _FakeWidgetGatewaySession();
  }

  @override
  Future<GlobalDynamicProxySession> startGlobalProxy(
    GlobalDynamicProxyConfig config, {
    required List<ProxyGatewayRoute> gateways,
    UpstreamProxyConfig? upstream,
    bool tunActive = false,
    Map<String, List<String>> tunControlAddresses = const {},
  }) async {
    final session = _FakeWidgetGlobalProxySession()
      ..latestRoutes = gateways
      ..latestTunActive = tunActive;
    return activeSession = session;
  }
}

class _FakeWidgetSystemProxy implements SystemProxy, SystemProxyLease {
  bool active = false;
  int enableCount = 0;
  int restoreCount = 0;

  @override
  UpstreamProxyConfig? get chainedUpstream => null;

  @override
  Future<UpstreamProxyConfig?> inspectUpstream(ProxyConfig config) async =>
      null;

  @override
  SystemProxyLease createLease(ProxyConfig config) => this;

  @override
  Future<void> enable() async {
    enableCount++;
    active = true;
  }

  @override
  Future<void> restore() async {
    restoreCount++;
    active = false;
  }
}

class _FakeWidgetTun implements ProxyTun, ProxyTunLease {
  final _done = Completer<void>();
  bool active = false;
  int reconfigureCount = 0;
  int restoreCount = 0;
  List<String> latestControlHosts = const [];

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
  ) async {
    latestControlHosts = hosts.toList();
    return {
      for (final host in hosts) host: ['192.0.2.10'],
    };
  }

  @override
  Future<void> enable({required Future<void> cancelled}) async {
    active = true;
  }

  @override
  Future<Map<String, List<String>>> reconfigure(
    TunRoutingSpec spec, {
    required Iterable<String> controlHosts,
  }) async {
    reconfigureCount++;
    latestControlHosts = controlHosts.toList();
    return {
      for (final host in controlHosts) host: ['192.0.2.10'],
    };
  }

  @override
  Future<void> get done => _done.future;

  @override
  Future<void> restore() async {
    restoreCount++;
    active = false;
  }
}

void main() {
  tearDown(Get.reset);

  Future<
    ({
      _FakeWidgetGlobalProxyEngine engine,
      _FakeWidgetSystemProxy systemProxy,
      _FakeWidgetTun tun,
      FakeAppWindow appWindow,
      GlobalDynamicProxyController globalProxy,
      SessionController sessions,
    })
  >
  pumpApp(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final engine = _FakeWidgetGlobalProxyEngine();
    final systemProxy = _FakeWidgetSystemProxy();
    final tun = _FakeWidgetTun();
    final appWindow = FakeAppWindow();
    final secretStore = InMemorySecretStore();

    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(
          globalProxyEngine: engine,
          systemProxy: systemProxy,
          proxyTun: tun,
          appWindow: appWindow,
          secretStore: secretStore,
        ),
      ),
    );
    await tester.pumpAndSettle();

    final gateways = Get.find<GatewayController>();
    const gwA = Host(
      id: 'gw-a',
      name: '研发网关',
      hostname: 'dev-gw.example.test',
      gatewayType: GatewayType.page,
      pageClientId: 'dev',
    );
    const gwB = Host(
      id: 'gw-b',
      name: '测试网关',
      hostname: 'qa-gw.example.test',
      gatewayType: GatewayType.page,
      pageClientId: 'qa',
    );
    await gateways.save(gwA);
    await gateways.savePassword(gwA.id, 'tok-a');
    await gateways.save(gwB);
    await gateways.savePassword(gwB.id, 'tok-b');
    await tester.pumpAndSettle();

    final globalProxy = Get.find<GlobalDynamicProxyController>();
    await globalProxy.ready;
    await tester.pumpAndSettle();

    return (
      engine: engine,
      systemProxy: systemProxy,
      tun: tun,
      appWindow: appWindow,
      globalProxy: globalProxy,
      sessions: Get.find<SessionController>(),
    );
  }

  testWidgets('切换分流模式和系统代理串联选项后，虚拟网卡提示保持一致', (tester) async {
    final env = await pumpApp(tester);
    await env.globalProxy.addGateway('gw-a');
    env.sessions.openGlobalDynamicProxy();
    await tester.pumpAndSettle();
    final help = find.byKey(const ValueKey('global-proxy-tun-help'));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    Future<void> checkHint() async {
      await mouse.moveTo(tester.getCenter(help));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(find.text('规则分流只接管命中规则的流量，全局出口接管默认流量。无需开启系统代理'), findsOneWidget);
      await mouse.moveTo(Offset.zero);
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
    }

    await checkHint();
    await tester.tap(find.byKey(const ValueKey('global-proxy-system-toggle')));
    await tester.pumpAndSettle();
    await checkHint();
    await tester.tap(find.byKey(const ValueKey('global-proxy-chain-toggle')));
    await tester.pumpAndSettle();
    await checkHint();
    await tester.tap(find.byKey(const ValueKey('global-proxy-mode-global')));
    await tester.pumpAndSettle();
    await checkHint();
  });

  testWidgets('输入仅刷新当前规则，保存保留焦点并继续处理校验和筛选', (tester) async {
    final env = await pumpApp(tester);
    await env.globalProxy.addGateway(
      'gw-a',
      rules: const [
        ProxyRule(type: ProxyRuleType.domainExact, value: 'first.test'),
        ProxyRule(type: ProxyRuleType.domainExact, value: 'second.test'),
      ],
    );
    env.sessions.openGlobalDynamicProxy();
    await tester.pumpAndSettle();
    final fields = find.descendant(
      of: find.byKey(const ValueKey('global-proxy-gw-gw-a')),
      matching: find.byType(AppTextFormField),
    );
    await tester.showKeyboard(fields.first);
    await tester.pump();
    final first = tester.widget<AppTextFormField>(fields.first).controller;
    final second = tester.widget<AppTextFormField>(fields.last);
    tester.testTextInput.enterText('edited.test');
    await tester.pump();
    expect(tester.widget<AppTextFormField>(fields.last), same(second));
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pumpAndSettle();
    expect(env.globalProxy.rulesOf('gw-a').first.value, 'edited.test');
    expect(
      tester.widget<AppTextFormField>(fields.first).controller,
      same(first),
    );
    tester.testTextInput.enterText('bad/path');
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pumpAndSettle();
    expect(find.text('请填写域名，不包含协议、端口或通配符'), findsOneWidget);
    expect(env.globalProxy.rulesOf('gw-a').first.value, 'edited.test');
    await tester.enterText(fields.first, 'valid.test');
    await tester.pump();
    expect(find.text('请填写域名，不包含协议、端口或通配符'), findsNothing);
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('global-proxy-filter-rule-gw-a')),
      'valid',
    );
    await tester.pumpAndSettle();
    expect(fields, findsOneWidget);
    await tester.enterText(fields.first, 'changed.test');
    await tester.pumpAndSettle();
    expect(find.text('没有匹配的规则'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pumpAndSettle();
    expect(env.globalProxy.rulesOf('gw-a').map((rule) => rule.value), [
      'changed.test',
      'second.test',
    ]);
  });

  testWidgets('折叠的网关首次展开使用最新规则，收起再展开保留未保存行', (tester) async {
    final env = await pumpApp(tester);
    await env.globalProxy.addGateway('gw-b');
    await env.globalProxy.addGateway('gw-a');
    env.sessions.openGlobalDynamicProxy();
    await tester.pumpAndSettle();
    final expand = find.byKey(const ValueKey('global-proxy-gw-expand-gw-b'));
    final add = find.byKey(const ValueKey('global-proxy-add-rule-gw-b'));
    expect(add, findsNothing);
    await env.globalProxy.updateGatewayRules('gw-b', const [
      ProxyRule(type: ProxyRuleType.domainSuffix, value: 'after.test'),
    ]);
    await tester.pumpAndSettle();
    expect(find.text('after.test'), findsNothing);
    await tester.tap(expand);
    await tester.pumpAndSettle();
    expect(find.text('after.test'), findsOneWidget);
    await tester.tap(add);
    await tester.pumpAndSettle();
    await tester.tap(expand);
    await tester.pumpAndSettle();
    await tester.tap(expand);
    await tester.pumpAndSettle();
    expect(find.text('after.test'), findsOneWidget);
    final fields = find.descendant(
      of: find.byKey(const ValueKey('global-proxy-gw-gw-b')),
      matching: find.byType(AppTextFormField),
    );
    expect(
      tester
          .widgetList<AppTextFormField>(fields)
          .map((field) => field.controller.text),
      ['after.test', ''],
    );
    expect(env.globalProxy.rulesOf('gw-b'), hasLength(1));
  });

  testWidgets('长规则列表与网关共用滚动区域，跨屏保存、筛选和拖入时保留草稿', (tester) async {
    final env = await pumpApp(tester);
    final proxy = env.globalProxy;
    await proxy.addGateway(
      'gw-a',
      rules: [
        for (var i = 0; i < 256; i++)
          ProxyRule(type: ProxyRuleType.domainExact, value: 'row$i.test'),
      ],
    );
    env.sessions.openGlobalDynamicProxy();
    await tester.pumpAndSettle();
    Finder keyed(String value) => find.byKey(ValueKey(value));
    final gateway = keyed('global-proxy-gw-gw-a');
    final fields = find.descendant(
      of: gateway,
      matching: find.byType(AppTextFormField),
    );
    final scroll = Scrollable.of(tester.element(fields.first)).position;
    expect(fields.evaluate().length, inInclusiveRange(2, 40));
    expect(find.text('row0.test').hitTestable(), findsOneWidget);
    expect(find.text('row255.test'), findsNothing);
    final initial = tester.widget<AppTextFormField>(fields.first).controller;
    await tester.enterText(fields.first, 'before-scroll.test');
    await tester.pump();
    scroll.jumpTo(scroll.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(find.text('row255.test').hitTestable(), findsOneWidget);
    await tester.enterText(fields.last, 'after-scroll.test');
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pumpAndSettle();
    expect(proxy.rulesOf('gw-a'), hasLength(256));
    expect(proxy.rulesOf('gw-a').first.value, 'before-scroll.test');
    expect(proxy.rulesOf('gw-a').last.value, 'after-scroll.test');
    expect(find.text('before-scroll.test'), findsNothing);
    expect(() => initial.addListener(() {}), throwsFlutterError);
    scroll.jumpTo(0);
    await tester.pumpAndSettle();
    final filter = keyed('global-proxy-filter-rule-gw-a');
    await tester.enterText(filter, 'after-scroll');
    await tester.pumpAndSettle();
    expect(fields, findsOneWidget);
    expect(find.text('after-scroll.test').hitTestable(), findsOneWidget);
    await tester.enterText(filter, '');
    await tester.pumpAndSettle();
    expect(find.text('before-scroll.test').hitTestable(), findsOneWidget);
    await tester.enterText(fields.first, 'edited-again.test');
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pumpAndSettle();
    expect(proxy.rulesOf('gw-a').first.value, 'edited-again.test');
    await tester.tap(keyed('global-proxy-add-rule-gw-a'));
    await tester.pumpAndSettle();
    scroll.jumpTo(scroll.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(
      tester.widget<AppTextFormField>(fields.last).controller.text,
      isEmpty,
    );
    expect(fields.last.hitTestable(), findsOneWidget);
    final tail = tester.widget<AppTextFormField>(fields.last);
    final drag = await tester.startGesture(
      tester.getCenter(keyed('sidebar-host-row-gw-b')),
    );
    await tester.pump();
    await drag.moveTo(tester.getCenter(fields.last));
    await tester.pump();
    expect(tester.widget<AppTextFormField>(fields.last), same(tail));
    await drag.up();
    await tester.pumpAndSettle();
    expect(proxy.orderedGateways.map((host) => host.id), ['gw-a', 'gw-b']);
    expect(keyed('global-proxy-gw-expand-gw-b').hitTestable(), findsOneWidget);
    expect(
      tester.widget<AppTextFormField>(fields.last).controller.text,
      isEmpty,
    );
    expect(proxy.rulesOf('gw-a'), hasLength(256));
  });

  testWidgets('添加网关支持目录展开，选择后隐藏已加入网关及空目录', (tester) async {
    final env = await pumpApp(tester);
    final folders = Get.find<GatewayFolderController>();
    final folder = await folders.create(name: '测试网关目录');
    final gateways = Get.find<GatewayController>();
    final gateway = gateways.hosts.firstWhere((host) => host.id == 'gw-b');
    await gateways.save(gateway.copyWith(folderId: folder.id));
    env.sessions.openGlobalDynamicProxy();
    await tester.pumpAndSettle();

    final addButton = find.byKey(const ValueKey('global-proxy-add-gateway'));
    final popover = find.byKey(
      const ValueKey('global-proxy-add-gateway-popover'),
    );
    final folderRow = find.byKey(
      ValueKey('global-proxy-add-gateway-folder-${folder.id}'),
    );
    final option = find.byKey(const ValueKey('global-proxy-pick-gw-gw-b'));
    await tester.tap(addButton);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(option, findsNothing);
    await tester.tap(folderRow);
    await tester.pump();
    expect(popover, findsOneWidget);
    expect(env.globalProxy.orderedGateways, isEmpty);
    await tester.tap(option);
    await tester.pumpAndSettle();
    expect(popover, findsNothing);
    expect(env.globalProxy.orderedGateways.map((host) => host.id), ['gw-b']);
    expect(folders.expanded, isEmpty);

    await tester.tap(addButton);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(folderRow, findsNothing);
    expect(
      find.byKey(const ValueKey('global-proxy-pick-gw-gw-a')),
      findsOneWidget,
    );
    await tester.tap(addButton);
    await tester.pumpAndSettle();
  });

  testWidgets('顶栏打开动态代理中心默认为空，支持从侧栏拖入网关、独立保存规则、冲突提示、拖拽排序、移出与关标签保活', (
    tester,
  ) async {
    final env = await pumpApp(tester);

    // 顶栏动态代理图标应与按钮居中对齐，并与右侧设置图标垂直对齐。
    final proxyButton = find.byKey(
      const ValueKey('global-proxy-header-button'),
    );
    final proxyIcon = find.descendant(
      of: proxyButton,
      matching: find.byType(AppIcon),
    );
    final settingsButton = find.byKey(const ValueKey('app-settings-button'));
    final settingsIcon = find.descendant(
      of: settingsButton,
      matching: find.byType(AppIcon),
    );
    final proxyButtonCenter = tester.getCenter(proxyButton);
    final proxyIconCenter = tester.getCenter(proxyIcon);
    final settingsIconCenter = tester.getCenter(settingsIcon);
    expect((proxyIconCenter.dx - proxyButtonCenter.dx).abs(), lessThan(0.5));
    expect((proxyIconCenter.dy - proxyButtonCenter.dy).abs(), lessThan(0.5));
    expect((proxyIconCenter.dy - settingsIconCenter.dy).abs(), lessThan(0.5));

    // 左侧网关不再展示动态代理入口。
    expect(
      find.byKey(const ValueKey('gateway-quick-proxy-gw-a')),
      findsNothing,
    );

    // 点击顶栏动态代理按钮直接打开「动态代理」页签，不再弹出悬浮窗。
    await tester.tap(proxyButton);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('global-proxy-quick-popover')),
      findsNothing,
    );
    expect(find.byType(DynamicProxyCenterPanel), findsOneWidget);
    expect(
      env.sessions.activeSessionId.value,
      SessionController.globalDynamicProxySessionId,
    );
    expect(find.text('动态代理'), findsNWidgets(2));

    // 默认没有已加入的网关，展示侧栏拖入空态提示。
    expect(env.globalProxy.orderedGateways, isEmpty);
    expect(find.text('从左侧「网关」栏拖拽网关到此处'), findsOneWidget);

    // 点击「添加网关」打开的下拉弹层宽度应保持紧凑（不撑满整屏），关闭后再走拖拽验证。
    final addButton = find.byKey(const ValueKey('global-proxy-add-gateway'));
    await tester.tap(addButton);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final addPopover = find.byKey(
      const ValueKey('global-proxy-add-gateway-popover'),
    );
    expect(addPopover, findsOneWidget);
    final popoverRect = tester.getRect(addPopover);
    expect(popoverRect.width, inInclusiveRange(200, 280));
    await tester.tap(addButton);
    await tester.pumpAndSettle();

    // 协议端口输入框采用紧凑高度（28px）。
    final httpPortSize = tester.getSize(
      find.byKey(const ValueKey('global-proxy-http-port')),
    );
    final socksPortSize = tester.getSize(
      find.byKey(const ValueKey('global-proxy-socks-port')),
    );
    expect(httpPortSize.height, AppTheme.inputCompactMinHeight);
    expect(socksPortSize.height, AppTheme.inputCompactMinHeight);

    // 从左侧侧边栏拖拽 gw-a 到动态代理中心拖放区。
    final sidebarGwA = find.byKey(const ValueKey('sidebar-host-row-gw-a'));
    final dropZone = find.byKey(
      const ValueKey('global-proxy-sidebar-drop-zone'),
    );
    final dragA = await tester.startGesture(tester.getCenter(sidebarGwA));
    await tester.pump();
    await dragA.moveTo(tester.getCenter(dropZone));
    await tester.pump();
    await dragA.up();
    await tester.pumpAndSettle();
    expect(env.globalProxy.orderedGateways.map((g) => g.id), ['gw-a']);

    // 筛选规则输入框采用与小号操作按钮匹配的紧凑高度。
    final filterSize = tester.getSize(
      find.byKey(const ValueKey('global-proxy-filter-rule-gw-a')),
    );
    final addRuleSize = tester.getSize(
      find.byKey(const ValueKey('global-proxy-add-rule-gw-a')),
    );
    expect(filterSize.height, AppTheme.inputCompactMinHeight);
    expect(
      (filterSize.height - addRuleSize.height).abs(),
      lessThanOrEqualTo(4),
    );

    // 再从左侧拖拽 gw-b 到 gw-a 卡片下半区域，插位到 #2。
    final sidebarGwB = find.byKey(const ValueKey('sidebar-host-row-gw-b'));
    final cardA = find.byKey(const ValueKey('global-proxy-gw-gw-a'));
    final rectA = tester.getRect(cardA);
    final dragB = await tester.startGesture(tester.getCenter(sidebarGwB));
    await tester.pump();
    await dragB.moveTo(Offset(rectA.center.dx, rectA.bottom - 6));
    await tester.pump();
    await dragB.up();
    await tester.pumpAndSettle();
    expect(env.globalProxy.orderedGateways.map((g) => g.id), ['gw-a', 'gw-b']);

    // 在动态代理中心独立配置规则（不回写网关实体），应检测到 gw-b 的 internal.test 规则冲突。
    await env.globalProxy.updateGatewayRules('gw-a', const [
      ProxyRule(type: ProxyRuleType.domainSuffix, value: 'internal.test'),
    ]);
    await env.globalProxy.updateGatewayRules('gw-b', const [
      ProxyRule(type: ProxyRuleType.domainSuffix, value: 'internal.test'),
      ProxyRule(type: ProxyRuleType.domainSuffix, value: 'qa.test'),
    ]);
    await tester.pumpAndSettle();
    expect(find.text('1 冲突'), findsOneWidget);
    expect(
      Get.find<GatewayController>().hosts
          .firstWhere((h) => h.id == 'gw-a')
          .proxyConfig
          .rules,
      isEmpty,
    );

    // 启动全局动态代理。
    await tester.tap(find.byKey(const ValueKey('global-proxy-start-button')));
    await tester.pumpAndSettle();
    expect(env.globalProxy.isRunning, isTrue);
    expect(env.globalProxy.connectedGatewayCount, 2);
    expect(find.text('↑ 0 B/s (0 B) · ↓ 0 B/s (0 B)'), findsOneWidget);
    expect(find.textContaining('Total'), findsNothing);
    final rule = find.text('internal.test').first;
    final editor = find
        .ancestor(of: rule, matching: find.byType(AppTextFormField))
        .first;
    final before = tester.widget<AppTextFormField>(editor);
    env.globalProxy.sendBytesPerSecond.value = 1536;
    env.globalProxy.totalReceivedBytes.value = 2097152;
    await tester.pumpAndSettle();
    expect(find.text('↑ 1.5 KB/s (0 B) · ↓ 0 B/s (2.0 MB)'), findsOneWidget);
    expect(tester.widget<AppTextFormField>(editor), same(before));

    // 真实的定时采样还会携带每个网关的流量，不能导致网关卡片整体重建。
    final original = env.globalProxy.runtimeOf('gw-a');
    final version = env.globalProxy.gatewaysVersion.value;
    env.engine.activeSession!.traffic = const ProxyTrafficSnapshot(
      sent: 4096,
      received: 8192,
      gateways: [
        ProxyGatewayTrafficSnapshot(
          gatewayId: 'gw-a',
          sent: 1024,
          received: 4096,
        ),
        ProxyGatewayTrafficSnapshot(
          gatewayId: 'gw-b',
          sent: 3072,
          received: 4096,
        ),
      ],
    );
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(original.sentBytes, 0);
    expect(env.globalProxy.runtimeOf('gw-a').sentBytes, 1024);
    expect(env.globalProxy.runtimeOf('gw-b').receivedBytes, 4096);
    expect(env.globalProxy.totalSentBytes.value, 4096);
    expect(env.globalProxy.gatewaysVersion.value, version);
    expect(tester.widget<AppTextFormField>(editor), same(before));

    // 运行中实时开启系统代理与虚拟网卡模式。
    await tester.tap(find.byKey(const ValueKey('global-proxy-system-toggle')));
    await tester.pumpAndSettle();
    expect(env.systemProxy.active, isTrue);

    await tester.tap(find.byKey(const ValueKey('global-proxy-tun-toggle')));
    await tester.pumpAndSettle();
    expect(env.tun.active, isTrue);

    // 不应显示上移/下移按钮，改为左侧拖拽手柄调整网关优先级。
    expect(find.byKey(const ValueKey('global-proxy-gw-up-gw-a')), findsNothing);
    expect(
      find.byKey(const ValueKey('global-proxy-gw-down-gw-a')),
      findsNothing,
    );
    final dragHandleA = find.byKey(const ValueKey('global-proxy-gw-drag-gw-a'));
    final cardB = find.byKey(const ValueKey('global-proxy-gw-gw-b'));
    expect(dragHandleA, findsOneWidget);

    // 拖拽 gw-a 到 gw-b 下半区域，实时热更新路由顺序为 [gw-b, gw-a]。
    final start = tester.getCenter(dragHandleA);
    final rectB = tester.getRect(cardB);
    final dropTarget = Offset(rectB.center.dx, rectB.bottom - 6);
    final gesture = await tester.startGesture(start);
    await tester.pump();
    await gesture.moveTo(dropTarget);
    await tester.pump();
    await gesture.up();
    await tester.pumpAndSettle();
    expect(
      env.engine.activeSession!.latestRoutes.map((r) => r.gatewayId).toList(),
      ['gw-b', 'gw-a'],
    );

    // 活跃的网关与已生效的规则没有移出入口。停用后才可确认移出。
    final remove = find.byKey(const ValueKey('global-proxy-gw-remove-gw-b'));
    final removeRule = find.byKey(
      const ValueKey('global-proxy-rule-remove-gw-b-0'),
    );
    expect(remove, findsNothing);
    expect(removeRule, findsNothing);
    await tester.tap(find.byKey(const ValueKey('global-proxy-gw-toggle-gw-b')));
    await tester.pumpAndSettle();
    expect(removeRule, findsOneWidget);
    final reconfigures = env.tun.reconfigureCount;
    await tester.tap(remove);
    await tester.pumpAndSettle();
    expect(find.text('将移除此网关的代理规则，侧栏中的网关会保留。'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('host-card-remove-cancel')));
    await tester.pumpAndSettle();
    expect(env.globalProxy.rulesOf('gw-b'), hasLength(2));
    await tester.tap(remove);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('host-card-remove-confirm')));
    await tester.pumpAndSettle();
    expect(remove, findsNothing);
    expect(env.tun.reconfigureCount, reconfigures);
    expect(
      env.engine.activeSession!.latestRoutes.map((r) => r.gatewayId).toList(),
      ['gw-a'],
    );
    expect(
      Get.find<GatewayController>().hosts.any((h) => h.id == 'gw-b'),
      isTrue,
    );

    // 关闭「动态代理中心」标签页：不弹确认框，全局动态代理保持后台运行。
    await tester.tap(
      find.byKey(
        const ValueKey(
          'session-tab-close-${SessionController.globalDynamicProxySessionId}',
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(Get.isDialogOpen, isFalse);
    expect(env.sessions.sessions, isEmpty);
    expect(env.globalProxy.isRunning, isTrue);
    expect(env.systemProxy.active, isTrue);
    expect(env.tun.active, isTrue);

    // 关闭主窗口先确认，不能在用户选择前中断代理或恢复系统设置。
    env.appWindow.requestClose();
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('window-close-confirmation')),
      findsOneWidget,
    );
    expect(env.globalProxy.isRunning, isTrue);
    expect(env.tun.active, isTrue);
    expect(env.systemProxy.active, isTrue);

    // 直接退出仍应恢复虚拟网卡与系统代理并停止全局动态代理。
    await tester.tap(find.byKey(const ValueKey('window-close-quit')));
    await tester.pumpAndSettle();
    expect(env.globalProxy.isRunning, isFalse);
    expect(env.tun.active, isFalse);
    expect(env.systemProxy.active, isFalse);
    expect(env.tun.restoreCount, 1);
    expect(env.systemProxy.restoreCount, 1);
    expect(env.appWindow.calls, contains('destroy'));
  });

  testWidgets('动态代理中心为多级跳板网关展示上级链路徽章并通过最外层首跳配置虚拟网卡防回环', (tester) async {
    final env = await pumpApp(tester);
    final gateways = Get.find<GatewayController>();
    const chainedGw = Host(
      id: 'gw-chained',
      name: '内网代理跳板',
      hostname: '10.88.0.2',
      username: 'jump',
      gatewayId: 'gw-a',
    );
    await gateways.save(chainedGw);
    await gateways.savePassword(chainedGw.id, 'chained-secret');
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('global-proxy-header-button')));
    await tester.pumpAndSettle();

    await env.globalProxy.addGateway(chainedGw.id);
    await env.globalProxy.setTunEnabled(true);
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('global-proxy-gw-upstream-gw-chained')),
      findsOneWidget,
    );
    expect(find.text('经 研发网关'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('global-proxy-start-button')));
    await tester.pumpAndSettle();

    expect(env.globalProxy.isRunning, isTrue);
    expect(env.tun.latestControlHosts, ['dev-gw.example.test']);
    expect(env.tun.latestControlHosts, isNot(contains('10.88.0.2')));
    final connected = env.engine.connectedGateways['gw-chained'];
    expect(connected, isNotNull);
    expect(connected!.chain.map((g) => g.host.id).toList(), [
      'gw-a',
      'gw-chained',
    ]);
    expect(env.engine.directAddressesByGateway['gw-chained'], ['192.0.2.10']);
    await env.globalProxy.stop();
    await tester.pumpAndSettle();
  });
}
