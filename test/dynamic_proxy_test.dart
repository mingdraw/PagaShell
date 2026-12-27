import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/gateways/gateway_controller.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/proxy_config.dart';
import 'package:pagashell/domain/proxy/dynamic_proxy_engine.dart';
import 'package:pagashell/domain/proxy/proxy_tun.dart';
import 'package:pagashell/domain/proxy/system_proxy.dart';
import 'package:pagashell/domain/repositories/known_host_repository.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/infrastructure/proxy/desktop_system_proxy.dart';
import 'package:pagashell/infrastructure/proxy/system_proxy_backend.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';
import 'package:pagashell/presentation/components/app_icon_button.dart';
import 'package:pagashell/presentation/components/app_text_form_field.dart';
import 'package:pagashell/presentation/localization/app_translations.dart';
import 'package:pagashell/presentation/proxy/clash_extension_dialog.dart';
import 'package:pagashell/presentation/proxy/dynamic_proxy_center_panel.dart';
import 'package:pagashell/presentation/proxy/dynamic_proxy_panel.dart';
import 'package:pagashell/presentation/proxy/v2ray_extension_dialog.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'support/in_memory_binding.dart';
import 'support/widget_capture.dart';

class _SharedHelper extends _Tun implements SharedNetworkHelper {}

class _Tun implements ProxyTun, ProxyTunLease {
  final ended = Completer<void>();
  final events = <String>[];
  List<String> latestControlHosts = const [];
  bool failEnable = false;
  bool failRestore = false;
  ProxyTunInstallation installation = ProxyTunInstallation.installed;
  bool failInstall = false;
  Completer<void>? installGate;
  Completer<void>? uninstallGate;
  int installs = 0;
  int uninstalls = 0;
  VoidCallback? beforeRestore;

  @override
  Future<ProxyTunInstallation> inspectInstallation() async => installation;

  @override
  Future<void> install() async {
    installs++;
    await installGate?.future;
    if (failInstall) {
      throw const SystemProxyException('虚拟网卡安装未完成，请确认管理员授权后重试');
    }
    installation = ProxyTunInstallation.installed;
  }

  @override
  Future<void> uninstall() async {
    uninstalls++;
    await uninstallGate?.future;
    installation = ProxyTunInstallation.notInstalled;
  }

  @override
  Future<ProxyTunLease> prepare(ProxyConfig config) async {
    events.add('prepare');
    return this;
  }

  @override
  Future<ProxyTunLease> prepareGlobal(TunRoutingSpec spec) async {
    events.add('prepare');
    return this;
  }

  @override
  Future<Map<String, List<String>>> reconfigure(
    TunRoutingSpec spec, {
    required Iterable<String> controlHosts,
  }) async {
    events.add('reconfigure');
    return prepareControlHosts(controlHosts);
  }

  @override
  Future<Map<String, List<String>>> prepareControlHosts(
    Iterable<String> hosts,
  ) async {
    latestControlHosts = hosts.toList();
    return {
      for (final host in hosts) host: ['192.0.2.21'],
    };
  }

  @override
  Future<void> enable({required Future<void> cancelled}) async {
    events.add('enable');
    if (failEnable) throw const SystemProxyException('TUN startup failed');
  }

  @override
  Future<void> get done => ended.future;

  @override
  Future<void> restore() async {
    beforeRestore?.call();
    events.add('restore');
    if (failRestore) throw const SystemProxyException('TUN restore failed');
  }
}

class _Secrets extends InMemorySecretStore {
  int reads = 0;
  @override
  Future<String?> read(String ref) {
    reads++;
    return super.read(ref);
  }
}

class _Proxy implements DynamicProxySession, DynamicProxyHotReload {
  final ended = Completer<void>();
  Completer<void>? closeGate;
  bool closed = false;
  bool reportDoneOnClose = true;
  Future<void>? _closing;
  final reloadedConfigs = <ProxyConfig>[];
  final reloadedUpstreams = <UpstreamProxyConfig?>[];
  Object? reloadError;
  @override
  Future<void> get done => ended.future;
  @override
  Future<void> updateRouting(
    ProxyConfig config, {
    UpstreamProxyConfig? upstream,
  }) async {
    if (reloadError != null) throw reloadError!;
    reloadedConfigs.add(config);
    reloadedUpstreams.add(upstream);
  }

  @override
  Future<void> close() => _closing ??= () async {
    await closeGate?.future;
    closed = true;
    if (reportDoneOnClose && !ended.isCompleted) {
      ended.complete();
      // 模拟真实 Rust 会话在 proxyStop 触发 done 后仍需异步关闭网关连接。
      await Future<void>.microtask(() {});
    }
  }();
}

class _TrafficProxy extends _Proxy implements DynamicProxyTrafficSource {
  int reads = 0;
  final resumedSample = Completer<ProxyTraffic>();

  @override
  Future<ProxyTraffic?> readTraffic() async {
    reads++;
    if (reads == 1) return (sent: 1024, received: 2);
    if (reads == 2) throw StateError('sample unavailable');
    return resumedSample.future;
  }
}

class _Engine implements SshEngine, DynamicProxyEngine {
  final proxies = <_Proxy>[];
  final gateways = <SshGateway?>[];
  final configs = <ProxyConfig>[];
  final upstreams = <UpstreamProxyConfig?>[];
  Completer<void>? startGate;
  _Proxy Function() createProxy = _Proxy.new;
  SshHostKey? hostKey;
  bool cancelled = false;
  Object? failure;

  @override
  Future<DynamicProxySession> startProxy(
    ProxyConfig config, {
    SshGateway? gateway,
    UpstreamProxyConfig? upstream,
    Map<String, List<String>> tunControlAddresses = const {},
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
  }) async {
    configs.add(config);
    gateways.add(gateway);
    upstreams.add(upstream);
    unawaited(cancelled?.then((_) => this.cancelled = true));
    if (hostKey case final key?) {
      final accepted = await verifyHostKey!(key);
      if (!accepted) {
        throw const SshEngineException('主机密钥未获信任，已取消连接');
      }
    }
    final proxy = createProxy();
    proxies.add(proxy);
    await startGate?.future;
    if (failure != null) throw failure!;
    return proxy;
  }

  @override
  Future<SshEngineSession> connect(
    Host host,
    SshCredentials credentials, {
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
  }) => throw StateError('Dynamic proxies must not open a target SSH session');
}

const _gateway = Host(
  id: 'proxy-gateway',
  name: 'Proxy gateway',
  hostname: 'jump.test',
);

class _SystemBackend implements SystemProxyBackend {
  final events = <String>[];
  Completer<void>? enableGate;
  Completer<void>? restoreGate;
  bool enableFails = false, restoreFails = false;
  UpstreamProxyConfig? previewUpstream;
  UpstreamProxyConfig? enabledUpstream;
  Object? inspectFailure;
  String? owner;
  void Function()? onEnable;

  @override
  Future<UpstreamProxyConfig?> inspectUpstream(ProxyConfig config) async {
    if (inspectFailure case final error?) throw error;
    if (!config.chainSystemProxy && previewUpstream != null) {
      throw const SystemProxyException('系统代理已被占用，请先停止其他代理或取消自动设置');
    }
    return config.chainSystemProxy ? previewUpstream : null;
  }

  @override
  Future<UpstreamProxyConfig?> enable(String owner, ProxyConfig config) async {
    events.add('enable');
    onEnable?.call();
    await enableGate?.future;
    this.owner = owner;
    if (enableFails) {
      throw const SystemProxyException('自动设置系统代理失败，请检查系统设置或取消自动设置');
    }
    return config.chainSystemProxy
        ? (enabledUpstream ?? previewUpstream)
        : null;
  }

  @override
  Future<void> restore(String owner) async {
    events.add('restore');
    await restoreGate?.future;
    if (restoreFails) throw StateError('restore failure');
    if (this.owner == owner) this.owner = null;
  }
}

