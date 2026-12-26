import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/application/ai/agent_controller.dart';
import 'package:pagashell/application/ai/ai_settings_controller.dart';
import 'package:pagashell/application/gateways/gateway_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/identities/identity_controller.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/domain/ai/ai_model.dart';
import 'package:pagashell/domain/entities/folder.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/rdp/rdp_engine.dart';
import 'package:pagashell/domain/repositories/known_host_repository.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/server_status.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/infrastructure/db/in_memory_folder_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_tree_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_identity_repository.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';

import '../support/agent_ssh_fixture.dart';
import '../support/fake_ai_connect.dart';
import '../support/fixture_terminal.dart';
import '../support/in_memory_agent_conversation_repository.dart';
import '../support/in_memory_ai_settings_repository.dart';

class _KnownHosts implements KnownHostRepository {
  final entries = <(String, int, ServerIdentityProtocol), SshHostKey>{};

  void trust(SshHostKey key) {
    entries[(key.hostname, key.port, key.protocol)] = key;
  }

  @override
  Future<List<SshHostKey>> listAll() async => entries.values.toList();

  @override
  Future<SshHostKey?> find(
    String hostname,
    int port, {
    ServerIdentityProtocol protocol = ServerIdentityProtocol.ssh,
  }) async => entries[(hostname, port, protocol)];

  @override
  Future<bool> trustIfAbsent(SshHostKey key) async {
    final k = (key.hostname, key.port, key.protocol);
    if (entries.containsKey(k)) return false;
    entries[k] = key;
    return true;
  }

  @override
  Future<bool> removeIfMatches(SshHostKey key) async {
    final k = (key.hostname, key.port, key.protocol);
    final existing = entries[k];
    if (existing == null || !existing.matches(key)) return false;
    entries.remove(k);
    return true;
  }
}

class _SshSession extends AgentSshFixture
    implements TerminalScreenSource, ServerStatusSource {
  final _frames = StreamController<TerminalFrame>.broadcast();

  @override
  String fingerprint(String text) =>
      sha256.convert(utf8.encode(text)).toString();

  @override
  Stream<TerminalFrame> startTerminalShell({
    required int cols,
    required int rows,
    int scrollback = 10000,
  }) => _frames.stream;

  @override
  Future<void> acknowledgeTerminalFrame(int frameId) async {}

  @override
  Future<void> resizeTerminal(int cols, int rows) async {}

  @override
  void write(String data) {}

  @override
  Future<ServerStatusSample> readServerStatus({
    ServerStatusSample? previous,
  }) async => const ServerStatusSample(
    system: 'Linux',
    systemRelease: 'Ubuntu 24.04',
    architecture: 'x86_64',
    uptimeSeconds: 3600,
    memoryTotal: 8 * 1024 * 1024 * 1024,
    memoryAvailable: 4 * 1024 * 1024 * 1024,
    filesystems: [],
    network: {},
    disks: {},
  );

  @override
  Future<void> close() async {
    await super.close();
    await _frames.close();
  }
}

class _DesktopSession extends Fake implements RdpEngineSession {
  @override
  Future<void> close() async {}
}

class _RdpEngine implements RdpEngine {
  int connectCalls = 0;

  @override
  Future<RdpEngineSession> connectDesktop(
    Host host,
    SshCredentials credentials, {
    required HostKeyVerifier verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
    bool? audioPlaybackOverride,
  }) async {
    connectCalls++;
    return _DesktopSession();
  }
}

class _SshEngine implements SshEngine {
  _SshEngine(this.hostKeys);

  final Map<String, SshHostKey> hostKeys;
  int connectCalls = 0;

  @override
  Future<SshEngineSession> connect(
    Host host,
    SshCredentials credentials, {
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
  }) async {
    connectCalls++;
    final key = hostKeys[host.id];
    if (key != null && verifyHostKey != null) {
      final ok = await verifyHostKey(key);
      if (!ok) throw const SshEngineException('主机指纹未通过验证');
    }
    return _SshSession();
  }
}

