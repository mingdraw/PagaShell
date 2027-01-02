import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/projects/code_projects_controller.dart';
import 'package:pagashell/application/projects/project_client.dart';
import 'package:pagashell/application/projects/project_connector.dart';
import 'package:pagashell/application/projects/project_tools.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/mcp/mcp_server_transport.dart';
import 'package:pagashell/domain/projects/code_node.dart';
import 'package:pagashell/domain/projects/code_project.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';

import 'fixture_terminal.dart';

class _Engine extends Fake implements SshEngine {}

class MemoryNodes implements CodeNodeRepository {
  List<CodeNode> list = [];
  bool failSave = false;
  @override
  Future<List<CodeNode>> read() async => list;
  @override
  Future<void> save(List<CodeNode> nodes) async {
    if (failSave) throw StateError('test write failed');
    list = List.of(nodes);
  }
}

class MemoryProjects implements CodeProjectRepository {
  List<CodeProject> list = [];
  @override
  Future<List<CodeProject>> read() async => list;
  @override
  Future<void> save(List<CodeProject> projects) async =>
      list = List.of(projects);
}

class ProjectFixture implements ProjectConnector {
  ProjectFixture({
    this.channel,
    this.dial,
    Host? host,
    Future<void> Function(String)? syncCodeNodeSecrets,
  }) : assert(dial == null || channel == null) {
    workspace = CodeProjectsController(
      enabled: true.obs,
      sessions: sessions,
      connector: this,
      repository: repo,
      nodeRepository: nodeRepo,
      secretStore: secrets,
      syncCodeNodeSecrets: syncCodeNodeSecrets,
    )..onStart();
    session = terminal(ProjectStub(), host: host);
    services.add(session.host);
  }
  final PagaCodeChannel? channel;
  final Future<PagaCodeChannel> Function()? dial;
  String? failure;
  int opens = 0;
  @override
  final RxList<Host> services = <Host>[].obs;
  @override
  Worker watch(void Function() changed) => ever(services, (_) => changed());
  @override
  Future<PagaCodeChannel> open(
    CodeProject project, {
    required Future<void> cancelled,
    ProjectTrust? trust,
  }) async {
    opens++;
    if (failure case final String error) throw ProjectException(error);
    if (!services.any(
      (h) => h.id == project.hostId && h.address == project.address,
    )) {
      throw const ProjectException('ssh_service_changed');
    }
    return dial == null ? channel ?? stub : await dial!();
  }

  final sessions = SessionController(engine: _Engine());
  final repo = MemoryProjects();
  final nodeRepo = MemoryNodes();
  final secrets = InMemorySecretStore();
  final stub = ProjectStub();
  late final CodeProjectsController workspace;
  late final Session session;

  Session terminal(
    PagaCodeChannel channel, {
    SshEngineSession? ssh,
    Host? host,
  }) => Session(
    id: 'tab',
    host:
        host ??
        const Host(
          id: 'server',
          name: 'Demo',
          hostname: 'private.internal',
          username: 'developer',
        ),
    phase: SessionPhase.ready,
    engineSession: ssh ?? ProjectSsh(channel),
    terminal: Terminal(onOutput: (_) {}),
  );

  CodeProject project({
    ProjectAccess access = ProjectAccess.code,
    bool run = true,
    String? id,
    String selector = 'demo',
  }) => CodeProject(
    id: id ?? CodeProject.randomId(),
    name: 'Demo',
    hostId: session.host.id,
    address: session.address,
    selector: selector,
    access: access,
    writable: access == ProjectAccess.code,
    run: run,
  );
  Future<CodeProject> bind({
    ProjectAccess access = ProjectAccess.code,
    bool run = true,
    String selector = 'demo',
  }) async {
    final p = project(access: access, run: run, selector: selector);
    await workspace.save(p);
    await workspace.connect(p);
    return p;
  }

  Future<void> dispose() async {
    await workspace.stopForExit();
    workspace.onClose();
    sessions.onClose();
  }
}

/// Exercise the local project client and review UI with a cancellable caller.
/// The actual MCP transport and command routing are tested in Rust.
class ProjectToolSession implements McpToolSession {
  ProjectToolSession(this.client);

  final ProjectClient client;
  final _listeners = <void Function()>{};
  bool _closed = false;

  @override
  bool get active => !_closed && client.active;

  @override
  void Function() onClose(void Function() listener) {
    if (!active) {
      listener();
    } else {
      _listeners.add(listener);
    }
    return () => _listeners.remove(listener);
  }

  void revoke() {
    _closed = true;
    for (final listener in _listeners.toList()) {
      listener();
    }
    _listeners.clear();
  }

  List<McpToolDefinition> listTools() =>
      active ? client.capabilities.definitions : const [];