void main() {
  final captureDir = Platform.environment['PAGASHELL_PROXY_CAPTURE_DIR'] ?? '';
  setUpAll(
    () => loadCaptureFonts(
      directory: captureDir,
      fonts: const [geistSans, lucideIcons, cascadiaMono],
    ),
  );
  tearDown(() {
    Get.reset();
    Get.locale = null;
  });

  Future<(_Engine, _Secrets, SessionController)> pump(
    WidgetTester tester, {
    Host host = _gateway,
    SystemProxy? systemProxy,
    ProxyTun? proxyTun,
    KnownHostRepository? knownHosts,
  }) async {
    tester.view.physicalSize = const Size(1360, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final engine = _Engine();
    final secrets = _Secrets();
    await tester.pumpWidget(
      RepaintBoundary(
        key: const ValueKey('proxy-capture'),
        child: PagaShellApp(
          binding: InMemoryBinding(
            sshEngine: engine,
            secretStore: secrets,
            systemProxy: systemProxy,
            proxyTun: proxyTun,
            knownHosts: knownHosts,
          ),
          platform: TargetPlatform.macOS,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await Get.find<GatewayController>().save(host);
    await Get.find<GatewayController>().savePassword(
      host.id,
      'test-token-only',
    );
    await tester.pumpAndSettle();
    secrets.reads = 0;
    return (engine, secrets, Get.find<SessionController>());
  }

  Future<void> capture(WidgetTester tester, String name) => captureWidget(
    tester,
    const ValueKey('proxy-capture'),
    name,
    directory: captureDir,
  );

  testWidgets('侧栏网关无动态代理入口，顶栏按钮直接打开全局动态代理中心页签且不读取凭据', (tester) async {
    final (engine, secrets, sessions) = await pump(tester);
    await tester.tap(find.text(_gateway.name), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    expect(find.widgetWithText(shadcn.MenuButton, '动态代理'), findsNothing);
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('global-proxy-header-button')));
    await tester.pumpAndSettle();
    expect(
      sessions.sessions.single.id,
      SessionController.globalDynamicProxySessionId,
    );
    expect(sessions.sessions.single.title, '动态代理');
    expect(sessions.sessions.single.kind, SessionKind.dynamicProxy);
    expect(sessions.sessions.single.phase, SessionPhase.closed);
    expect(find.byType(DynamicProxyCenterPanel), findsOneWidget);
    expect(
      sessions.openGlobalDynamicProxy(),
      SessionController.globalDynamicProxySessionId,
    );
    sessions.openGlobalPortForward();
    expect(sessions.sessions, hasLength(2));
    sessions.openGlobalDynamicProxy();
    await tester.pumpAndSettle();
    expect(find.byType(DynamicProxyCenterPanel), findsOneWidget);
    expect(find.text('直连'), findsNothing);
    expect(engine.proxies, isEmpty);
    expect(secrets.reads, 0);
    await capture(tester, 'proxy-global');
    await sessions.closeAll();
    await tester.pumpAndSettle();
  });

  testWidgets('Page 代理未启用直接关，运行时原生菜单、⌘W 和关闭按钮都先确认', (tester) async {
    final host = _gateway.copyWith(
      gatewayType: GatewayType.page,
      pageClientId: 'inside',
    );
    final (engine, _, sessions) = await pump(tester, host: host);
    var id = sessions.openProxy(host);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(ValueKey('session-tab-close-$id')));
    await tester.pumpAndSettle();
    expect(sessions.sessions, isEmpty);
    expect(Get.isDialogOpen, isFalse);

    id = sessions.openProxy(host);
    await tester.pumpAndSettle();
    await tester.tap(find.text('启动代理'));
    await tester.pumpAndSettle();
    const codec = StandardMethodCodec();
    final command = tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      'pagashell/window',
      codec.encodeMethodCall(const MethodCall('closeActiveTab')),
      null,
    );
    await tester.pumpAndSettle();
    expect(codec.decodeEnvelope((await command)!), isNull);
    expect(find.text('${host.name}（动态代理）'), findsOneWidget);
    expect(engine.proxies.single.closed, isFalse);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(sessions.sessions.single.phase, SessionPhase.ready);
    expect(engine.proxies.single.closed, isFalse);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyW);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('session-stop-and-close')),
      findsOneWidget,
    );
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(sessions.activeSessionId.value, id);
    expect(engine.proxies.single.closed, isFalse);

    await tester.tap(find.byKey(ValueKey('session-tab-close-$id')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('session-stop-and-close')));
    await tester.pumpAndSettle();
    expect(engine.proxies.single.closed, isTrue);
    expect(sessions.sessions, isEmpty);
    expect(Get.isDialogOpen, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('规则模式使用网关凭据，运行时可热更新模式与规则且锁定端口与系统代理，停止后可重启', (tester) async {
    final host = _gateway.copyWith(
      proxyConfig: const ProxyConfig(mode: ProxyMode.rule),
    );
    final (engine, secrets, sessions) = await pump(tester, host: host);
    sessions.openProxy(host);
    await tester.pumpAndSettle();
    await tester.tap(find.text('启动代理'));
    await tester.pumpAndSettle();
    expect(sessions.sessions.single.phase, SessionPhase.ready);
    expect(engine.gateways.single!.host.id, host.id);
    expect(secrets.reads, 1);
    expect(
      tester
          .widget<shadcn.RadioGroup<ProxyMode>>(
            find.byType(shadcn.RadioGroup<ProxyMode>),
          )
          .enabled,
      isTrue,
    );
    expect(
      tester
          .widget<AppTextFormField>(
            find.byKey(const ValueKey('proxy-HTTP(S)-port')),
          )
          .enabled,
      isFalse,
    );
    expect(
      tester
          .widget<shadcn.Checkbox>(
            find.byKey(const ValueKey('proxy-auto-system')),
          )
          .onChanged,
      isNull,
    );

    // 运行中不能修改协议端口或系统代理开关。
    final gateways = Get.find<GatewayController>();
    await expectLater(
      gateways.saveProxyConfig(
        host.id,
        const ProxyConfig(mode: ProxyMode.rule, httpPort: 28080),
      ),
      throwsStateError,
    );

    // 运行中新增规则热更新，不重建代理实例也不重新读取凭据。
    await tester.ensureVisible(find.text('添加规则'));
    await tester.tap(find.text('添加规则'));
    await tester.pumpAndSettle();
    final ruleValue = find.byKey(const ValueKey('proxy-rule-value'));
    await tester.ensureVisible(ruleValue);
    await tester.enterText(ruleValue, 'corp.internal');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(engine.proxies, hasLength(1));
    expect(engine.proxies.single.closed, isFalse);
    expect(engine.proxies.single.reloadedConfigs, hasLength(1));
    expect(
      engine.proxies.single.reloadedConfigs.last.rules.single.value,
      'corp.internal',
    );
    expect(
      (await gateways.findSaved(host.id))!.proxyConfig.rules.single.value,
      'corp.internal',
    );

    // 运行中切换至全局模式同样热更新。
    final globalCard = find.byKey(const ValueKey('proxy-mode-global'));
    await tester.ensureVisible(globalCard);
    await tester.tap(globalCard);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<shadcn.RadioGroup<ProxyMode>>(
            find.byType(shadcn.RadioGroup<ProxyMode>),
          )
          .value,
      ProxyMode.global,
    );
    expect(engine.proxies, hasLength(1));
    expect(engine.proxies.single.reloadedConfigs.last.mode, ProxyMode.global);
    expect(
      (await gateways.findSaved(host.id))!.proxyConfig.mode,
      ProxyMode.global,
    );
    expect(secrets.reads, 1);

    await tester.tap(find.text('停止代理'));
    await tester.pumpAndSettle();
    expect(engine.proxies.single.closed, isTrue);
    expect(sessions.sessions.single.phase, SessionPhase.closed);
    await tester.tap(find.text('启动代理'));
    await tester.pumpAndSettle();
    expect(engine.proxies, hasLength(2));
    expect(engine.configs.last.mode, ProxyMode.global);
    expect(secrets.reads, 2);
    await sessions.closeAll();
    await tester.pumpAndSettle();
    expect(engine.proxies.every((p) => p.closed), isTrue);
  });

  testWidgets('开启自动系统代理时热更新模式与规则不重复设置系统代理，热更新失败显示错误', (tester) async {
    final backend = _SystemBackend();
    final host = _gateway.copyWith(
      proxyConfig: const ProxyConfig(
        mode: ProxyMode.rule,
        autoSystemProxy: true,
      ),
    );
    final (engine, _, sessions) = await pump(
      tester,
      host: host,
      systemProxy: DesktopSystemProxy(backend: backend),
    );
    sessions.openProxy(host);
    await tester.pumpAndSettle();
    await tester.tap(find.text('启动代理'));
    await tester.pumpAndSettle();
    expect(backend.events, ['enable']);

    await tester.tap(find.byKey(const ValueKey('proxy-mode-global')));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(backend.events, ['enable']);
    expect(engine.proxies.single.reloadedConfigs.single.mode, ProxyMode.global);

    // 引擎拒绝热更新时，保留已保存配置并显示错误。
    engine.proxies.single.reloadError = const SshEngineException('动态代理未运行');
    await tester.tap(find.byKey(const ValueKey('proxy-mode-rule')));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(find.text('动态代理未运行'), findsOneWidget);
    expect(
      (await Get.find<GatewayController>().findSaved(host.id))!
          .proxyConfig
          .mode,
      ProxyMode.global,
    );

    await sessions.closeAll();
    await tester.pumpAndSettle();
    expect(backend.events, ['enable', 'restore']);
  });

  testWidgets('Page 使用已保存的最新端点、协议端口和令牌；删除网关清理代理', (tester) async {
    final host = _gateway.copyWith(
      gatewayType: GatewayType.page,
      pageClientId: 'inside',
    );
    final (engine, secrets, sessions) = await pump(tester, host: host);
    sessions.openProxy(host);
    await tester.pumpAndSettle();
    final controller = Get.find<GatewayController>();
    await controller.save(
      host.copyWith(hostname: 'new-relay.test', pageClientId: 'new-client'),
    );
    await tester.enterText(
      find.byKey(const ValueKey('proxy-HTTP(S)-port')),
      '28080',
    );
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    await tester.tap(find.text('启动代理'));
    await tester.pumpAndSettle();
    expect(engine.gateways.single!.host.hostname, 'new-relay.test');
    expect(engine.gateways.single!.host.pageClientId, 'new-client');
    expect(engine.gateways.single!.credentials.password, 'test-token-only');
    expect(engine.configs.single.httpPort, 28080);
    expect(engine.configs.single.httpsPort, 28080);
    expect(engine.configs.single.httpEnabled, isTrue);
    expect(engine.configs.single.httpsEnabled, isTrue);
    expect(secrets.reads, 1);
    await controller.remove(host.id);
    await tester.pumpAndSettle();
    expect(engine.proxies.single.closed, isTrue);
    expect(sessions.sessions, isEmpty);
  });

  testWidgets('HTTP(S) 只有一组开关和端口，同时保存 HTTP 与 HTTPS', (tester) async {
    final (_, _, sessions) = await pump(tester);
    sessions.openProxy(_gateway);
    await tester.pumpAndSettle();
    final checkbox = find.widgetWithText(shadcn.Checkbox, 'HTTP(S)');
    expect(checkbox, findsOneWidget);
    expect(find.widgetWithText(shadcn.Checkbox, 'HTTP'), findsNothing);
    expect(find.widgetWithText(shadcn.Checkbox, 'HTTPS'), findsNothing);
    expect(
      find.descendant(
        of: find.byType(DynamicProxyPanel),
        matching: find.byType(AppTextFormField),
      ),
      findsNWidgets(2),
    );
    final port = find.byKey(const ValueKey('proxy-HTTP(S)-port'));
    await tester.enterText(port, '28080');
    await tester.tap(checkbox);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    final controller = Get.find<GatewayController>();
    var config = (await controller.findSaved(_gateway.id))!.proxyConfig;
    expect(config.httpEnabled, isFalse);
    expect(config.httpsEnabled, isFalse);
    expect(config.httpPort, 28080);
    expect(config.httpsPort, 28080);
    expect(tester.widget<AppTextFormField>(port).enabled, isFalse);
    await tester.tap(checkbox);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    config = (await controller.findSaved(_gateway.id))!.proxyConfig;
    expect(config.httpEnabled, isTrue);
    expect(config.httpsEnabled, isTrue);
    expect(config.socks5Enabled, isFalse);
    await sessions.closeAll();
    await tester.pumpAndSettle();
  });

  for (final (http, https, expectedPort) in [
    (true, false, 28080),
    (false, true, 28443),
    (true, true, 28080),
  ]) {
    testWidgets('兼容旧配置 HTTP=$http HTTPS=$https，统一使用端口 $expectedPort', (
      tester,
    ) async {
      final host = _gateway.copyWith(
        proxyConfig: ProxyConfig.fromJson({
          'mode': 'direct',
          'httpEnabled': http,
          'httpPort': 28080,
          'httpsEnabled': https,
          'httpsPort': 28443,
        }),
      );
      final (engine, _, sessions) = await pump(tester, host: host);
      sessions.openProxy(host);
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<AppTextFormField>(
              find.byKey(const ValueKey('proxy-HTTP(S)-port')),
            )
            .controller
            .text,
        '$expectedPort',
      );
      await tester.tap(find.text('启动代理'));
      await tester.pumpAndSettle();
      final config = engine.configs.single;
      expect(config.mode, ProxyMode.rule);
      expect(config.httpEnabled, isTrue);
      expect(config.httpsEnabled, isTrue);
      expect(config.httpPort, expectedPort);
      expect(config.httpsPort, expectedPort);
      await sessions.closeAll();
      await tester.pumpAndSettle();
    });
  }

  testWidgets('流量读取失败和切签时保留累计数据，隐藏期间暂停采样', (tester) async {
    final (engine, _, sessions) = await pump(tester);
    final traffic = _TrafficProxy();
    engine.createProxy = () => traffic;
    final id = sessions.openProxy(_gateway);
    await tester.pumpAndSettle();
    await tester.tap(find.text('启动代理'));
    await tester.pumpAndSettle();
    final original = find.textContaining('累计 1.0 KB');
    expect(original, findsOneWidget);

    await tester.pump(const Duration(seconds: 1));
    expect(traffic.reads, 2);
    expect(original, findsOneWidget);

    sessions.openGlobalPortForward();
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 3));
    expect(traffic.reads, 2);
    expect(original, findsNothing);
    sessions.activate(id);
    await tester.pumpAndSettle();
    expect(traffic.reads, 3);
    expect(original, findsOneWidget);
    traffic.resumedSample.complete((sent: 2048, received: 2));
    await tester.pumpAndSettle();
    expect(find.textContaining('累计 2.0 KB'), findsOneWidget);

    await sessions.closeAll();
    await tester.pumpAndSettle();
  });

  testWidgets('代理规则自动保存；无效输入不覆盖；关闭有效草稿立即保存', (tester) async {
    final host = _gateway.copyWith(
      proxyConfig: const ProxyConfig(mode: ProxyMode.rule),
    );
    final (_, _, sessions) = await pump(tester, host: host);
    var id = sessions.openProxy(host);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('添加规则'));
    await tester.tap(find.text('添加规则'));
    await tester.pumpAndSettle();
    final value = find.byKey(const ValueKey('proxy-rule-value'));
    await tester.ensureVisible(value);
    await tester.enterText(value, 'internal.test');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    final controller = Get.find<GatewayController>();
    expect(
      (await controller.findSaved(host.id))!.proxyConfig.rules.single.value,
      'internal.test',
    );
    final preview = find.byKey(const ValueKey('proxy-test-rules'));
    final previewTarget = find.byKey(const ValueKey('proxy-preview-target'));
    await tester.ensureVisible(preview);
    await tester.tap(preview);
    await tester.pumpAndSettle();
    await tester.enterText(previewTarget, 'api.internal.test');
    await tester.tap(find.byKey(const ValueKey('proxy-preview-evaluate')));
    await tester.pumpAndSettle();
    expect(find.text('通过网关 · 命中 域名后缀 · internal.test'), findsOneWidget);
    Get.back<void>();
    await tester.pumpAndSettle();
    await tester.enterText(value, 'https://invalid.test');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(
      (await controller.findSaved(host.id))!.proxyConfig.rules.single.value,
      'internal.test',
    );
    await tester.tap(preview);
    await tester.pumpAndSettle();
    expect(previewTarget, findsNothing);
    await tester.enterText(value, 'new.internal.test');
    await sessions.close(id);
    await tester.pumpAndSettle();
    final saved = (await controller.findSaved(host.id))!;
    expect(saved.proxyConfig.rules.single.value, 'new.internal.test');
    id = sessions.openProxy(saved);
    await tester.pumpAndSettle();
    expect(
      tester.widget<AppTextFormField>(value).controller.text,
      'new.internal.test',
    );
    await sessions.close(id);
    await tester.pumpAndSettle();
  });

  testWidgets('外部更新按规则保存值比较，空白不重建输入框，原地修改规则仍会同步', (tester) async {
    const first = ProxyRule(
      type: ProxyRuleType.domainSuffix,
      value: 'first.test',
    );
    const second = ProxyRule(
      type: ProxyRuleType.domainSuffix,
      value: 'second.test',
    );
    final rules = [first, second];
    final host = _gateway.copyWith(
      proxyConfig: ProxyConfig(mode: ProxyMode.rule, rules: rules),
    );
    final (_, _, sessions) = await pump(tester, host: host);
    final id = sessions.openProxy(host);
    await tester.pumpAndSettle();
    final values = find.byKey(const ValueKey('proxy-rule-value'));
    TextEditingController input() =>
        tester.widget<AppTextFormField>(values.first).controller;
    final original = input();
    rules.first = const ProxyRule(
      type: ProxyRuleType.domainSuffix,
      value: ' first.test ',
    );
    // 同一 Host 实例会被 SessionController 视为未变化。发布新快照并复用原规则列表。
    sessions.updateProxyHost(host.copyWith(name: 'first update'));
    await tester.pumpAndSettle();
    expect(input(), same(original));
    rules[0] = second;
    rules[1] = first;
    sessions.updateProxyHost(host.copyWith(name: 'second update'));
    await tester.pumpAndSettle();
    expect(input().text, second.value);
    await sessions.close(id);
    await tester.pumpAndSettle();
  });

  testWidgets('规则面板宽窄屏、英文及 Radio Card 模式选择可用', (tester) async {
    final host = _gateway.copyWith(
      proxyConfig: const ProxyConfig(
        mode: ProxyMode.rule,
        socks5Enabled: true,
        rules: [
          ProxyRule(
            type: ProxyRuleType.domainSuffix,
            value: 'internal.example.com',
          ),
          ProxyRule(type: ProxyRuleType.ip, value: '10.0.0.0/16'),
          ProxyRule(type: ProxyRuleType.ip, value: '2001:db8::/32'),
        ],
      ),
    );
    final (_, _, sessions) = await pump(tester, host: host);
    sessions.openProxy(host);
    await tester.pumpAndSettle();
    await capture(tester, 'proxy-rules-wide');
    tester.view.physicalSize = const Size(800, 800);
    await tester.pumpAndSettle();
    await capture(tester, 'proxy-rules-narrow');
    expect(tester.takeException(), isNull);
    await tester.runAsync(() async {
      unawaited(Get.updateLocale(AppTranslations.englishLocale));
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });
    await tester.pumpAndSettle();
    await capture(tester, 'proxy-rules-english');
    expect(find.text('Direct'), findsNothing);
    final global = find.byKey(const ValueKey('proxy-mode-global'));
    await tester.ensureVisible(global);
    await tester.tap(global);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(
      (await Get.find<GatewayController>().findSaved(host.id))!
          .proxyConfig
          .mode,
      ProxyMode.global,
    );
    expect(find.byKey(const ValueKey('proxy-rule-value')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('proxy-mode-rule')));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(
      (await Get.find<GatewayController>().findSaved(host.id))!
          .proxyConfig
          .mode,
      ProxyMode.rule,
    );
    expect(find.byKey(const ValueKey('proxy-rule-value')), findsNWidgets(3));
    tester.view.physicalSize = const Size(1360, 1000);
    await tester.pumpAndSettle();
    await capture(tester, 'proxy-rules-english-wide');
    expect(tester.takeException(), isNull);
    await sessions.closeAll();
    await tester.pumpAndSettle();
  });

  testWidgets('长规则列表按需构建，筛选及新增末行后保留屏外草稿', (tester) async {
    final host = _gateway.copyWith(
      proxyConfig: ProxyConfig(
        mode: ProxyMode.rule,
        rules: [
          for (var i = 0; i < 512; i++)
            ProxyRule(type: ProxyRuleType.domainExact, value: 'rule-$i.test'),
        ],
      ),
    );
    final (_, _, sessions) = await pump(tester, host: host);
    sessions.openProxy(host);
    await tester.pumpAndSettle();
    final fields = find.byKey(const ValueKey('proxy-rule-value'));
    expect(fields.evaluate().length, inInclusiveRange(1, 64));
    final filter = find.byKey(const ValueKey('proxy-rule-search'));
    await tester.enterText(filter, 'rule-511.test');
    await tester.pumpAndSettle();
    expect(fields, findsOneWidget);
    await tester.enterText(fields, 'last.test');
    await tester.pump();
    await tester.tap(find.text('添加规则'));
    await tester.pumpAndSettle();
    final added = tester.widget<AppTextFormField>(fields.last);
    expect(added.controller.text, isEmpty);
    final input = find.descendant(
      of: fields.last,
      matching: find.byType(EditableText),
    );
    expect(tester.widget<EditableText>(input).focusNode.hasFocus, isTrue);
    await tester.enterText(fields.last, 'new.test');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    final saved = await Get.find<GatewayController>().findSaved(host.id);
    final rules = saved!.proxyConfig.rules;
    expect(rules, hasLength(513));
    expect(rules.first.value, 'rule-0.test');
    expect(rules[511].value, 'last.test');
    expect(rules.last.value, 'new.test');
  });

  testWidgets('多规则支持筛选过滤（不丢隐藏规则）与批量编辑自动保存和热更新', (tester) async {
    final host = _gateway.copyWith(
      proxyConfig: ProxyConfig(
        mode: ProxyMode.rule,
        socks5Enabled: true,
        rules: [
          for (var i = 1; i <= 12; i++)
            ProxyRule(type: ProxyRuleType.ip, value: '10.110.167.$i'),
          const ProxyRule(type: ProxyRuleType.domainSuffix, value: 'sslip.io'),
          const ProxyRule(
            type: ProxyRuleType.domainExact,
            value: 'git.corp.internal',
          ),
          const ProxyRule(type: ProxyRuleType.domainPrefix, value: 'k8s.'),
        ],
      ),
    );
    final (engine, _, sessions) = await pump(tester, host: host);
    sessions.openProxy(host);
    await tester.pumpAndSettle();

    expect(
      find.descendant(
        of: find.byKey(const ValueKey('proxy-rule-count')),
        matching: find.text('15'),
      ),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('proxy-rule-value')), findsNWidgets(15));
    await capture(tester, 'proxy-rules-many-wide');

    // 窄屏下同样无溢出。
    tester.view.physicalSize = const Size(800, 720);
    await tester.pumpAndSettle();
    await capture(tester, 'proxy-rules-many-narrow');
    expect(tester.takeException(), isNull);

    // 搜索筛选：只展示匹配项，修改后保留未展示规则。
    final search = find.byKey(const ValueKey('proxy-rule-search'));
    await tester.enterText(search, 'sslip');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('proxy-rule-value')), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('proxy-rule-count')),
        matching: find.text('1/15'),
      ),
      findsOneWidget,
    );
    await tester.enterText(
      find.byKey(const ValueKey('proxy-rule-value')),
      'apps.sslip.io',
    );
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    final controller = Get.find<GatewayController>();
    final savedAfterFilterEdit = (await controller.findSaved(host.id))!
        .proxyConfig
        .rules;
    expect(savedAfterFilterEdit, hasLength(15));
    expect(savedAfterFilterEdit.any((r) => r.value == 'apps.sslip.io'), isTrue);

    // 无匹配时可一键清除筛选。
    await tester.enterText(search, 'no-such-rule-xyz');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('proxy-rule-value')), findsNothing);
    expect(find.text('没有匹配的规则'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('proxy-rule-search-reset')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('proxy-rule-value')), findsNWidgets(15));

    // 运行中批量编辑不能移除已生效的规则，但可以追加和去重。
    await tester.tap(find.text('启动代理'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('proxy-batch-rules')));
    await tester.pumpAndSettle();
    final editor = find.byKey(const ValueKey('proxy-batch-editor'));
    expect(editor, findsOneWidget);
    final editorText = tester.widget<shadcn.TextField>(editor).controller!.text;
    expect(editorText, contains('*.apps.sslip.io'));
    expect(editorText, contains('\ngit.corp.internal\n'));
    expect(editorText, endsWith('\nk8s.*'));
    await tester.enterText(editor, '10.0.0.1\nhttps://invalid.example');
    await tester.tap(find.byKey(const ValueKey('proxy-batch-apply')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('proxy-batch-error')), findsOneWidget);
    expect(find.textContaining('第 2 行'), findsOneWidget);

    await tester.enterText(
      editor,
      '# 常用内网\n10.74.20.125\n*.sslip.io\napi.internal.test\ndev.*\n*SSLIP.IO\nAPI.INTERNAL.TEST\n',
    );
    await tester.tap(find.byKey(const ValueKey('proxy-batch-apply')));
    await tester.pumpAndSettle();
    expect(find.text('请先停用网关或停止代理再移除规则'), findsOneWidget);
    expect(engine.proxies.single.reloadedConfigs, isEmpty);
    await tester.enterText(
      editor,
      editorText.replaceFirst('*.apps.sslip.io', '*.replaced.test'),
    );
    await tester.tap(find.byKey(const ValueKey('proxy-batch-apply')));
    await tester.pumpAndSettle();
    expect(find.text('请先停用网关或停止代理再移除规则'), findsOneWidget);
    expect(engine.proxies.single.reloadedConfigs, isEmpty);
    await tester.enterText(
      editor,
      '$editorText\n*.new-service.test\n*.NEW-SERVICE.TEST',
    );
    await tester.tap(find.byKey(const ValueKey('proxy-batch-apply')));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('proxy-batch-editor')), findsNothing);
    expect(find.byKey(const ValueKey('proxy-rule-value')), findsNWidgets(16));
    final updated = engine.proxies.single.reloadedConfigs.last.rules;
    expect(updated, hasLength(16));
    expect(updated.last.value, 'new-service.test');
    expect(tester.takeException(), isNull);
    await sessions.closeAll();
    await tester.pumpAndSettle();
  });

  test('关闭启动中的代理等待迟到句柄清理后才允许同网关重新启动', () async {
    final engine = _Engine()..startGate = Completer<void>();
    final sessions = SessionController(engine: engine);
    final id = sessions.openProxy(_gateway);
    final gateway = SshGateway(
      host: _gateway,
      credentials: const SshCredentials.password('test-only'),
    );
    final starting = sessions.startProxy(id, _gateway, gateway: gateway);
    await Future<void>.delayed(Duration.zero);
    final closing = sessions.close(id);
    final nextId = sessions.openProxy(_gateway);
    final next = sessions.startProxy(nextId, _gateway, gateway: gateway);
    await Future<void>.delayed(Duration.zero);
    expect(engine.proxies, hasLength(1));
    expect(engine.cancelled, isTrue);
    engine.startGate!.complete();
    await Future.wait([starting, closing, next]);
    expect(engine.proxies.first.closed, isTrue);
    expect(engine.proxies, hasLength(2));
    expect(sessions.sessions.single.phase, SessionPhase.ready);
    await sessions.closeAll();
    sessions.onClose();
  });

  test('启动中的代理关闭请求只确认一次，确认前不取消，确认后释放迟到句柄', () async {
    final engine = _Engine()..startGate = Completer<void>();
    final sessions = SessionController(engine: engine);
    final id = sessions.openProxy(_gateway);
    final starting = sessions.startProxy(
      id,
      _gateway,
      gateway: SshGateway(
        host: _gateway,
        credentials: const SshCredentials.password('test-only'),
      ),
    );
    await Future<void>.delayed(Duration.zero);
    final decision = Completer<bool>();
    var confirmations = 0;
    Future<bool> confirm(List<Session> running) {
      confirmations++;
      expect(running.single.phase, SessionPhase.connecting);
      return decision.future;
    }

    final closing = sessions.requestTabClose([id], confirm: confirm);
    final repeated = sessions.requestTabClose([id], confirm: confirm);
    expect(identical(closing, repeated), isTrue);
    expect(confirmations, 1);
    expect(engine.cancelled, isFalse);
    expect(engine.proxies.single.closed, isFalse);
    decision.complete(true);
    await Future<void>.delayed(Duration.zero);
    expect(engine.cancelled, isTrue);
    engine.startGate!.complete();
    await Future.wait([starting, closing, repeated]);
    expect(engine.proxies.single.closed, isTrue);
    expect(sessions.sessions, isEmpty);
    sessions.onClose();
  });

  test('停止正在启动的代理，取消后保留关闭状态且释放迟到句柄', () async {
    final engine = _Engine()..startGate = Completer<void>();
    final sessions = SessionController(engine: engine);
    final id = sessions.openProxy(_gateway);
    final starting = sessions.startProxy(
      id,
      _gateway,
      gateway: SshGateway(
        host: _gateway,
        credentials: const SshCredentials.password('test-only'),
      ),
    );
    await Future<void>.delayed(Duration.zero);
    final stopped = sessions.stopProxy(id);
    expect(sessions.sessions.single.phase, SessionPhase.stopping);
    engine.startGate!.complete();
    await Future.wait([starting, stopped]);
    expect(sessions.sessions.single.phase, SessionPhase.closed);
    expect(engine.proxies.single.closed, isTrue);
    await sessions.closeAll();
    sessions.onClose();
  });

  test('重启后旧监听迟到的结束事件不能关闭新代理', () async {
    final engine = _Engine();
    final sessions = SessionController(engine: engine);
    final id = sessions.openProxy(_gateway);
    final gateway = SshGateway(
      host: _gateway,
      credentials: const SshCredentials.password('test-only'),
    );
    await sessions.startProxy(id, _gateway, gateway: gateway);
    final old = engine.proxies.single..reportDoneOnClose = false;
    await sessions.stopProxy(id);
    await sessions.startProxy(id, _gateway, gateway: gateway);
    old.ended.completeError(const SshEngineException('old listener ended'));
    await Future<void>.delayed(Duration.zero);
    expect(sessions.sessions.single.phase, SessionPhase.ready);
    expect(engine.proxies.last.closed, isFalse);
    await sessions.closeAll();
    sessions.onClose();
  });

  test('等待旧代理清理时停止重启，不得在清理完成后又启动监听', () async {
    final engine = _Engine();
    final sessions = SessionController(engine: engine);
    final id = sessions.openProxy(_gateway);
    final gateway = SshGateway(
      host: _gateway,
      credentials: const SshCredentials.password('test-only'),
    );
    await sessions.startProxy(id, _gateway, gateway: gateway);
    final first = engine.proxies.single..closeGate = Completer<void>();
    first.ended.completeError(const SshEngineException('listener failed'));
    await Future<void>.delayed(Duration.zero);
    final restarting = sessions.startProxy(id, _gateway, gateway: gateway);
    final stopping = sessions.stopProxy(id);
    first.closeGate!.complete();
    await Future.wait([restarting, stopping]);
    expect(engine.proxies, hasLength(1));
    expect(sessions.sessions.single.phase, SessionPhase.closed);
    await sessions.closeAll();
    sessions.onClose();
  });

  test('监听意外结束标记失败，重启等待旧连接关闭', () async {
    final engine = _Engine();
    final sessions = SessionController(engine: engine);
    final id = sessions.openProxy(_gateway);
    final gateway = SshGateway(
      host: _gateway,
      credentials: const SshCredentials.password('test-only'),
    );
    await sessions.startProxy(id, _gateway, gateway: gateway);
    final first = engine.proxies.single..closeGate = Completer<void>();
    first.ended.completeError(const SshEngineException('listener failed'));
    await Future<void>.delayed(Duration.zero);
    expect(sessions.sessions.single.phase, SessionPhase.failed);
    final restarting = sessions.startProxy(id, _gateway, gateway: gateway);
    await Future<void>.delayed(Duration.zero);
    expect(engine.proxies, hasLength(1));
    first.closeGate!.complete();
    await restarting;
    expect(engine.proxies, hasLength(2));
    expect(sessions.sessions.single.phase, SessionPhase.ready);
    await sessions.closeAll();
    sessions.onClose();
  });

  testWidgets('Clash 脚本使用当前草稿，可复制且宽窄屏、中英文可用', (tester) async {
    final host = _gateway.copyWith(
      proxyConfig: const ProxyConfig(
        mode: ProxyMode.rule,
        rules: [
          ProxyRule(type: ProxyRuleType.domainSuffix, value: 'corp.internal'),
          ProxyRule(type: ProxyRuleType.ip, value: '10.20.0.0/16'),
        ],
      ),
    );
    final (engine, secrets, sessions) = await pump(tester, host: host);
    sessions.openProxy(host);
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('proxy-HTTP(S)-port')),
      '28080',
    );
    await tester.enterText(
      find.byKey(const ValueKey('proxy-rule-value')).first,
      'new.corp.internal',
    );
    await tester.tap(find.byKey(const ValueKey('proxy-clash-script')));
    await tester.pumpAndSettle();
    final dialog = tester.widget<ClashExtensionDialog>(
      find.byType(ClashExtensionDialog),
    );
    expect(dialog.script.node['port'], 28080);
    expect(dialog.script.mode, ProxyMode.rule);
    expect(
      dialog.script.rules.first,
      startsWith('DOMAIN-SUFFIX,new.corp.internal,'),
    );
    expect(
      find.text('规则模式：命中已配置规则的请求通过 PagaShell 网关，其余流量沿用 Clash 原有分流。'),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('clash-extension-code')), findsOneWidget);
    expect(secrets.reads, 0);
    expect(engine.proxies, isEmpty);
    await capture(tester, 'proxy-clash-script-wide');

    String? clipboard;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        clipboard = (call.arguments as Map<dynamic, dynamic>)['text'] as String;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tester.tap(find.byKey(const ValueKey('clash-extension-copy')));
    await tester.pumpAndSettle();
    expect(clipboard, dialog.script.source);
    expect(find.text('已复制'), findsOneWidget);

    tester.view.physicalSize = const Size(800, 680);
    await tester.pumpAndSettle();
    await capture(tester, 'proxy-clash-script-narrow');
    expect(tester.takeException(), isNull);
    await tester.runAsync(() async {
      unawaited(Get.updateLocale(AppTranslations.englishLocale));
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });
    await tester.pumpAndSettle();
    await capture(tester, 'proxy-clash-script-english');
    expect(find.text('Copied'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(find.byType(ClashExtensionDialog), findsNothing);
    final global = find.byKey(const ValueKey('proxy-mode-global'));
    await tester.ensureVisible(global);
    await tester.tap(global);
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('proxy-clash-script')));
    await tester.pumpAndSettle();
    final globalDialog = tester.widget<ClashExtensionDialog>(
      find.byType(ClashExtensionDialog),
    );
    expect(globalDialog.script.mode, ProxyMode.global);
    expect(globalDialog.script.rules, [
      'MATCH,${globalDialog.script.node['name']}',
    ]);
    expect(globalDialog.script.source, isNot(contains('corp.internal')));
    expect(
      find.text(
        'Global mode: Traffic not matched by existing Clash rules uses the PagaShell gateway.',
      ),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('clash-extension-copy')));
    await tester.pumpAndSettle();
    expect(clipboard, globalDialog.script.source);
    await capture(tester, 'proxy-clash-script-global-english');
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    await sessions.closeAll();
    await tester.pumpAndSettle();
  });

  testWidgets('没有启用协议时在面板提示，不展示无效 Clash 脚本', (tester) async {
    final (_, _, sessions) = await pump(tester);
    sessions.openProxy(_gateway);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(shadcn.Checkbox, 'HTTP(S)'));
    await tester.tap(find.byKey(const ValueKey('proxy-clash-script')));
    await tester.pumpAndSettle();
    expect(find.byType(ClashExtensionDialog), findsNothing);
    expect(find.text('请至少启用一种代理协议'), findsOneWidget);
    await sessions.closeAll();
    await tester.pumpAndSettle();
  });

  testWidgets('v2rayN 配置使用未启动的当前草稿，在窄屏可复制', (tester) async {
    final host = _gateway.copyWith(
      proxyConfig: const ProxyConfig(
        mode: ProxyMode.rule,
        rules: [
          ProxyRule(type: ProxyRuleType.domainSuffix, value: 'corp.internal'),
        ],
      ),
    );
    final (engine, secrets, sessions) = await pump(tester, host: host);
    tester.view.physicalSize = const Size(800, 680);
    sessions.openProxy(host);
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('proxy-HTTP(S)-port')),
      '28080',
    );
    await tester.enterText(
      find.byKey(const ValueKey('proxy-rule-value')),
      'new.corp.internal',
    );
    final button = find.byKey(const ValueKey('proxy-v2ray-config'));
    await tester.ensureVisible(button);
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(find.byType(V2RayExtensionDialog), findsOneWidget);
    expect(find.byKey(const ValueKey('v2ray-extension-code')), findsOneWidget);
    expect(secrets.reads, 0);
    expect(engine.proxies, isEmpty);

    String? clipboard;
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        clipboard = (call.arguments as Map<dynamic, dynamic>)['text'] as String;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tester.tap(find.byKey(const ValueKey('v2ray-extension-copy')));
    await tester.pumpAndSettle();
    expect(clipboard, isNotNull);
    final json = jsonDecode(clipboard!) as Map<String, Object?>;
    expect((json['outbounds'] as List<Object?>).last, {
      'tag': 'pagashell-${_gateway.id}',
      'protocol': 'http',
      'settings': {
        'servers': [
          {'address': '127.0.0.1', 'port': 28080},
        ],
      },
    });
    expect(clipboard, contains('domain:new.corp.internal'));
    expect(find.text('已复制'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    await sessions.closeAll();
  });

  testWidgets('虚拟网卡默认关闭，启用后锁定规则', (tester) async {
    final tun = _Tun();
    final backend = _SystemBackend();
    final host = _gateway.copyWith(
      proxyConfig: const ProxyConfig(
        mode: ProxyMode.rule,
        autoSystemProxy: true,
        rules: [
          ProxyRule(type: ProxyRuleType.domainSuffix, value: 'corp.test'),
        ],
      ),
    );
    final (engine, _, sessions) = await pump(
      tester,
      host: host,
      systemProxy: DesktopSystemProxy(backend: backend),
      proxyTun: tun,
    );
    final id = sessions.openProxy(host);
    await tester.pumpAndSettle();
    final toggle = find.byKey(const ValueKey('proxy-tun'));
    expect(
      tester.widget<shadcn.Checkbox>(toggle).state,
      shadcn.CheckboxState.unchecked,
    );
    await tester.tap(toggle);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    final saved = await Get.find<GatewayController>().findSaved(host.id);
    expect(saved?.proxyConfig.tunEnabled, isTrue);
    await tester.tap(find.text('启动代理'));
    await tester.pumpAndSettle();
    expect(tun.events, ['prepare', 'enable']);
    expect(sessions.canHotReloadProxy(id), isFalse);
    expect(find.text('虚拟网卡模式已启用'), findsOneWidget);
    expect(tester.widget<shadcn.Checkbox>(toggle).onChanged, isNull);
    tun.beforeRestore = () {
      expect(engine.proxies.single.closed, isFalse);
      expect(backend.events, ['enable']);
    };
    await tester.tap(find.text('停止代理'));
    await tester.pumpAndSettle();
    expect(tun.events.last, 'restore');
    expect(backend.events, ['enable', 'restore']);
    expect(engine.proxies.single.closed, isTrue);
    await sessions.closeAll();
  });

  testWidgets('共享网络助手在首次系统代理授权后更新面板，安装和卸载入口同步切换', (tester) async {
    final tun = _SharedHelper()
      ..installation = ProxyTunInstallation.notInstalled;
    final (_, _, sessions) = await pump(
      tester,
      systemProxy: DesktopSystemProxy(backend: _SystemBackend()),
      proxyTun: tun,
    );
    sessions.openProxy(_gateway);
    await tester.pumpAndSettle();
    final install = find.byKey(const ValueKey('proxy-tun-install'));
    final uninstall = find.byKey(const ValueKey('proxy-tun-uninstall'));
    final system = find.byKey(const ValueKey('proxy-auto-system'));
    final adapter = find.byKey(const ValueKey('proxy-tun'));
    expect(find.text('网络助手未安装'), findsOneWidget);
    expect(tester.widget<AppIconButton>(install).tooltip, '安装网络助手');
    expect(tester.widget<shadcn.Checkbox>(system).onChanged, isNotNull);
    expect(tester.widget<shadcn.Checkbox>(adapter).onChanged, isNull);
    sessions.networkHelperActionChanged(TunInstallationAction.install);
    await tester.pump();
    expect(find.text('正在安装网络助手'), findsOneWidget);
    expect(tester.widget<AppIconButton>(install).onPressed, isNull);
    expect(tester.widget<shadcn.Checkbox>(system).onChanged, isNull);
    sessions.networkHelperActionChanged(null);
    tun.installation = ProxyTunInstallation.installed;
    sessions.networkHelperChanged(tun.installation);
    await tester.pumpAndSettle();
    expect(find.text('网络助手已安装'), findsOneWidget);
    expect(tester.widget<AppIconButton>(uninstall).tooltip, '卸载网络助手');
    expect(tester.widget<shadcn.Checkbox>(adapter).onChanged, isNotNull);
    expect(tun.installs, 0);
    await tester.tap(uninstall);
    await tester.pumpAndSettle();
    expect(tun.uninstalls, 1);
    expect(find.text('网络助手未安装'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await sessions.closeAll();
  });

  testWidgets('虚拟网卡可独立于系统代理安装、启用和卸载', (tester) async {
    final installGate = Completer<void>();
    final uninstallGate = Completer<void>();
    final tun = _Tun()
      ..installation = ProxyTunInstallation.notInstalled
      ..installGate = installGate
      ..uninstallGate = uninstallGate
      ..failInstall = true;
    final systemProxy = _SystemBackend();
    final (engine, _, sessions) = await pump(
      tester,
      systemProxy: DesktopSystemProxy(backend: systemProxy),
      proxyTun: tun,
    );
    sessions.openProxy(_gateway);
    await tester.pumpAndSettle();
    final system = find.byKey(const ValueKey('proxy-auto-system'));
    final toggle = find.byKey(const ValueKey('proxy-tun'));
    final install = find.byKey(const ValueKey('proxy-tun-install'));
    final uninstall = find.byKey(const ValueKey('proxy-tun-uninstall'));
    final notInstalled = find.text('虚拟网卡未安装');
    expect(notInstalled, findsOneWidget);
    final installRect = tester.getRect(install);
    expect(installRect.right, closeTo(tester.getRect(notInstalled).left, 0.5));
    expect(
      tester.getCenter(toggle).dy,
      closeTo(tester.getCenter(system).dy, 0.5),
    );
    expect(tester.widget<AppIconButton>(install).tooltip, '安装虚拟网卡');
    expect(tester.widget<shadcn.Checkbox>(toggle).onChanged, isNull);
    await capture(tester, 'proxy-virtual-adapter-install');
    final help = find.byKey(const ValueKey('proxy-tun-help'));
    const helpText = '规则分流只接管命中规则的流量，全局出口接管默认流量。无需开启系统代理';
    expect(find.text(helpText), findsNothing);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(tester.getCenter(help));
    await tester.pump();
    expect(
      tester.binding.mouseTracker.debugDeviceActiveCursor(1),
      SystemMouseCursors.basic,
    );
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text(helpText), findsOneWidget);
    await mouse.moveTo(Offset.zero);
    await tester.pumpAndSettle();
    await tester.tap(install);
    await tester.pump();
    expect(tun.installs, 1);
    expect(find.text('正在安装虚拟网卡'), findsOneWidget);
    expect(tester.getRect(install), installRect);
    expect(tester.widget<AppIconButton>(install).onPressed, isNull);
    expect(
      find.descendant(
        of: install,
        matching: find.byType(shadcn.CircularProgressIndicator),
      ),
      findsOneWidget,
    );
    await tester.tapAt(installRect.center);
    await tester.pump();
    expect(tun.installs, 1);
    installGate.complete();
    await tester.pumpAndSettle();
    expect(find.text('虚拟网卡安装未完成，请确认管理员授权后重试'), findsOneWidget);
    expect(tester.widget<shadcn.Checkbox>(toggle).onChanged, isNull);

    tun.failInstall = false;
    await tester.tap(install);
    await tester.pumpAndSettle();
    final installed = find.text('虚拟网卡已安装');
    expect(installed, findsOneWidget);
    expect(
      tester.getRect(uninstall).right,
      closeTo(tester.getRect(installed).left, 0.5),
    );
    expect(tester.widget<AppIconButton>(uninstall).tooltip, '卸载虚拟网卡');
    await tester.tapAt(tester.getCenter(help));
    await tester.pump();
    expect(
      tester.widget<shadcn.Checkbox>(toggle).state,
      shadcn.CheckboxState.unchecked,
    );
    expect(engine.proxies, isEmpty);
    await tester.tap(toggle);
    await tester.pumpAndSettle();

    await tester.tap(system);
    await tester.pumpAndSettle();
    expect(
      tester.widget<shadcn.Checkbox>(toggle).state,
      shadcn.CheckboxState.checked,
    );
    await tester.tap(system);
    await tester.pumpAndSettle();
    expect(
      tester.widget<shadcn.Checkbox>(toggle).state,
      shadcn.CheckboxState.checked,
    );
    expect(installed, findsOneWidget);
    await tester.tap(find.text('启动代理'));
    await tester.pumpAndSettle();
    expect(find.text('虚拟网卡模式已启用'), findsOneWidget);
    expect(engine.configs.single.usesTun, isTrue);
    expect(engine.configs.single.autoSystemProxy, isFalse);
    expect(tun.events, ['prepare', 'enable']);
    expect(systemProxy.events, isEmpty);
    expect(uninstall, findsNothing);
    await tester.tap(find.text('停止代理'));
    await tester.pumpAndSettle();
    expect(tun.events, ['prepare', 'enable', 'restore']);
    expect(systemProxy.events, isEmpty);

    await tester.tap(uninstall);
    await tester.pump();
    expect(find.text('正在卸载虚拟网卡'), findsOneWidget);
    expect(tester.widget<AppIconButton>(uninstall).onPressed, isNull);
    uninstallGate.complete();
    await tester.pumpAndSettle();
    expect(tun.installs, 2);
    expect(tun.uninstalls, 1);
    expect(find.text('虚拟网卡未安装'), findsOneWidget);
    expect(
      tester.widget<shadcn.Checkbox>(toggle).state,
      shadcn.CheckboxState.unchecked,
    );
    await sessions.closeAll();
  });

  testWidgets('TUN 启动和恢复失败保留可重试的监听，恢复后才关闭', (tester) async {
    final tun = _Tun()
      ..failEnable = true
      ..failRestore = true;
    final backend = _SystemBackend();
    final host = _gateway.copyWith(
      proxyConfig: const ProxyConfig(
        mode: ProxyMode.rule,
        autoSystemProxy: true,
        tunEnabled: true,
        rules: [ProxyRule(type: ProxyRuleType.ip, value: '10.200.0.1')],
      ),
    );
    final (engine, _, sessions) = await pump(
      tester,
      host: host,
      systemProxy: DesktopSystemProxy(backend: backend),
      proxyTun: tun,
    );
    final id = sessions.openProxy(host);
    await tester.pumpAndSettle();
    await tester.tap(find.text('启动代理'));
    await tester.pumpAndSettle();
    expect(tun.events, ['prepare', 'enable', 'restore']);
    expect(sessions.proxyNeedsCleanup(id), isTrue);
    expect(backend.events, ['enable']);
    expect(engine.proxies.single.closed, isFalse);
    tun.failRestore = false;
    await tester.tap(find.byKey(const ValueKey('proxy-retry-cleanup')));
    await tester.pumpAndSettle();
    expect(tun.events, ['prepare', 'enable', 'restore', 'restore']);
    expect(backend.events, ['enable', 'restore']);
    expect(engine.proxies.single.closed, isTrue);
    await sessions.closeAll();
  });

  testWidgets('系统代理切换串联与扩展入口，自动保存且运行时锁定', (tester) async {
    final backend = _SystemBackend();
    final (engine, _, sessions) = await pump(
      tester,
      systemProxy: DesktopSystemProxy(backend: backend),
    );
    sessions.openProxy(_gateway);
    await tester.pumpAndSettle();
    final checkbox = find.byKey(const ValueKey('proxy-auto-system'));
    final chainBox = find.byKey(const ValueKey('proxy-chain-system'));
    final clash = find.byKey(const ValueKey('proxy-clash-script'));
    final v2ray = find.byKey(const ValueKey('proxy-v2ray-config'));
    expect(
      find.descendant(of: checkbox, matching: find.text('系统代理')),
      findsOneWidget,
    );
    expect(clash, findsOneWidget);
    expect(v2ray, findsOneWidget);
    expect(chainBox, findsNothing);
    expect(
      tester.widget<shadcn.Checkbox>(checkbox).state,
      shadcn.CheckboxState.unchecked,
    );
    await capture(tester, 'proxy-system-proxy-off');
    await tester.tap(checkbox);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(chainBox, findsOneWidget);
    expect(find.text('串联已有系统代理'), findsOneWidget);
    expect(clash, findsNothing);
    expect(v2ray, findsNothing);
    expect(
      (await Get.find<GatewayController>().findSaved(_gateway.id))!
          .proxyConfig
          .autoSystemProxy,
      isTrue,
    );
    await capture(tester, 'proxy-system-proxy-on');
    await tester.tap(find.text('启动代理'));
    await tester.pumpAndSettle();
    expect(engine.configs.single.autoSystemProxy, isTrue);
    expect(tester.widget<shadcn.Checkbox>(checkbox).onChanged, isNull);
    await tester.tap(find.text('停止代理'));
    await tester.pumpAndSettle();
    expect(backend.events, ['enable', 'restore']);
    expect(tester.widget<shadcn.Checkbox>(checkbox).onChanged, isNotNull);
    await tester.tap(checkbox);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpAndSettle();
    expect(chainBox, findsNothing);
    expect(clash, findsOneWidget);
    expect(v2ray, findsOneWidget);
    await tester.tap(find.text('启动代理'));
    await tester.pumpAndSettle();
    expect(engine.configs.last.autoSystemProxy, isFalse);
    expect(backend.events, ['enable', 'restore']);
    await sessions.closeAll();
    await tester.pumpAndSettle();
  });

  testWidgets('串联已有系统代理在启用前预注入上游、界面展示提示并在规则热更新时保留', (tester) async {
    const previousUpstream = UpstreamProxyConfig(
      http: UpstreamProxyEndpoint(
        protocol: UpstreamProxyProtocol.http,
        host: '127.0.0.1',
        port: 7897,
      ),
      https: UpstreamProxyEndpoint(
        protocol: UpstreamProxyProtocol.http,
        host: '127.0.0.1',
        port: 7897,
      ),
      bypass: ['localhost', '10.*'],
    );
    final backend = _SystemBackend()..previewUpstream = previousUpstream;
    final (engine, _, sessions) = await pump(
      tester,
      systemProxy: DesktopSystemProxy(backend: backend),
    );
    final chainedGateway = _gateway.copyWith(
      proxyConfig: const ProxyConfig(
        mode: ProxyMode.rule,
        autoSystemProxy: true,
        chainSystemProxy: true,
        rules: [ProxyRule(type: ProxyRuleType.ip, value: '10.110.167.11')],
      ),
    );
    await Get.find<GatewayController>().saveProxyConfig(
      _gateway.id,
      chainedGateway.proxyConfig,
    );
    sessions.openProxy(chainedGateway);
    await tester.pumpAndSettle();

    final chainBox = find.byKey(const ValueKey('proxy-chain-system'));
    expect(chainBox, findsOneWidget);
    expect(find.text('串联已有系统代理'), findsOneWidget);
    expect(
      tester.widget<shadcn.Checkbox>(chainBox).state,
      shadcn.CheckboxState.checked,
    );

    backend.onEnable = () {
      // Upstream must already be passed to the listener before OS proxy flips.
      expect(engine.upstreams, [previousUpstream]);
    };
    await tester.tap(find.text('启动代理'));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('proxy-chained-upstream-hint')),
      findsOneWidget,
    );
    expect(find.textContaining('127.0.0.1:7897'), findsOneWidget);
    expect(tester.widget<shadcn.Checkbox>(chainBox).onChanged, isNull);

    // Hot-reloading rules while running must keep the chained upstream intact.
    await Get.find<GatewayController>().saveProxyConfig(
      _gateway.id,
      ProxyConfig.fromJson({
        ...chainedGateway.proxyConfig.toJson(),
        'rules': [
          const ProxyRule(
            type: ProxyRuleType.domainSuffix,
            value: 'sslip.io',
          ).toJson(),
        ],
      }),
    );
    await tester.pumpAndSettle();
    expect(engine.proxies.single.reloadedUpstreams.last, previousUpstream);

    await tester.tap(find.text('停止代理'));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('proxy-chained-upstream-hint')),
      findsNothing,
    );
    expect(backend.events, ['enable', 'restore']);
    await sessions.closeAll();
    await tester.pumpAndSettle();
  });

  final autoHost = _gateway.copyWith(
    proxyConfig: const ProxyConfig(autoSystemProxy: true),
  );
  SshGateway route(Host host) => SshGateway(
    host: host,
    credentials: const SshCredentials.password('test-only'),
  );

  for (final action in ['stop', 'close', 'delete', 'exit']) {
    test('系统代理在监听成功后设置，$action 等待恢复后释放监听', () async {
      final engine = _Engine();
      final backend = _SystemBackend()
        ..onEnable = () => expect(engine.proxies.single.closed, isFalse);
      final sessions = SessionController(
        engine: engine,
        systemProxy: DesktopSystemProxy(backend: backend),
      );
      final id = sessions.openProxy(autoHost);
      await sessions.startProxy(id, autoHost, gateway: route(autoHost));
      expect(sessions.sessions.single.phase, SessionPhase.ready);
      expect(backend.owner, isNotNull);
      switch (action) {
        case 'stop':
          await sessions.stopProxy(id);
        case 'close':
          await sessions.close(id);
        case 'delete':
          await sessions.closeProxyForHost(autoHost.id);
        case 'exit':
          await sessions.closeAll();
      }
      expect(backend.events, ['enable', 'restore']);
      expect(backend.owner, isNull);
      expect(engine.proxies.single.closed, isTrue);
      await sessions.closeAll();
      sessions.onClose();
    });
  }

  test('未知代理启动异常显示通用提示，不回显平台原文', () async {
    final engine = _Engine()
      ..failure = StateError(
        '/Users/test/private/proxy.sock: platform failure',
      );
    final sessions = SessionController(
      engine: engine,
      systemProxy: DesktopSystemProxy(backend: _SystemBackend()),
    );
    final id = sessions.openProxy(autoHost);
    await sessions.startProxy(id, autoHost, gateway: route(autoHost));
    expect(sessions.sessions.single.phase, SessionPhase.failed);
    expect(sessions.sessions.single.error, '动态代理启动失败，请检查网关配置和网络');
    await sessions.closeAll();
    sessions.onClose();
  });

  test('不启用串联已有系统代理时，先检测系统代理占用再启动监听并保留真实错误', () async {
    final engine = _Engine();
    final backend = _SystemBackend()
      ..previewUpstream = const UpstreamProxyConfig(
        http: UpstreamProxyEndpoint(
          protocol: UpstreamProxyProtocol.http,
          host: '127.0.0.1',
          port: 7897,
        ),
      );
    final sessions = SessionController(
      engine: engine,
      systemProxy: DesktopSystemProxy(backend: backend),
    );
    final strictHost = _gateway.copyWith(
      proxyConfig: const ProxyConfig(
        autoSystemProxy: true,
        chainSystemProxy: false,
      ),
    );
    final id = sessions.openProxy(strictHost);
    await sessions.startProxy(id, strictHost, gateway: route(strictHost));
    expect(engine.proxies, isEmpty);
    expect(backend.events, isEmpty);
    expect(sessions.sessions.single.phase, SessionPhase.failed);
    expect(sessions.sessions.single.error, '系统代理已被占用，请先停止其他代理或取消自动设置');
    await sessions.closeAll();
    sessions.onClose();
  });

  test('监听启动失败不设置系统代理，设置失败回滚并关闭已启动监听且保留真实错误', () async {
    final engine = _Engine()..failure = const SshEngineException('bind failed');
    final backend = _SystemBackend();
    final sessions = SessionController(
      engine: engine,
      systemProxy: DesktopSystemProxy(backend: backend),
    );
    final id = sessions.openProxy(autoHost);
    await sessions.startProxy(id, autoHost, gateway: route(autoHost));
    expect(backend.events, isEmpty);
    engine.failure = null;
    backend.enableFails = true;
    await sessions.startProxy(id, autoHost, gateway: route(autoHost));
    expect(backend.events, ['enable', 'restore']);
    expect(sessions.sessions.single.phase, SessionPhase.failed);
    expect(sessions.sessions.single.error, '自动设置系统代理失败，请检查系统设置或取消自动设置');
    expect(engine.proxies.last.closed, isTrue);
    expect(backend.owner, isNull);
    await sessions.closeAll();
    sessions.onClose();
  });

  test('设置系统代理中停止，等待迟到设置恢复后再关闭监听', () async {
    final engine = _Engine();
    final backend = _SystemBackend()..enableGate = Completer<void>();
    final sessions = SessionController(
      engine: engine,
      systemProxy: DesktopSystemProxy(backend: backend),
    );
    final id = sessions.openProxy(autoHost);
    final starting = sessions.startProxy(
      id,
      autoHost,
      gateway: route(autoHost),
    );
    await Future<void>.delayed(Duration.zero);
    final stopping = sessions.stopProxy(id);
    expect(engine.proxies.single.closed, isFalse);
    backend.enableGate!.complete();
    await Future.wait([starting, stopping]);
    expect(sessions.sessions.single.phase, SessionPhase.closed);
    expect(backend.events, ['enable', 'restore']);
    expect(backend.owner, isNull);
    expect(engine.proxies.single.closed, isTrue);
    await sessions.closeAll();
    sessions.onClose();
  });

  test('系统代理恢复失败保留监听和标签、阻止退出，重试可恢复', () async {
    final engine = _Engine();
    final backend = _SystemBackend();
    final sessions = SessionController(
      engine: engine,
      systemProxy: DesktopSystemProxy(backend: backend),
    );
    final id = sessions.openProxy(autoHost);
    await sessions.startProxy(id, autoHost, gateway: route(autoHost));
    backend.restoreFails = true;
    await sessions.close(id);
    expect(sessions.sessions.single.id, id);
    expect(sessions.proxyNeedsCleanup(id), isTrue);
    expect(engine.proxies.single.closed, isFalse);
    await expectLater(
      sessions.closeAll(),
      throwsA(isA<SystemProxyException>()),
    );
    backend.restoreFails = false;
    await sessions.stopProxy(id);
    expect(sessions.proxyNeedsCleanup(id), isFalse);
    expect(engine.proxies.single.closed, isTrue);
    await sessions.closeAll();
    sessions.onClose();
  });

  test('批量关闭时其他标签独立释放，退出等待系统代理恢复并允许失败后重试', () async {
    final engine = _Engine();
    final gate = Completer<void>();
    final backend = _SystemBackend()
      ..restoreGate = gate
      ..restoreFails = true;
    final sessions = SessionController(
      engine: engine,
      systemProxy: DesktopSystemProxy(backend: backend),
    );
    addTearDown(sessions.onClose);
    final id = sessions.openProxy(autoHost);
    await sessions.startProxy(id, autoHost, gateway: route(autoHost));
    const other = Host(id: 'other', name: 'Other', hostname: 'other.test');
    final ordinary = sessions.openProxy(other);
    await sessions.startProxy(ordinary, other, gateway: route(other));
    final closing = sessions.requestTabClose(
      [ordinary, id, id],
      confirm: (list) async {
        expect(list.map((s) => s.id), [id, ordinary]);
        return true;
      },
    );
    await Future<void>.delayed(Duration.zero);
    var exited = false;
    final exit = expectLater(
      sessions.closeForExit(),
      throwsA(isA<SystemProxyException>()),
    ).then((_) => exited = true);
    try {
      await Future<void>.delayed(Duration.zero);
      expect(exited, isFalse);
      expect(backend.events, ['enable', 'restore']);
      expect(engine.proxies.last.closed, isTrue);
      expect(engine.proxies.first.closed, isFalse);
      expect(sessions.sessions.single.id, id);
      expect(sessions.activeSessionId.value, id);
    } finally {
      gate.complete();
      await closing;
      await exit;
    }
    expect(sessions.proxyNeedsCleanup(id), isTrue);
    expect(sessions.sessions.single.id, id);
    expect(engine.proxies.first.closed, isFalse);
    backend.restoreFails = false;
    await sessions.closeForExit();
    expect(backend.events, ['enable', 'restore', 'restore']);
    expect(engine.proxies.first.closed, isTrue);
    expect(sessions.sessions, isEmpty);
  });

  testWidgets('确认关闭代理等待系统代理恢复，恢复失败保留监听和标签供重试', (tester) async {
    final backend = _SystemBackend()..restoreFails = true;
    final (engine, _, sessions) = await pump(
      tester,
      host: autoHost,
      systemProxy: DesktopSystemProxy(backend: backend),
    );
    final id = sessions.openProxy(autoHost);
    await sessions.startProxy(id, autoHost, gateway: route(autoHost));
    await tester.pumpAndSettle();

    Future<void> confirmClose() async {
      await tester.tap(find.byKey(ValueKey('session-tab-close-$id')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('session-close-confirmation')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('session-stop-and-close')));
      await tester.pumpAndSettle();
    }

    await confirmClose();
    expect(sessions.sessions.single.id, id);
    expect(sessions.proxyNeedsCleanup(id), isTrue);
    expect(engine.proxies.single.closed, isFalse);
    expect(backend.owner, isNotNull);
    backend.restoreFails = false;
    backend.restoreGate = Completer<void>();
    await confirmClose();
    expect(sessions.sessions.single.id, id);
    expect(engine.proxies.single.closed, isFalse);
    backend.restoreGate!.complete();
    await tester.pumpAndSettle();
    expect(sessions.sessions, isEmpty);
    expect(engine.proxies.single.closed, isTrue);
    expect(backend.owner, isNull);
    expect(tester.takeException(), isNull);
  });

  test('多个网关不能覆盖系统代理所有权，第二个启动前即被拒绝', () async {
    final engine = _Engine();
    final backend = _SystemBackend();
    final sessions = SessionController(
      engine: engine,
      systemProxy: DesktopSystemProxy(backend: backend),
    );
    final first = sessions.openProxy(autoHost);
    await sessions.startProxy(first, autoHost, gateway: route(autoHost));
    final secondHost = Host(
      id: 'second-proxy',
      name: 'Second',
      hostname: 'second.test',
      proxyConfig: autoHost.proxyConfig,
    );
    final second = sessions.openProxy(secondHost);
    await sessions.startProxy(second, secondHost, gateway: route(secondHost));
    expect(backend.events, ['enable']);
    expect(engine.proxies, hasLength(1));
    expect(engine.proxies.first.closed, isFalse);
    expect(sessions.sessions.last.phase, SessionPhase.failed);
    expect(sessions.sessions.last.error, '系统代理已被占用，请先停止其他代理或取消自动设置');
    await sessions.closeAll();
    expect(backend.events, ['enable', 'restore']);
    sessions.onClose();
  });

  test('监听意外中断也恢复系统代理', () async {
    final engine = _Engine();
    final backend = _SystemBackend();
    final sessions = SessionController(
      engine: engine,
      systemProxy: DesktopSystemProxy(backend: backend),
    );
    final id = sessions.openProxy(autoHost);
    await sessions.startProxy(id, autoHost, gateway: route(autoHost));
    engine.proxies.single.ended.completeError(
      const SshEngineException('listener failed'),
    );
    await Future<void>.delayed(Duration.zero);
    expect(backend.owner, isNull);
    expect(sessions.sessions.single.phase, SessionPhase.failed);
    await sessions.closeAll();
    sessions.onClose();
  });

  testWidgets('正常退出请求等待系统代理恢复再关闭监听', (tester) async {
    final backend = _SystemBackend()..restoreGate = Completer<void>();
    final (engine, _, sessions) = await pump(
      tester,
      host: autoHost,
      systemProxy: DesktopSystemProxy(backend: backend),
    );
    final id = sessions.openProxy(autoHost);
    await sessions.startProxy(id, autoHost, gateway: route(autoHost));
    await tester.pumpAndSettle();
    var exited = false;
    final exit = tester.binding.handleRequestAppExit();
    unawaited(exit.then((_) => exited = true));
    await tester.pump();
    expect(backend.events, ['enable', 'restore']);
    expect(exited, isFalse);
    expect(engine.proxies.single.closed, isFalse);
    backend.restoreGate!.complete();
    await tester.pumpAndSettle();
    expect(await exit, ui.AppExitResponse.exit);
    expect(engine.proxies.single.closed, isTrue);
    expect(backend.owner, isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('系统代理恢复超时后，系统退出请求可经用户确认继续', (tester) async {
    final backend = _SystemBackend()..restoreGate = Completer<void>();
    final (engine, _, sessions) = await pump(
      tester,
      host: autoHost,
      systemProxy: DesktopSystemProxy(backend: backend),
    );
    final id = sessions.openProxy(autoHost);
    await sessions.startProxy(id, autoHost, gateway: route(autoHost));
    await tester.pumpAndSettle();

    final exit = tester.binding.handleRequestAppExit();
    await tester.pump();
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(find.text('恢复系统代理：等待超时'), findsOneWidget);
    expect(find.textContaining('系统代理可能仍指向已停止的 PagaShell'), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey('exit-with-incomplete-cleanup')),
    );
    await tester.pumpAndSettle();
    expect(await exit, ui.AppExitResponse.exit);
    expect(engine.proxies.single.closed, isFalse);

    backend.restoreGate!.complete();
    await tester.pumpAndSettle();
    expect(engine.proxies.single.closed, isTrue);
    expect(backend.events, ['enable', 'restore']);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('删除网关前恢复系统代理，失败保留网关和凭据供重试', (tester) async {
    final backend = _SystemBackend();
    final (engine, _, sessions) = await pump(
      tester,
      host: autoHost,
      systemProxy: DesktopSystemProxy(backend: backend),
    );
    final gateways = Get.find<GatewayController>();
    final id = sessions.openProxy(autoHost);
    await sessions.startProxy(id, autoHost, gateway: route(autoHost));
    backend.restoreFails = true;
    await expectLater(
      gateways.remove(autoHost.id),
      throwsA(isA<SystemProxyException>()),
    );
    expect(await gateways.findSaved(autoHost.id), isNotNull);
    expect(await gateways.passwordOf(autoHost.id), 'test-token-only');
    expect(engine.proxies.single.closed, isFalse);
    backend.restoreFails = false;
    await gateways.remove(autoHost.id);
    expect(await gateways.findSaved(autoHost.id), isNull);
    expect(engine.proxies.single.closed, isTrue);
    await tester.pumpAndSettle();
  });

  test('等待系统授权时监听中断，迟到的设置会恢复且不会转为就绪', () async {
    final engine = _Engine();
    final backend = _SystemBackend()..enableGate = Completer<void>();
    final sessions = SessionController(
      engine: engine,
      systemProxy: DesktopSystemProxy(backend: backend),
    );
    final id = sessions.openProxy(autoHost);
    final starting = sessions.startProxy(
      id,
      autoHost,
      gateway: route(autoHost),
    );
    await Future<void>.delayed(Duration.zero);
    engine.proxies.single.ended.completeError(
      const SshEngineException('listener failed'),
    );
    await Future<void>.delayed(Duration.zero);
    backend.enableGate!.complete();
    await starting;
    await Future<void>.delayed(Duration.zero);
    expect(sessions.sessions.single.phase, SessionPhase.failed);
    expect(backend.owner, isNull);
    expect(engine.proxies.single.closed, isTrue);
    await sessions.closeAll();
    sessions.onClose();
  });

  testWidgets('SSH 网关指纹变更后可清除旧指纹并重新确认启动代理', (tester) async {
    const oldKey = SshHostKey(
      hostname: 'jump.test',
      port: 22,
      keyType: 'ssh-ed25519',
      fingerprint: 'SHA256:old-proxy-gateway',
    );
    const newKey = SshHostKey(
      hostname: 'jump.test',
      port: 22,
      keyType: 'ssh-ed25519',
      fingerprint: 'SHA256:new-proxy-gateway',
    );
    final known = _ProxyKnownHosts(oldKey);
    final (engine, _, sessions) = await pump(tester, knownHosts: known);
    engine.hostKey = newKey;
    sessions.openProxy(_gateway);
    await tester.pumpAndSettle();

    await tester.tap(find.text('启动代理'));
    await tester.pumpAndSettle();
    expect(sessions.sessions.single.phase, SessionPhase.hostKeyPending);
    expect(find.text('主机指纹已变更，连接已阻止'), findsOneWidget);

    await tester.tap(find.text('拒绝连接'));
    await tester.pumpAndSettle();
    expect(sessions.sessions.single.phase, SessionPhase.failed);
    final clear = find.byKey(const ValueKey('clear-host-key-and-retry'));
    expect(clear, findsOneWidget);
    expect(engine.proxies, isEmpty);

    // 清除失败时保留错误和旧记录，不启动代理。
    known.failToRemove = true;
    await tester.tap(clear);
    await tester.pumpAndSettle();
    expect(sessions.sessions.single.phase, SessionPhase.failed);
    expect(find.text('无法清除主机指纹，请重试'), findsOneWidget);
    expect(known.stored, same(oldKey));
    expect(engine.proxies, isEmpty);

    // 恢复后清除旧指纹并重新核验。
    known.failToRemove = false;
    await tester.tap(clear);
    await tester.pumpAndSettle();
    expect(known.stored, isNull);
    expect(sessions.sessions.single.phase, SessionPhase.hostKeyPending);
    expect(find.text('首次连接：确认主机指纹'), findsOneWidget);

    await tester.tap(find.text('信任并连接'));
    await tester.pumpAndSettle();
    expect(sessions.sessions.single.phase, SessionPhase.ready);
    expect(known.stored, same(newKey));
    expect(engine.proxies, hasLength(1));
    await sessions.closeAll();
    await tester.pumpAndSettle();
  });

  testWidgets('单网关动态代理面板展示上级跳板链徽章且虚拟网卡放行最外层首跳主机名', (tester) async {
    final tun = _Tun();
    const outer = Host(
      id: 'gw-outer-page',
      name: 'Page 首跳',
      hostname: 'relay.outer.test',
      port: 7443,
      gatewayType: GatewayType.page,
      pageClientId: 'office',
    );
    const inner = Host(
      id: 'gw-inner-ssh',
      name: '内网代理',
      hostname: '10.0.9.2',
      gatewayId: 'gw-outer-page',
      proxyConfig: ProxyConfig(
        mode: ProxyMode.rule,
        tunEnabled: true,
        rules: [
          ProxyRule(type: ProxyRuleType.domainSuffix, value: 'corp.test'),
        ],
      ),
    );
    final (engine, _, sessions) = await pump(
      tester,
      host: outer,
      proxyTun: tun,
    );
    final gateways = Get.find<GatewayController>();
    await gateways.savePassword(outer.id, 'page-token');
    await gateways.save(inner);
    await gateways.savePassword(inner.id, 'inner-secret');
    await tester.pumpAndSettle();

    sessions.openProxy(inner);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('proxy-gateway-upstream-badge')),
      findsOneWidget,
    );
    expect(find.text('经 Page 首跳'), findsOneWidget);

    await tester.tap(find.text('启动代理'));
    await tester.pumpAndSettle();

    expect(tun.latestControlHosts, ['relay.outer.test']);
    expect(tun.latestControlHosts, isNot(contains('10.0.9.2')));
    expect(engine.gateways.single!.chain.map((g) => g.host.id), [
      outer.id,
      inner.id,
    ]);
    await sessions.closeAll();
    await tester.pumpAndSettle();
  });
}

class _ProxyKnownHosts implements KnownHostRepository {
  _ProxyKnownHosts(this.stored);
  SshHostKey? stored;
  bool failToRemove = false;

  @override
  Future<List<SshHostKey>> listAll() async => [?stored];

  @override
  Future<SshHostKey?> find(
    String hostname,
    int port, {
    ServerIdentityProtocol protocol = ServerIdentityProtocol.ssh,
  }) async {
    final current = stored;
    if (current != null &&
        current.hostname == hostname &&
        current.port == port &&
        current.protocol == protocol) {
      return current;
    }
    return null;
  }

  @override
  Future<bool> trustIfAbsent(SshHostKey key) async {
    if (stored != null) return false;
    stored = key;
    return true;
  }

  @override
  Future<bool> removeIfMatches(SshHostKey key) async {
    if (failToRemove) throw StateError('db error');
    final current = stored;
    if (current == null || !current.matches(key)) return false;
    stored = null;
    return true;
  }
}
