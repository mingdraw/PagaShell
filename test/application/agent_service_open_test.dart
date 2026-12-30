import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/ai/agent_controller.dart';
import 'package:pagashell/application/ai/ai_settings_controller.dart';
import 'package:pagashell/application/gateways/gateway_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/hosts/saved_host_connection.dart';
import 'package:pagashell/application/identities/identity_controller.dart';
import 'package:pagashell/application/rdp/desktop_tools.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/domain/ai/ai_model.dart';
import 'package:pagashell/domain/entities/folder.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/repositories/known_host_repository.dart';
import 'package:pagashell/domain/ssh/agent_ops.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/server_status.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/infrastructure/db/in_memory_folder_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_tree_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_identity_repository.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';

import '../support/agent_ssh_fixture.dart';
import '../support/desktop_fixture.dart';
import '../support/fake_ai_connect.dart';
import '../support/fake_rdp_engine.dart';
import '../support/fake_vnc_engine.dart';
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
  final writesToShell = <String>[];
  void Function()? onWrite;
  bool shellStarted = false;
  bool closed = false;

  @override
  String fingerprint(String text) =>
      sha256.convert(utf8.encode(text)).toString();

  @override
  Stream<TerminalFrame> startTerminalShell({
    required int cols,
    required int rows,
    int scrollback = 10000,
  }) {
    shellStarted = true;
    return _frames.stream;
  }

  @override
  Future<void> acknowledgeTerminalFrame(int frameId) async {}

  @override
  Future<void> resizeTerminal(int cols, int rows) async {}

  @override
  void write(String data) {
    writesToShell.add(data);
    onWrite?.call();
  }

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
    closed = true;
    await super.close();
    await _frames.close();
  }
}

class _SshEngine implements SshEngine {
  _SshEngine(this.hostKeys);

