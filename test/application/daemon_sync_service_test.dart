import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/ai/ai_settings_controller.dart';
import 'package:pagashell/application/daemon/daemon_sync_service.dart';
import 'package:pagashell/application/daemon/host_secret_callback.dart';
import 'package:pagashell/application/forward/global_port_forward_controller.dart';
import 'package:pagashell/application/gateways/gateway_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/identities/identity_controller.dart';
import 'package:pagashell/application/mcp/mcp_server_controller.dart';
import 'package:pagashell/application/projects/code_projects_controller.dart';
import 'package:pagashell/application/proxy/global_dynamic_proxy_controller.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/application/tray/system_tray_controller.dart';
import 'package:pagashell/domain/daemon/daemon_client.dart';
import 'package:pagashell/domain/entities/forward_port.dart';
import 'package:pagashell/domain/entities/global_dynamic_proxy_config.dart';
import 'package:pagashell/domain/entities/global_port_forward_config.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/mcp/mcp_models.dart';
import 'package:pagashell/domain/projects/code_project.dart';
import 'package:pagashell/domain/rdp/desktop_tool.dart';
import 'package:pagashell/domain/repositories/known_host_repository.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/tray/system_tray.dart';
import 'package:pagashell/domain/vault/secret_store.dart';
import 'package:pagashell/infrastructure/daemon/daemon_system_tray.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';

import '../support/desktop_fixture.dart';
import '../support/fake_rdp_engine.dart';
import '../support/fake_system_tray.dart';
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

class _ThrowingDisconnectDaemonClient extends InMemoryDaemonClient {
  _ThrowingDisconnectDaemonClient({this.hang = false});

  final bool hang;
  int disconnectCalls = 0;

