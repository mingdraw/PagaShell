import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/ai/ai_settings_controller.dart';
import 'package:pagashell/application/ai/remote_code_tools.dart';
import 'package:pagashell/application/gateways/gateway_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/identities/identity_controller.dart';
import 'package:pagashell/application/mcp/mcp_server_controller.dart';
import 'package:pagashell/application/projects/code_projects_controller.dart';
import 'package:pagashell/application/projects/project_client.dart';
import 'package:pagashell/application/projects/project_connector.dart';
import 'package:pagashell/application/projects/project_tools.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/domain/ai/ai_model.dart';
import 'package:pagashell/domain/daemon/daemon_client.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/identity.dart';
import 'package:pagashell/domain/mcp/mcp_models.dart';
import 'package:pagashell/domain/mcp/mcp_server_transport.dart';
import 'package:pagashell/domain/projects/code_project.dart';
import 'package:pagashell/domain/repositories/known_host_repository.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/vault/secret_store.dart';
import 'package:pagashell/infrastructure/db/in_memory_folder_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_tree_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_identity_repository.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';

import '../support/code_project_fixture.dart';
import '../support/in_memory_ai_settings_repository.dart';
import '../support/in_memory_binding.dart';
import '../support/in_memory_daemon_client.dart';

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
    final mapKey = (key.hostname, key.port, key.protocol);
    if (_entries.containsKey(mapKey)) return false;
    _entries[mapKey] = key;
    return true;
  }

  @override
  Future<bool> removeIfMatches(SshHostKey key) async {
    final mapKey = (key.hostname, key.port, key.protocol);
    final existing = _entries[mapKey];
    if (existing == null || !existing.matches(key)) return false;
    _entries.remove(mapKey);
    return true;
  }
}

class _ThrowingMcpFactory implements McpServerFactory {
  @override
  Future<void> changePort(int port, Future<void> Function() save) =>
      throw StateError('local factory must not be used in daemon mode');

  @override
  Future<McpServerHandle> start({
    required int port,
    required String token,
    required McpServerDelegate delegate,
  }) => throw StateError('local factory must not be used in daemon mode');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(Get.reset);

