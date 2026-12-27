import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/gateways/gateway_controller.dart';
import 'package:pagashell/application/proxy/global_dynamic_proxy_controller.dart';
import 'package:pagashell/domain/daemon/daemon_client.dart';
import 'package:pagashell/domain/entities/global_dynamic_proxy_config.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/proxy_config.dart';
import 'package:pagashell/domain/proxy/dynamic_proxy_engine.dart';
import 'package:pagashell/domain/proxy/proxy_tun.dart';
import 'package:pagashell/domain/proxy/system_proxy.dart';
import 'package:pagashell/domain/repositories/known_host_repository.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';

import '../support/in_memory_binding.dart';
import '../support/in_memory_daemon_client.dart';
import '../support/in_memory_settings_repository.dart';

class _MemoryKnownHosts implements KnownHostRepository {
  final _entries = <(String, int, ServerIdentityProtocol), SshHostKey>{};

  @override
  Future<List<SshHostKey>> listAll() async => _entries.values.toList();

  @override
  Future<SshHostKey?> find(
    String hostname,
    int port, {
    ServerIdentityProtocol protocol = ServerIdentityProtocol.ssh,
  }) async => _entries[(hostname, port, protocol)];

  @override
  Future<bool> trustIfAbsent(SshHostKey key) async {
    final k = (key.hostname, key.port, key.protocol);
    if (_entries.containsKey(k)) return false;
    _entries[k] = key;
    return true;
  }

