import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/forward/global_port_forward_controller.dart';
import 'package:pagashell/application/forward/x11_forwarding_controller.dart';
import 'package:pagashell/application/gateways/gateway_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/domain/daemon/daemon_client.dart';
import 'package:pagashell/domain/entities/forward_port.dart';
import 'package:pagashell/domain/entities/global_port_forward_config.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/repositories/known_host_repository.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/domain/ssh/x11_forwarding.dart';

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

  group('GlobalPortForwardController daemon adapter', () {
    const localHost = Host(
      id: 'h1',
      name: 'Test',
      hostname: 'localhost',
      port: 22,
      username: 'test',
    );
    const keyTarget = (
      host: localHost,
      credentials: SshCredentials.privateKey('fixture', passphrase: 'phrase'),
      gateway: SshGateway(
        host: Host(
          id: 'jump',
          name: 'Jump',
          hostname: 'jump.invalid',
          port: 22,
          username: 'test',
        ),
        credentials: SshCredentials.agent(agentFingerprint: 'SHA256:fixture'),
      ),
    );
    const idle = <String, dynamic>{'runtimes': <String, dynamic>{}};
    const running = <String, dynamic>{
      'runtimes': {
        'h1': {'phase': 'ready'},
      },
    };

    late InMemoryDaemonClient daemon;
    Future<GlobalPortForwardController> createController(
      InMemoryRequestHandler handler,
    ) async {
      final settings = InMemorySettingsRepository()
        ..globalPortForwardConfig = const GlobalPortForwardConfig(
          services: [
            GlobalPortForwardServiceEntry(
              hostId: 'h1',
              ports: [ForwardPort.local(localPort: 10458, targetPort: 10458)],
            ),
          ],
        );
      InMemoryBinding(settingsRepository: settings).dependencies();
      final hosts = Get.find<HostController>();
      await hosts.save(localHost);
      daemon = InMemoryDaemonClient(onRequest: handler);
      await daemon.connect();
      final controller = GlobalPortForwardController(
        engine: Get.find<SshEngine>(),
        settingsRepository: settings,
        hosts: hosts,
        daemon: daemon,
      )..onInit();
      await controller.ready;
      addTearDown(() async {
        controller.onClose();
        await daemon.dispose();
      });
      return controller;
    }

    test(
      'rejected overrides unlock the service and allow a private key retry',
      () async {
        var attempts = 0;
        final controller = await createController((method, params) async {
          if (method != 'forward.start') return idle;
          final chain = params['overrideChain'] as Map<String, dynamic>;
          final target = chain['target'] as Map<String, dynamic>;
          final jumps = chain['gateways'] as List<dynamic>;
          expect(target['auth'], {
            'type': 'privateKey',
            'private_key': 'fixture',
            'passphrase': 'phrase',
          });
          expect((jumps.single as Map<String, dynamic>)['auth'], {
            'type': 'agent',
            'key_fingerprint': 'SHA256:fixture',
          });
          if (++attempts == 1) {
            throw const DaemonException('invalid_params', '无效连接链参数');
          }
          return running;
        });
        await expectLater(
          controller.startService('h1', resolvedTarget: keyTarget),
          throwsA(isA<SshEngineException>()),
        );
        final failed = controller.runtimeOf('h1');
        expect(failed.phase, PortForwardServicePhase.failed);
        expect(failed.error, '无效连接链参数');
        expect(failed.activePorts, isEmpty);
        expect(controller.hasActiveOrCleaningUp, isFalse);
        await controller.startService('h1', resolvedTarget: keyTarget);
        expect(controller.runtimeOf('h1').phase, PortForwardServicePhase.ready);
        await controller.stopService('h1');
        expect(controller.hasActiveOrCleaningUp, isFalse);
      },
    );

    test(
      'a late start reply cannot reset the live listener to connecting',
      () async {
        final reply = Completer<Map<String, dynamic>>();
        final controller = await createController((method, _) async {
          if (method == 'forward.start') return reply.future;
          return idle;
        });
        final start = controller.startService('h1', resolvedTarget: keyTarget);
        daemon.emitEvent('forward.state', running);
        await Future<void>.delayed(Duration.zero);
        expect(controller.runtimeOf('h1').phase, PortForwardServicePhase.ready);
        reply.complete({
          'runtimes': {
            'h1': {'phase': 'connecting'},
          },
        });
        await start;
        expect(controller.runtimeOf('h1').phase, PortForwardServicePhase.ready);
        await controller.stopAll();
        expect(controller.hasActiveOrCleaningUp, isFalse);
      },
    );

    test(
      'cancel and stop all invalidate late starts and credential prompts',
      () async {
        final pending = Completer<Map<String, dynamic>>();
        var attempts = 0;
        final order = <int>[];
        final controller = await createController((method, params) async {
          if (method == 'forward.start' ||
              method == 'forward.stop' ||
              method == 'forward.stop_all') {
            order.add(params['commandId'] as int);
          }
          if (method != 'forward.start') return idle;
          attempts++;
          return pending.future;
        });
        final start = controller.startService('h1', resolvedTarget: keyTarget);
        expect(controller.runtimeOf('h1').isBusy, isTrue);
        await controller.stopService('h1');
        pending.complete(running);
        await start;
        expect(controller.hasActiveOrCleaningUp, isFalse);

        final prompt = Completer<PortForwardTarget?>();
        final retry = controller.startService(
          'h1',
          resolveTarget: (_) => prompt.future,
        );
        expect(controller.hasActiveOrCleaningUp, isTrue);
        await controller.stopAll();
        prompt.complete(keyTarget);
        await retry;
        expect(attempts, 1);
        expect(order, hasLength(3));
        expect(order[0], lessThan(order[1]));
        expect(order[1], lessThan(order[2]));
        expect(controller.hasActiveOrCleaningUp, isFalse);
      },
    );

    test(
      'failed stop remains retryable without hiding a live listener',
      () async {
        var first = true;
        final controller = await createController((method, _) async {
          if (method == 'forward.stop') {
            if (!first) return idle;
            first = false;
            throw const DaemonException('daemon_disconnected', '本地服务连接已断开');
          }
          return running;
        });
        await expectLater(
          controller.stopService('h1'),
          throwsA(isA<Exception>()),
        );
        expect(controller.runtimeOf('h1').phase, PortForwardServicePhase.ready);
        await controller.stopService('h1');
        expect(controller.hasActiveOrCleaningUp, isFalse);
      },
    );

    test('syncs config, hydrates runtimes, handles host key review/clear retry, encodes overrides, and keeps daemon alive on onClose', () async {
      Get.reset();
      final settingsRepo = InMemorySettingsRepository()
        ..globalPortForwardConfig = const GlobalPortForwardConfig(
          services: [
            GlobalPortForwardServiceEntry(
              hostId: 'h1',
              ports: [ForwardPort.local(localPort: 15432, targetPort: 5432)],
            ),
          ],
        );
      final knownHosts = _MemoryKnownHosts();
      InMemoryBinding(
        settingsRepository: settingsRepo,
        knownHosts: knownHosts,
      ).dependencies();

      final hosts = Get.find<HostController>();
      final gateways = Get.find<GatewayController>();
      const pageGw = Host(
        id: 'gw-page',
        name: 'Page GW',
        hostname: 'page.invalid',
        port: 443,
        username: 'pg',
        gatewayType: GatewayType.page,
        pageClientId: 'cid-1',
      );
      const host = Host(
        id: 'h1',
        name: 'Web DB',
        hostname: '10.0.0.10',
        port: 22,
        username: 'ops',
        gatewayId: 'gw-page',
      );
      await gateways.save(pageGw);
      await hosts.save(host);

      var phase = 'stopped';
      Future<void> Function(Map<String, dynamic>)? onStartHook;
      final syncedSecrets = <String>[];

      Map<String, dynamic> snapshot() => {
        'runtimes': {
          if (phase != 'stopped')
            'h1': {
              'hostId': 'h1',
              'phase': phase,
              'error': phase == 'failed' ? '主机指纹已变化，请确认服务器身份后再连接' : null,
              'portErrors': const <Object>[],
              'hostKeyFailure': phase == 'failed'
                  ? {
                      'presented': {
                        'protocol': 'ssh',
                        'hostname': '10.0.0.10',
                        'port': 22,
                        'keyType': 'ssh-ed25519',
                        'fingerprint': 'SHA256:mutated',
                      },
                      'trusted': {
                        'protocol': 'ssh',
                        'hostname': '10.0.0.10',
                        'port': 22,
                        'keyType': 'ssh-ed25519',
                        'fingerprint': 'SHA256:first',
                      },
                    }
                  : null,
              'activePorts': const [
                {
                  'direction': 'local',
                  'listenPort': 15432,
                  'bindHost': '127.0.0.1',
                  'targetHost': '127.0.0.1',
                  'targetPort': 5432,
                  'enabled': true,
                  'note': '',
                },
              ],
            },
        },
      };

      final daemon = InMemoryDaemonClient(
        onRequest: (method, params) async {
          switch (method) {
            case 'forward.sync_config':
            case 'forward.status':
              return snapshot();
            case 'forward.start':
              await onStartHook?.call(params);
              return snapshot();
            case 'forward.stop':
            case 'forward.stop_all':
              phase = 'stopped';
              return snapshot();
            case 'forward.clear_host_key_failure':
              phase = 'stopped';
              return snapshot();
          }
          return const {'ok': true};
        },
      );
      await daemon.ensureStarted();
      await daemon.connect();

      final controller = GlobalPortForwardController(
        engine: Get.find<SshEngine>(),
        settingsRepository: settingsRepo,
        hosts: hosts,
        knownHosts: knownHosts,
        daemon: daemon,
        syncHostSecrets: (id) async => syncedSecrets.add(id),
      )..onInit();
      await controller.ready;

      expect(
        daemon.requests.any((r) => r.method == 'forward.sync_config'),
        isTrue,
      );

      Future<bool> waitCallback(
        int id,
        String fingerprint, {
        int? commandId,
      }) async {
        await daemon.sendCallback(id, 'ui.forward_host_key_review', {
          'hostId': 'h1',
          'commandId': ?commandId,
          'endpointHostId': 'h1',
          'hostname': '10.0.0.10',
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

      var reviewCount = 0;
      onStartHook = (params) async {
        final id = params['commandId'] as int;
        expect(
          await waitCallback(98, 'SHA256:stale', commandId: id - 1),
          isFalse,
        );
        expect(
          await waitCallback(99, 'SHA256:unconfirmed', commandId: id),
          isFalse,
        );
        throw const DaemonException('ssh_host_key_untrusted', '未确认主机指纹');
      };
      await expectLater(
        controller.startService(
          'h1',
          resolvedTarget: (
            host: host,
            credentials: const SshCredentials.password('pw'),
            gateway: null,
          ),
          reviewHostKey: (_, review) async {
            reviewCount++;
            throw StateError('review unavailable');
          },
        ),
        throwsA(isA<SshEngineException>()),
      );
      expect(reviewCount, 1);
      expect(controller.hasActiveOrCleaningUp, isFalse);
      expect(await knownHosts.find('10.0.0.10', 22), isNull);

      // Confirm inline while forward.state updates.
      onStartHook = (params) async {
        expect(params['overrideChain'], isNotNull);
        final chain = params['overrideChain'] as Map<String, dynamic>;
        expect(chain['gateways'] as List<dynamic>, hasLength(1));
        final fut = waitCallback(101, 'SHA256:first');
        await Future<void>.delayed(Duration.zero);
        // Even if an intervening forward.state update arrives, inline review remains visible.
        daemon.emitEvent('forward.state', {
          'runtimes': {
            'h1': {
              'hostId': 'h1',
              'phase': 'connecting',
              'portErrors': const <Object>[],
              'activePorts': const <Object>[],
            },
          },
        });
        await Future<void>.delayed(Duration.zero);
        expect(controller.runtimeOf('h1').hostKeyReview, isNotNull);
        controller.confirmHostKey('h1', trust: true);
        expect(await fut, isTrue);
        phase = 'ready';
      };

      await controller.startService(
        'h1',
        resolvedTarget: (
          host: host,
          credentials: const SshCredentials.password('pw'),
          gateway: SshGateway.page(host: pageGw, token: 'page-tok'),
        ),
      );
      expect(controller.runtimeOf('h1').phase, PortForwardServicePhase.ready);
      expect(
        (await knownHosts.find('10.0.0.10', 22))?.fingerprint,
        'SHA256:first',
      );

      // Daemon forward.state pushes port error & recovery.
      daemon.emitEvent('forward.state', {
        'runtimes': {
          'h1': {
            'hostId': 'h1',
            'phase': 'ready',
            'portErrors': [
              {'direction': 'local', 'listenPort': 15432, 'message': '目标拒绝'},
            ],
            'activePorts': const <Object>[],
          },
        },
      });
      await Future<void>.delayed(Duration.zero);
      expect(
        controller
            .runtimeOf('h1')
            .hasPortError(ForwardPortDirection.local, 15432),
        isTrue,
      );

      // Stop & restart without resolvedTarget syncs vault secrets & handles HostKeyChangedException.
      await controller.stopService('h1');
      expect(controller.runtimeOf('h1').phase, PortForwardServicePhase.stopped);

      onStartHook = (params) async {
        expect(params.containsKey('overrideChain'), isFalse);
        expect(await waitCallback(102, 'SHA256:mutated'), isFalse);
        phase = 'failed';
        throw const DaemonException(
          'ssh_host_key_changed',
          '主机指纹已变化，请确认服务器身份后再连接',
        );
      };
      await expectLater(
        controller.startService('h1'),
        throwsA(isA<HostKeyChangedException>()),
      );
      expect(syncedSecrets, ['h1']);
      expect(controller.runtimeOf('h1').hostKeyFailure, isNotNull);

      // clearHostKeyAndRetry clears matching known host and reconnects cleanly.
      onStartHook = (_) async {
        expect(await waitCallback(103, 'SHA256:new-valid'), isTrue);
        phase = 'ready';
      };
      await controller.clearHostKeyAndRetry(
        'h1',
        reviewHostKey: (_, review) async => !review.hasChanged,
      );
      expect(
        (await knownHosts.find('10.0.0.10', 22))?.fingerprint,
        'SHA256:new-valid',
      );
      expect(controller.runtimeOf('h1').phase, PortForwardServicePhase.ready);

      // onClose preserves daemon; new controller shutdownForExit stops all.
      final stopAllBeforeClose = daemon.requests
          .where((r) => r.method == 'forward.stop_all')
          .length;
      controller.onClose();
      await Future<void>.delayed(Duration.zero);
      expect(
        daemon.requests.where((r) => r.method == 'forward.stop_all').length,
        stopAllBeforeClose,
      );

      final controller2 = GlobalPortForwardController(
        engine: Get.find<SshEngine>(),
        settingsRepository: settingsRepo,
        hosts: hosts,
        knownHosts: knownHosts,
        daemon: daemon,
      )..onInit();
      await controller2.ready;
      expect(controller2.runtimeOf('h1').phase, PortForwardServicePhase.ready);
      await controller2.shutdownForExit();
      expect(
        daemon.requests.where((r) => r.method == 'forward.stop_all').length,
        stopAllBeforeClose + 1,
      );
      await daemon.dispose();
    });
  });

  group('X11ForwardingController daemon adapter', () {
    test('syncs IDs, probes via daemon, starts tunnel with override & review, guards removal, and keeps daemon alive on onClose', () async {
      Get.reset();
      final settingsRepo = InMemorySettingsRepository()..x11ServiceIds = ['h1'];
      final knownHosts = _MemoryKnownHosts();
      InMemoryBinding(
        settingsRepository: settingsRepo,
        knownHosts: knownHosts,
      ).dependencies();

      final hosts = Get.find<HostController>();
      final sessions = Get.find<SessionController>();
      const host = Host(
        id: 'h1',
        name: 'Linux GUI',
        hostname: '10.0.0.88',
        port: 22,
        username: 'dev',
      );
      await hosts.save(host);

      var active = false;
      var statusStr = 'unavailable';
      String? display;
      Future<void> Function(Map<String, dynamic>)? onStartHook;

      Map<String, dynamic> snapshot() => {
        'serviceIds': ['h1'],
        'tunnels': {
          if (active || statusStr == 'noDisplay')
            'h1': {
              'hostId': 'h1',
              'status': statusStr,
              'display': display,
              'error': null,
              'hostKeyFailure': null,
              'active': active,
            },
        },
      };

      final daemon = InMemoryDaemonClient(
        onRequest: (method, params) async {
          switch (method) {
            case 'x11.sync_config':
            case 'x11.status':
              return snapshot();
            case 'x11.probe':
              return {'status': 'ready'};
            case 'x11.start':
              await onStartHook?.call(params);
              return snapshot();
            case 'x11.stop':
            case 'x11.stop_all':
              active = false;
              statusStr = 'unavailable';
              display = null;
              return snapshot();
          }
          return const {'ok': true};
        },
      );
      await daemon.ensureStarted();
      await daemon.connect();

      final controller = X11ForwardingController(
        hosts: hosts,
        sessions: sessions,
        settingsRepository: settingsRepo,
        engine: Get.find<SshEngine>(),
        daemon: daemon,
        knownHosts: knownHosts,
        onReviewHostKey: (_, review) async => !review.hasChanged,
      )..onInit();
      await controller.ready;

      expect(daemon.requests.any((r) => r.method == 'x11.sync_config'), isTrue);

      await controller.checkDisplay();
      expect(controller.displayStatus.value, X11Status.ready);
      expect(daemon.requests.any((r) => r.method == 'x11.probe'), isTrue);

      onStartHook = (params) async {
        final chain = params['overrideChain'] as Map<String, dynamic>;
        final target = chain['target'] as Map<String, dynamic>;
        final auth = target['auth'] as Map<String, dynamic>;
        expect(auth['type'], 'privateKey');
        await daemon.sendCallback(201, 'ui.x11_host_key_review', {
          'hostId': 'h1',
          'endpointHostId': 'h1',
          'hostname': '10.0.0.88',
          'port': 22,
          'keyType': 'ssh-ed25519',
          'fingerprint': 'SHA256:x11-key',
        });
        for (var i = 0; i < 60; i++) {
          final reply = daemon.callbackReplies
              .where((r) => r.id == 201)
              .firstOrNull;
          if (reply != null) {
            expect(reply.result?['approved'], isTrue);
            break;
          }
          await Future<void>.delayed(Duration.zero);
        }
        active = true;
        statusStr = 'ready';
        display = 'localhost:11.0';
      };

      await controller.start(
        'h1',
        (_) async => (
          host: host,
          credentials: const SshCredentials.privateKey(
            '---KEY---',
            passphrase: 'sec',
          ),
          gateway: null,
        ),
        checkDisplayFirst: true,
      );
      expect(controller.isDaemonActive('h1'), isTrue);
      expect(controller.daemonRuntimes['h1']?.display, 'localhost:11.0');
      expect(
        (await knownHosts.find('10.0.0.88', 22))?.fingerprint,
        'SHA256:x11-key',
      );
      expect(() => controller.checkServiceRemoval('h1'), throwsStateError);

      // Remote event updates interruption cleanly.
      daemon.emitEvent('x11.state', {
        'tunnels': {
          'h1': {
            'hostId': 'h1',
            'status': 'interrupted',
            'display': 'localhost:11.0',
            'active': true,
          },
        },
      });
      await Future<void>.delayed(Duration.zero);
      expect(controller.daemonRuntimes['h1']?.status, X11Status.interrupted);

      // onClose keeps daemon X11 running; shutdownForExit stops all.
      final stopCountBeforeClose = daemon.requests
          .where((r) => r.method == 'x11.stop_all')
          .length;
      controller.onClose();
      await Future<void>.delayed(Duration.zero);
      expect(
        daemon.requests.where((r) => r.method == 'x11.stop_all').length,
        stopCountBeforeClose,
      );

      active = true;
      statusStr = 'ready';
      final controller2 = X11ForwardingController(
        hosts: hosts,
        sessions: sessions,
        settingsRepository: settingsRepo,
        engine: Get.find<SshEngine>(),
        daemon: daemon,
      )..onInit();
      await controller2.ready;
      await controller2.shutdownForExit();
      expect(
        daemon.requests.where((r) => r.method == 'x11.stop_all').length,
        stopCountBeforeClose + 1,
      );
      await daemon.dispose();
    });
  });
}