  @override
  Future<void> disconnect() async {
    disconnectCalls++;
    connected = false;
    if (hang) {
      await Completer<void>().future;
    }
    throw StateError('disconnect boom');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(Get.reset);

  group('DaemonSyncService & DaemonSystemTray', () {
    test('syncs service and gateway secrets and MCP permissions and stays connected when hidden', () async {
      Get.reset();
      final secretStore = InMemorySecretStore();
      final knownHosts = _MemoryKnownHosts();
      await knownHosts.trustIfAbsent(
        const SshHostKey(
          hostname: 'srv.example.com',
          port: 22,
          keyType: 'ssh-ed25519',
          fingerprint: 'SHA256:trusted',
        ),
      );

      final settingsRepo = InMemorySettingsRepository(
        languageCode: 'en_US',
        minimizeToTrayOnClose: false,
        globalPortForwardConfig: const GlobalPortForwardConfig(
          services: [
            GlobalPortForwardServiceEntry(
              hostId: 'h-fwd',
              ports: [ForwardPort.local(localPort: 15432, targetPort: 5432)],
            ),
          ],
        ),
        globalDynamicProxyConfig: const GlobalDynamicProxyConfig(
          gateways: [GlobalProxyGatewayEntry(gatewayId: 'gw-child')],
        ),
      )..x11ServiceIds = ['h-x11'];

      final syncedSecrets = <String, Object?>{};
      Map<String, dynamic>? lastSnapshot;
      List<dynamic>? lastUiSessions;
      final methods = <String>[];
      var failNextSnapshot = false;

      final daemon = InMemoryDaemonClient(
        onRequest: (method, params) async {
          methods.add(method);
          switch (method) {
            case 'sync.secrets':
              final entries = params['entries'] as Map<String, dynamic>;
              syncedSecrets.addAll(entries);
              return {'count': syncedSecrets.length};
            case 'sync.snapshot':
              if (failNextSnapshot) {
                failNextSnapshot = false;
                throw const DaemonException('unavailable', 'temporary');
              }
              lastSnapshot = params;
              return const {'ok': true};
            case 'sync.ui_sessions':
              if (!methods.contains('ui.attach')) return const {'ok': false};
              lastUiSessions = params['sessions'] as List<dynamic>;
              return const {'ok': true};
            case 'proxy.status':
            case 'proxy.sync_config':
            case 'proxy.tun_inspect':
              return const {
                'phase': 'stopped',
                'systemProxyPhase': 'off',
                'tunPhase': 'off',
                'tunInstallation': 'installed',
              };
            case 'forward.sync_config':
              return const {'runtimes': <String, Object?>{}};
            case 'x11.sync_config':
              return const {
                'serviceIds': ['h-x11'],
                'tunnels': <String, Object?>{},
              };
            case 'mcp.status':
              return const {'accessMode': 'readOnly', 'auditLogs': <Object>[]};
            case 'projects.sync':
              return const {'enabled': true, 'runtimes': <String, Object?>{}};
          }
          return const {'ok': true};
        },
      );
      await daemon.ensureStarted();
      await daemon.connect();

      InMemoryBinding(
        settingsRepository: settingsRepo,
        knownHosts: knownHosts,
        secretStore: secretStore,
        daemon: daemon,
      ).dependencies();

      final hosts = Get.find<HostController>();
      final gateways = Get.find<GatewayController>();
      final identities = Get.find<IdentityController>();
      final settings = Get.find<SettingsController>();
      final sessions = Get.find<SessionController>();
      final projects = Get.find<CodeProjectsController>();
      final mcp = Get.find<McpServerController>();
      final proxy = Get.find<GlobalDynamicProxyController>();
      final forward = Get.find<GlobalPortForwardController>();
      final tray = Get.find<SystemTrayController>();
      final sync = Get.find<DaemonSyncService>();
      final systemTray = Get.find<SystemTray>();
      expect(systemTray, isA<DaemonSystemTray>());

      final identity = await identities.saveWithPassword(
        name: 'Ops Ident',
        username: 'ops',
        password: 'ident-secret-pw',
      );
      const rootGw = Host(
        id: 'gw-root',
        name: 'Root GW',
        hostname: 'root-gw.example.com',
        port: 22,
        username: 'jump',
      );
      const childGw = Host(
        id: 'gw-child',
        name: 'Child GW',
        hostname: 'child-gw.example.com',
        port: 22,
        username: 'gw2',
        gatewayId: 'gw-root',
      );
      await gateways.save(rootGw);
      await secretStore.put(hostPasswordSecretRef('gw-root'), 'root-gw-pw');
      await gateways.save(childGw);
      await secretStore.put(hostPasswordSecretRef('gw-child'), 'child-gw-pw');

      const fwdHost = Host(
        id: 'h-fwd',
        name: 'Forward Target',
        hostname: 'srv.example.com',
        port: 22,
        username: 'ops',
        identityId: null,
      );
      final fwdWithIdent = fwdHost.copyWith(identityId: identity.id);
      const x11Host = Host(
        id: 'h-x11',
        name: 'X11 Target',
        hostname: 'x11.example.com',
        port: 22,
        username: 'gui',
      );
      await hosts.save(fwdWithIdent);
      await hosts.save(x11Host);
      await secretStore.put(hostPasswordSecretRef('h-x11'), 'x11-host-pw');

      await mcp.setAccessMode(McpAccessMode.fullAccess);

      final projectId = CodeProject.randomId();
      await projects.save(
        CodeProject(
          id: projectId,
          name: 'Backend',
          hostId: 'h-fwd',
          address: fwdWithIdent.address,
          selector: '/srv/app',
          access: ProjectAccess.view,
        ),
      );
      expect(projectId, hasLength(22));

      // Let initial startup ready + debounced updates flush, then call markUiReady().
      await sync.ready;
      await proxy.ready;
      await forward.ready;
      // The daemon only accepts session deltas after ui.attach.
      sessions.sessions.add(
        Session(
          id: 'opened-during-startup',
          host: fwdWithIdent,
          kind: SessionKind.localTerminal,
          phase: SessionPhase.ready,
        ),
      );
      await sync.syncUiSessionsNow();
      expect(lastUiSessions, isNull);
      await sync.markUiReady();

      final attachIdx = methods.lastIndexOf('ui.attach');
      final snapshotIdx = methods.indexOf('sync.snapshot');
      expect(snapshotIdx, greaterThanOrEqualTo(0));
      expect(attachIdx, greaterThan(snapshotIdx));
      expect(methods.lastIndexOf('sync.ui_sessions'), greaterThan(attachIdx));
      expect(
        (lastUiSessions!.single as Map<String, dynamic>)['id'],
        'opened-during-startup',
      );
      sessions.sessions.clear();

      await sync.syncSnapshotNow();
      expect(lastSnapshot, isNotNull);
      final settingsJson = lastSnapshot!['settings'] as Map<String, dynamic>;
      expect(settingsJson['languageCode'], 'en_US');
      expect(settingsJson['minimizeToTrayOnClose'], isFalse);
      final initialConfig = {
        'accessMode': 'fullAccess',
        'useSshTerminal': false,
        'desktopTools': [
          for (final tool in DesktopTool.values) tool.mcp.toJson(),
        ],
      };
      expect(settingsJson['mcpConfig'], initialConfig);
      final beforeAgentToggle = lastSnapshot;
      await Get.find<AiSettingsController>().setUseSshTerminal(false);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      expect(lastSnapshot, same(beforeAgentToggle));
      expect((lastSnapshot!['settings'] as Map)['mcpConfig'], initialConfig);
      sessions.sessions.add(desktopSession(FakeRdpSession()));
      await sync.syncUiSessionsNow();
      expect(lastUiSessions!.single, containsPair('supportsDesktop', true));
      failNextSnapshot = true;
      await settings.setExperimentalDesktopControl(false);
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect((lastSnapshot!['settings'] as Map)['mcpConfig'], {
        ...initialConfig,
        'desktopTools': isEmpty,
      });
      expect(
        (lastSnapshot!['uiSessions'] as List).single,
        isNot(contains('supportsDesktop')),
      );
      sessions.sessions.clear();
      expect(settingsJson['x11ServiceIds'], ['h-x11']);
      expect(lastSnapshot!['hosts'] as List<dynamic>, hasLength(2));
      expect(lastSnapshot!['gateways'] as List<dynamic>, hasLength(2));
      expect(lastSnapshot!['identities'] as List<dynamic>, hasLength(1));
      expect(lastSnapshot!['knownHosts'] as List<dynamic>, hasLength(1));

      // Only the configured service and gateway credentials are synced.
      expect(syncedSecrets[identity.secretRef!], 'ident-secret-pw');
      expect(syncedSecrets[hostPasswordSecretRef('gw-root')], 'root-gw-pw');
      expect(syncedSecrets[hostPasswordSecretRef('gw-child')], 'child-gw-pw');
      expect(syncedSecrets[hostPasswordSecretRef('h-x11')], 'x11-host-pw');
      expect(syncedSecrets.keys.any((k) => k.contains('mcp')), isFalse);

      // DaemonSystemTray updates background visibility & dispatches ui.command / ui.focus.
      var shownCount = 0;
      var openedQuickConnect = 0;
      tray.onShowWindow = () async => shownCount++;
      tray.onOpenQuickConnect = () async => openedQuickConnect++;

      daemon.emitEvent('ui.focus');
      daemon.emitEvent('ui.command', {
        'action': SystemTrayController.actionQuickConnect,
      });
      await Future<void>.delayed(Duration.zero);
      expect(shownCount, 1);
      expect(openedQuickConnect, 1);

      await systemTray.setBackgroundMode(true);
      await systemTray.setBackgroundMode(true); // deduplicated
      final visibleCalls = daemon.requests
          .where((r) => r.method == 'ui.set_visible')
          .toList();
      expect(visibleCalls, hasLength(1));
      expect(visibleCalls.single.params['visible'], isFalse);

      // Tray minimizeToTray toggle syncs back cleanly.
      daemon.emitEvent('settings.minimize_to_tray_changed', {
        'minimizeToTrayOnClose': true,
      });
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(settings.minimizeToTrayOnClose.value, isTrue);

      // UI session changes sync to daemon.
      sessions.sessions.add(
        Session(
          id: 'local-1',
          host: fwdWithIdent,
          kind: SessionKind.localTerminal,
          phase: SessionPhase.ready,
        ),
      );
      await sync.syncUiSessionsNow();
      expect(lastUiSessions, hasLength(1));
      expect(
        (lastUiSessions!.first as Map<String, dynamic>)['isLocalShell'],
        isTrue,
      );

      expect(daemon.connected, isTrue);
      expect(
        daemon.requests
            .singleWhere((r) => r.method == 'ui.attach')
            .params['trayUpdates'],
        isTrue,
      );
      await sync.shutdownDaemonForExit();
      expect(daemon.requests.any((r) => r.method == 'daemon.shutdown'), isTrue);
      expect(daemon.connected, isFalse);

      await daemon.dispose();
    });

    test(
      'host secret callbacks validate IDs and redact storage errors',
      () async {
        final daemon = InMemoryDaemonClient();
        addTearDown(daemon.dispose);
        final hosts = <String>[];
        for (final (id, hostId) in [(1, '  '), (2, 'host')]) {
          await replyHostSecrets(
            daemon,
            DaemonCallback(
              id: id,
              method: 'ui.resolve_host_secrets',
              params: {'hostId': hostId},
            ),
            (id) async {
              hosts.add(id);
              throw StateError('sensitive-vault-detail');
            },
          );
        }
        expect(hosts, ['host']);
        expect(daemon.callbackReplies.map((r) => r.errorCode), [
          'invalid_params',
          'resolve_secrets_failed',
        ]);
        expect(
          daemon.callbackReplies.map((r) => r.result),
          everyElement(isNull),
        );
        expect(
          daemon.callbackReplies.last.errorMessage,
          isNot(contains('sensitive-vault-detail')),
        );
      },
    );

    test('InMemoryBinding centralizes ui.resolve_host_secrets once in DaemonSyncService', () async {
      Get.reset();
      final daemon = InMemoryDaemonClient(
        onRequest: (method, params) async => switch (method) {
          'mcp.status' => {'accessMode': 'readOnly', 'auditLogs': <Object>[]},
          'forward.state' => {'tunnels': <String, dynamic>{}},
          'proxy.state' => {'running': false, 'phase': 'idle'},
          'x11.state' => {'tunnels': <String, dynamic>{}},
          'projects.state' => {'projects': <Object?>[]},
          _ => const {'ok': true},
        },
      );
      await daemon.ensureStarted();
      await daemon.connect();

      InMemoryBinding(
        settingsRepository: InMemorySettingsRepository(),
        daemon: daemon,
      ).dependencies();
      final sync = Get.find<DaemonSyncService>();
      final hosts = Get.find<HostController>();
      await sync.ready;

      const host = Host(
        id: 'h-central',
        name: 'Central Host',
        hostname: 'central.invalid',
        username: 'ops',
      );
      await hosts.save(host);
      await hosts.savePassword(host.id, 'central-secret');
      await Future<void>.delayed(Duration.zero);

      final requestCountBefore = daemon.requests.length;
      await daemon.sendCallback(99, 'ui.resolve_host_secrets', {
        'hostId': host.id,
      });
      await Future<void>.delayed(Duration.zero);

      final newSyncs = daemon.requests
          .skip(requestCountBefore)
          .where((r) => r.method == 'sync.secrets')
          .toList();
      expect(newSyncs, hasLength(1));
      expect(
        (newSyncs.single.params['entries']
            as Map<String, dynamic>)[hostPasswordSecretRef(host.id)],
        'central-secret',
      );
      final replies = daemon.callbackReplies.where((r) => r.id == 99).toList();
      expect(replies, hasLength(1));
      expect(replies.single.result, {'ok': true});
      await daemon.dispose();
    });

    test('tray is usable before the initial workspace sync finishes', () async {
      final daemon = InMemoryDaemonClient(
        onRequest: (method, _) async => {
          'tooltip': 'PagaShell',
          'items': [
            {'id': 'window.show', 'label': '打开'},
            {'id': 'app.quit', 'label': '退出'},
          ],
        },
      );
      await daemon.connect();
      final native = FakeSystemTray();
      final tray = DaemonSystemTray(daemon, native);
      final actions = <String>[];
      tray.setEventHandler(onMenuItemSelected: actions.add);
      await tray.initialize();
      await Future<void>.delayed(Duration.zero);
      expect(native.latestState?.items.last.id, 'app.quit');
      native.emitMenuItemSelected('app.quit');
      expect(actions, ['app.quit']);
      expect(daemon.requests.single.method, 'tray.menu_state');
      await tray.dispose();
      await daemon.dispose();
    });

    test(
      'an early hide survives attach and late menu replies are ignored',
      () async {
        final menu = Completer<Map<String, dynamic>>();
        final daemon = InMemoryDaemonClient(
          onRequest: (method, _) async {
            if (method == 'tray.menu_state') return menu.future;
            return const {};
          },
        );
        await daemon.connect();
        final native = FakeSystemTray();
        final tray = DaemonSystemTray(daemon, native);
        await tray.initialize();
        await tray.setBackgroundMode(true);
        daemon.emitEvent('tray.state', {
          'tooltip': 'Live',
          'items': <Object>[],
        });
        await Future<void>.delayed(Duration.zero);
        menu.complete({'tooltip': 'Old', 'items': <Object>[]});
        await Future<void>.delayed(Duration.zero);
        expect(native.latestState?.tooltip, 'Live');
        expect(
          daemon.requests
              .where((r) => r.method == 'ui.set_visible')
              .map((r) => r.params['visible']),
          [false, false],
        );
        await tray.dispose();
        await daemon.dispose();
      },
    );

    test('DaemonSystemTray buffers early commands until handler is wired and initialize runs', () async {
      final daemon = InMemoryDaemonClient();
      await daemon.ensureStarted();
      await daemon.connect();

      final native = FakeSystemTray();
      final tray = DaemonSystemTray(daemon, native);
      await tray.initialize();
      expect(native.initialized, isTrue);

      daemon.emitEvent('tray.state', {
        'tooltip': 'PagaShell',
        'hasActiveServices': true,
        'items': [
          {
            'kind': 'submenu',
            'label': '映射',
            'children': [
              {
                'kind': 'checkbox',
                'id': 'forward.global.service:h1',
                'checked': true,
              },
            ],
          },
          {'kind': 'separator', 'enabled': false},
          {'kind': 'normal', 'id': 'app.quit', 'label': '退出'},
        ],
      });
      daemon.emitEvent('ui.focus');
      daemon.emitEvent('ui.command', {'action': 'action.settings'});
      await Future<void>.delayed(Duration.zero);

      final received = <String>[];
      tray.setEventHandler(onMenuItemSelected: received.add);
      expect(received, ['window.show', 'action.settings']);
      final state = native.latestState!;
      expect(state.hasActiveServices, isTrue);
      expect(state.items.first.kind, SystemTrayMenuItemKind.submenu);
      expect(state.items.first.children.single.checked, isTrue);
      expect(state.items[1].enabled, isFalse);
      await tray.setBackgroundMode(true);
      expect(native.backgroundModes, [true]);
      native.emitMenuItemSelected('app.quit');
      expect(received.last, 'app.quit');
      expect(daemon.requests.any((r) => r.method == 'tray.action'), isFalse);

      await tray.dispose();
      expect(native.disposed, isTrue);
      // Dispose does not close or disconnect DaemonClient.
      expect(daemon.connected, isTrue);
      await daemon.dispose();
    });

    test('shutdown discards queued workspace and session updates', () async {
      final shutdown = Completer<Map<String, dynamic>>();
      final daemon = InMemoryDaemonClient(
        onRequest: (method, _) async {
          if (method == 'daemon.shutdown') return shutdown.future;
          return const {};
        },
      );
      await daemon.connect();
      InMemoryBinding(daemon: daemon).dependencies();
      final sync = Get.find<DaemonSyncService>();
      await sync.ready;
      await sync.markUiReady();
      final snapshot = sync.syncSnapshotNow();
      final exiting = sync.shutdownDaemonForExit();
      await snapshot;
      await sync.syncUiSessionsNow();
      shutdown.complete(const {});
      await exiting;
      final methods = daemon.requests.map((r) => r.method).toList();
      expect(methods, contains('daemon.shutdown'));
      expect(
        methods
            .skip(methods.indexOf('daemon.shutdown') + 1)
            .where((method) => method.startsWith('sync.')),
        isEmpty,
      );
    });

    test(
      'shutdownDaemonForExit tolerates disconnect failures and stalls',
      () async {
        for (final hang in [false, true]) {
          Get.reset();
          final daemon = _ThrowingDisconnectDaemonClient(hang: hang);
          await daemon.ensureStarted();
          await daemon.connect();

          InMemoryBinding(
            settingsRepository: InMemorySettingsRepository(),
            daemon: daemon,
          ).dependencies();

          final sync = Get.find<DaemonSyncService>();
          await sync.ready;

          await sync.shutdownDaemonForExit();
          expect(
            daemon.requests.any((r) => r.method == 'daemon.shutdown'),
            isTrue,
          );
          expect(daemon.disconnectCalls, 1);
        }
      },
    );
  });
}
