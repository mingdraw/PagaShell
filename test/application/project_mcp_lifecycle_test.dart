import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/application/projects/project_client.dart';
import 'package:pagashell/application/projects/project_tools.dart';
import 'package:pagashell/domain/projects/code_project.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/infrastructure/ssh/rust_ssh_engine.dart';
import 'package:pagashell/src/rust/frb_generated.dart';

import '../support/code_project_fixture.dart';
import '../support/project_ssh_server.dart';

Future<ProjectToolSession> _startSession(
  ProjectFixture fx, {
  String selector = 'demo',
}) async {
  final project = fx.project(selector: selector);
  await fx.workspace.save(project);
  return ProjectToolSession(await fx.workspace.forAgent(project));
}

extension on ProjectToolSession {
  Future<bool> apply(String id) async =>
      !(await callTool('project_apply', {'change_id': id})).isError;

  Future<ProjectJson> call(String op, [ProjectJson args = const {}]) async {
    final reply = await callTool('project_$op', args);
    expect(reply.isError, false, reason: '$op returned ${reply.text}');
    return jsonDecode(reply.text) as ProjectJson;
  }
}

// Use the process transport when testing the client without a native library.
class _Stdio implements PagaCodeChannel {
  _Stdio(this.process)
    : lines = StreamIterator(
        process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
      );
  final Process process;
  final StreamIterator<String> lines;
  bool closed = false;
  @override
  Future<String> exchange(String frame) async {
    process.stdin.writeln(frame);
    await process.stdin.flush();
    if (!await lines.moveNext()) throw const FormatException();
    return lines.current;
  }

  @override
  Future<void> close() async {
    if (closed) return;
    closed = true;
    await process.stdin.close();
    await lines.cancel();
    await process.exitCode.timeout(
      const Duration(seconds: 5),
      onTimeout: () {
        process.kill();
        return -1;
      },
    );
  }
}

// The optional Unix fixture reuses the Rust test server. It accepts a single
// loopback connection with a fresh host key and a per-test credential.
Future<ProjectFixture> _sshFixture(
  String binary,
  Map<String, String> env,
) async {
  final (:secret, :host, :fingerprint) = await startProjectSshServer(
    binary,
    env,
  );
  SshEngineSession? connection;
  addTearDown(() async => connection?.close());
  return ProjectFixture(
    host: host,
    dial: () async {
      final ssh = await const RustSshEngine().connect(
        host,
        SshCredentials.password(secret),
        verifyHostKey: (key) async => key.fingerprint == fingerprint,
      );
      connection = ssh;
      return (ssh as PagaCodeSource).openPagaCode();
    },
  );
}