  @override
  Future<bool> removeIfMatches(SshHostKey key) async {
    final k = (key.hostname, key.port, key.protocol);
    final existing = _entries[k];
    if (existing == null || !existing.matches(key)) return false;
    _entries.remove(k);
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(Get.reset);

  group('GlobalDynamicProxyController daemon adapter', () {
    test('syncs cold config, inspects TUN, and hydrates already-running daemon on re-attach', () async {
      Get.reset();
      const initialConfig = GlobalDynamicProxyConfig(
        mode: ProxyMode.rule,
        httpPort: 18081,
        gateways: [GlobalProxyGatewayEntry(gatewayId: 'gw-ssh')],
      );
      final settingsRepo = InMemorySettingsRepository()
        ..globalDynamicProxyConfig = initialConfig;
      final knownHosts = _MemoryKnownHosts();
      InMemoryBinding(
        settingsRepository: settingsRepo,
        knownHosts: knownHosts,
      ).dependencies();

      final gateways = Get.find<GatewayController>();
      const sshGw = Host(
        id: 'gw-ssh',
        name: 'SSH GW',
        hostname: 'gw.example.com',
        port: 22,
        username: 'ops',
      );
      await gateways.save(sshGw);

      var phase = 'stopped';
      var spPhase = 'off';
      var tunPhase = 'off';
      String? tunInstall;
      Map<String, dynamic>? upstreamJson;
      var daemonConfigJson = initialConfig.toJson();

      Map<String, dynamic> snapshot({bool configChanged = false}) => {
        'systemProxySupported': true,
        'tunSupported': true,
        'sharedNetworkHelper': true,
        'phase': phase,
        'error': null,
        'systemProxyPhase': spPhase,
        'systemProxyError': null,
        'chainedUpstream': upstreamJson,
        'tunPhase': tunPhase,
        'tunError': null,
        'tunInstallation': ?tunInstall,
        'tunInstallationAction': null,
        'totalSentBytes': phase == 'running' ? 1024 : 0,
        'totalReceivedBytes': phase == 'running' ? 4096 : 0,
        'sendBytesPerSecond': 0,
        'receiveBytesPerSecond': 0,
        'runtimes': {
          if (phase == 'running')
            'gw-ssh': {
              'gatewayId': 'gw-ssh',
              'phase': 'connected',
              'error': null,
              'hostKeyReview': null,
              'hostKeyFailure': null,
              'sentBytes': 1024,
              'receivedBytes': 4096,
            },
        },
        'config': daemonConfigJson,
        'configChanged': configChanged,
      };

      final daemon = InMemoryDaemonClient(
        onRequest: (method, params) async {
          switch (method) {
            case 'proxy.status':
              return snapshot();
            case 'proxy.tun_inspect':
              tunInstall = 'installed';
              return snapshot();
            case 'proxy.sync_config':
              daemonConfigJson = params['config'] as Map<String, dynamic>;
              return snapshot();
          }
          return const {'ok': true};
        },
      );
      await daemon.ensureStarted();
      await daemon.connect();

      final first = GlobalDynamicProxyController(
        engine: Get.find<SshEngine>() as GlobalDynamicProxyEngine,
        settingsRepository: settingsRepo,
        gateways: gateways,
        knownHosts: knownHosts,
        daemon: daemon,
      )..onInit();
      await first.ready;

      expect(daemon.requests.map((r) => r.method), [
        'proxy.status',
        'proxy.sync_config',
        'proxy.tun_inspect',
      ]);
      expect(first.hasSystemProxySupport, isTrue);
      expect(first.hasTunSupport, isTrue);
      expect(first.hasSharedNetworkHelper, isTrue);
      expect(first.tunInstallation.value, ProxyTunInstallation.installed);
      expect(first.phase.value, GlobalProxyPhase.stopped);

      first.onClose();
      expect(daemon.requests.where((r) => r.method == 'proxy.stop'), isEmpty);

      // Simulate daemon now running with system proxy chained upstream and TUN active.
      phase = 'running';
      spPhase = 'active';
      tunPhase = 'active';
      upstreamJson = {
        'http': {'protocol': 'http', 'host': '127.0.0.1', 'port': 7890},
        'socks5': {'protocol': 'socks5', 'host': '127.0.0.1', 'port': 7891},
        'bypass': ['localhost', '127.0.0.1'],
        'excludeSimpleHostnames': true,
      };
      daemonConfigJson = initialConfig
          .copyWith(autoSystemProxy: true, tunEnabled: true)
          .toJson();

      daemon.requests.clear();
      final second = GlobalDynamicProxyController(
        engine: Get.find<SshEngine>() as GlobalDynamicProxyEngine,
        settingsRepository: settingsRepo,
        gateways: gateways,
        knownHosts: knownHosts,
        daemon: daemon,
      )..onInit();
      await second.ready;

      expect(
        daemon.requests.where((r) => r.method == 'proxy.sync_config'),
        isEmpty,
      );
      expect(second.phase.value, GlobalProxyPhase.running);
      expect(second.systemProxyPhase.value, GlobalTakeoverPhase.active);
      expect(second.tunPhase.value, GlobalTakeoverPhase.active);
      expect(
        second.chainedUpstream.value,
        const UpstreamProxyConfig(
          http: UpstreamProxyEndpoint(
            protocol: UpstreamProxyProtocol.http,
            host: '127.0.0.1',
            port: 7890,
          ),
          socks5: UpstreamProxyEndpoint(
            protocol: UpstreamProxyProtocol.socks5,
            host: '127.0.0.1',
            port: 7891,
          ),
          bypass: ['localhost', '127.0.0.1'],
          excludeSimpleHostnames: true,
        ),
      );
      expect(second.runtimeOf('gw-ssh').phase, ProxyGatewayPhase.connected);
      expect(second.config.value.autoSystemProxy, isTrue);
      expect(second.config.value.tunEnabled, isTrue);

      second.onClose();
      await daemon.dispose();
    });

    test('starts SSH + Page gateways with overrides, verifies host keys, and updates traffic without structural rebuilds', () async {
      Get.reset();
      const cfg = GlobalDynamicProxyConfig(
        mode: ProxyMode.rule,
        gateways: [
          GlobalProxyGatewayEntry(gatewayId: 'gw-ssh'),
          GlobalProxyGatewayEntry(gatewayId: 'gw-page'),
        ],
      );
      final settingsRepo = InMemorySettingsRepository()
        ..globalDynamicProxyConfig = cfg;
      final knownHosts = _MemoryKnownHosts();
      InMemoryBinding(
        settingsRepository: settingsRepo,
        knownHosts: knownHosts,
      ).dependencies();

      final gateways = Get.find<GatewayController>();
      const sshGw = Host(
        id: 'gw-ssh',
        name: 'SSH Bastion',
        hostname: 'bastion.example.com',
        port: 22,
        username: 'alice',
      );
      const pageGw = Host(
        id: 'gw-page',
        name: 'Page Relay',
        hostname: 'relay.invalid',
        port: 443,
        username: 'relay-user',
        gatewayType: GatewayType.page,
        pageClientId: 'page-client-1',
      );
      await gateways.save(sshGw);
      await gateways.save(pageGw);

      var phase = 'stopped';
      Future<void> Function(Map<String, dynamic>)? onStartHook;
      final syncedSecrets = <String>[];

      Map<String, dynamic> snapshot() => {
        'systemProxySupported': true,
        'tunSupported': true,
        'sharedNetworkHelper': true,
        'phase': phase,
        'systemProxyPhase': 'off',
        'tunPhase': 'off',
        'tunInstallation': 'installed',
        'runtimes': {
          if (phase == 'running') ...{
            'gw-ssh': {
              'gatewayId': 'gw-ssh',
              'phase': 'connected',
              'sentBytes': 10,
              'receivedBytes': 20,
            },
            'gw-page': {
              'gatewayId': 'gw-page',
              'phase': 'connected',
              'sentBytes': 5,
              'receivedBytes': 15,
            },
          },
        },
        'config': cfg.toJson(),
      };

      final daemon = InMemoryDaemonClient(
        onRequest: (method, params) async {
          switch (method) {
            case 'proxy.status':
            case 'proxy.sync_config':
            case 'proxy.tun_inspect':
              return snapshot();
            case 'proxy.start':
              await onStartHook?.call(params);
              return snapshot();
          }
          return const {'ok': true};
        },
      );
      await daemon.ensureStarted();
      await daemon.connect();

      final controller = GlobalDynamicProxyController(
        engine: Get.find<SshEngine>() as GlobalDynamicProxyEngine,
        settingsRepository: settingsRepo,
        gateways: gateways,
        knownHosts: knownHosts,
        daemon: daemon,
        syncGatewaySecrets: (id) async => syncedSecrets.add(id),
      )..onInit();
      await controller.ready;

      Future<bool> askHostKey(int id, String fingerprint) async {
        await daemon.sendCallback(id, 'ui.proxy_host_key_review', {
          'gatewayId': 'gw-ssh',
          'hopHostId': 'gw-ssh',
          'hostname': 'bastion.example.com',
          'port': 22,
          'keyType': 'ssh-ed25519',
          'fingerprint': fingerprint,
        });
        for (var i = 0; i < 60; i++) {
          final reply = daemon.callbackReplies
              .where((r) => r.id == id)
              .firstOrNull;
          if (reply != null) return reply.result?['approved'] == true;
          await Future<void>.delayed(Duration.zero);
        }
        fail('timed out waiting for callback $id');
      }

      final reviewedHosts = <String>[];
      onStartHook = (params) async {
        final overrides = params['overrideChains'] as Map<String, dynamic>;
        expect(overrides.keys, containsAll(['gw-ssh', 'gw-page']));
        final sshTarget =
            (overrides['gw-ssh'] as Map<String, dynamic>)['target']
                as Map<String, dynamic>;
        expect(sshTarget['gatewayType'], 'ssh');
        expect((sshTarget['auth'] as Map<String, dynamic>)['password'], 'pw');

        final pageTarget =
            (overrides['gw-page'] as Map<String, dynamic>)['target']
                as Map<String, dynamic>;
        expect(pageTarget['gatewayType'], 'page');
        final pageCfg = pageTarget['pageGateway'] as Map<String, dynamic>;
        expect(pageCfg['clientId'], 'page-client-1');
        expect(pageCfg['token'], 'page-token');

        // First-time key prompts reviewer and trusts in knownHosts.
        expect(await askHostKey(1, 'SHA256:first'), isTrue);
        expect(reviewedHosts, ['bastion.example.com']);
        // Same key is auto-trusted without re-prompting.
        expect(await askHostKey(2, 'SHA256:first'), isTrue);
        expect(reviewedHosts, ['bastion.example.com']);
        // Changed key is rejected automatically without calling reviewer.
        expect(await askHostKey(3, 'SHA256:mutated'), isFalse);
        expect(reviewedHosts, ['bastion.example.com']);

        phase = 'running';
      };

      await controller.start(
        resolveCredentials: (gw) async => gw.id == 'gw-page'
            ? const SshGateway(
                host: pageGw,
                credentials: SshCredentials.password('page-token'),
              )
            : const SshGateway(
                host: sshGw,
                credentials: SshCredentials.password('pw'),
              ),
        reviewHostKey: (host, review) async {
          reviewedHosts.add(host.hostname);
          return !review.hasChanged;
        },
      );

      expect(controller.phase.value, GlobalProxyPhase.running);
      expect(
        (await knownHosts.find('bastion.example.com', 22))?.fingerprint,
        'SHA256:first',
      );

      final versionBeforeTraffic = controller.gatewaysVersion.value;
      daemon.emitEvent('proxy.traffic', {
        'totalSentBytes': 512,
        'totalReceivedBytes': 2048,
        'sendBytesPerSecond': 128,
        'receiveBytesPerSecond': 512,
        'gateways': [
          {'gatewayId': 'gw-ssh', 'sentBytes': 400, 'receivedBytes': 1500},
          {'gatewayId': 'gw-page', 'sentBytes': 112, 'receivedBytes': 548},
        ],
      });
      await Future<void>.delayed(Duration.zero);

      expect(controller.totalSentBytes.value, 512);
      expect(controller.totalReceivedBytes.value, 2048);
      expect(controller.sendBytesPerSecond.value, 128);
      expect(controller.receiveBytesPerSecond.value, 512);
      expect(
        controller.runtimeOf('gw-ssh', includeTrafficUpdates: true).sentBytes,
        400,
      );
      expect(
        controller
            .runtimeOf('gw-page', includeTrafficUpdates: true)
            .receivedBytes,
        548,
      );
      expect(controller.gatewaysVersion.value, versionBeforeTraffic);

      controller.onClose();
      await daemon.dispose();
    });

    test('handles resolve_gateway_credentials callbacks, live toggles, configChanged persistence, and restore failure retry', () async {
      Get.reset();
      const baseCfg = GlobalDynamicProxyConfig(
        mode: ProxyMode.rule,
        gateways: [GlobalProxyGatewayEntry(gatewayId: 'gw-1')],
      );
      final settingsRepo = InMemorySettingsRepository()
        ..globalDynamicProxyConfig = baseCfg;
      final knownHosts = _MemoryKnownHosts();
      InMemoryBinding(
        settingsRepository: settingsRepo,
        knownHosts: knownHosts,
      ).dependencies();

      final gateways = Get.find<GatewayController>();
      const gw1 = Host(
        id: 'gw-1',
        name: 'GW 1',
        hostname: 'gw1.example.com',
        port: 22,
        username: 'root',
      );
      const gw2 = Host(
        id: 'gw-2',
        name: 'GW 2',
        hostname: 'gw2.example.com',
        port: 22,
        username: 'root',
      );
      await gateways.save(gw1);
      await gateways.save(gw2);

      var currentCfg = baseCfg;
      var phase = 'running';
      var spPhase = 'off';
      var tunPhase = 'off';
      var tunInstall = 'notInstalled';
      var failNextStopRestore = true;
      final syncedSecrets = <String>[];

      Map<String, dynamic> snapshot({bool configChanged = false}) => {
        'systemProxySupported': true,
        'tunSupported': true,
        'sharedNetworkHelper': true,
        'phase': phase,
        'systemProxyPhase': spPhase,
        'systemProxyError': spPhase == 'restoreFailed'
            ? '恢复系统代理失败，请重试停止代理'
            : null,
        'tunPhase': tunPhase,
        'tunInstallation': tunInstall,
        'runtimes': {
          if (phase == 'running')
            for (final entry in currentCfg.gateways)
              entry.gatewayId: {
                'gatewayId': entry.gatewayId,
                'phase': entry.enabled ? 'connected' : 'idle',
              },
        },
        'config': currentCfg.toJson(),
        'configChanged': configChanged,
      };

      final daemon = InMemoryDaemonClient(
        onRequest: (method, params) async {
          switch (method) {
            case 'proxy.status':
            case 'proxy.tun_inspect':
              return snapshot();
            case 'proxy.sync_config':
              currentCfg = GlobalDynamicProxyConfig.fromJson(
                params['config'] as Map<String, dynamic>,
              );
              return snapshot();
            case 'proxy.set_system_proxy':
              final enabled = params['enabled'] == true;
              currentCfg = currentCfg.copyWith(autoSystemProxy: enabled);
              spPhase = enabled ? 'active' : 'off';
              return snapshot();
            case 'proxy.set_chain_system_proxy':
              currentCfg = currentCfg.copyWith(
                chainSystemProxy: params['enabled'] == true,
              );
              return snapshot();
            case 'proxy.set_tun_enabled':
              final enabled = params['enabled'] == true;
              currentCfg = currentCfg.copyWith(tunEnabled: enabled);
              tunPhase = enabled ? 'active' : 'off';
              return snapshot();
            case 'proxy.set_routing_mode':
              currentCfg = currentCfg.copyWith(
                mode: ProxyMode.values.byName(params['mode'] as String),
                globalGatewayId: params['globalGatewayId'] as String?,
              );
              return snapshot();
            case 'proxy.add_gateway':
              final id = params['gatewayId'] as String;
              final list = [...currentCfg.gateways]
                ..removeWhere((g) => g.gatewayId == id);
              list.add(GlobalProxyGatewayEntry(gatewayId: id));
              currentCfg = currentCfg.copyWith(gateways: list);
              return snapshot();
            case 'proxy.remove_gateway':
              final id = params['gatewayId'] as String;
              currentCfg = currentCfg.copyWith(
                gateways: [
                  for (final g in currentCfg.gateways)
                    if (g.gatewayId != id) g,
                ],
              );
              return snapshot();
            case 'proxy.set_gateway_enabled':
              final id = params['gatewayId'] as String;
              final enabled = params['enabled'] == true;
              currentCfg = currentCfg.copyWith(
                gateways: [
                  for (final g in currentCfg.gateways)
                    if (g.gatewayId == id) g.copyWith(enabled: enabled) else g,
                ],
              );
              return snapshot();
            case 'proxy.reconnect_gateway':
              return snapshot();
            case 'proxy.tun_install':
              tunInstall = params['install'] == true
                  ? 'installed'
                  : 'notInstalled';
              return snapshot();
            case 'proxy.stop':
              if (failNextStopRestore) {
                failNextStopRestore = false;
                spPhase = 'restoreFailed';
                throw const DaemonException(
                  'proxy_restore_failed',
                  '恢复系统代理失败，请重试停止代理',
                );
              }
              phase = 'stopped';
              spPhase = 'off';
              tunPhase = 'off';
              return snapshot();
          }
          return const {'ok': true};
        },
      );
      await daemon.ensureStarted();
      await daemon.connect();

      final controller = GlobalDynamicProxyController(
        engine: Get.find<SshEngine>() as GlobalDynamicProxyEngine,
        settingsRepository: settingsRepo,
        gateways: gateways,
        knownHosts: knownHosts,
        daemon: daemon,
        syncGatewaySecrets: (id) async => syncedSecrets.add(id),
      )..onInit();
      await controller.ready;

      // Live toggles & config mutations.
      await controller.changeTunInstallation(install: true);
      expect(controller.tunInstallation.value, ProxyTunInstallation.installed);
      controller.tunInstallationAction.value = TunInstallationAction.update;
      daemon.emitEvent('proxy.state', {
        'phase': 'unknown',
        'systemProxyPhase': 'unknown',
        'tunPhase': 'unknown',
        'tunInstallation': 'unknown',
        'tunInstallationAction': 'unknown',
        'totalSentBytes': 12.5,
        'runtimes': {
          'gw-1': {'phase': 'unknown'},
        },
      });
      await Future<void>.delayed(Duration.zero);
      expect(controller.phase.value, GlobalProxyPhase.stopped);
      expect(controller.systemProxyPhase.value, GlobalTakeoverPhase.off);
      expect(controller.tunPhase.value, GlobalTakeoverPhase.off);
      expect(controller.tunInstallation.value, ProxyTunInstallation.installed);
      expect(controller.tunInstallationAction.value, isNull);
      expect(controller.runtimeOf('gw-1').phase, ProxyGatewayPhase.idle);
      expect(controller.totalSentBytes.value, 12);
      daemon.emitEvent('proxy.state', snapshot());
      await Future<void>.delayed(Duration.zero);

      await controller.setSystemProxyEnabled(true);
      expect(controller.systemProxyPhase.value, GlobalTakeoverPhase.active);
      expect(controller.config.value.autoSystemProxy, isTrue);

      await controller.setChainSystemProxy(false);
      expect(controller.config.value.chainSystemProxy, isFalse);

      await controller.setTunEnabled(true);
      expect(controller.tunPhase.value, GlobalTakeoverPhase.active);
      expect(controller.config.value.tunEnabled, isTrue);

      await controller.addGateway('gw-2');
      await controller.reorderGateways(['gw-2', 'gw-1']);
      await controller.updateGatewayRules('gw-2', const [
        ProxyRule(type: ProxyRuleType.domainSuffix, value: 'internal'),
      ]);
      await expectLater(
        controller.updateListenerSettings(httpEnabled: true, httpPort: 18090),
        throwsA(isA<SshEngineException>()),
      );
      await controller.setRoutingMode(
        ProxyMode.global,
        globalGatewayId: 'gw-1',
      );
      expect(controller.config.value.mode, ProxyMode.global);

      await controller.setGatewayEnabled('gw-2', false);
      expect(controller.config.value.entryFor('gw-2')?.enabled, isFalse);
      await controller.reconnectGateway('gw-1');
      expect(syncedSecrets, contains('gw-1'));

      await controller.removeGateway('gw-2');
      expect(controller.config.value.hasGateway('gw-2'), isFalse);

      // Reverse ui.resolve_gateway_credentials callback.
      controller.onResolveGatewayCredentials = (gw) async => gw.id == 'gw-1'
          ? const SshGateway(
              host: gw1,
              credentials: SshCredentials.password('cb-pw'),
            )
          : null;
      await daemon.sendCallback(11, 'ui.resolve_gateway_credentials', {
        'gatewayId': 'gw-1',
      });
      await daemon.sendCallback(12, 'ui.resolve_gateway_credentials', {
        'gatewayId': 'missing-gw',
      });
      for (var i = 0; i < 60 && daemon.callbackReplies.length < 2; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      final okReply = daemon.callbackReplies.firstWhere((r) => r.id == 11);
      final chain = okReply.result!['overrideChain'] as Map<String, dynamic>;
      final target = chain['target'] as Map<String, dynamic>;
      final auth = target['auth'] as Map<String, dynamic>;
      expect(auth['password'], 'cb-pw');
      final cancelledReply = daemon.callbackReplies.firstWhere(
        (r) => r.id == 12,
      );
      expect(cancelledReply.result?['cancelled'], isTrue);

      // Daemon tray action updates config via proxy.state(configChanged: true) -> persisted!
      currentCfg = currentCfg.copyWith(chainSystemProxy: true);
      daemon.emitEvent('proxy.state', snapshot(configChanged: true));
      await Future<void>.delayed(Duration.zero);
      expect(controller.config.value.chainSystemProxy, isTrue);
      expect(settingsRepo.globalDynamicProxyConfig?.chainSystemProxy, isTrue);

      // stop() restore failure sets restoreFailed and throws SystemProxyException.
      await expectLater(
        controller.stop(),
        throwsA(isA<SystemProxyException>()),
      );
      expect(
        controller.systemProxyPhase.value,
        GlobalTakeoverPhase.restoreFailed,
      );
      expect(controller.systemProxyNeedsRestore, isTrue);

      // Subsequent shutdownForExit() retries proxy.stop and clears state.
      final shutdownError = await controller.shutdownForExit();
      expect(shutdownError, isNull);
      expect(controller.phase.value, GlobalProxyPhase.stopped);
      expect(controller.systemProxyPhase.value, GlobalTakeoverPhase.off);
      expect(controller.tunPhase.value, GlobalTakeoverPhase.off);

      await controller.updateListenerSettings(
        httpEnabled: true,
        httpPort: 18090,
      );
      expect(controller.config.value.httpPort, 18090);

      controller.onClose();
      await daemon.dispose();
    });

    test(
      'shutdownForExit returns restore error string on restore failure',
      () async {
        Get.reset();
        const cfg = GlobalDynamicProxyConfig(
          autoSystemProxy: true,
          gateways: [GlobalProxyGatewayEntry(gatewayId: 'gw-1')],
        );
        final settingsRepo = InMemorySettingsRepository()
          ..globalDynamicProxyConfig = cfg;
        InMemoryBinding(settingsRepository: settingsRepo).dependencies();
        final gateways = Get.find<GatewayController>();
        await gateways.save(
          const Host(
            id: 'gw-1',
            name: 'GW 1',
            hostname: 'gw1.example.com',
            port: 22,
            username: 'root',
          ),
        );

        final daemon = InMemoryDaemonClient(
          onRequest: (method, params) async {
            switch (method) {
              case 'proxy.status':
                return {
                  'phase': 'running',
                  'systemProxyPhase': 'active',
                  'systemProxyError': '恢复系统代理失败，请重试停止代理',
                  'tunPhase': 'off',
                  'tunInstallation': 'installed',
                  'runtimes': const <String, Object?>{},
                  'config': cfg.toJson(),
                };
              case 'proxy.stop':
                throw const DaemonException(
                  'proxy_restore_failed',
                  '恢复系统代理失败，请重试停止代理',
                );
            }
            return const {'ok': true};
          },
        );
        await daemon.ensureStarted();
        await daemon.connect();

        final controller = GlobalDynamicProxyController(
          engine: Get.find<SshEngine>() as GlobalDynamicProxyEngine,
          settingsRepository: settingsRepo,
          gateways: gateways,
          daemon: daemon,
        )..onInit();
        await controller.ready;

        final errorMessage = await controller.shutdownForExit();
        expect(errorMessage, '恢复系统代理失败，请重试停止代理');

        controller.onClose();
        await daemon.dispose();
      },
    );
  });
}
