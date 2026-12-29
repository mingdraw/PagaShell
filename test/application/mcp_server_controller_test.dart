import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' show RxBool;
import 'package:pagashell/application/ai/remote_code_tools.dart';
import 'package:pagashell/application/gateways/gateway_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/hosts/saved_host_connection.dart';
import 'package:pagashell/application/identities/identity_controller.dart';
import 'package:pagashell/application/mcp/mcp_tool_executor.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/domain/ai/agent_skill.dart';
import 'package:pagashell/domain/ai/ai_model.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/mcp/mcp_models.dart';
import 'package:pagashell/domain/mcp/mcp_server_transport.dart';
import 'package:pagashell/domain/repositories/known_host_repository.dart';
import 'package:pagashell/domain/ssh/agent_ops.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/server_status.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/infrastructure/db/app_database.dart';
import 'package:pagashell/infrastructure/db/drift_ai_settings_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_folder_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_tree_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_identity_repository.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';

import '../support/agent_ssh_fixture.dart';
import '../support/fixture_terminal.dart';

Map<String, dynamic> _asMap(Object? value) => value! as Map<String, dynamic>;

List<dynamic> _asList(Object? value) => value! as List<dynamic>;

class _InMemoryKnownHosts implements KnownHostRepository {
  final _store = <(String, int, ServerIdentityProtocol), SshHostKey>{};

  void trust(SshHostKey key) {
    _store[(key.hostname, key.port, key.protocol)] = key;
  }

  @override
  Future<List<SshHostKey>> listAll() async => _store.values.toList();

  @override
  Future<SshHostKey?> find(
    String hostname,
    int port, {
    ServerIdentityProtocol protocol = ServerIdentityProtocol.ssh,
  }) async => _store[(hostname, port, protocol)];

  @override
  Future<bool> trustIfAbsent(SshHostKey key) async {
    final k = (key.hostname, key.port, key.protocol);
    if (_store.containsKey(k)) return false;
    _store[k] = key;
    return true;
  }

  @override
  Future<bool> removeIfMatches(SshHostKey key) async {
    final k = (key.hostname, key.port, key.protocol);
    final existing = _store[k];
    if (existing == null || !existing.matches(key)) return false;
    _store.remove(k);
    return true;
  }
}