Map<String, dynamic> _toolResult(Map<String, dynamic> requestBody, String id) {
  final messages = (requestBody['messages'] as List)
      .cast<Map<Object?, Object?>>();
  final message = messages.firstWhere((m) => m['tool_call_id'] == id);
  return jsonDecode(message['content']! as String) as Map<String, dynamic>;
}

void main() {
  const sshHost = Host(
    id: 'ssh-1',
    name: 'prod-web',
    hostname: '10.0.0.10',
    username: 'ops',
    note: 'SECRET-NOTE-DO-NOT-LEAK',
    tags: ['web'],
  );
  const dupA = Host(
    id: 'dup-a',
    name: 'shared-name',
    hostname: '10.0.0.11',
    username: 'root',
  );
  const dupB = Host(
    id: 'dup-b',
    name: 'shared-name',
    hostname: '10.0.0.12',
    username: 'root',
    folderId: 'sub',
  );
  const untrustedHost = Host(
    id: 'ssh-new',
    name: 'new-box',
    hostname: '10.0.0.20',
    username: 'root',
  );
  const changedHost = Host(
    id: 'ssh-changed',
    name: 'changed-box',
    hostname: '10.0.0.30',
    username: 'root',
  );
  const noCredsHost = Host(
    id: 'ssh-nocreds',
    name: 'no-creds',
    hostname: '10.0.0.40',
    username: 'root',
  );
  const rdpHost = Host(
    id: 'rdp-1',
    name: 'win-desktop',
    hostname: '10.0.0.50',
    port: 3389,
    username: 'admin',
    serviceType: ServiceType.rdp,
  );
  const telnetHost = Host(
    id: 'telnet-1',
    name: 'switch-telnet',
    hostname: '10.0.0.60',
    port: 23,
    username: '',
    serviceType: ServiceType.telnet,
  );

  Future<
    ({
      AgentController agent,
      SessionController sessions,
      HostController hosts,
      _SshEngine sshEngine,
      _RdpEngine rdpEngine,
    })
  >
  setup(FakeAiConnect connect) async {
    final store = InMemorySecretStore();
    final knownHosts = _KnownHosts();
    knownHosts.trust(
      const SshHostKey(
        hostname: '10.0.0.10',
        port: 22,
        keyType: 'ssh-ed25519',
        fingerprint: 'SHA256:prod-fp',
      ),
    );
    knownHosts.trust(
      const SshHostKey(
        hostname: '10.0.0.30',
        port: 22,
        keyType: 'ssh-ed25519',
        fingerprint: 'SHA256:old-fp',
      ),
    );
    knownHosts.trust(
      const SshHostKey(
        hostname: '10.0.0.50',
        port: 3389,
        protocol: ServerIdentityProtocol.rdp,
        keyType: 'x509',
        fingerprint: 'SHA256:rdp-fp',
      ),
    );
    final sshEngine = _SshEngine({
      'ssh-1': const SshHostKey(
        hostname: '10.0.0.10',
        port: 22,
        keyType: 'ssh-ed25519',
        fingerprint: 'SHA256:prod-fp',
      ),
      'ssh-new': const SshHostKey(
        hostname: '10.0.0.20',
        port: 22,
        keyType: 'ssh-ed25519',
        fingerprint: 'SHA256:new-fp',
      ),
      'ssh-changed': const SshHostKey(
        hostname: '10.0.0.30',
        port: 22,
        keyType: 'ssh-ed25519',
        fingerprint: 'SHA256:tampered-fp',
      ),
    });
    final rdpEngine = _RdpEngine();
    final sessions = SessionController(
      engine: sshEngine,
      rdpEngine: rdpEngine,
      knownHosts: knownHosts,
    );
    final hostRepo = InMemoryHostRepository();
    final folderRepo = InMemoryFolderRepository();
    await folderRepo.upsert(const Folder(id: 'sub', name: 'sub'));
    final treeRepo = InMemoryHostTreeRepository(
      folders: folderRepo,
      hosts: hostRepo,
    );
    final gwRepo = InMemoryHostRepository();
    final gwTree = InMemoryHostTreeRepository(
      folders: InMemoryFolderRepository(),
      hosts: gwRepo,
    );
    final idRepo = InMemoryIdentityRepository(
      services: hostRepo,
      gateways: gwRepo,
    );
    final hosts = HostController(
      repository: hostRepo,
      secretStore: store,
      treeRepository: treeRepo,
      sessions: sessions,
    );
    final gateways = GatewayController(
      repository: gwRepo,
      secretStore: store,
      treeRepository: gwTree,
      services: hostRepo,
      sessions: sessions,
    );
    final identities = IdentityController(
      repository: idRepo,
      secretStore: store,
    );
    for (final h in [
      sshHost,
      dupA,
      dupB,
      untrustedHost,
      changedHost,
      noCredsHost,
      rdpHost,
      telnetHost,
    ]) {
      await hosts.save(h);
    }
    await hosts.savePassword('ssh-1', 'prod-secret-pw');
    await hosts.savePassword('ssh-new', 'new-secret-pw');
    await hosts.savePassword('ssh-changed', 'changed-secret-pw');
    await hosts.savePassword('rdp-1', 'rdp-secret-pw');

    final settings = AiSettingsController(
      repository: InMemoryAiSettingsRepository(),
      secretStore: store,
    );
    await settings.saveApi(
      format: AiApiFormat.openai,
      baseUrl: 'https://api.test/v1',
      defaultModel: 'test-model',
      apiKey: 'test-key',
    );
    final agent = AgentController(
      connect: connect,
      settings: settings,
      secretStore: store,
      sessions: sessions,
      hosts: hosts,
      gateways: gateways,
      identities: identities,
      knownHosts: knownHosts,
      conversations: InMemoryAgentConversationRepository(),
    )..onInit();
    addTearDown(() async {
      agent.onClose();
      await sessions.closeAll();
      sessions.onClose();
      settings.onClose();
      connect.dispose();
    });
    return (
      agent: agent,
      sessions: sessions,
      hosts: hosts,
      sshEngine: sshEngine,
      rdpEngine: rdpEngine,
    );
  }

  test('Agent list_hosts 返回全部协议且不泄漏敏感信息，open_service 自动挂载并可在同轮继续检查', () async {
    var step = 0;
    String? openedSessionId;
    final connect = FakeAiConnect((request) {
      step++;
      if (step == 1) {
        return openAiReply(
          '',
          calls: [
            {
              'id': 'list-1',
              'type': 'function',
              'function': {'name': 'list_hosts', 'arguments': '{}'},
            },
          ],
        );
      }
      if (step == 2) {
        final listed = _toolResult(request.body, 'list-1');
        expect(jsonEncode(listed), isNot(contains('SECRET-NOTE-DO-NOT-LEAK')));
        expect(jsonEncode(listed), isNot(contains('prod-secret-pw')));
        expect(jsonEncode(listed), isNot(contains('prod-fp')));
        final hosts = (listed['hosts'] as List).cast<Map<Object?, Object?>>();
        expect(hosts.map((h) => h['protocol']).toSet(), {
          'ssh',
          'rdp',
          'telnet',
        });
        return openAiReply(
          '',
          calls: [
            {
              'id': 'open-1',
              'type': 'function',
              'function': {
                'name': 'open_service',
                'arguments': jsonEncode({'name': 'prod-web'}),
              },
            },
          ],
        );
      }
      if (step == 3) {
        final opened = _toolResult(request.body, 'open-1');
        expect(opened['opened'], isTrue);
        expect(opened['ready'], isTrue);
        expect(opened['attachedToTurn'], isTrue);
        expect(opened['reused'], isFalse);
        openedSessionId = opened['session_id'] as String;
        final system =
            ((request.body['messages'] as List).first
                as Map<Object?, Object?>)['content'];
        expect(system, contains(openedSessionId!));
        return openAiReply(
          '',
          calls: [
            {
              'id': 'status-1',
              'type': 'function',
              'function': {
                'name': 'get_server_status',
                'arguments': jsonEncode({'session_id': openedSessionId}),
              },
            },
          ],
        );
      }
      final status = _toolResult(request.body, 'status-1');
      expect(status['session_id'], openedSessionId);
      expect(status['system'], contains('Ubuntu 24.04'));
      return openAiReply('已打开并读取状态。');
    });
    final app = await setup(connect);
    await app.agent.send('帮我打开 prod-web 并查看状态');
    expect(app.sshEngine.connectCalls, 1);
    expect(app.sessions.sessions, hasLength(1));
    expect(app.agent.entries.last.text, '已打开并读取状态。');
  });

  test('open_service 复用已有会话、支持 SFTP/RDP、挂起未信任指纹并拒绝变更指纹与重名/缺凭据', () async {
    var step = 0;
    final connect = FakeAiConnect((request) {
      step++;
      if (step == 1) {
        return openAiReply(
          '',
          calls: [
            {
              'id': 'open-ssh-1',
              'type': 'function',
              'function': {
                'name': 'open_service',
                'arguments': jsonEncode({'host_id': 'ssh-1'}),
              },
            },
            {
              'id': 'open-ssh-reuse',
              'type': 'function',
              'function': {
                'name': 'open_service',
                'arguments': jsonEncode({'host_id': 'ssh-1'}),
              },
            },
            {
              'id': 'open-sftp',
              'type': 'function',
              'function': {
                'name': 'open_service',
                'arguments': jsonEncode({
                  'host_id': 'ssh-1',
                  'kind': 'fileTransfer',
                }),
              },
            },
            {
              'id': 'open-rdp',
              'type': 'function',
              'function': {
                'name': 'open_service',
                'arguments': jsonEncode({'host_id': 'rdp-1'}),
              },
            },
            {
              'id': 'open-untrusted',
              'type': 'function',
              'function': {
                'name': 'open_service',
                'arguments': jsonEncode({'host_id': 'ssh-new'}),
              },
            },
            {
              'id': 'open-changed',
              'type': 'function',
              'function': {
                'name': 'open_service',
                'arguments': jsonEncode({'host_id': 'ssh-changed'}),
              },
            },
            {
              'id': 'open-dup',
              'type': 'function',
              'function': {
                'name': 'open_service',
                'arguments': jsonEncode({'name': 'shared-name'}),
              },
            },
            {
              'id': 'open-nocreds',
              'type': 'function',
              'function': {
                'name': 'open_service',
                'arguments': jsonEncode({'host_id': 'ssh-nocreds'}),
              },
            },
          ],
        );
      }
      expect(_toolResult(request.body, 'open-ssh-1')['reused'], isFalse);
      expect(_toolResult(request.body, 'open-ssh-reuse')['reused'], isTrue);
      expect(_toolResult(request.body, 'open-sftp')['kind'], 'fileTransfer');
      expect(_toolResult(request.body, 'open-rdp')['kind'], 'remoteDesktop');
      final untrusted = _toolResult(request.body, 'open-untrusted');
      expect(untrusted['opened'], isTrue);
      expect(untrusted['ready'], isFalse);
      expect(untrusted['phase'], 'hostKeyPending');
      final changed = _toolResult(request.body, 'open-changed');
      expect(changed['opened'], isFalse);
      expect(changed['code'], 'host_key_verification_failed');
      final dup = _toolResult(request.body, 'open-dup');
      expect(dup['opened'], isFalse);
      expect(dup['error'], contains('dup-a'));
      expect(dup['error'], contains('dup-b'));
      expect(_toolResult(request.body, 'open-nocreds')['opened'], isFalse);
      return openAiReply('全部结果已处理。');
    });
    final app = await setup(connect);
    await app.agent.send('打开多个服务');
    expect(app.sshEngine.connectCalls, 4);
    expect(app.rdpEngine.connectCalls, 1);
    expect(
      app.sessions.sessions.any(
        (s) => s.host.id == 'ssh-new' && s.phase == SessionPhase.hostKeyPending,
      ),
      isTrue,
    );
    expect(
      app.sessions.sessions.any((s) => s.host.id == 'ssh-changed'),
      isFalse,
    );
  });
}