void main() {
  test('MCP discovery stays offline and a failed SSH dial is visible and retryable', () async {
    final fx = ProjectFixture()..failure = 'ssh_connect_failed';
    addTearDown(fx.dispose);
    final session = await _startSession(fx);
    expect(session.listTools().map((t) => t.name), contains('project_graph'));
    expect(fx.opens, 0);
    final reply = await session.callTool('project_status', {});
    expect(reply.isError, true);
    expect(reply.text, 'ssh_connect_failed');
    expect(fx.opens, 1);
    expect(fx.sessions.sessions, isEmpty);
    fx.failure = null;
    await Future.wait([session.call('status'), session.call('status')]);
    expect(fx.opens, 2);
    expect(fx.stub.ops, ['hello', 'status', 'status']);
    expect(fx.sessions.sessions, isEmpty);
  });

  test('SSH transport loss reaches the MCP caller without a replay', () async {
    final fx = ProjectFixture();
    addTearDown(fx.dispose);
    final session = await _startSession(fx);
    await session.call('status');
    fx.stub.drop = true;
    final result = await session.callTool('project_status', {});
    expect(result.isError, true);
    expect(result.text, 'connection_lost');
    expect(fx.stub.ops, ['hello', 'status', 'status']);
    expect(fx.opens, 1);
    fx.stub.drop = false;
    await session.call('status');
    expect(fx.opens, 2);
    expect(fx.stub.ops, ['hello', 'status', 'status', 'hello', 'status']);
  });

  for (final closeOwner in [true, false]) {
    test(
      'ending a project MCP session ${closeOwner ? 'cancels its own' : 'preserves another client’s'} pending approval',
      () async {
        final fx = ProjectFixture();
        addTearDown(fx.dispose);
        final owner = await _startSession(fx);
        final other = ProjectToolSession(owner.client);
        final reviewing = Completer<ProjectReview>();
        final approval = Completer<bool>();
        fx.workspace.onReview = (review) {
          reviewing.complete(review);
          return approval.future;
        };
        final pending = owner.apply('pending');
        final review = await reviewing.future.timeout(
          const Duration(seconds: 3),
        );
        (closeOwner ? owner : other).revoke();
        final expired = review.expired;
        approval.complete(true);
        expect(expired, closeOwner);
        expect(await pending.timeout(const Duration(seconds: 3)), !closeOwner);
        expect(fx.stub.ops.contains('apply'), !closeOwner);
        final survivor = closeOwner ? other : owner;
        expect((await survivor.call('status'))['project'], 'demo');
        expect(fx.workspace.clients, hasLength(1));
      },
    );
  }

  test(
    'ending a queued client session drops its write before review',
    () async {
      final fx = ProjectFixture();
      addTearDown(fx.dispose);
      final first = await _startSession(fx);
      await first.client.ensureConnected();
      final second = ProjectToolSession(first.client);
      final reviewing = Completer<ProjectReview>();
      final approval = Completer<bool>();
      fx.workspace.onReview = (review) {
        reviewing.complete(review);
        return approval.future;
      };
      final pending = first.apply('first');
      final review = await reviewing.future.timeout(const Duration(seconds: 3));
      final queued = second.apply('queued');
      second.revoke();
      expect(review.expired, false);
      approval.complete(true);
      expect(await pending, true);
      expect(await queued, false);
      expect(fx.stub.ops, ['hello', 'describe', 'apply']);
      expect((await first.call('status'))['project'], 'demo');
    },
  );

  for (final cause in [
    'disable',
    'remove saved service',
    'exit',
    'edit project',
    'delete project',
  ]) {
    test(
      '$cause disconnects the project and revokes the pending approval',
      () async {
        final fx = ProjectFixture();
        addTearDown(fx.dispose);
        final session = await _startSession(fx);
        final reviewing = Completer<ProjectReview>();
        final approval = Completer<bool>();
        fx.workspace.onReview = (review) {
          reviewing.complete(review);
          return approval.future;
        };
        final pending = session.apply('pending');
        final review = await reviewing.future.timeout(
          const Duration(seconds: 3),
        );
        switch (cause) {
          case 'disable':
            fx.workspace.enabled.value = false;
          case 'remove saved service':
            fx.services.clear();
          case 'exit':
            await fx.workspace.stopForExit();
          case 'delete project':
            await fx.workspace.remove(fx.workspace.projects.single);
          case 'edit project':
            await fx.workspace.save(
              fx.project(
                id: fx.workspace.projects.single.id,
                access: ProjectAccess.view,
              ),
            );
        }
        expect(review.expired, true);
        approval.complete(true);
        expect(await pending.timeout(const Duration(seconds: 3)), false);
        expect(fx.stub.ops, isNot(contains('apply')));
        expect(session.active, false);
        expect((await session.callTool('project_status', {})).isError, true);
        expect(fx.workspace.clients, isEmpty);
      },
    );
  }

  final bin = Platform.environment['PAGACODE_BIN'];
  final library = Platform.environment['PAGASHELL_TEST_NATIVE_LIBRARY'];
  final useSsh = library != null && !Platform.isWindows;
  if (bin != null && useSsh) {
    setUpAll(
      () => RustLib.init(externalLibrary: ExternalLibrary.open(library)),
    );
    tearDownAll(RustLib.dispose);
  }

  Future<ProjectFixture> connect(Map<String, String> env) async {
    final ProjectFixture fx;
    if (useSsh) {
      fx = await _sshFixture(bin!, env);
    } else {
      final proc = await Process.start(bin!, ['serve'], environment: env);
      final channel = _Stdio(proc);
      addTearDown(channel.close);
      fx = ProjectFixture(channel: channel);
    }
    addTearDown(fx.dispose);
    return fx;
  }

  test(
    'project calls with a registered Unicode directory preserve CRLF through edits and rollback',
    () async {
      final tmp = await Directory.systemTemp.createTemp('pagacode-path-');
      addTearDown(() => tmp.delete(recursive: true));
      final root = await Directory('${tmp.path}/示例 项目').create();
      const path = 'src/中文 文件.txt';
      final file = await File('${root.path}/$path').create(recursive: true);
      const text = 'first line\r\n远端读取\r\n';
      await file.writeAsBytes(utf8.encode(text));
      final config = File('${tmp.path}/state/projects.json');
      final env = {'PAGACODE_CONFIG': config.absolute.path};
      final registration = await Process.run(bin!, [
        'register',
        'demo',
        root.absolute.path,
        '--code',
        '--write',
        '--fts',
      ], environment: env);
      expect(registration.exitCode, 0, reason: '${registration.stderr}');
      final cfg = jsonDecode(await config.readAsString()) as ProjectJson;
      final policy = (cfg['projects'] as ProjectJson)['demo'] as ProjectJson;
      // Use the helper's spelling, including the drive letter on Windows.
      final selector = policy['root'] as String;
      final fx = await connect(env);
      final approved = <ProjectTool>[];
      fx.workspace.onReview = (review) async {
        expect(review.caller, ProjectCaller.mcp);
        expect(review.diff, contains('远端更新'));
        approved.add(review.tool);
        return true;
      };
      final session = await _startSession(fx, selector: selector);
      final status = await session.call('status');
      expect(status['project'], 'demo');
      if (RegExp(r'^[A-Za-z]:').hasMatch(selector)) {
        expect(status['os'], 'windows');
      }
      final search = await session.call('search', {
        'kind': 'text',
        'query': '远端读取',
      });
      expect(
        (search['rows'] as List<dynamic>).single,
        containsPair('path', path),
      );
      final read = await session.call('read', {
        'files': [
          {'path': path},
        ],
      });
      final row = (read['files'] as List<dynamic>).single as ProjectJson;
      expect(row['content'], text);
      final preview = await session.call('preview', {
        'files': [
          {
            'path': path,
            'expected_sha256': row['sha256'],
            'edits': [
              {'old_text': '远端读取', 'new_text': '远端更新'},
            ],
          },
        ],
      });
      final change = {'change_id': preview['change_id']};
      expect((await session.call('apply', change))['count'], 1);
      expect(
        await file.readAsBytes(),
        utf8.encode(text.replaceFirst('读取', '更新')),
      );
      expect((await session.call('rollback', change))['count'], 1);
      expect(await file.readAsBytes(), utf8.encode(text));
      expect(approved, [ProjectTool.apply, ProjectTool.rollback]);
    },
    timeout: const Timeout(Duration(minutes: 3)),
    skip: bin == null
        ? 'Set PAGACODE_BIN to a local PagaCode executable'
        : false,
  );

  test(
    'project client via ${useSsh ? 'FRB + SSH' : 'stdio'} and real PagaCode supports search, review, Git, tasks and revocation',
    () async {
      final tmp = await Directory.systemTemp.createTemp('pagacode-mcp-');
      addTearDown(() => tmp.delete(recursive: true));
      final root = await Directory('${tmp.path}/demo code').create();
      final file = File('${root.path}/demo.c');
      const source =
          'int sum(int a,int b){return a+b;}\nint main(void){return sum(1,2);}\n';
      await file.writeAsString(source);
      final config = File('${tmp.path}/state/projects.json');
      final env = {'PAGACODE_CONFIG': config.absolute.path};
      final registration = await Process.run(bin!, [
        'register',
        'demo',
        root.absolute.path,
        '--code',
        '--write',
        '--fts',
      ], environment: env);
      expect(registration.exitCode, 0, reason: '${registration.stderr}');
      final git = Platform.environment['PATH']!
          .split(Platform.isWindows ? ';' : ':')
          .map((d) => File('$d/${Platform.isWindows ? "git.exe" : "git"}'))
          .firstWhere((file) => file.existsSync())
          .absolute
          .path;
      expect(
        (await Process.run(git, [
          'init',
        ], workingDirectory: root.path)).exitCode,
        0,
      );
      final cfg = jsonDecode(await config.readAsString()) as ProjectJson;
      final policy = (cfg['projects'] as ProjectJson)['demo'] as ProjectJson;
      policy['git'] = git;
      policy['tasks'] = {
        'check': {
          'program': git,
          'args': ['--version'],
        },
      };
      final clangd = Platform.environment['PAGACODE_CLANGD'];
      if (clangd != null) {
        policy['languages'] = {
          'c': {
            'program': clangd,
            'args': ['--background-index=false'],
          },
        };
      }
      await config.writeAsString(jsonEncode(cfg));
      final fx = await connect(env);
      final reviewed = <ProjectTool>[];
      fx.workspace.onReview = (request) async {
        expect(request.caller, ProjectCaller.mcp);
        if (request.tool == ProjectTool.apply ||
            request.tool == ProjectTool.rollback) {
          expect(request.diff, contains('a-b'));
        }
        reviewed.add(request.tool);
        return true;
      };
      final session = await _startSession(fx);
      expect(fx.opens, 0);
      expect((await session.call('status'))['project'], 'demo');
      expect(fx.opens, 1);
      final graph = await session.call('graph', {
        'symbol': 'sum',
        'direction': 'in',
        'relation': 'calls',
      });
      expect(jsonEncode(graph['nodes']), contains('main'));
      expect(jsonEncode(graph['edges']), contains('calls'));
      expect(
        (await session.call('graph', {
          'symbol': 'sum',
          'direction': 'in',
          'relation': 'calls',
          'if_result_sha256': graph['result_sha256'],
        }))['unchanged'],
        isTrue,
      );
      expect((await session.call('refresh'))['files'], 1);
      final search = await session.call('search', {
        'kind': 'symbol',
        'query': 'sum',
      });
      expect(
        (search['rows'] as List<dynamic>).single,
        containsPair('path', 'demo.c'),
      );
      final unchanged = await session.call('search', {
        'kind': 'symbol',
        'query': 'sum',
        'if_result_sha256': search['result_sha256'],
      });
      expect(unchanged['unchanged'], true);
      final files = {
        'files': [
          {'path': 'demo.c', 'symbol': 'sum'},
        ],
      };
      final read = await session.call('read', files);
      expect(jsonEncode(read), contains('a+b'));
      expect(await session.call('read', files), read);
      final preview = await session.call('preview', {
        'files': [
          {
            'path': 'demo.c',
            'edits': [
              {'old_text': 'a+b', 'new_text': 'a-b'},
            ],
          },
        ],
      });
      final change = {'change_id': preview['change_id']};
      expect(await file.readAsString(), source);
      expect((await session.call('apply', change))['count'], 1);
      expect(await file.readAsString(), contains('a-b'));
      expect(jsonEncode(await session.call('git_status')), contains('demo.c'));
      expect(
        (await session.call('git_diff', {'path': 'demo.c'}))['diff'],
        contains('a-b'),
      );
      expect((await session.call('rollback', change))['rolled_back'], true);
      expect(await file.readAsString(), source);
      final job = await session.call('task_start', {'name': 'check'});
      final start = Stopwatch()..start();
      while (true) {
        final result = await session.call('task_status', {
          'task_id': job['task_id'],
        });
        if (result['state'] == 'succeeded') break;
        expect(start.elapsed, lessThan(const Duration(seconds: 5)));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect((await session.call('task_list'))['tasks'], hasLength(1));
      if (clangd != null) {
        final hover = await session.call('lsp', {
          'method': 'hover',
          'path': 'demo.c',
          'line': 2,
          'column': 24,
        });
        expect(hover['text'], contains('sum'));
      }
      expect(reviewed, [
        ProjectTool.apply,
        ProjectTool.rollback,
        ProjectTool.taskStart,
        if (clangd != null) ProjectTool.lsp,
      ]);
      policy['writable'] = false;
      await config.writeAsString(jsonEncode(cfg));
      final failed = await session.callTool('project_status', {});
      expect(failed.isError, true);
      expect(fx.workspace.clients, isEmpty);
      expect(session.active, false);
    },
    timeout: const Timeout(Duration(minutes: 3)),
    skip: bin == null
        ? 'Set PAGACODE_BIN to a local PagaCode executable'
        : false,
  );
}