  final Map<String, SshHostKey> hostKeys;
  late _SshSession last;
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
    return last = _SshSession();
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
      AiSettingsController settings,
      SessionController sessions,
      HostController hosts,
      GatewayController gateways,
      IdentityController identities,
      _SshEngine sshEngine,
      FakeRdpEngine rdpEngine,
      DesktopTools? desktop,
    })
  >
  setup(FakeAiConnect connect, {bool enableDesktop = false}) async {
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
    final rdpEngine = FakeRdpEngine(
      identity: enableDesktop
          ? const SshHostKey(
              hostname: '10.0.0.50',
              port: 3389,
              protocol: ServerIdentityProtocol.rdp,
              keyType: 'x509',
              fingerprint: 'SHA256:new-fingerprint',
              certificateError: 'unknownIssuer',
            )
          : null,
    );
    final sessions = SessionController(
      engine: sshEngine,
      rdpEngine: rdpEngine,
      vncEngine: FakeVncEngine(),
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
    if (enableDesktop) {
      await hosts.save(
        const Host(
          id: 'vnc-1',
          name: 'vnc-desktop',
          hostname: 'desktop.invalid',
          port: 5900,
          serviceType: ServiceType.vnc,
        ),
      );
      await hosts.savePassword('vnc-1', 'vnc-secret-pw');
    }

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
    final desktop = enableDesktop
        ? (DesktopTools(true.obs, sessions)..onInit())
        : null;
    final agent = AgentController(
      desktop: desktop,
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
      desktop?.onClose();
      await sessions.closeAll();
      sessions.onClose();
      settings.onClose();
      connect.dispose();
    });
    return (
      agent: agent,
      settings: settings,
      sessions: sessions,
      hosts: hosts,
      gateways: gateways,
      identities: identities,
      sshEngine: sshEngine,
      rdpEngine: rdpEngine,
      desktop: desktop,
    );
  }

  Map<String, Object> desktopCall(String name, Map<String, Object> args) => {
    'id': name,
    'type': 'function',
    'function': {'name': name, 'arguments': jsonEncode(args)},
  };

  Future<Session> waitForReview(AgentController agent) async {
    for (var i = 0; i < 500; i++) {
      if (agent.pendingDesktopCertificate.value case final review?) {
        return review;
      }
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    throw StateError('Missing certificate notification: ${agent.error.value}');
  }

  test('按名称打开桌面时只复用当前凭证所对应的域和登录用户', () async {
    final app = await setup(
      FakeAiConnect((_) => fail('unexpected model call')),
    );
    final identity = await app.identities.saveWithPassword(
      name: 'test login',
      username: 'operator',
      serviceType: ServiceType.rdp,
      rdpDomain: 'LAB',
      password: 'fixture',
    );
    app.identities.onInit();
    addTearDown(app.identities.onClose);
    await app.hosts.save(rdpHost.copyWith(identityId: identity.id));
    Future<OpenSavedHostOutcome> open() => openSavedHostSession(
      sessions: app.sessions,
      hosts: app.hosts,
      gateways: app.gateways,
      identities: app.identities,
      name: rdpHost.name,
      kindName: 'remoteDesktop',
      requireTrustedHostKey: false,
    );
    final first = await open();
    expect(first.ok, isTrue);
    expect(app.sessions.rdpLoginDomain(first.session!), 'LAB');
    expect((await open()).session?.id, first.session!.id);
    for (final user in ['operator', 'maintainer']) {
      await app.identities.updateIdentity(
        id: identity.id,
        name: identity.name,
        username: user,
        rdpDomain: 'TEST',
      );
      expect((await app.identities.findSaved(identity.id))?.rdpDomain, 'TEST');
      final next = await open();
      expect(next.reused, isFalse);
      expect(next.session!.loginUsername, user);
      expect(app.sessions.rdpLoginDomain(next.session!), 'TEST');
      expect((await open()).session?.id, next.session!.id);
    }
    expect(app.rdpEngine.authentications, 3);
  });

  for (final vnc in [false, true]) {
    final name = vnc ? 'vnc-desktop' : 'win-desktop';
    final annotated = vnc ? '$name (VNC)' : '$name（RDP）';
    test('桌面名称 $annotated 仅当原名无匹配时按协议和完整名称查找', () async {
      final app = await setup(
        FakeAiConnect((_) => openAiReply('done')),
        enableDesktop: true,
      );
      Future<List<Map<String, Object?>>> lookup(
        String query, {
        bool all = true,
      }) => listSavedHostSummaries(
        hosts: app.hosts,
        sessions: app.sessions,
        query: query,
        includeAll: all,
      );
      final found = await lookup(annotated.toUpperCase());
      expect(found.single['protocol'], vnc ? 'vnc' : 'rdp');
      expect(await lookup(annotated, all: false), isEmpty);
      expect(await lookup(vnc ? '$name（RDP）' : '$name (vnc)'), isEmpty);
      expect(await lookup('desktop (RDP)'), isEmpty);
      await app.hosts.save(
        Host(
          id: 'literal',
          name: annotated,
          hostname: 'literal.invalid',
          username: 'test',
        ),
      );
      expect((await lookup(annotated)).single['host_id'], 'literal');
    });
    test('无需 @ 即可发现、打开 $name，并在同一轮授权看图和操作', () async {
      var step = 0;
      late DesktopTools tools;
      late SessionController sessions;
      late String id;
      final attached = Completer<DesktopFixture>();
      final connect = FakeAiConnect((request) {
        final body = request.body;
        final input = jsonEncode(body);
        expect(input, isNot(contains('secret-pw')));
        expect(input, isNot(contains('SHA256:new-fingerprint')));
        switch (++step) {
          case 1:
            expect(input, contains('remoteDesktop'));
            expect(input, isNot(contains('cannot read')));
            expect(input, contains('after connection'));
            expect(
              jsonEncode(body['tools']),
              isNot(contains('desktop_screenshot')),
            );
            return openAiReply(
              '',
              calls: [
                desktopCall('list_hosts', {'query': annotated}),
              ],
            );
          case 2:
            final matches = _toolResult(body, 'list_hosts')['hosts'] as List;
            final host = matches.single as Map;
            expect(host['supportsDesktop'], true);
            return openAiReply(
              '',
              calls: [
                desktopCall('open_service', {
                  'name': annotated,
                  'kind': 'remoteDesktop',
                }),
              ],
            );
          case 3:
            final opened = _toolResult(body, 'open_service');
            expect(opened['attachedToTurn'], isTrue);
            expect(opened['ready'], isTrue);
            expect(opened['supportsDesktop'], isTrue);
            expect(opened['supportsOps'], isFalse);
            expect(opened['next'], contains('desktop_screenshot'));
            expect(jsonEncode(body['tools']), contains('desktop_screenshot'));
            id = opened['session_id'] as String;
            attached.complete(
              DesktopFixture(
                sessions,
                tools,
                existing: sessions.sessionById(id)!,
              ),
            );
            return openAiReply(
              '',
              calls: [
                desktopCall('desktop_status', {'session_id': id}),
              ],
            );
          case 4:
            expect(_toolResult(body, 'desktop_status')['frame_ready'], true);
            return openAiReply(
              '',
              calls: [
                desktopCall('desktop_screenshot', {
                  'session_id': id,
                  'purpose': '检查任务管理器',
                }),
              ],
            );
          case 5:
            expect(input, contains(DesktopFixture.image));
            final token = RegExp(r'frame-[a-zA-Z0-9_-]{20}')
                .firstMatch(input)!
                .group(0)!;
            return openAiReply(
              '',
              calls: [
                desktopCall('desktop_type', {
                  'session_id': id,
                  'purpose': '检查应用',
                  'text': 'test',
                  'frame_id': token,
                }),
              ],
            );
          default:
            return openAiReply('已查看');
        }
      });
      final app = await setup(connect, enableDesktop: true);
      tools = app.desktop!;
      sessions = app.sessions;
      final run = app.agent.send('打开 $name 检查资源');
      if (!vnc) {
        final pending = await waitForReview(app.agent);
        expect(pending.hostKeyReview!.hasChanged, isTrue);
        expect(app.rdpEngine.authentications, 0);
        expect(step, 2);
        sessions.confirmHostKey(
          pending.id,
          trust: true,
          expected: pending.hostKeyReview,
        );
      }
      final desktop = await attached.future.timeout(const Duration(seconds: 2));
      expect(app.agent.pendingDesktopCertificate.value, isNull);
      expect(desktop.captures, isEmpty);
      desktop.view.decide(await desktop.prompt(), DesktopGrant.control);
      await run;
      expect(app.agent.error.value, isNull);
      expect(app.sshEngine.connectCalls, 0);
      expect(app.rdpEngine.authentications, vnc ? 0 : 1);
      expect(desktop.sent.single.text, 'test');
      expect(desktop.view.active, isFalse);
      expect(step, 6);
    });
  }

  for (final stop in [false, true]) {
    test('RDP 证书确认期间${stop ? "停止" : "拒绝"}后不认证，失效的确认不能重开', () async {
      var step = 0;
      final connect = FakeAiConnect((request) {
        if (++step == 1) {
          return openAiReply(
            '',
            calls: [
              desktopCall('open_service', {'host_id': 'rdp-1'}),
            ],
          );
        }
        expect(_toolResult(request.body, 'open_service')['opened'], isFalse);
        return openAiReply('未连接');
      });
      final app = await setup(connect, enableDesktop: true);
      final run = app.agent.send('打开 win-desktop');
      final pending = await waitForReview(app.agent);
      if (stop) {
        app.agent.stop();
      } else {
        app.sessions.confirmHostKey(
          pending.id,
          trust: false,
          expected: pending.hostKeyReview,
        );
      }
      await run;
      app.sessions.confirmHostKey(
        pending.id,
        trust: true,
        expected: pending.hostKeyReview,
      );
      await Future<void>.delayed(Duration.zero);
      expect(app.agent.pendingDesktopCertificate.value, isNull);
      expect(app.rdpEngine.authentications, 0);
      expect(app.sessions.sessions, isEmpty);
      expect(step, stop ? 1 : 2);
    });
  }

  for (final terminal in [true, false]) {
    test('Agent 按 SSH 模式连接、执行并回读输出，使用终端 = $terminal', () async {
      var step = 0;
      Map<String, Object> call(
        String id,
        String tool,
        Map<String, Object> args,
      ) => {
        'id': id,
        'type': 'function',
        'function': {'name': tool, 'arguments': jsonEncode(args)},
      };
      late _SshEngine engine;
      late SessionController sessions;
      final connect = FakeAiConnect((request) {
        switch (++step) {
          case 1:
            return openAiReply(
              '',
              calls: [
                call('open', 'open_service', {'host_id': sshHost.id}),
              ],
            );
          case 2:
            final opened = _toolResult(request.body, 'open');
            expect(opened['attachedToTurn'], isTrue);
            expect(
              opened['sshExecution'],
              terminal ? 'terminal' : 'background',
            );
            expect(sessions.sessions.length, terminal ? 1 : 0);
            if (terminal) {
              engine.last.onWrite = () => sessions.sessions.single.terminal!
                  .writeText('terminal-result\r\n');
            } else {
              engine.last.onExec = (exec) {
                exec.emit(
                  const SshExecEvent(
                    SshExecEventKind.stdout,
                    data: 'background-result\npassword=hidden\n',
                  ),
                );
                exec.finish(code: 0);
              };
            }
            return openAiReply(
              '',
              calls: [
                call('cmd', 'exec_ssh_command', {
                  'command': 'uptime',
                  'purpose': 'check',
                }),
                call('read', 'read_terminal_output', {}),
              ],
            );
          default:
            return openAiReply('done');
        }
      });
      final app = await setup(connect);
      engine = app.sshEngine;
      sessions = app.sessions;
      if (!terminal) await app.settings.setUseSshTerminal(false);
      app.agent.selectAccessMode(AgentAccessMode.approveWrites);
      await app.agent.send('Check prod-web');
      expect(app.agent.entries.last.text, 'done');
      expect(engine.connectCalls, 1);
      expect(engine.last.shellStarted, terminal);
      expect(engine.last.writesToShell, terminal ? ['uptime\r'] : isEmpty);
      expect(
        engine.last.execs.map((exec) => exec.command),
        terminal ? isEmpty : ['uptime'],
      );
      expect(engine.last.closed, !terminal);
      expect(sessions.backgroundSshSessions(app.agent), isEmpty);
      final command = _toolResult(connect.requests.last.body, 'cmd');
      final read = _toolResult(connect.requests.last.body, 'read');
      expect(command['session_id'], read['session_id']);
      expect(
        read['output'],
        contains(terminal ? 'terminal-result' : 'background-result'),
      );
      expect(read['completionKnown'], !terminal);
      expect(
        jsonEncode(connect.requests.last.body),
        isNot(contains('password=hidden')),
      );
    });
  }

  test('拖入服务时后台连接不建终端，拒绝未信任和已变更指纹，恢复终端模式时清理引用', () async {
    final app = await setup(FakeAiConnect((_) => openAiReply('done')));
    await app.settings.setUseSshTerminal(false);
    for (final id in [untrustedHost.id, changedHost.id]) {
      final result = await app.agent.connectBackgroundHost(
        id,
        cancelled: () => false,
      );
      expect(result.hostKeyRejected, isTrue);
      expect(result.session, isNull);
    }
    final first = await app.agent.connectBackgroundHost(
      sshHost.id,
      cancelled: () => false,
    );
    final next = await app.agent.connectBackgroundHost(
      sshHost.id,
      cancelled: () => false,
    );
    expect(next.session, same(first.session));
    expect(app.sessions.sessions, isEmpty);
    expect(app.agent.canReferenceSession(first.session!), isTrue);
    app.agent.setReferencedSessions([first.session!]);
    await app.settings.setUseSshTerminal(true);
    expect(app.agent.selectedSessions, isEmpty);
    expect(app.sshEngine.last.closed, isTrue);
    expect(app.agent.canReferenceSession(first.session!), isFalse);
  });

  test('切换 SSH 执行方式时不打断无关的普通对话', () async {
    final started = Completer<void>();
    final finish = Completer<void>();
    final app = await setup(
      FakeAiConnect((_) async {
        started.complete();
        await finish.future;
        return openAiReply('completed');
      }),
    );
    final response = app.agent.send('hello');
    await started.future;
    await app.settings.setUseSshTerminal(false);
    finish.complete();
    await response;
    expect(app.agent.entries.last.text, 'completed');
    expect(app.sessions.sessions, isEmpty);
  });

  test('切换 SSH 执行方式时取消待审批的命令，两条路径都不重放', () async {
    final app = await setup(
      FakeAiConnect(
        (_) => openAiReply(
          '',
          calls: [
            {
              'id': 'command',
              'type': 'function',
              'function': {
                'name': 'exec_ssh_command',
                'arguments': jsonEncode({
                  'command': 'uptime',
                  'purpose': 'inspect',
                }),
              },
            },
          ],
        ),
      ),
    );
    await app.settings.setUseSshTerminal(false);
    final opened = await app.agent.connectBackgroundHost(
      sshHost.id,
      cancelled: () => false,
    );
    final done = app.agent.send(
      'inspect',
      referencedSessions: [opened.session!],
    );
    for (
      var i = 0;
      i < 20 && !app.agent.entries.any((e) => e.command != null);
      i++
    ) {
      await Future<void>.delayed(Duration.zero);
    }
    final proposal = app.agent.entries.map((e) => e.command).nonNulls.single;
    expect(proposal.state.value, AgentCommandState.pending);
    await app.settings.setUseSshTerminal(true);
    await done;
    expect(app.agent.approveCommand(proposal), isFalse);
    expect(app.sshEngine.last.closed, isTrue);
    expect(app.sshEngine.last.execs, isEmpty);
    expect(app.sshEngine.last.writesToShell, isEmpty);
    expect(app.sessions.sessions, isEmpty);
  });

  test('移除草稿释放后台 SSH，发送时保留本轮引用直至完成', () async {
    final app = await setup(FakeAiConnect((_) => openAiReply('done')));
    await app.settings.setUseSshTerminal(false);
    for (final send in [false, true]) {
      final opened = await app.agent.connectBackgroundHost(
        sshHost.id,
        cancelled: () => false,
      );
      final target = opened.session!;
      app.agent.setReferencedSessions([target]);
      app.agent.setReferencedSessions([]);
      if (send) {
        await app.agent.send('check', referencedSessions: [target]);
        expect(app.agent.error.value, isNull);
        expect(app.agent.entries.last.text, 'done');
      }
      await Future<void>.delayed(Duration.zero);
      expect(app.sshEngine.last.closed, isTrue);
      expect(app.sessions.backgroundSshSessions(app.agent), isEmpty);
      expect(app.sessions.sessions, isEmpty);
    }
  });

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
    expect(app.rdpEngine.connectedHosts, hasLength(1));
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
