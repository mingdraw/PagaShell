import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/projects/code_projects_controller.dart';
import 'package:pagashell/application/projects/project_tools.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/mcp/mcp_models.dart';
import 'package:pagashell/domain/mcp/mcp_server_transport.dart';
import 'package:pagashell/domain/projects/code_project.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/infrastructure/mcp/local_mcp_http_server.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';

import 'fixture_terminal.dart';

class _Engine extends Fake implements SshEngine {}

class MemoryProjects implements CodeProjectRepository {
  List<CodeProject> list = [];
  @override
  Future<List<CodeProject>> read() async => list;
  @override
  Future<void> save(List<CodeProject> projects) async =>
      list = List.of(projects);
}

class ProjectFixture implements ProjectMcpHost {
  ProjectFixture({
    ProjectMcpHost? mcp,
    PagaCodeChannel? channel,
    SshEngineSession? ssh,
    Host? host,
  }) : assert(ssh == null || channel == null) {
    workspace = CodeProjectsController(
      enabled: true.obs,
      sessions: sessions,
      repository: repo,
      secrets: secrets,
      mcp: mcp ?? this,
    )..onStart();
    session = terminal(channel ?? stub, ssh: ssh, host: host);
    sessions.sessions.add(session);
  }
  final sessions = SessionController(engine: _Engine());
  final repo = MemoryProjects();
  final secrets = InMemorySecretStore();
  final stub = ProjectStub();
  final factory = LocalMcpServerFactory();
  int port = McpServerConfig.defaultPort;
  @override
  String get endpointUrl => McpServerConfig(port: port).endpointUrl;
  @override
  Future<McpServerHandle> registerProject({
    required String token,
    required McpServerDelegate delegate,
  }) => factory.start(port: port, token: token, delegate: delegate);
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
    await workspace.connect(p, session);
    return p;
  }

  Future<void> dispose() async {
    await workspace.stopForExit();
    workspace.onClose();
    sessions.onClose();
  }
}

class ProjectSsh extends Fake implements SshEngineSession, PagaCodeSource {
  ProjectSsh(this.channel);
  final PagaCodeChannel channel;
  @override
  Future<PagaCodeChannel> openPagaCode() async => channel;
  @override
  Future<void> close() async {}
}

class ProjectStub implements PagaCodeChannel {
  bool closed = false;
  bool mismatch = false;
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