  Future<McpToolResult> callTool(String name, ProjectJson args) async {
    try {
      final value = await client.call(
        name,
        args,
        caller: ProjectCaller.mcp,
        clientSession: this,
        authorized: () => active,
      );
      return McpToolResult(
        text: jsonEncode(value),
        isError: value['error'] != null,
      );
    } on ProjectException catch (error) {
      return McpToolResult(text: error.code, isError: true);
    }
  }
}

class ProjectSsh extends Fake implements SshEngineSession, PagaCodeSource {
  ProjectSsh(this.channel);
  final PagaCodeChannel channel;
  @override
  Future<PagaCodeChannel> openPagaCode() async => channel;
  int closed = 0;
  @override
  Future<void> close() async => closed++;
}

class ProjectEngine extends Fake implements SshEngine {
  ProjectEngine(this.channel);
  final ProjectStub channel;
  final authenticated = <ProjectSsh>[];
  final attempts = <Host>[];
  String fingerprint = 'SHA256:test';
  SshGateway? gatewayUsed;
  bool simulateFailure = false;

  @override
  Future<SshEngineSession> connect(
    Host host,
    SshCredentials credentials, {
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
  }) async {
    attempts.add(host);
    gatewayUsed = gateway;
    if (simulateFailure) throw StateError('private endpoint');
    for (final h in [...?gateway?.chain.map((g) => g.host), host]) {
      if (!await verifyHostKey!(
        SshHostKey(
          hostname: h.hostname,
          port: h.port,
          keyType: 'ssh-ed25519',
          fingerprint: fingerprint,
        ),
      )) {
        throw const SshEngineException('untrusted');
      }
    }
    final session = ProjectSsh(channel);
    authenticated.add(session);
    return session;
  }
}

class ProjectStub implements PagaCodeChannel {
  bool closed = false;
  bool mismatch = false;
  bool drop = false;
  String sha = 'a' * 64;
  String text = 'fn hello() {}';
  final frames = <ProjectJson>[];
  final responses = <String, ProjectJson>{};
  final errors = <String, String>{};
  late ProjectJson info;
  List<Object?> get ops => frames.map((r) => r['op']).toList();

  @override
  Future<void> close() async => closed = true;
  @override
  Future<String> exchange(String raw) async {
    final frame = jsonDecode(raw) as ProjectJson;
    frames.add(frame);
    final args = frame['args'] as ProjectJson;
    final op = frame['op'] as String;
    if (drop) throw StateError('private endpoint');
    if (op == 'hello') {
      final selector = args['project'] as String;
      final windows = RegExp(r'^[A-Za-z]:[\\/]').hasMatch(selector);
      info = {
        ...args,
        'project': RegExp(r'^[a-zA-Z0-9_-]{1,64}$').hasMatch(selector)
            ? selector
            : 'demo',
        'os': windows ? 'windows' : 'linux',
        'arch': 'x86_64',
        'index': 'memory',
        'version': '0.1.0',
        'git': args['access'] != 'status',
        'graph': args['access'] != 'status',
        'tasks': ifRun(args, ['check']),
        'languages': args['access'] == 'code'
            ? ifRun(args, ['rust'])
            : <String>[],
      }..remove('run');
    }
    final result =
        responses[op] ??
        switch (op) {
          'hello' || 'status' => info,
          'read' => {
            'files': [
              for (final file
                  in (args['files'] as List<dynamic>).cast<ProjectJson>())
                {
                  'path': file['path'],
                  'sha256': sha,
                  'encoding': file['encoding'] ?? 'utf-8',
                  if (file['if_sha256'] != sha)
                    'start_line': file['start_line'] ?? 1,
                  if (file['if_sha256'] == sha)
                    'unchanged': true
                  else
                    'content': text,
                },
            ],
          },
          'describe' => {
            'applied': false,
            'files': ['demo.rs'],
            'diff': '-old\n+new',
          },
          'search' => {
            'revision': 'e' * 32,
            'result_sha256': 'f' * 64,
            'rows': [
              {'path': 'demo.rs', 'bytes': 33},
            ],
            'skipped': 0,
            'incomplete': false,
          },
          'apply' => {
            'change_id': args['change_id'],
            'rolled_back': false,
            'count': 1,
            'files': ['demo.rs'],
          },
          'task_list' => {'tasks': <ProjectJson>[]},
          _ => <String, dynamic>{},
        };
    return jsonEncode({
      'id': mismatch ? -1 : frame['id'],
      if (errors[op] != null) 'error': errors[op] else 'result': result,
    });
  }

  List<String> ifRun(ProjectJson args, List<String> values) =>
      args['run'] == true ? values : const [];
}