  group('McpServerController daemon adapter', () {
    late InMemorySecretStore secretStore;
    late InMemoryAiSettingsRepository aiRepo;
    late AiSettingsController aiSettings;
    late InMemoryHostRepository hostRepo;
    late InMemoryHostRepository gatewayRepo;
    late InMemoryIdentityRepository identityRepo;
    late HostController hosts;
    late GatewayController gateways;
    late IdentityController identities;
    late SessionController sessions;
    late RemoteCodeTools remoteCode;
    late _MemoryKnownHosts knownHosts;

    Future<void> setUpDeps({
      AiSettings initial = const AiSettings(),
      bool remoteCodeEnabled = false,
    }) async {
      Get.reset();
      secretStore = InMemorySecretStore();
      knownHosts = _MemoryKnownHosts();
      InMemoryBinding(
        knownHosts: knownHosts,
        secretStore: secretStore,
      ).dependencies();
      aiRepo = InMemoryAiSettingsRepository()..value = initial;
      aiSettings = AiSettingsController(
        repository: aiRepo,
        secretStore: secretStore,
      )..onInit();
      hostRepo = InMemoryHostRepository();
      gatewayRepo = InMemoryHostRepository();
      identityRepo = InMemoryIdentityRepository(
        services: hostRepo,
        gateways: gatewayRepo,
      );
      sessions = Get.find<SessionController>();
      hosts = HostController(
        repository: hostRepo,
        secretStore: secretStore,
        treeRepository: InMemoryHostTreeRepository(
          folders: InMemoryFolderRepository(),
          hosts: hostRepo,
        ),
        sessions: sessions,
      )..onInit();
      gateways = GatewayController(
        repository: gatewayRepo,
        secretStore: secretStore,
        treeRepository: InMemoryHostTreeRepository(
          folders: InMemoryFolderRepository(),
          hosts: gatewayRepo,
        ),
        services: hostRepo,
        sessions: sessions,
      )..onInit();
      identities = IdentityController(
        repository: identityRepo,
        secretStore: secretStore,
      )..onInit();
      remoteCode = RemoteCodeTools(remoteCodeEnabled.obs, sessions)..onInit();
    }

    test('hydrates running state, syncs mutations and rollback, and handles events/callbacks without double auditing', () async {
      await setUpDeps(
        initial: const AiSettings(
          mcp: McpServerConfig(
            enabled: true,
            port: 48888,
            accessMode: McpAccessMode.readOnly,
            tokenSecretRef: 'mcp-token-saved',
          ),
        ),
        remoteCodeEnabled: true,
      );
      await secretStore.put('mcp-token-saved', 'saved-bearer-token');

      var activeDaemonPort = 48888;
      final daemon = InMemoryDaemonClient(
        onRequest: (method, params) async {
          switch (method) {
            case 'mcp.status':
              return {
                'running': true,
                'port': activeDaemonPort,
                'accessMode': 'readOnly',
                'remoteCodeEnabled': true,
                'activeClients': 2,
                'statusError': null,
                'auditLogs': [
                  {
                    'timestampMs': 1700000000000,
                    'toolName': 'list_hosts',
                    'target': null,
                    'status': 'success',
                    'durationMs': 4,
                    'summary': '1 SSH host(s)',
                  },
                ],
              };
            case 'mcp.change_port':
              activeDaemonPort = (params['port'] as num).toInt();
              return {
                'running': true,
                'port': activeDaemonPort,
                'activeClients': 2,
                'statusError': null,
              };
            case 'mcp.start':
              activeDaemonPort = (params['port'] as num).toInt();
              return {
                'running': true,
                'port': activeDaemonPort,
                'activeClients': 0,
                'statusError': null,
              };
            case 'mcp.stop':
              return {
                'running': false,
                'port': activeDaemonPort,
                'activeClients': 0,
                'statusError': null,
              };
            case 'mcp.set_access_mode':
            case 'mcp.update_token':
            case 'mcp.set_remote_code_enabled':
            case 'mcp.clear_audit':
            case 'sync.secrets':
              return {'ok': true};
          }
          return {'ok': true};
        },
      );
      await daemon.ensureStarted();
      await daemon.connect();

      final controller = McpServerController(
        aiSettings: aiSettings,
        sessions: sessions,
        hosts: hosts,
        gateways: gateways,
        identities: identities,
        serverFactory: _ThrowingMcpFactory(),
        remoteCode: remoteCode,
        knownHosts: knownHosts,
        daemon: daemon,
      )..onInit();
      await controller.ready;

      expect(controller.running.value, isTrue);
      expect(controller.boundPort.value, 48888);
      expect(controller.activeClients.value, 2);
      expect(controller.token.value, 'saved-bearer-token');
      expect(controller.auditLogs, hasLength(1));
      expect(controller.auditLogs.single.toolName, 'list_hosts');
      expect(
        daemon.requests.any((r) => r.method == 'mcp.set_remote_code_enabled'),
        isTrue,
      );

      // Failed config save rolls back daemon port.
      aiRepo.failSave = true;
      await expectLater(
        controller.updatePort(49001),
        throwsA(isA<AiSettingsException>()),
      );
      expect(
        daemon.requests
            .where((r) => r.method == 'mcp.change_port')
            .map((r) => r.params['port'])
            .toList(),
        [49001, 48888],
      );
      expect(controller.boundPort.value, 48888);

      // Successful port, accessMode, remoteCode toggle, token rotation, audit clear.
      aiRepo.failSave = false;
      await controller.updatePort(49002);
      expect(controller.boundPort.value, 49002);
      expect(aiSettings.state.value.mcp.port, 49002);

      await controller.setAccessMode(McpAccessMode.fullAccess);
      expect(daemon.requests.last.method, 'mcp.set_access_mode');
      expect(daemon.requests.last.params['accessMode'], 'fullAccess');

      remoteCode.enabled.value = false;
      await Future<void>.delayed(Duration.zero);
      expect(
        daemon.requests.any(
          (r) =>
              r.method == 'mcp.set_remote_code_enabled' &&
              r.params['enabled'] == false,
        ),
        isTrue,
      );

      final rotated = await controller.rotateToken();
      expect(rotated, isNot('saved-bearer-token'));
      expect(controller.token.value, rotated);
      expect(daemon.requests.last.method, 'mcp.update_token');
      expect(daemon.requests.last.params['token'], rotated);

      controller.clearAuditLogs();
      expect(controller.auditLogs, isEmpty);
      expect(daemon.requests.last.method, 'mcp.clear_audit');

      // Incoming daemon events update UI state, audits, and persisted enabled flag.
      daemon.emitEvent('mcp.state', {
        'running': true,
        'port': 49002,
        'activeClients': 3,
        'statusError': null,
      });
      daemon.emitEvent('mcp.audit', {
        'timestampMs': 1700000001000,
        'toolName': 'get_server_status',
        'target': 'prod',
        'status': 'success',
        'durationMs': 12,
        'summary': 'ok',
      });
      daemon.emitEvent('mcp.persisted_enabled', {'enabled': false});
      await Future<void>.delayed(Duration.zero);
      expect(controller.activeClients.value, 3);
      expect(controller.auditLogs, hasLength(1));
      expect(controller.auditLogs.single.toolName, 'get_server_status');
      expect(aiSettings.state.value.mcp.enabled, isFalse);

      // Callback ui.mcp_ops_call runs locally without double-recording audits.
      await daemon.sendCallback(10, 'ui.mcp_ops_call', {
        'tool': 'list_sessions',
        'arguments': <String, dynamic>{},
      });
      await Future<void>.delayed(Duration.zero);
      final opsReply = daemon.callbackReplies.singleWhere((r) => r.id == 10);
      expect(opsReply.errorCode, isNull);
      expect(opsReply.result?['isError'], isFalse);
      expect(controller.auditLogs, hasLength(1));

      // Callback ui.resolve_host_secrets pushes host & gateway secrets to daemon RAM.
      const pageGw = Host(
        id: 'gw-page',
        name: 'Page GW',
        hostname: 'page.invalid',
        username: 'pg',
        gatewayType: GatewayType.page,
        pageClientId: 'cid-1',
      );
      const identity = Identity(
        id: 'id-1',
        name: 'Deploy Key',
        username: 'deploy',
        authType: AuthType.privateKey,
        secretRef: 'sec-id-1',
      );
      final encodedKey = jsonEncode({
        'version': 1,
        'privateKey': '---PRIVATE KEY---',
        'passphrase': 'pass',
      });
      await secretStore.put('sec-id-1', encodedKey);
      await identityRepo.upsert(identity);
      await gateways.save(pageGw);
      await gateways.savePassword(pageGw.id, 'page-secret-tok');
      await hosts.save(
        const Host(
          id: 'h-1',
          name: 'App Server',
          hostname: 'app.invalid',
          username: 'ubuntu',
          identityId: 'id-1',
          gatewayId: 'gw-page',
        ),
      );

      await daemon.sendCallback(11, 'ui.resolve_host_secrets', {
        'hostId': 'h-1',
      });
      await Future<void>.delayed(Duration.zero);
      final syncReq = daemon.requests.lastWhere(
        (r) => r.method == 'sync.secrets',
      );
      final entries = syncReq.params['entries'] as Map<String, dynamic>;
      expect(entries['sec-id-1'], encodedKey);
      expect(entries[hostPasswordSecretRef('gw-page')], 'page-secret-tok');
      final resolveReply = daemon.callbackReplies.singleWhere(
        (r) => r.id == 11,
      );
      expect(resolveReply.result, {'ok': true});

      // onClose() detaches UI without stopping the background daemon.
      final stopCountBeforeClose = daemon.requests
          .where((r) => r.method == 'mcp.stop')
          .length;
      controller.onClose();
      await Future<void>.delayed(Duration.zero);
      expect(
        daemon.requests.where((r) => r.method == 'mcp.stop').length,
        stopCountBeforeClose,
      );
      expect(controller.token.value, isNull);

      // Fresh controller can explicitly stop daemon on full quit via stopForExit().
      final controller2 = McpServerController(
        aiSettings: aiSettings,
        sessions: sessions,
        hosts: hosts,
        gateways: gateways,
        identities: identities,
        serverFactory: _ThrowingMcpFactory(),
        remoteCode: remoteCode,
        daemon: daemon,
        autoStart: false,
      )..onInit();
      await controller2.ready;
      await controller2.stopForExit();
      expect(
        daemon.requests.where((r) => r.method == 'mcp.stop').length,
        stopCountBeforeClose + 1,
      );
      await daemon.dispose();
    });

    test('setAccessMode rolls back on failure and stop failure preserves running state', () async {
      await setUpDeps(
        initial: const AiSettings(
          mcp: McpServerConfig(
            enabled: true,
            port: 48888,
            accessMode: McpAccessMode.readOnly,
            tokenSecretRef: 'mcp-token-saved',
          ),
        ),
      );
      await secretStore.put('mcp-token-saved', 'saved-bearer-token');

      var failAccessMode = false;
      var failStop = false;
      final daemon = InMemoryDaemonClient(
        onRequest: (method, params) async {
          switch (method) {
            case 'mcp.status':
              return {
                'running': true,
                'port': 48888,
                'activeClients': 2,
                'statusError': null,
              };
            case 'mcp.set_access_mode':
              if (failAccessMode) {
                throw const DaemonException('invalid_mode', 'mode rejected');
              }
              return {'running': true, 'port': 48888, 'statusError': null};
            case 'mcp.stop':
              if (failStop) {
                throw const DaemonException('busy', 'stop rejected');
              }
              return {'running': false, 'port': null, 'activeClients': 0};
            default:
              return const {'ok': true};
          }
        },
      );
      await daemon.ensureStarted();
      await daemon.connect();

      final controller = McpServerController(
        aiSettings: aiSettings,
        sessions: sessions,
        hosts: hosts,
        gateways: gateways,
        identities: identities,
        serverFactory: _ThrowingMcpFactory(),
        remoteCode: remoteCode,
        knownHosts: knownHosts,
        daemon: daemon,
      )..onInit();
      await controller.ready;

      failAccessMode = true;
      await expectLater(
        controller.setAccessMode(McpAccessMode.fullAccess),
        throwsA(
          isA<McpServerException>().having(
            (e) => e.message,
            'message',
            'mode rejected',
          ),
        ),
      );
      expect(controller.statusError.value, 'mode rejected');
      expect(aiSettings.state.value.mcp.accessMode, McpAccessMode.readOnly);

      failAccessMode = false;
      aiRepo.failSave = true;
      await expectLater(
        controller.setAccessMode(McpAccessMode.fullAccess),
        throwsA(isA<AiSettingsException>()),
      );
      expect(
        daemon.requests
            .where((r) => r.method == 'mcp.set_access_mode')
            .skip(1)
            .map((r) => r.params['accessMode'])
            .toList(),
        ['fullAccess', 'readOnly'],
      );
      aiRepo.failSave = false;

      failStop = true;
      await expectLater(
        controller.setEnabled(false),
        throwsA(
          isA<McpServerException>().having(
            (e) => e.message,
            'message',
            'stop rejected',
          ),
        ),
      );
      expect(controller.running.value, isTrue);
      expect(controller.boundPort.value, 48888);
      expect(controller.activeClients.value, 2);
      expect(controller.statusError.value, 'stop rejected');
      expect(aiSettings.state.value.mcp.enabled, isTrue);

      await daemon.dispose();
    });
  });