class _McpSshSession extends AgentSshFixture
    implements TerminalScreenSource, ServerStatusSource {
  @override
  String fingerprint(String text) =>
      sha256.convert(utf8.encode(text)).toString();

  final _frames = StreamController<TerminalFrame>.broadcast();
  final written = <String>[];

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
  void write(String data) {
    written.add(data);
  }

  @override
  Future<ServerStatusSample> readServerStatus({
    ServerStatusSample? previous,
  }) async => const ServerStatusSample(
    system: 'Linux',
    systemRelease: 'Ubuntu 24.04',
    architecture: 'x86_64',
    loadAverage: [0.42, 0.38, 0.31],
    uptimeSeconds: 7200,
    memoryTotal: 16 * 1024 * 1024 * 1024,
    memoryAvailable: 8 * 1024 * 1024 * 1024,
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

class _ScriptedSshEngine implements SshEngine {
  _ScriptedSshEngine(this.hostKeys, this.sessionFactory);

  final Map<String, SshHostKey> hostKeys;
  final _McpSshSession Function(Host host, SshCredentials creds) sessionFactory;
  int connectCalls = 0;
  SshGateway? lastGateway;
  bool waitForCancel = false;

  @override
  Future<SshEngineSession> connect(
    Host host,
    SshCredentials credentials, {
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
  }) async {
    connectCalls++;
    lastGateway = gateway;
    if (waitForCancel) {
      await cancelled!;
      throw const SshEngineException('已取消');
    }
    for (final hop in gateway?.chain ?? const <SshGateway>[]) {
      final hopKey = hostKeys[hop.host.id];
      if (hopKey != null && verifyHostKey != null) {
        final ok = await verifyHostKey(hopKey);
        if (!ok) throw const SshEngineException('主机指纹未通过验证');
      }
    }
    final key = hostKeys[host.id];
    if (key != null && verifyHostKey != null) {
      final ok = await verifyHostKey(key);
      if (!ok) throw const SshEngineException('主机指纹未通过验证');
    }
    return sessionFactory(host, credentials);
  }
}

void main() {
  test('DriftAiSettingsRepository 正确持久化与向后兼容 MCP 配置', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final repo = DriftAiSettingsRepository(db);
    expect((await repo.read()).useSshTerminal, isTrue);

    await db
        .into(db.appSettings)
        .insertOnConflictUpdate(
          AppSettingsCompanion.insert(
            key: DriftAiSettingsRepository.settingsKey,
            value: jsonEncode({'models': <Object>[]}),
          ),
        );
    final legacy = await repo.read();
    expect(legacy.useSshTerminal, isTrue);
    expect(legacy.mcp.accessMode, McpAccessMode.readOnly);
    for (final old in [
      {
        'enabled': true,
        'port': 48888,
        'tokenSecretRef': 'obsolete',
        'accessMode': 'fullAccess',
      },
      {'accessMode': 'unknown'},
    ]) {
      await db
          .into(db.appSettings)
          .insertOnConflictUpdate(
            AppSettingsCompanion.insert(
              key: DriftAiSettingsRepository.settingsKey,
              value: jsonEncode({'models': <Object>[], 'mcp': old}),
            ),
          );
      expect((await repo.read()).mcp.toJson(), {'accessMode': 'readOnly'});
    }
    const savedMcp = McpServerConfig(accessMode: McpAccessMode.fullAccess);
    await repo.save(const AiSettings(mcp: savedMcp, useSshTerminal: false));
    final reloaded = await repo.read();
    expect(reloaded.useSshTerminal, isFalse);
    expect(reloaded.mcp, savedMcp);
    final json = _asMap(
      jsonDecode((await db.select(db.appSettings).getSingle()).value),
    );
    expect(json['mcp'], {'accessMode': 'fullAccess'});
  });

  test('运维命令仅包含应用路径和 stdio 参数，保留空格、引号和非 ASCII 路径', () {
    const path = '/Applications/部署 "测试"/PagaShell.app/Contents/MacOS/pagashell';
    const command = McpCommand.operations(path);
    expect(
      command.codexToml,
      '[mcp_servers.pagashell]\ncommand = ${jsonEncode(path)}\nargs = ["--mcp-stdio"]\n',
    );
    expect(jsonDecode(command.clientJson), {
      'mcpServers': {
        'pagashell': {
          'type': 'stdio',
          'command': path,
          'args': ['--mcp-stdio'],
        },
      },
    });
    expect(jsonDecode(command.stdioJson), {
      'mcpServers': {
        'pagashell': {
          'command': path,
          'args': ['--mcp-stdio'],
        },
      },
    });
  });

  group('MCP 会话工具', () {
    late InMemorySecretStore secretStore;
    late _InMemoryKnownHosts knownHosts;
    late Map<String, SshHostKey> hostKeys;
    late Map<String, _McpSshSession> liveSessions;
    late _ScriptedSshEngine sshEngine;
    late SessionController sessions;
    late HostController hosts;
    late GatewayController gateways;
    late IdentityController identities;
    late McpToolExecutor executor;
    late RemoteCodeTools code;
    late McpAccessMode mode;
    final auditLogs = <McpAuditEntry>[];

    void setAccessMode(McpAccessMode next) {
      mode = next;
      executor.invalidatePendingCodeRequests();
    }

    const trustedHost = Host(
      id: 'h-prod',
      name: 'prod-db',
      hostname: '10.0.0.10',
      port: 22,
      username: 'ops',
      note: 'TOP-SECRET-NOTE-NEVER-EXPOSE',
      tags: ['prod', 'mysql'],
    );
    const untrustedHost = Host(
      id: 'h-new',
      name: 'new-node',
      hostname: '10.0.0.20',
      port: 22,
      username: 'root',
    );
    const changedKeyHost = Host(
      id: 'h-changed',
      name: 'changed-node',
      hostname: '10.0.0.30',
      port: 22,
      username: 'root',
    );
    const noCredsHost = Host(
      id: 'h-nocreds',
      name: 'no-creds',
      hostname: '10.0.0.40',
      port: 22,
      username: 'root',
    );
    const rdpHost = Host(
      id: 'h-rdp',
      name: 'win-box',
      hostname: '10.0.0.50',
      port: 3389,
      username: 'administrator',
      serviceType: ServiceType.rdp,
    );

    setUp(() async {
      secretStore = InMemorySecretStore();

      knownHosts = _InMemoryKnownHosts();
      knownHosts.trust(
        const SshHostKey(
          hostname: '10.0.0.10',
          port: 22,
          keyType: 'ssh-ed25519',
          fingerprint: 'SHA256:trusted-prod-fp',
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

      hostKeys = {
        'h-prod': const SshHostKey(
          hostname: '10.0.0.10',
          port: 22,
          keyType: 'ssh-ed25519',
          fingerprint: 'SHA256:trusted-prod-fp',
        ),
        'h-new': const SshHostKey(
          hostname: '10.0.0.20',
          port: 22,
          keyType: 'ssh-ed25519',
          fingerprint: 'SHA256:brand-new-fp',
        ),
        'h-changed': const SshHostKey(
          hostname: '10.0.0.30',
          port: 22,
          keyType: 'ssh-ed25519',
          fingerprint: 'SHA256:tampered-fp',
        ),
      };

      liveSessions = {};
      sshEngine = _ScriptedSshEngine(hostKeys, (host, creds) {
        final s = _McpSshSession();
        s.files['/etc/my.cnf'] = '[mysqld]\nmax_connections = 100\n';
        s.onExec = (exec) {
          if (exec.command.contains('secret-leak')) {
            exec.emit(
              const SshExecEvent(
                SshExecEventKind.stdout,
                data: 'password=super-secret-value\nok\n',
              ),
            );
            exec.finish(code: 0);
          } else if (exec.command.startsWith('nginx -t')) {
            exec.emit(
              const SshExecEvent(
                SshExecEventKind.stdout,
                data: 'syntax is ok\n',
              ),
            );
            exec.finish(code: 0);
          } else {
            exec.emit(
              SshExecEvent(
                SshExecEventKind.stdout,
                data: 'ran:${exec.command}\n',
              ),
            );
            exec.finish(code: 0);
          }
        };
        liveSessions[host.id] = s;
        return s;
      });

      sessions = SessionController(engine: sshEngine, knownHosts: knownHosts);
      final hostRepo = InMemoryHostRepository();
      final folderRepo = InMemoryFolderRepository();
      final hostTree = InMemoryHostTreeRepository(
        folders: folderRepo,
        hosts: hostRepo,
      );
      final gwRepo = InMemoryHostRepository();
      final gwFolders = InMemoryFolderRepository();
      final gwTree = InMemoryHostTreeRepository(
        folders: gwFolders,
        hosts: gwRepo,
      );
      final idRepo = InMemoryIdentityRepository(
        services: hostRepo,
        gateways: gwRepo,
      );

      hosts = HostController(
        repository: hostRepo,
        secretStore: secretStore,
        treeRepository: hostTree,
        sessions: sessions,
      );
      gateways = GatewayController(
        repository: gwRepo,
        secretStore: secretStore,
        treeRepository: gwTree,
        services: hostRepo,
        sessions: sessions,
      );
      identities = IdentityController(
        repository: idRepo,
        secretStore: secretStore,
      );

      for (final h in [
        trustedHost,
        untrustedHost,
        changedKeyHost,
        noCredsHost,
        rdpHost,
      ]) {
        await hosts.save(h);
      }
      await hosts.savePassword('h-prod', 'prod-ssh-password-never-leak');
      await hosts.savePassword('h-new', 'new-node-password');
      await hosts.savePassword('h-changed', 'changed-node-password');

      code = RemoteCodeTools(RxBool(false), sessions)..onInit();
      mode = McpAccessMode.readOnly;
      auditLogs.clear();
      executor = McpToolExecutor(
        remoteCode: code,
        accessMode: () => mode,
        onAudit: (entry) => auditLogs.insert(0, entry),
        sessions: sessions,
        hosts: hosts,
        gateways: gateways,
        identities: identities,
        knownHosts: knownHosts,
      );
    });

    tearDown(() async {
      executor.resetBackgroundSsh();
      await sessions.closeAll();
      code.onClose();
      sessions.onClose();
    });

    McpToolExecutor readOnlyExecutor({void Function(McpAuditEntry)? audit}) =>
        McpToolExecutor(
          hosts: hosts,
          gateways: gateways,
          identities: identities,
          sessions: sessions,
          knownHosts: knownHosts,
          accessMode: () => McpAccessMode.readOnly,
          onAudit: audit ?? (_) {},
        );

    Future<Session> openVisibleSession() async {
      final outcome = await openSavedHostSession(
        sessions: sessions,
        hosts: hosts,
        gateways: gateways,
        identities: identities,
        hostId: trustedHost.id,
        reuseExisting: false,
      );
      return outcome.session!;
    }

    test('工具、资源和提示词按需提供相同的 Markdown，不开启连接或暴露其他入口', () async {
      final resources = executor.listResources().map((r) => r.uri);
      final prompts = executor.listPrompts().map((p) => p.name);
      expect(executor.instructions, isNot(contains('desktop_screenshot')));
      for (final skill in AgentSkill.builtIn) {
        final uri = 'pagashell://skills/${skill.id}';
        final name = 'ops_${skill.id}';
        expect(resources, contains(uri));
        expect(prompts, contains(name));
        final tool = await executor.callTool('read_skill', {'id': skill.id});
        final resource = await executor.readResource(uri);
        final prompt = await executor.getPrompt(name, {});
        expect(tool.isError, isFalse);
        expect(tool.text, skill.instructions);
        expect(resource?.text, skill.instructions);
        expect(prompt?.messages.single.text, endsWith(skill.instructions));
        expect(tool.text, isNot(contains('order: ')));
      }
      for (final name in [
        'propose_ssh_command',
        'get_workspace_context',
        'project_apply',
      ]) {
        final result = await executor.callTool(name, {
          'host_id': trustedHost.id,
        });
        expect(result.isError, isTrue);
        expect(result.text, contains('Unknown tool'));
      }
      expect(
        (await executor.callTool('read_skill', {'id': '../ssh'})).isError,
        isTrue,
      );
      expect(await executor.readResource('pagashell://skills/../ssh'), isNull);
      expect(await executor.getPrompt('ops_unknown', {}), isNull);
      expect(sshEngine.connectCalls, 0);
    });

    test('按 host_id 新建独立后台 SSH，拒绝冲突目标且不会新建标签', () async {
      final denied = await executor.callTool('exec_ssh_command', {
        'host_id': trustedHost.id,
        'command': 'systemctl restart mysql',
      });
      expect(denied.isError, isTrue);
      expect(sshEngine.connectCalls, 0);
      final first = await executor.callTool('exec_ssh_command', {
        'host_id': trustedHost.id,
        'command': 'uname -a',
        'wait_ms': 0,
      });
      expect(first.isError, isFalse, reason: first.text);
      expect(first.text, contains('ran:uname -a'));
      expect(sessions.sessions, isEmpty);
      final original = liveSessions[trustedHost.id]!;
      expect(original.written, isEmpty);
      expect(original.execs.single.command, 'uname -a');
      final second = await executor.callTool('connect_host', {
        'host_id': trustedHost.id,
        'reuse_existing': false,
      });
      final secondId = _asMap(jsonDecode(second.text))['session_id'];
      expect(secondId, isNot(_asMap(jsonDecode(first.text))['session_id']));
      expect(sessions.activeSession, isNull);
      final read = await executor.callTool('read_terminal_output', {
        'session_id': secondId,
      });
      expect(_asMap(jsonDecode(read.text))['available'], isFalse);
      final next = await executor.callTool('exec_ssh_command', {
        'session_id': secondId,
        'command': 'uptime',
        'wait_ms': 0,
      });
      expect(_asMap(jsonDecode(next.text))['session_id'], secondId);
      expect(original.execs, hasLength(1));
      expect(liveSessions[trustedHost.id]!.execs.single.command, 'uptime');
      expect(liveSessions[trustedHost.id]!.written, isEmpty);
      expect(sessions.sessions, isEmpty);
      expect(sshEngine.connectCalls, 2);
      expect(
        (await executor.callTool('exec_ssh_command', {
          'session_id': 'closed',
          'host_id': trustedHost.id,
          'command': 'uptime',
        })).isError,
        isTrue,
      );
      expect(sshEngine.connectCalls, 2);
    });

    test('终端忙碌时后台命令不干扰输入或标签焦点', () async {
      final visible = await openVisibleSession();
      final shell = liveSessions[trustedHost.id]!;
      visible.terminal!.writeText('[sudo] password for ops: ');
      final activeId = sessions.activeSession?.id;
      final result = await executor.callTool('exec_ssh_command', {
        'host_id': trustedHost.id,
        'command': 'uptime',
      });
      expect(result.text, contains('ran:uptime'));
      expect(shell.written, isEmpty);
      expect(shell.execs.single.command, 'uptime');
      expect(sessions.sessions.single.id, visible.id);
      expect(sessions.activeSession?.id, activeId);
    });

    test('按 host_id 不复用同一服务曾经使用的其他登录账号', () async {
      final visible = await openVisibleSession();
      final previous = liveSessions[trustedHost.id]!;
      sessions.sessions[0] = visible.copyWith(loginUsername: 'old-user');
      final result = await executor.callTool('exec_ssh_command', {
        'host_id': trustedHost.id,
        'command': 'uptime',
      });
      expect(result.text, contains('ran:uptime'));
      expect(previous.execs, isEmpty);
      expect(previous.written, isEmpty);
      expect(sshEngine.connectCalls, 2);
      expect(sessions.sessions.single.id, visible.id);
    });

    test('后台模式按服务连接且无终端标签，send 和 exec 都仅走后台并回读最近一次结果', () async {
      final opened = await executor.callTool('open_service', {
        'name': trustedHost.name,
      });
      final id = _asMap(jsonDecode(opened.text))['session_id'];
      expect(sessions.sessions, isEmpty);
      final inventory = await executor.callTool('list_hosts', {
        'query': trustedHost.name,
      });
      final listed = _asList(_asMap(jsonDecode(inventory.text))['hosts'])
          .single;
      expect(_asMap(listed)['connectedSessionIds'], [id]);
      expect(sessions.activeSession, isNull);
      final silent = liveSessions[trustedHost.id]!;
      expect(
        (await executor.callTool('exec_ssh_command', {
          'host_id': trustedHost.id,
          'command': 'uptime',
        })).text,
        contains('ran:uptime'),
      );
      expect(sshEngine.connectCalls, 1);
      expect(
        (await executor.callTool('send_terminal_command', {
          'session_id': id,
          'command': 'echo secret-leak',
        })).isError,
        isTrue,
      );
      setAccessMode(McpAccessMode.fullAccess);
      expect(
        (await executor.callTool('send_terminal_command', {
          'session_id': id,
          'command': 'echo secret-leak',
        })).isError,
        isFalse,
      );
      final read = await executor.callTool('read_terminal_output', {
        'session_id': id,
      });
      expect(read.text, contains('[redacted]'));
      expect(read.text, isNot(contains('super-secret-value')));
      expect(read.text, isNot(contains('ran:uptime')));
      expect(silent.execs.map((exec) => exec.command), [
        'uptime',
        'echo secret-leak',
      ]);
      expect(silent.written, isEmpty);
      expect(sessions.sessions, isEmpty);
      for (final host in [untrustedHost, changedKeyHost]) {
        final rejected = await executor.callTool('open_service', {
          'host_id': host.id,
        });
        expect(rejected.isError, isTrue);
        expect(rejected.text, contains('host_key_verification_failed'));
        final read = await executor.callToolWithAudit('read_terminal_output', {
          'host_id': host.id,
        });
        expect(read.result.isError, isTrue);
        expect(read.audit.status, McpAuditStatus.denied);
        expect(sessions.sessions, isEmpty);
      }
    });

    test('后台执行复用已连接的 SSH，不读屏幕，重连后不复用输出', () async {
      final visible = await openVisibleSession();
      final opened = await executor.callTool('connect_host', {
        'host_id': trustedHost.id,
      });
      final id = _asMap(jsonDecode(opened.text))['session_id'];
      expect(id, visible.id);
      final shell = liveSessions[trustedHost.id]!;
      sessions.sessions.single.terminal!.writeText(
        'private interactive screen',
      );
      final before = await executor.callTool('read_terminal_output', {
        'session_id': id,
      });
      expect(_asMap(jsonDecode(before.text))['available'], isFalse);
      expect(before.text, isNot(contains('private interactive screen')));
      await executor.callTool('exec_ssh_command', {
        'session_id': id,
        'command': 'uptime',
      });
      expect(shell.written, isEmpty);
      final output = await executor.callTool('read_terminal_output', {
        'session_id': id,
      });
      expect(output.text, contains('ran:uptime'));
      expect(output.text, isNot(contains('private interactive screen')));
      sessions.sessions[0] = sessions.sessions.single.copyWith(
        engineSession: _McpSshSession(),
      );
      final after = await executor.callTool('read_terminal_output', {
        'session_id': id,
      });
      expect(after.text, isNot(contains('ran:uptime')));
      expect(sshEngine.connectCalls, 1);
      expect(sessions.sessions.length, 1);
      await shell.close();
    });

    test('只读模式优先拒绝写操作，旧版 wait_ms 参数也不能读取终端', () async {
      final audit = <McpAuditEntry>[];
      final executor = readOnlyExecutor(audit: audit.add);
      for (final method in [
        'edit_remote_file',
        'rollback_remote_file',
        'send_terminal_command',
      ]) {
        final result = await executor.callTool(method, {});
        expect(result.isError, isTrue);
        expect(result.text, contains('read-only mode'));
        expect(audit.last.status, McpAuditStatus.denied);
      }
      final shell = _McpSshSession();
      final terminal = Terminal();
      addTearDown(terminal.dispose);
      sessions.sessions.add(
        Session(
          id: 'tab',
          host: trustedHost,
          phase: SessionPhase.ready,
          engineSession: shell,
          terminal: terminal,
        ),
      );
      Future<Map<String, dynamic>> read(int wait) async {
        final result = await executor.callTool('read_terminal_output', {
          'wait_ms': wait,
        });
        expect(result.isError, isFalse);
        return _asMap(jsonDecode(result.text));
      }

      final observed = read(3000);
      terminal.writeText('first\r\npassword=hidden-value\r\nready');
      final output = await observed;
      expect(output['available'], isFalse);
      expect(output.toString(), isNot(contains('hidden-value')));
      expect((await read(0)).toString(), isNot(contains('ready')));
      expect(terminal.listeners, isEmpty);
      expect(shell.written, isEmpty);
    });

    test('主机摘要隔离协议和端口，保留就绪终端顺序并跟随会话变化', () async {
      knownHosts.trust(
        const SshHostKey(
          hostname: '10.0.0.20',
          port: 22,
          protocol: ServerIdentityProtocol.rdp,
          keyType: 'x509',
          fingerprint: 'rdp-only',
        ),
      );
      await hosts.save(
        noCredsHost.copyWith(hostname: trustedHost.hostname, port: 2222),
      );
      Session tab(String id, {SessionKind kind = SessionKind.terminal}) =>
          Session(
            id: id,
            host: trustedHost,
            phase: SessionPhase.ready,
            kind: kind,
            engineSession: _McpSshSession(),
          );
      sessions.sessions.addAll([
        tab('second'),
        tab('transfer', kind: SessionKind.fileTransfer),
        tab('first'),
        tab('closed').copyWith(phase: SessionPhase.closed),
        const Session(
          id: 'no-engine',
          host: trustedHost,
          phase: SessionPhase.ready,
        ),
      ]);
      final executor = readOnlyExecutor();
      final resource = await executor.readResource('pagashell://hosts');
      final entries = _asList(_asMap(jsonDecode(resource!.text))['hosts'])
          .map(_asMap);
      expect(entries.map((h) => h['name']), [
        'changed-node',
        'new-node',
        'no-creds',
        'prod-db',
      ]);
      expect(entries.map((h) => h['hostKeyTrusted']), [
        true,
        false,
        false,
        true,
      ]);
      expect(entries.map((h) => h['hasSavedCredentials']), [
        true,
        true,
        false,
        true,
      ]);
      expect(entries.last['connectedSessionIds'], ['second', 'first']);
      expect(entries.first['connectedSessionIds'], isEmpty);
      expect(resource.text, isNot(contains('trusted-prod-fp')));

      Future<bool> unavailable(String id) async => (await executor.callTool(
        'get_server_status',
        {'session_id': id},
      )).isError;
      expect(await unavailable(' second '), isFalse);
      sessions.sessions[0] = sessions.sessions[0].copyWith(
        phase: SessionPhase.reconnecting,
      );
      expect(await unavailable('second'), isTrue);
      expect(await unavailable('transfer'), isTrue);
      expect(await unavailable('first'), isFalse);
      expect(await knownHosts.removeIfMatches(hostKeys['h-prod']!), isTrue);
      final result = await executor.callTool('list_hosts', {
        'query': ' MySql ',
      });
      final single = _asMap(
        _asList(_asMap(jsonDecode(result.text))['hosts']).single,
      );
      expect(single['connectedSessionIds'], ['first']);
      expect(single['hostKeyTrusted'], isFalse);
      expect(result.text, isNot(contains('TOP-SECRET-NOTE')));
    });

    test('按需连接超时只关闭本次创建的会话，保留原有标签和两种超时文案', () async {
      final existing = (await openVisibleSession()).id;
      sshEngine.waitForCancel = true;
      for (final trusted in [false, true]) {
        final outcome = await openSavedHostSession(
          sessions: sessions,
          hosts: hosts,
          gateways: gateways,
          identities: identities,
          hostId: 'h-prod',
          reuseExisting: false,
          requireTrustedHostKey: trusted,
          timeout: Duration.zero,
        );
        expect(outcome.note, 'connection timeout');
        expect(
          outcome.error,
          trusted
              ? 'SSH connection timed out after 0 seconds.'
              : 'Connection timed out after 0 seconds.',
        );
        expect(sessions.sessions.single.id, existing);
        expect(sessions.sessions.single.phase, SessionPhase.ready);
      }
    });

    test('open_service 校验 kind，connect_host 保持后台 SSH 字段和单条审计', () async {
      for (final kind in [42, 'unknown']) {
        final result = await executor.callTool('open_service', {
          'host_id': 'h-prod',
          'kind': kind,
        });
        expect(result.isError, isTrue);
        expect(auditLogs.first.summary, 'invalid kind');
        expect(auditLogs.first.target, isNull);
      }
      expect(sshEngine.connectCalls, 0);
      final result = await executor.callTool('connect_host', {
        'host_id': '  h-prod ',
        'kind': 42,
      });
      expect(result.isError, isFalse);
      expect(_asMap(jsonDecode(result.text)).keys, [
        'session_id',
        'host_id',
        'sshExecution',
        'name',
        'hostname',
        'port',
        'username',
        'reused',
        'phase',
      ]);
      expect(auditLogs, hasLength(3));
      expect(auditLogs.first.status, McpAuditStatus.success);
    });

    test('按需连接已信任主机、拒绝未信任/已变更指纹和无凭据/RDP主机、且绝不泄漏敏感信息', () async {
      final listHostsRes = await executor.callTool('list_hosts', {});
      final hostsText = listHostsRes.text;
      expect(hostsText, isNot(contains('TOP-SECRET-NOTE')));
      expect(hostsText, isNot(contains('prod-ssh-password')));
      expect(hostsText, isNot(contains('win-box')));
      final hostsData = _asList(_asMap(jsonDecode(hostsText))['hosts']);
      final prodEntry = hostsData
          .map(_asMap)
          .firstWhere((item) => item['host_id'] == 'h-prod');
      expect(prodEntry['hostKeyTrusted'], isTrue);
      expect(prodEntry['hasSavedCredentials'], isTrue);

      final untrustedRes = await executor.callTool('connect_host', {
        'host_id': 'h-new',
      });
      expect(untrustedRes.isError, isTrue);
      expect(untrustedRes.text, contains('host_key_verification_failed'));
      expect(sessions.sessions, isEmpty);

      final changedRes = await executor.callTool('connect_host', {
        'host_id': 'h-changed',
      });
      expect(changedRes.isError, isTrue);
      expect(changedRes.text, contains('host_key_verification_failed'));
      expect(sessions.sessions, isEmpty);

      final noCredsRes = await executor.callTool('connect_host', {
        'host_id': 'h-nocreds',
      });
      expect(noCredsRes.isError, isTrue);

      final rdpRes = await executor.callTool('connect_host', {
        'host_id': 'h-rdp',
      });
      expect(rdpRes.isError, isTrue);

      final connectedRes = await executor.callTool('connect_host', {
        'name': 'prod-db',
      });
      expect(connectedRes.isError, isFalse);
      final connected = _asMap(jsonDecode(connectedRes.text));
      expect(connected['reused'], isFalse);
      final sessionId = connected['session_id'] as String;
      expect(sessions.sessions, isEmpty);
      expect(connected['sshExecution'], 'background');

      final beforeCalls = sshEngine.connectCalls;
      final reusedRes = await executor.callTool('connect_host', {
        'host_id': 'h-prod',
      });
      final reused = _asMap(jsonDecode(reusedRes.text));
      expect(reused['reused'], isTrue);
      expect(reused['session_id'], sessionId);
      expect(sshEngine.connectCalls, beforeCalls);
    });

    test('MCP 实验工具实时刷新，按权限发现和调用，返回结构化结果且审计不含代码', () async {
      const path = "/repo/示例's.dart";
      final shell = _McpSshSession()..files[path] = 'fixture_source = 1;\n';
      sessions.sessions.add(
        Session(
          id: 'tab',
          host: trustedHost,
          phase: SessionPhase.ready,
          engineSession: shell,
        ),
      );
      Set<String> names() =>
          executor.listTools().map((tool) => tool.name).toSet();

      Future<McpToolResult> call(String name, Map<String, Object?> args) =>
          executor.callTool(name, {'session_id': 'tab', ...args});
      const read = 'read_remote_code',
          replace = 'replace_remote_code',
          bash = 'run_remote_bash';
      const readers = [read, 'find_remote_files', 'search_remote_code'];
      final original = names();
      expect(original.intersection({...readers, replace, bash}), isEmpty);
      expect((await call(read, {'path': path})).isError, true);
      expect(shell.reads, isEmpty);
      setAccessMode(McpAccessMode.readOnly);
      code.enabled.value = true;
      final limited = names();
      expect(limited, containsAll(readers));
      expect(limited.intersection({replace, bash}), isEmpty);
      for (final name in [replace, bash]) {
        expect((await call(name, {})).isError, true);
        expect(auditLogs.first.status, McpAuditStatus.denied);
      }
      final result = await call(read, {'path': path});
      final data = result.structuredContent!;
      expect(data, jsonDecode(result.text));
      expect(data['content'], shell.files[path]);
      expect(data['session_id'], 'tab');
      setAccessMode(McpAccessMode.fullAccess);
      expect(names(), containsAll([...readers, replace, bash]));
      final preview = {
        'files': [
          {'path': path, 'expected_sha256': data['sha256']},
        ],
        'edits': [
          {'oldText': 'fixture_source = 1', 'newText': 'fixture_source = 2'},
        ],
      };
      final dry = await call(replace, preview);
      expect(dry.text, contains('"dry_run":true'));
      expect(shell.writes, isEmpty);
      final applied = await call(replace, {...preview, 'dry_run': false});
      expect(applied.isError, false);
      final file = _asMap(_asList(applied.structuredContent!['files']).single);
      expect(shell.files[path], 'fixture_source = 2;\n');
      final rollback = await call('rollback_remote_file', {
        'path': path,
        'backup_path': file['backup_path'],
        'current_sha256': file['sha256'],
        'backup_sha256': file['original_sha256'],
      });
      expect(rollback.isError, false);
      expect(shell.files[path], 'fixture_source = 1;\n');
      expect(
        auditLogs.map((log) => log.summary).join(),
        isNot(contains('fixture_source')),
      );
      final started = Completer<AgentExecFixture>();
      shell.onExec = started.complete;
      final running = call(bash, {'cwd': '/repo', 'command': 'make'});
      final handle = await started.future;
      setAccessMode(McpAccessMode.readOnly);
      expect((await running).isError, true);
      expect(handle.cancels, 1);
      code.enabled.value = false;
      expect(names().intersection({...readers, replace, bash}), isEmpty);
      expect((await call(read, {'path': path})).isError, true);
    });

    test('敏感文件与命令拦截记为拒绝，批量读取中的真实故障仍记为失败', () async {
      final shell = _McpSshSession()
        ..files['/repo/config'] = 'password = my-db-secret'
        ..files['/repo/readme'] = 'public';
      sessions.sessions.add(
        Session(
          id: 'tab',
          host: trustedHost,
          phase: SessionPhase.ready,
          engineSession: shell,
        ),
      );
      code.enabled.value = true;
      setAccessMode(McpAccessMode.fullAccess);
      Future<void> check(
        String tool,
        Map<String, Object?> args,
        McpAuditStatus status,
      ) async {
        final result = await executor.callTool(tool, {
          'session_id': 'tab',
          ...args,
        });
        expect(result.isError, isTrue);
        expect(auditLogs.first.status, status, reason: result.text);
        expect(auditLogs.first.summary, isNot(contains('my-db-secret')));
      }

      const denied = McpAuditStatus.denied, error = McpAuditStatus.error;
      await check('read_remote_code', {'path': '/repo/.env'}, denied);
      await check('read_remote_code', {'path': '/repo/config'}, denied);
      for (final (path, status) in [
        ('/repo/readme', denied),
        ('/repo/missing', error),
      ]) {
        await check('read_remote_code', {
          'files': [
            {'path': '/repo/config'},
            {'path': path},
          ],
        }, status);
      }
      const command = 'PGPASSWORD=my-db-secret psql';
      await check('run_remote_bash', {
        'command': command,
        'cwd': '/repo',
      }, denied);
      await check('send_terminal_command', {'command': command}, denied);
      expect(shell.execs, isEmpty);
      expect(shell.written, isEmpty);
      for (final (failure, status) in [
        (RemoteFileError.sensitive, denied),
        (RemoteFileError.failed, error),
        (RemoteFileError.outcomeUnknown, error),
      ]) {
        shell.readError = failure;
        await check('read_remote_file', {'path': '/repo/readme'}, status);
      }
    });

    test('完全放行与只读模式隔离、配置编辑、备份、校验、回滚和脱敏', () async {
      setAccessMode(McpAccessMode.fullAccess);

      final conn = await executor.callTool('connect_host', {
        'host_id': 'h-prod',
      });
      final sessionId = _asMap(jsonDecode(conn.text))['session_id'] as String;

      final profileRes = await executor.callTool('inspect_server_profile', {
        'session_id': sessionId,
      });
      expect(profileRes.isError, isFalse);
      expect(profileRes.text, contains('"cpuCores":8'));

      final readRes = await executor.callTool('read_remote_file', {
        'session_id': sessionId,
        'path': '/etc/my.cnf',
      });
      final readData = _asMap(jsonDecode(readRes.text));
      final originalSha = readData['sha256'] as String;

      final conflictRes = await executor.callTool('edit_remote_file', {
        'session_id': sessionId,
        'path': '/etc/my.cnf',
        'purpose': 'Bump max_connections',
        'expected_sha256': 'stale-sha',
        'edits': [
          {
            'oldText': 'max_connections = 100',
            'newText': 'max_connections = 300',
          },
        ],
      });
      expect(conflictRes.isError, isTrue);
      expect(conflictRes.text, contains('conflict'));
      expect(auditLogs.first.status, McpAuditStatus.error);

      final secretEdit = await executor.callTool('edit_remote_file', {
        'session_id': sessionId,
        'path': '/etc/my.cnf',
        'purpose': 'Bad secret write',
        'edits': [
          {
            'oldText': 'max_connections = 100',
            'newText': 'password = my-db-secret',
          },
        ],
      });
      expect(secretEdit.isError, isTrue);
      expect(auditLogs.first.status, McpAuditStatus.denied);

      final badCmd = await executor.callTool('exec_ssh_command', {
        'session_id': sessionId,
        'command': 'PGPASSWORD=secret psql -c "select 1"',
      });
      expect(badCmd.isError, isTrue);

      final editRes = await executor.callTool('edit_remote_file', {
        'session_id': sessionId,
        'path': '/etc/my.cnf',
        'purpose': 'Tune MySQL max_connections',
        'expected_sha256': originalSha,
        'validation_command': 'nginx -t',
        'edits': [
          {
            'oldText': 'max_connections = 100',
            'newText': 'max_connections = 300',
          },
        ],
      });
      expect(editRes.isError, isFalse);
      final editData = _asMap(jsonDecode(editRes.text));
      expect(editData['applied'], isTrue);
      expect(editData['backupPath'], isNotNull);
      expect(editData['validationPassed'], isTrue);
      expect(
        liveSessions['h-prod']!.files['/etc/my.cnf'],
        contains('max_connections = 300'),
      );

      final rollbackRes = await executor.callTool('rollback_remote_file', {
        'session_id': sessionId,
        'path': '/etc/my.cnf',
        'current_sha256': editData['sha256'],
        'backup_path': editData['backupPath'],
        'backup_sha256': editData['previousSha256'],
      });
      expect(rollbackRes.isError, isFalse);
      expect(
        liveSessions['h-prod']!.files['/etc/my.cnf'],
        contains('max_connections = 100'),
      );

      final leakCheck = await executor.callTool('exec_ssh_command', {
        'session_id': sessionId,
        'command': 'echo secret-leak',
      });
      final leakText = leakCheck.text;
      expect(leakText, isNot(contains('super-secret-value')));
      expect(leakText, contains('[redacted]'));

      setAccessMode(McpAccessMode.readOnly);
      final tools = executor.listTools();
      final roNames = tools.map((t) => t.name).toSet();
      expect(roNames, contains('inspect_server_profile'));
      expect(roNames, contains('exec_ssh_command'));
      expect(roNames, isNot(contains('edit_remote_file')));
      expect(roNames, isNot(contains('rollback_remote_file')));
      expect(roNames, isNot(contains('send_terminal_command')));
      final exec = tools.singleWhere((tool) => tool.name == 'exec_ssh_command');
      expect(exec.inputSchema['required'], ['command']);
      expect(exec.annotations.readOnlyHint, isTrue);

      final blockedEdit = await executor.callTool('edit_remote_file', {
        'session_id': sessionId,
        'path': '/etc/my.cnf',
        'purpose': 'Blocked in read-only',
        'content': 'x',
      });
      expect(blockedEdit.isError, isTrue);

      final blockedExec = await executor.callTool('exec_ssh_command', {
        'session_id': sessionId,
        'command': 'systemctl restart mysql',
      });
      expect(blockedExec.isError, isTrue);
      expect(auditLogs.first.status, McpAuditStatus.denied);

      final allowedExec = await executor.callTool('exec_ssh_command', {
        'session_id': sessionId,
        'command': 'uname -a',
      });
      expect(allowedExec.isError, isFalse);
    });

    test('connect_host 支持多级跳板网关链路（含 Page -> SSH -> SSH -> Target）', () async {
      const pageGateway = Host(
        id: 'gw-page',
        name: 'Site Page',
        hostname: 'page.example',
        port: 443,
        gatewayType: GatewayType.page,
        pageClientId: 'site-a',
        pageServerFingerprint: 'fp-page',
      );
      const jump1 = Host(
        id: 'gw-jump-1',
        name: 'Jump 1',
        hostname: '10.1.0.1',
        port: 22,
        username: 'jump1',
        gatewayId: 'gw-page',
      );
      const jump2 = Host(
        id: 'gw-jump-2',
        name: 'Jump 2',
        hostname: '10.1.0.2',
        port: 2222,
        username: 'jump2',
        gatewayId: 'gw-jump-1',
      );
      const chainedTarget = Host(
        id: 'h-chained',
        name: 'chained-app',
        hostname: '10.1.0.10',
        port: 22,
        username: 'app',
        gatewayId: 'gw-jump-2',
      );

      await gateways.save(pageGateway);
      await gateways.savePassword(pageGateway.id, 'page-secret-token');
      await gateways.save(jump1);
      await gateways.savePassword(jump1.id, 'jump1-pass');
      await gateways.save(jump2);
      await gateways.savePassword(jump2.id, 'jump2-pass');
      await hosts.save(chainedTarget);
      await hosts.savePassword(chainedTarget.id, 'app-pass');

      const jump1Key = SshHostKey(
        hostname: '10.1.0.1',
        port: 22,
        keyType: 'ssh-ed25519',
        fingerprint: 'SHA256:jump1-fp',
      );
      const jump2Key = SshHostKey(
        hostname: '10.1.0.2',
        port: 2222,
        keyType: 'ssh-ed25519',
        fingerprint: 'SHA256:jump2-fp',
      );
      const targetKey = SshHostKey(
        hostname: '10.1.0.10',
        port: 22,
        keyType: 'ssh-ed25519',
        fingerprint: 'SHA256:chained-app-fp',
      );
      hostKeys[jump1.id] = jump1Key;
      hostKeys[jump2.id] = jump2Key;
      hostKeys[chainedTarget.id] = targetKey;
      knownHosts
        ..trust(jump1Key)
        ..trust(jump2Key)
        ..trust(targetKey);

      final res = await executor.callTool('connect_host', {
        'host_id': 'h-chained',
      });
      expect(res.isError, isFalse, reason: res.text);
      final chain = sshEngine.lastGateway!.chain;
      expect(chain.map((hop) => hop.host.id), [
        'gw-page',
        'gw-jump-1',
        'gw-jump-2',
      ]);
      expect(chain[0].host.gatewayType, GatewayType.page);
      expect(chain[0].credentials.password, 'page-secret-token');
      expect(chain[1].credentials.password, 'jump1-pass');
      expect(chain[2].credentials.password, 'jump2-pass');

      // 缺少中间跳板凭据时直接返回错误且不发起连接。
      final callsBefore = sshEngine.connectCalls;
      await gateways.clearPassword(jump1.id);
      await hosts.save(
        const Host(
          id: 'h-chained-2',
          name: 'chained-app-2',
          hostname: '10.1.0.11',
          port: 22,
          username: 'app',
          gatewayId: 'gw-jump-2',
        ),
      );
      await hosts.savePassword('h-chained-2', 'app-pass');
      final errRes = await executor.callTool('connect_host', {
        'host_id': 'h-chained-2',
      });
      expect(errRes.isError, isTrue);
      expect(errRes.text, contains('Gateway has no saved credentials'));
      expect(sshEngine.connectCalls, callsBefore);
    });

    test('list_hosts 返回全部协议，SSH 与 SFTP 复用后台通道并拒绝未信任指纹', () async {
      await hosts.save(
        const Host(
          id: 'h-telnet',
          name: 'switch-telnet',
          hostname: '10.0.0.60',
          port: 23,
          username: '',
          serviceType: ServiceType.telnet,
        ),
      );
      final defaultList = await executor.callTool('list_hosts', {});
      expect(defaultList.text, isNot(contains('win-box')));
      expect(defaultList.text, isNot(contains('switch-telnet')));

      final allList = await executor.callTool('list_hosts', {
        'include_all': true,
      });
      expect(allList.isError, isFalse);
      expect(allList.text, isNot(contains('TOP-SECRET-NOTE')));
      expect(allList.text, isNot(contains('prod-ssh-password')));
      final allHosts = _asList(_asMap(jsonDecode(allList.text))['hosts'])
          .map(_asMap)
          .toList();
      expect(allHosts.map((h) => h['protocol']).toSet(), {
        'ssh',
        'rdp',
        'telnet',
      });
      final telnet = allHosts.singleWhere((h) => h['host_id'] == 'h-telnet');
      expect(telnet['hasSavedCredentials'], isTrue);
      expect(telnet['supportsOps'], isFalse);

      final open1 = await executor.callTool('open_service', {
        'host_id': 'h-prod',
      });
      expect(open1.isError, isFalse);
      final opened = _asMap(jsonDecode(open1.text));
      expect(opened['opened'], isTrue);
      expect(opened['ready'], isTrue);
      expect(opened['reused'], isFalse);

      final open2 = await executor.callTool('open_service', {
        'host_id': 'h-prod',
      });
      expect(_asMap(jsonDecode(open2.text))['reused'], isTrue);

      final openSftp = await executor.callTool('open_service', {
        'host_id': 'h-prod',
        'kind': 'fileTransfer',
      });
      final sftp = _asMap(jsonDecode(openSftp.text));
      expect(sftp['kind'], 'fileTransfer');
      expect(sftp['sshExecution'], 'background');
      expect(sftp['session_id'], opened['session_id']);
      expect(sessions.sessions, isEmpty);

      final pending = await executor.callTool('open_service', {
        'host_id': 'h-new',
      });
      expect(pending.isError, isTrue);
      final pendingJson = _asMap(jsonDecode(pending.text));
      expect(pendingJson['opened'], isFalse);
      expect(pendingJson['code'], 'host_key_verification_failed');
      expect(sessions.sessions, isEmpty);

      final changed = await executor.callTool('open_service', {
        'host_id': 'h-changed',
      });
      expect(changed.isError, isTrue);
      expect(changed.text, contains('host_key_verification_failed'));
    });
  });
}
