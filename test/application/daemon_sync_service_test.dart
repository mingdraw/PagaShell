import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/ai/ai_settings_controller.dart';
import 'package:pagashell/application/daemon/daemon_sync_service.dart';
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
import 'package:pagashell/domain/entities/forward_port.dart';
import 'package:pagashell/domain/entities/global_dynamic_proxy_config.dart';
import 'package:pagashell/domain/entities/global_port_forward_config.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/projects/code_project.dart';
import 'package:pagashell/domain/repositories/known_host_repository.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/tray/system_tray.dart';
import 'package:pagashell/domain/vault/secret_store.dart';
import 'package:pagashell/infrastructure/daemon/daemon_system_tray.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';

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
    test('syncs snapshot, service/gateway/MCP secrets, orders ui.attach after ready, handles tray events, detaches, and shuts down', () async {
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

      final daemon = InMemoryDaemonClient(
        onRequest: (method, params) async {
          methods.add(method);
          switch (method) {
            case 'sync.secrets':
              final entries = params['entries'] as Map<String, dynamic>;
              syncedSecrets.addAll(entries);
              return {'count': syncedSecrets.length};
            case 'sync.snapshot':
              lastSnapshot = params;
              return const {'ok': true};
            case 'sync.ui_sessions':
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
              return const {
                'running': false,
                'port': 47321,
                'activeClients': 0,
                'accessMode': 'fullAccess',
                'auditLogs': <Object>[],
              };
            case 'mcp.start':
              return const {
                'running': true,
                'port': 47321,
                'activeClients': 0,
                'accessMode': 'fullAccess',
                'auditLogs': <Object>[],
              };
            case 'projects.sync':
              return const {
                'enabled': true,
                'serving': <String>[],
                'runtimes': <String, Object?>{},
              };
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
      final aiSettings = Get.find<AiSettingsController>();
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

      await aiSettings.ready;
      final mcpToken = await aiSettings.ensureMcpToken();
      await aiSettings.saveMcpConfig(enabled: true, port: 47321);
      await mcp.setEnabled(true);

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
      await sync.markUiReady();

      final attachIdx = methods.lastIndexOf('ui.attach');
      final snapshotIdx = methods.indexOf('sync.snapshot');
      expect(snapshotIdx, greaterThanOrEqualTo(0));
      expect(attachIdx, greaterThan(snapshotIdx));

      await sync.syncSnapshotNow();
      expect(lastSnapshot, isNotNull);
      final settingsJson = lastSnapshot!['settings'] as Map<String, dynamic>;
      expect(settingsJson['languageCode'], 'en_US');
      expect(settingsJson['minimizeToTrayOnClose'], isFalse);
      expect(
        (settingsJson['mcpConfig'] as Map<String, dynamic>)['enabled'],
        isTrue,
      );
      expect(settingsJson['x11ServiceIds'], ['h-x11']);
      expect(lastSnapshot!['hosts'] as List<dynamic>, hasLength(2));
      expect(lastSnapshot!['gateways'] as List<dynamic>, hasLength(2));
      expect(lastSnapshot!['identities'] as List<dynamic>, hasLength(1));
      expect(lastSnapshot!['knownHosts'] as List<dynamic>, hasLength(1));

      // All configured secrets + gateway chains + identity secret + MCP token synced.
      expect(syncedSecrets[identity.secretRef!], 'ident-secret-pw');
      expect(syncedSecrets[hostPasswordSecretRef('gw-root')], 'root-gw-pw');
      expect(syncedSecrets[hostPasswordSecretRef('gw-child')], 'child-gw-pw');
      expect(syncedSecrets[hostPasswordSecretRef('h-x11')], 'x11-host-pw');
      expect(syncedSecrets[DaemonSecretSync.mcpTokenSecretKey], mcpToken);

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

      // mcp_copy tray notice routes through SystemTrayController callbacks.
      final okNotices = <String>[];
      final errNotices = <String>[];
      tray.onNoticeSuccess = okNotices.add;
      tray.onNoticeError = errNotices.add;
      daemon.emitEvent('tray.notice', {'kind': 'mcp_copy', 'ok': true});
      daemon.emitEvent('tray.notice', {'kind': 'mcp_copy', 'ok': false});
      await Future<void>.delayed(Duration.zero);
      expect(okNotices, hasLength(1));
      expect(errNotices, hasLength(1));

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

      // detachToTray flushes, requests ui.detach_to_tray, and disconnects.
      expect(await sync.detachToTray(), isTrue);
      expect(
        daemon.requests.any((r) => r.method == 'ui.detach_to_tray'),
        isTrue,
      );
      expect(daemon.connected, isFalse);

      // Reconnect for shutdownDaemonForExit test.
      await daemon.connect();
      await sync.shutdownDaemonForExit();
      expect(daemon.requests.any((r) => r.method == 'daemon.shutdown'), isTrue);
      expect(daemon.connected, isFalse);

      await daemon.dispose();
    });

    test('DaemonSystemTray buffers early commands until handler is wired and initialize runs', () async {
      final daemon = InMemoryDaemonClient();
      await daemon.ensureStarted();
      await daemon.connect();

      final tray = DaemonSystemTray(daemon);
      await tray.initialize();

      daemon.emitEvent('ui.focus');
      daemon.emitEvent('ui.command', {'action': 'action.settings'});
      await Future<void>.delayed(Duration.zero);

      final received = <String>[];
      tray.setEventHandler(onMenuItemSelected: received.add);
      expect(received, ['window.show', 'action.settings']);

      await tray.dispose();
      // Dispose does not close or disconnect DaemonClient.
      expect(daemon.connected, isTrue);
      await daemon.dispose();
    });

    test('detachToTray and shutdownDaemonForExit tolerate disconnect failures and stalls', () async {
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

        expect(await sync.detachToTray(), isTrue);
        expect(
          daemon.requests.any((r) => r.method == 'ui.detach_to_tray'),
          isTrue,
        );
        expect(daemon.disconnectCalls, 1);

        await daemon.connect();
        await sync.shutdownDaemonForExit();
        expect(
          daemon.requests.any((r) => r.method == 'daemon.shutdown'),
          isTrue,
        );
        expect(daemon.disconnectCalls, 2);
      }
    });
  });
}