  group('CodeProjectsController daemon adapter', () {
    test('syncs projects, resolves host key & approvals, handles expiry and state events, and keeps daemon alive on onClose', () async {
      Get.reset();
      final secretStore = InMemorySecretStore();
      final knownHosts = _MemoryKnownHosts();
      InMemoryBinding(
        knownHosts: knownHosts,
        secretStore: secretStore,
      ).dependencies();
      final sessions = Get.find<SessionController>();
      final repo = MemoryProjects();
      final enabled = true.obs;
      final mcp = Get.find<McpServerController>();

      final project = CodeProject(
        id: 'proj_0123456789abcdefg',
        name: 'Demo Repo',
        hostId: 'h1',
        address: 'dev@127.0.0.1',
        selector: 'demo-repo',
        access: ProjectAccess.code,
        writable: true,
        run: true,
      );
      await repo.save([project]);

      var daemonConnected = false;
      var daemonServing = false;
      final syncedHosts = <String>[];
      late InMemoryDaemonClient daemon;
      Future<void> Function()? onConnectHook;
      Map<String, dynamic> daemonSnapshot() => {
        'enabled': enabled.value,
        'serving': [if (daemonServing) project.id],
        'clients': [
          if (daemonConnected)
            {
              'projectId': project.id,
              'active': true,
              'connected': true,
              'capabilities': {
                'pending': false,
                'os': 'linux',
                'arch': 'x86_64',
                'version': '0.1.0',
                'remoteId': 'demo-repo',
                'index': 'sqlite',
                'tasks': ['test'],
                'languages': ['rust'],
                'code': true,
                'view': true,
                'writable': true,
                'git': true,
                'run': true,
                'graph': true,
              },
            },
        ],
      };

      daemon = InMemoryDaemonClient(
        onRequest: (method, params) async {
          switch (method) {
            case 'projects.sync':
              return daemonSnapshot();
            case 'projects.connect':
              await onConnectHook?.call();
              return daemonSnapshot();
            case 'projects.disconnect':
              daemonConnected = false;
              daemonServing = false;
              return daemonSnapshot();
            case 'projects.start_mcp':
              daemonServing = true;
              return daemonSnapshot();
            case 'projects.stop_mcp':
              daemonServing = false;
              return daemonSnapshot();
            case 'projects.call':
              if (params['tool'] == 'project_refresh') {
                throw const DaemonException(
                  'connection_lost',
                  'connection_lost',
                );
              }
              return {'ok': true, 'tool': params['tool']};
          }
          return {'ok': true};
        },
      );
      await daemon.ensureStarted();
      await daemon.connect();

      final controller = CodeProjectsController(
        enabled: enabled,
        sessions: sessions,
        connector: SavedProjectConnector(
          engine: Get.find(),
          hosts: Get.find(),
          identities: Get.find(),
          gateways: Get.find(),
          knownHosts: knownHosts,
        ),
        repository: repo,
        secrets: secretStore,
        mcp: mcp,
        daemon: daemon,
        knownHosts: knownHosts,
        syncHostSecrets: (hostId) async => syncedHosts.add(hostId),
      )..onInit();
      await controller.ready;

      expect(daemon.requests.any((r) => r.method == 'projects.sync'), isTrue);

      Future<bool> askHostKeyCallback(int id, String fingerprint) async {
        await daemon.sendCallback(id, 'ssh.host_key_review', {
          'projectId': project.id,
          'hostId': 'h1',
          'hostname': '127.0.0.1',
          'port': 22,
          'keyType': 'ssh-ed25519',
          'fingerprint': fingerprint,
        });
        for (var i = 0; i < 50; i++) {
          final reply = daemon.callbackReplies
              .where((r) => r.id == id)
              .firstOrNull;
          if (reply != null) return reply.result?['approved'] == true;
          await Future<void>.delayed(Duration.zero);
        }
        fail('timed out waiting for callback $id');
      }

      // First connect asks trust via ssh.host_key_review and saves KnownHost.
      onConnectHook = () async {
        final approved = await askHostKeyCallback(20, 'SHA256:first-key');
        expect(approved, isTrue);
        daemonConnected = true;
      };
      await controller.connect(
        project,
        trust: (review) async => !review.hasChanged,
      );

      expect(syncedHosts, ['h1']);
      expect(
        (await knownHosts.find('127.0.0.1', 22))?.fingerprint,
        'SHA256:first-key',
      );
      final client = await controller.forAgent(project);
      expect(client.connected, isTrue);
      expect(client.capabilities.tasks, ['test']);

      // Changed key must be rejected even if user prompt callback returns true.
      await controller.disconnect(project.id);
      onConnectHook = () async {
        final approved = await askHostKeyCallback(21, 'SHA256:mutated-key');
        expect(approved, isFalse);
        throw const DaemonException(
          'ssh_host_key_changed',
          'ssh_host_key_changed',
        );
      };
      await expectLater(
        controller.connect(project, trust: (_) async => true),
        throwsA(
          isA<ProjectException>().having(
            (e) => e.code,
            'code',
            'ssh_host_key_changed',
          ),
        ),
      );
      expect(
        (await knownHosts.find('127.0.0.1', 22))?.fingerprint,
        'SHA256:first-key',
      );

      // Reconnect cleanly for subsequent tests.
      onConnectHook = () async {
        daemonConnected = true;
      };
      await controller.connect(project, trust: (_) async => true);
      final activeClient = await controller.forAgent(project);

      // ProjectClient.call delegates to projects.call & maps DaemonException -> ProjectException.
      final statusRes = await activeClient.call(
        'project_status',
        {},
        caller: ProjectCaller.agent,
      );
      expect(statusRes['ok'], isTrue);
      await expectLater(
        activeClient.call('project_refresh', {}, caller: ProjectCaller.agent),
        throwsA(
          isA<ProjectException>().having(
            (e) => e.code,
            'code',
            'connection_lost',
          ),
        ),
      );

      // project.review approves via onReview, and project.review_expired expires pending review.
      controller.onReview = (review) async => review.tool == ProjectTool.apply;
      await daemon.sendCallback(30, 'project.review', {
        'reviewId': 'rev-1',
        'projectId': project.id,
        'project': project.toJson(),
        'tool': 'project_apply',
        'caller': 'mcp',
        'summary': 'src/main.rs',
        'diff': '--- a\n+++ b\n',
      });
      await Future<void>.delayed(Duration.zero);
      expect(daemon.callbackReplies.singleWhere((r) => r.id == 30).result, {
        'approved': true,
      });

      final reviewGate = Completer<bool>();
      late ProjectReview capturedReview;
      controller.onReview = (review) {
        capturedReview = review;
        return reviewGate.future;
      };
      final rev2Fut = daemon.sendCallback(31, 'project.review', {
        'reviewId': 'rev-2',
        'projectId': project.id,
        'project': project.toJson(),
        'tool': 'project_apply',
        'caller': 'mcp',
        'summary': 'src/lib.rs',
      });
      await Future<void>.delayed(Duration.zero);
      daemon.emitEvent('project.review_expired', {'reviewId': 'rev-2'});
      await Future<void>.delayed(Duration.zero);
      expect(capturedReview.expired, isTrue);
      reviewGate.complete(true);
      await rev2Fut;
      await Future<void>.delayed(Duration.zero);
      expect(daemon.callbackReplies.singleWhere((r) => r.id == 31).result, {
        'approved': false,
      });

      // startMcp / stopMcp / resetToken + projects.state event updates.
      await controller.startMcp(project);
      expect(controller.serving, contains(project.id));
      await controller.resetToken(project);
      expect(controller.serving, isEmpty);
      await controller.startMcp(project);
      expect(controller.serving, contains(project.id));

      // onClose() must leave daemon projects & MCP routes untouched.
      final disconnectsBeforeClose = daemon.requests
          .where((r) => r.method == 'projects.disconnect')
          .length;
      final stopMcpBeforeClose = daemon.requests
          .where((r) => r.method == 'projects.stop_mcp')
          .length;
      controller.onClose();
      await Future<void>.delayed(Duration.zero);
      expect(
        daemon.requests.where((r) => r.method == 'projects.disconnect').length,
        disconnectsBeforeClose,
      );
      expect(
        daemon.requests.where((r) => r.method == 'projects.stop_mcp').length,
        stopMcpBeforeClose,
      );

      // New UI attach hydrates from projects.state and stopForExit() disconnects all.
      final controller2 = CodeProjectsController(
        enabled: enabled,
        sessions: sessions,
        connector: SavedProjectConnector(
          engine: Get.find(),
          hosts: Get.find(),
          identities: Get.find(),
          gateways: Get.find(),
          knownHosts: knownHosts,
        ),
        repository: repo,
        secrets: secretStore,
        mcp: mcp,
        daemon: daemon,
        knownHosts: knownHosts,
      )..onInit();
      await controller2.ready;
      expect(controller2.serving, contains(project.id));
      expect(controller2.clients[project.id]?.connected, isTrue);

      await controller2.stopForExit();
      expect(
        daemon.requests.where((r) => r.method == 'projects.disconnect').length,
        disconnectsBeforeClose + 1,
      );
      expect(controller2.serving, isEmpty);
      await daemon.dispose();
    });
  });
}
