import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/ai/ai_settings_controller.dart';
import 'package:pagashell/application/ai/remote_code_tools.dart';
import 'package:pagashell/application/call_statistics.dart';
import 'package:pagashell/application/daemon/daemon_secret_sync.dart';
import 'package:pagashell/application/gateways/gateway_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/identities/identity_controller.dart';
import 'package:pagashell/application/mcp/mcp_server_controller.dart';
import 'package:pagashell/application/projects/code_projects_controller.dart';
import 'package:pagashell/application/projects/project_client.dart';
import 'package:pagashell/application/projects/project_connector.dart';
import 'package:pagashell/application/projects/project_tools.dart';
import 'package:pagashell/application/rdp/desktop_tools.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/domain/daemon/daemon_client.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/identity.dart';
import 'package:pagashell/domain/mcp/mcp_models.dart';
import 'package:pagashell/domain/mcp/mcp_server_transport.dart';
import 'package:pagashell/domain/projects/code_project.dart';
import 'package:pagashell/domain/repositories/known_host_repository.dart';
import 'package:pagashell/domain/ssh/agent_ops.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/vault/secret_store.dart';
import 'package:pagashell/infrastructure/db/in_memory_folder_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_tree_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_identity_repository.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';

import '../support/agent_ssh_fixture.dart';
import '../support/code_project_fixture.dart';
import '../support/desktop_fixture.dart';
import '../support/fake_rdp_engine.dart';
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
      bool remoteCodeEnabled = false,
      FakeRdpEngine? rdpEngine,
    }) async {
      Get.reset();
      secretStore = InMemorySecretStore();
      knownHosts = _MemoryKnownHosts();
      InMemoryBinding(
        rdpEngine: rdpEngine,
        knownHosts: knownHosts,
        secretStore: secretStore,
      ).dependencies();
      aiRepo = InMemoryAiSettingsRepository();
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

    for (final decision in [
      'accept',
      'cancel',
      'expired',
      'disconnected',
      'disabled',
    ]) {
      test('MCP 打开已保存 RDP，证书例外绑定原请求 $decision', () async {
        const host = Host(
          id: 'win',
          name: 'win',
          hostname: 'desktop.invalid',
          username: 'ops',
          port: 3389,
          serviceType: ServiceType.rdp,
        );
        final rdp = FakeRdpEngine(
          identity: const SshHostKey(
            hostname: 'desktop.invalid',
            port: 3389,
            keyType: 'X.509 SHA-256',
            fingerprint: 'SHA256:test-only',
            protocol: ServerIdentityProtocol.rdp,
            certificateError: 'expired',
          ),
        );
        await setUpDeps(rdpEngine: rdp);
        await hosts.save(host);
        await hosts.savePassword(host.id, 'test-secret');
        var active = true;
        final daemon = InMemoryDaemonClient(
          onRequest: (method, params) async => method == 'mcp.desktop_active'
              ? {'active': active && params['callbackId'] == 63}
              : {'ok': true},
        );
        await daemon.connect();
        addTearDown(daemon.dispose);
        final tools = Get.find<DesktopTools>();
        if (decision == 'disabled') tools.enabled.value = false;
        final controller = McpServerController(
          aiSettings: aiSettings,
          sessions: sessions,
          hosts: hosts,
          gateways: gateways,
          identities: identities,
          daemon: daemon,
          desktop: tools,
          knownHosts: knownHosts,
        )..onInit();
        addTearDown(controller.onClose);
        await controller.ready;
        await daemon.sendCallback(63, 'ui.mcp_ops_call', {
          'tool': 'open_service',
          'desktopOpen': true,
          'arguments': {'name': 'win', 'kind': 'remoteDesktop', 'trust': true},
        });
        await Future<void>.delayed(Duration.zero);
        final pending = sessions.sessions.single;
        expect(pending.phase, SessionPhase.hostKeyPending);
        expect(sessions.desktopOpening(pending.id)!.mcp, isTrue);
        expect(rdp.authentications, 0);
        expect(daemon.callbackReplies, isEmpty);
        expect(
          daemon.requests.where((r) => r.params['certificatePending'] == true),
          hasLength(1),
        );
        expect(daemon.requests.toString(), isNot(contains('SHA256:test-only')));
        daemon.emitEvent('mcp.desktop_open_cancelled', {'callbackId': 62});
        await Future<void>.delayed(Duration.zero);
        expect(sessions.desktopOpening(pending.id)!.current, isTrue);
        if (decision == 'cancel' || decision == 'disabled') {
          daemon.emitEvent('mcp.desktop_open_cancelled', {'callbackId': 63});
        } else if (decision == 'disconnected') {
          await daemon.disconnect();
          daemon.emitEvent('daemon.disconnected');
        } else if (decision == 'expired') {
          active = false;
        }
        await Future<void>.delayed(Duration.zero);
        sessions.confirmHostKey(
          pending.id,
          trust: true,
          expected: pending.hostKeyReview,
        );
        await Future<void>.delayed(Duration.zero);
        expect(rdp.authentications, decision == 'accept' ? 1 : 0);
        expect(await knownHosts.listAll(), isEmpty);
        expect(sessions.desktopOpening(pending.id), isNull);
        if (decision == 'disconnected') {
          expect(daemon.callbackReplies, isEmpty);
        } else {
          final result = daemon.callbackReplies.single.result!;
          expect(result['isError'], decision != 'accept');
          expect(result.toString(), isNot(contains('test-secret')));
          expect(result.toString(), isNot(contains('test-only')));
          if (decision == 'accept') {
            expect(result['text'], contains('"supportsDesktop":true'));
            expect(result['text'], contains(pending.id));
          }
        }
        if (decision != 'accept') expect(sessions.sessions, isEmpty);
        await sessions.closeAll();
      });
    }

    test('desktop MCP private callback binds consent to one transport and honors revocation', () async {
      await setUpDeps();
      final daemon = InMemoryDaemonClient(
        onRequest: (method, args) async => method == 'mcp.desktop_active'
            ? {
                'active': !{17, 25}.contains(args['callbackId']),
              }
            : {'ok': true},
      );
      addTearDown(daemon.dispose);
      await daemon.connect();
      final reader = FakeDesktopText();
      final tools = DesktopTools(true.obs, sessions, textRecognizer: reader)
        ..onInit();
      addTearDown(tools.onClose);
      final desktop = DesktopFixture(sessions, tools, vnc: true);
      final controller = McpServerController(
        aiSettings: aiSettings,
        sessions: sessions,
        hosts: hosts,
        gateways: gateways,
        identities: identities,
        daemon: daemon,
        desktop: tools,
      )..onInit();
      addTearDown(controller.onClose);
      await controller.ready;
      await controller.setAccessMode(McpAccessMode.readOnly);
      Future<void> send(
        int id,
        DesktopTool tool, {
        int? client = 7,
        Map<String, dynamic> values = const {},
      }) async {
        await daemon.sendCallback(id, 'ui.mcp_ops_call', {
          'tool': tool.id,
          'desktopClientId': ?client,
          'arguments': desktop.args(tool, values),
        });
        await Future<void>.delayed(Duration.zero);
      }

      Future<Map<String, dynamic>> result(int id) async {
        for (var i = 0; i < 50; i++) {
          final reply = daemon.callbackReplies
              .where((r) => r.id == id)
              .firstOrNull;
          if (reply != null) return reply.result!;
          await Future<void>.delayed(Duration.zero);
        }
        fail('missing callback response');
      }

      await send(
        10,
        DesktopTool.screenshot,
        client: null,
        values: {'desktopClientId': 7},
      );
      expect((await result(10))['auditStatus'], 'denied');
      expect(desktop.view.active, isFalse);
      await send(11, DesktopTool.screenshot);
      final prompt = await desktop.prompt();
      expect(prompt.canControl, isFalse);
      expect(prompt.caller, (mcp: true, identity: 7));
      desktop.view.decide(prompt, DesktopGrant.observe);
      final shot = await result(11);
      expect(shot['imagePng'], DesktopFixture.image);
      expect(shot['text'], isNot(contains(DesktopFixture.image)));
      expect((shot['structuredContent'] as Map)['untrusted_ocr'], [
        'UNIT1234-XY',
      ]);
      expect(shot['text'], contains('UNIT1234-XY'));
      expect(reader.calls, [false]);
      desktop.token = (shot['structuredContent'] as Map)['frame_id'] as String;
      await send(12, DesktopTool.type, values: {'text': 'check'});
      expect((await result(12))['auditStatus'], 'denied');
      await controller.setAccessMode(McpAccessMode.fullAccess);
      expect(desktop.view.active, isFalse);
      await send(13, DesktopTool.screenshot);
      desktop.view.decide(await desktop.prompt(), DesktopGrant.control);
      desktop.token =
          ((await result(13))['structuredContent'] as Map)['frame_id']
              as String;
      await send(14, DesktopTool.type, client: 8, values: {'text': 'other'});
      expect((await result(14))['auditStatus'], 'denied');
      daemon.emitEvent('mcp.desktop_revoked', {'clientId': 8});
      daemon.emitEvent('mcp.desktop_revoked', {
        'clientId': 7,
        'sessionId': 'other',
      });
      await Future<void>.delayed(Duration.zero);
      expect(desktop.view.active, isTrue);
      final writing = Completer<void>();
      desktop.pendingInput = writing.future;
      await send(21, DesktopTool.type, values: {'text': 'cancelled'});
      void cancel(int id) => daemon.emitEvent('mcp.desktop_revoked', {
        'clientId': 7,
        'sessionId': desktop.session.id,
        'callbackId': id,
      });
      cancel(21);
      await Future<void>.delayed(Duration.zero);
      writing.complete();
      expect((await result(21))['auditStatus'], 'denied');
      expect(desktop.sent, isEmpty);
      expect(desktop.view.continuous, isTrue);
      expect(desktop.view.blocksLocalInput, isTrue);
      await send(22, DesktopTool.type, values: {'text': 'stale frame'});
      expect((await result(22))['auditStatus'], 'denied');
      await send(25, DesktopTool.screenshot);
      expect((await result(25))['auditStatus'], 'denied');
      expect((await result(25)).toString(), isNot(contains('UNIT1234-XY')));
      expect(desktop.view.continuous, isTrue);
      await send(23, DesktopTool.screenshot);
      desktop.token =
          ((await result(23))['structuredContent'] as Map)['frame_id']
              as String;
      cancel(21); // Late cancellation must not invalidate the new screenshot.
      await Future<void>.delayed(Duration.zero);
      await send(15, DesktopTool.type, values: {'text': 'check'});
      final input = await result(15);
      expect(input['isError'], isFalse);
      expect(input.containsKey('imagePng'), isFalse);
      expect(input.toString(), isNot(contains('UNIT1234-XY')));
      expect(desktop.sent.single.text, 'check');
      daemon.emitEvent('mcp.desktop_revoked', {'clientId': 7});
      await Future<void>.delayed(Duration.zero);
      expect(desktop.view.active, isFalse);
      await send(16, DesktopTool.screenshot);
      await desktop.prompt();
      daemon.emitEvent('daemon.disconnected', {});
      expect((await result(16))['auditStatus'], 'denied');
      expect(desktop.view.active, isFalse);
      await send(17, DesktopTool.screenshot);
      desktop.view.decide(await desktop.prompt(), DesktopGrant.control);
      expect((await result(17))['auditStatus'], 'denied');
      expect(desktop.captures, hasLength(3));
      expect(desktop.view.active, isFalse);
      expect(controller.auditLogs, isEmpty);
    });

    test('syncs permissions and handles events and callbacks without double auditing', () async {
      await setUpDeps(remoteCodeEnabled: true);
      final daemon = InMemoryDaemonClient(
        onRequest: (method, params) async {
          switch (method) {
            case 'mcp.status':
              return {
                'accessMode': 'readOnly',
                'remoteCodeEnabled': true,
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
        remoteCode: remoteCode,
        knownHosts: knownHosts,
        daemon: daemon,
      )..onInit();
      await controller.ready;

      expect(controller.auditLogs, hasLength(1));
      expect(controller.auditLogs.single.toolName, 'list_hosts');
      expect(daemon.requests.map((r) => r.method), ['mcp.status']);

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

      controller.clearAuditLogs();
      expect(controller.auditLogs, isEmpty);
      expect(daemon.requests.last.method, 'mcp.clear_audit');

      daemon.emitEvent('mcp.audit', {
        'timestampMs': 1700000001000,
        'toolName': 'get_server_status',
        'target': 'prod',
        'status': 'success',
        'durationMs': 12,
        'summary': 'ok',
      });
      await Future<void>.delayed(Duration.zero);
      expect(controller.auditLogs, hasLength(1));
      expect(controller.auditLogs.single.toolName, 'get_server_status');
      expect(aiSettings.state.value.mcp.toJson(), {'accessMode': 'fullAccess'});

      // Callback ui.mcp_ops_call runs locally without double-recording audits.
      await daemon.sendCallback(10, 'ui.mcp_ops_call', {
        'tool': 'list_sessions',
        'arguments': <String, dynamic>{},
      });
      await Future<void>.delayed(Duration.zero);
      final opsReply = daemon.callbackReplies.singleWhere((r) => r.id == 10);
      expect(opsReply.errorCode, isNull);
      expect(opsReply.result?['isError'], isFalse);
      expect(opsReply.result?['auditStatus'], 'success');
      expect(controller.auditLogs, hasLength(1));

      // DaemonSyncService owns this callback even when MCP is in full access.
      await daemon.sendCallback(11, 'ui.resolve_host_secrets', {
        'hostId': 'h-1',
      });
      await Future<void>.delayed(Duration.zero);
      expect(daemon.callbackReplies.where((r) => r.id == 11), isEmpty);
      final requestCount = daemon.requests.length;
      controller.onClose();
      await Future<void>.delayed(Duration.zero);
      expect(daemon.requests, hasLength(requestCount));
      await daemon.dispose();
    });

    test('旧版回调始终走后台 SSH，切换 Agent 设置不丢失 MCP 输出', () async {
      await setUpDeps();
      final events = <String>[];
      const host = Host(id: 'h-sync', name: 'sync-node', hostname: '10.0.0.88');
      await hosts.save(host);
      final shell = AgentSshFixture()
        ..onExec = (exec) {
          exec.emit(
            const SshExecEvent(
              SshExecEventKind.stdout,
              data: 'background-result',
            ),
          );
          exec.finish(code: 0);
        };
      sessions.sessions.add(
        Session(
          id: 's-ready',
          host: host,
          phase: SessionPhase.ready,
          engineSession: shell,
        ),
      );
      final daemon = InMemoryDaemonClient();
      addTearDown(daemon.dispose);
      await daemon.connect();
      final controller = McpServerController(
        aiSettings: aiSettings,
        sessions: sessions,
        hosts: hosts,
        gateways: gateways,
        identities: identities,
        knownHosts: knownHosts,
        daemon: daemon,
        syncUiSessions: () async {
          events.add('synced');
          expect(daemon.callbackReplies, isEmpty);
        },
      )..onInit();
      addTearDown(controller.onClose);
      await controller.ready;

      await daemon.sendCallback(42, 'ui.mcp_ops_call', {
        'tool': 'open_service',
        'arguments': {'host_id': 'h-sync'},
      });
      await Future<void>.delayed(Duration.zero);
      expect(events, ['synced']);
      final reply = daemon.callbackReplies.singleWhere((r) => r.id == 42);
      expect(reply.result?['isError'], isFalse);
      expect(reply.result?['text'], contains('s-ready'));
      expect(reply.result?['text'], contains('"sshExecution":"background"'));

      await daemon.sendCallback(43, 'ui.mcp_ops_call', {
        'tool': 'exec_ssh_command',
        'arguments': {'session_id': 's-ready', 'command': 'uptime'},
        'useSshTerminal': true,
      });
      await Future<void>.delayed(Duration.zero);
      final exec = daemon.callbackReplies.singleWhere((r) => r.id == 43);
      expect(exec.result?['isError'], isFalse);
      expect(shell.execs.single.command, 'uptime');
      await aiSettings.setUseSshTerminal(false);
      await daemon.sendCallback(44, 'ui.mcp_ops_call', {
        'tool': 'read_terminal_output',
        'arguments': {'session_id': 's-ready'},
        'useSshTerminal': true,
      });
      await Future<void>.delayed(Duration.zero);
      final read = daemon.callbackReplies.singleWhere((r) => r.id == 44);
      expect(read.result?['text'], contains('background-result'));
      expect(sessions.sessions.single.id, 's-ready');
      expect(events, ['synced']);
    });

    test('交互终端转发保留只读拒绝和执行错误，统计只计本地服务回传的一条审计', () async {
      await setUpDeps(remoteCodeEnabled: true);
      final daemon = InMemoryDaemonClient();
      addTearDown(daemon.dispose);
      await daemon.connect();
      final controller = McpServerController(
        aiSettings: aiSettings,
        sessions: sessions,
        hosts: hosts,
        gateways: gateways,
        identities: identities,
        remoteCode: remoteCode,
        daemon: daemon,
      )..onInit();
      addTearDown(controller.onClose);
      await controller.ready;
      final shell = AgentSshFixture();
      sessions.sessions.add(
        Session(
          id: 'tab',
          host: const Host(id: 'h', name: 'test', hostname: 'test.invalid'),
          phase: SessionPhase.ready,
          engineSession: shell,
        ),
      );
      final calls = CallStatistics(controller);
      for (final (id, tool, args, status) in [
        (
          1,
          'exec_ssh_command',
          {'command': 'systemctl restart mysql'},
          'denied',
        ),
        (2, 'read_remote_code', {'path': '/repo/.env'}, 'denied'),
        (3, 'read_remote_file', {'path': '/repo/missing.txt'}, 'error'),
      ]) {
        await daemon.sendCallback(id, 'ui.mcp_ops_call', {
          'tool': tool,
          'arguments': {'session_id': 'tab', ...args},
        });
        await Future<void>.delayed(Duration.zero);
        final reply = daemon.callbackReplies.singleWhere((r) => r.id == id);
        expect(reply.result?['isError'], isTrue);
        expect(reply.result?['auditStatus'], status);
        expect(calls.mcp, hasLength(id - 1));
        daemon.emitEvent('mcp.audit', {
          'toolName': tool,
          'status': reply.result!['auditStatus'],
        });
        await Future<void>.delayed(Duration.zero);
      }
      expect(shell.execs, isEmpty);
      expect(calls.mcp.map((sample) => sample.outcome), [
        CallOutcome.failed,
        CallOutcome.denied,
        CallOutcome.denied,
      ]);
      expect(CallSummary(calls.mcp).failed, 1);
    });

    test(
      'on-demand sync resolves only the host identity and its Page gateway',
      () async {
        await setUpDeps();
        final daemon = InMemoryDaemonClient();
        addTearDown(daemon.dispose);
        await daemon.ensureStarted();
        await daemon.connect();
        final sync = DaemonSecretSync(
          daemon: daemon,
          hostRepository: hostRepo,
          gatewayRepository: gatewayRepo,
          identityRepository: identityRepo,
          secretStore: secretStore,
        );
        addTearDown(sync.dispose);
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

        await sync.syncHostSecrets('h-1');
        final syncReq = daemon.requests.lastWhere(
          (r) => r.method == 'sync.secrets',
        );
        final entries = syncReq.params['entries'] as Map<String, dynamic>;
        expect(entries, {
          'sec-id-1': encodedKey,
          hostPasswordSecretRef('gw-page'): 'page-secret-tok',
        });
      },
    );

    test(
      'setAccessMode handles rejection and rolls back on persistence failure',
      () async {
        await setUpDeps();
        var failAccessMode = false;
        final daemon = InMemoryDaemonClient(
          onRequest: (method, params) async {
            if (method == 'mcp.set_access_mode' && failAccessMode) {
              throw const DaemonException('invalid_mode', 'mode rejected');
            }
            return {'accessMode': params['accessMode'] ?? 'readOnly'};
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
        expect(controller.config.accessMode, McpAccessMode.readOnly);
        expect(controller.busy.value, isFalse);
        controller.onClose();

        await daemon.dispose();
      },
    );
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
      final syncedHosts = <String>[];
      late InMemoryDaemonClient daemon;
      Future<void> Function()? onConnectHook;
      Map<String, dynamic> daemonSnapshot() => {
        'enabled': enabled.value,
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

      final disconnectsBeforeClose = daemon.requests
          .where((r) => r.method == 'projects.disconnect')
          .length;
      controller.onClose();
      await Future<void>.delayed(Duration.zero);
      expect(
        daemon.requests.where((r) => r.method == 'projects.disconnect').length,
        disconnectsBeforeClose,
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
        daemon: daemon,
        knownHosts: knownHosts,
      )..onInit();
      await controller2.ready;
      expect(controller2.clients[project.id]?.connected, isTrue);

      await controller2.stopForExit();
      expect(
        daemon.requests.where((r) => r.method == 'projects.disconnect').length,
        disconnectsBeforeClose + 1,
      );
      expect(controller2.clients, isEmpty);
      await daemon.dispose();
    });
  });
}
