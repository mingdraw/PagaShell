import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/application/projects/project_client.dart';
import 'package:pagashell/application/projects/project_mcp_delegate.dart';
import 'package:pagashell/application/projects/project_tools.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/mcp/mcp_server_transport.dart';
import 'package:pagashell/domain/projects/code_project.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/infrastructure/ssh/rust_ssh_engine.dart';
import 'package:pagashell/src/rust/frb_generated.dart';

import '../support/code_project_fixture.dart';

class _Mcp {
  _Mcp(this.endpoint, this.token);
  final Uri endpoint;
  final String token;
  final _http = HttpClient()..findProxy = (_) => 'DIRECT';
  String? _session;
  int _id = 0;

  static Future<_Mcp> start(
    ProjectFixture fx, {
    String selector = 'demo',
  }) async {
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    fx.port = socket.port;
    await socket.close();
    final p = fx.project(selector: selector);
    await fx.workspace.save(p);
    await fx.workspace.startMcp(p);
    return connect(
      Uri.parse(fx.workspace.endpointUrl),
      await fx.workspace.token(p),
    );
  }

  static Future<_Mcp> connect(Uri endpoint, String token) async {
    final client = _Mcp(endpoint, token);
    addTearDown(() => client._http.close(force: true));
    await client.rpc('initialize', {
      'protocolVersion': '2025-06-18',
      'capabilities': <String, Object>{},
      'clientInfo': {'name': 'PagaCode fixture', 'version': '1'},
    });
    expect(client._session, isNotNull);
    return client;
  }

  Future<void> endSession() async {
    final request = await _request('DELETE');
    final response = await request.close();
    expect(response.statusCode, HttpStatus.noContent);
    await response.drain<void>();
  }

  Future<bool> apply(String id) async {
    try {
      final reply = await rpc('tools/call', {
        'name': 'project_apply',
        'arguments': {'change_id': id},
      });
      return reply['isError'] != true;
    } on IOException {
      return false;
    }
  }

  Future<HttpClientRequest> _request(String method) async {
    final req = await _http.openUrl(method, endpoint);
    req.persistentConnection = false;
    req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
    if (_session != null) req.headers.set('MCP-Session-Id', _session!);
    return req;
  }

  Future<ProjectJson> rpc(String method, ProjectJson params) async {
    final request = await _request('POST');
    request.headers.contentType = ContentType.json;
    request.write(
      jsonEncode({
        'id': ++_id,
        'jsonrpc': '2.0',
        'method': method,
        'params': params,
      }),
    );
    final res = await request.close();
    if (res.statusCode == HttpStatus.unauthorized ||
        res.statusCode == HttpStatus.notFound) {
      await res.drain<void>();
      throw const HttpException('MCP authorization revoked');
    }
    expect(res.statusCode, 200);
    _session ??= res.headers.value('mcp-session-id');
    final body = jsonDecode(await utf8.decoder.bind(res).join()) as ProjectJson;
    expect(body.containsKey('error'), isFalse, reason: '$body');
    return body['result'] as ProjectJson;
  }

  Future<ProjectJson> call(String op, [ProjectJson args = const {}]) async {
    final reply = await rpc('tools/call', {
      'name': 'project_$op',
      'arguments': args,
    });
    expect(reply['isError'], isNot(true), reason: '$op returned $reply');
    final content = (reply['content'] as List<dynamic>).single as ProjectJson;
    return jsonDecode(content['text'] as String) as ProjectJson;
  }

  Future<HttpClientResponse> sse() async {
    final req = await _request('GET');
    req.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');
    final res = await req.close();
    expect(res.statusCode, 200);
    return res;
  }
}

// Signal after the second call has entered the real project queue, so the
// test never has to guess whether the HTTP request arrived before DELETE.
class _ObservedDelegate extends ProjectMcpDelegate {
  _ObservedDelegate(super.client);
  final queued = Completer<void>();

  @override
  Future<McpToolResult> callTool(
    String name,
    Map<String, dynamic> arguments, {
    McpToolSession? clientSession,
  }) {
    final result = super.callTool(
      name,
      arguments,
      clientSession: clientSession,
    );
    if (arguments['change_id'] == 'queued') queued.complete();
    return result;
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
  final secret = CodeProject.randomId(32);
  final process = await Process.start(
    'cargo',
    [
      'test',
      '--manifest-path',
      'rust/Cargo.toml',
      '--locked',
      'flutter_project_ssh_fixture',
      '--',
      '--ignored',
      '--nocapture',
    ],
    environment: {
      ...env,
      'PAGACODE_BIN': File(binary).absolute.path,
      'PAGASHELL_PROJECT_FIXTURE_SECRET': secret,
    },
  );
  final errors = utf8.decoder.bind(process.stderr).join();
  final ready = Completer<RegExpMatch>();
  final marker = RegExp(r'PROJECT_FIXTURE (\d+) (SHA256:\S+)');
  final lines = utf8.decoder
      .bind(process.stdout)
      .transform(const LineSplitter());
  final output = lines.forEach((line) {
    final match = marker.firstMatch(line);
    if (match != null && !ready.isCompleted) ready.complete(match);
  });
  unawaited(
    output.then((_) async {
      if (!ready.isCompleted) ready.completeError(StateError(await errors));
    }),
  );
  addTearDown(() async {
    final code = await process.exitCode.timeout(
      const Duration(seconds: 5),
      onTimeout: () {
        process.kill();
        return -1;
      },
    );
    expect(code, 0, reason: await errors);
  });
  final match = await ready.future.timeout(const Duration(minutes: 2));
  final host = Host(
    id: 'loopback',
    name: 'Fixture',
    hostname: InternetAddress.loopbackIPv4.address,
    port: int.parse(match[1]!),
    username: 'fixture',
  );
  SshEngineSession? connection;
  addTearDown(() async => connection?.close());
  return ProjectFixture(
    host: host,
    dial: () async {
      final ssh = await const RustSshEngine().connect(
        host,
        SshCredentials.password(secret),
        verifyHostKey: (key) async => key.fingerprint == match[2],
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
    final http = await _Mcp.start(fx);
    final tools = await http.rpc('tools/list', {});
    expect(jsonEncode(tools), contains('project_graph'));
    expect(fx.opens, 0);
    final reply = await http.rpc('tools/call', {
      'name': 'project_status',
      'arguments': <String, dynamic>{},
    });
    expect(reply['isError'], true);
    expect(jsonEncode(reply), contains('ssh_connect_failed'));
    expect(fx.opens, 1);
    expect(fx.sessions.sessions, isEmpty);
    fx.failure = null;
    await Future.wait([http.call('status'), http.call('status')]);
    expect(fx.opens, 2);
    expect(fx.stub.ops, ['hello', 'status', 'status']);
    expect(fx.sessions.sessions, isEmpty);
  });

  test('SSH transport loss reaches the MCP caller without a replay', () async {
    final fx = ProjectFixture();
    addTearDown(fx.dispose);
    final http = await _Mcp.start(fx);
    await http.call('status');
    fx.stub.drop = true;
    final result = await http.rpc('tools/call', {
      'name': 'project_status',
      'arguments': <String, dynamic>{},
    });
    expect(result['isError'], true);
    expect(jsonEncode(result), contains('connection_lost'));
    expect(jsonEncode(result), isNot(contains('private endpoint')));
    expect(fx.stub.ops, ['hello', 'status', 'status']);
    expect(fx.opens, 1);
    fx.stub.drop = false;
    await http.call('status');
    expect(fx.opens, 2);
    expect(fx.stub.ops, ['hello', 'status', 'status', 'hello', 'status']);
  });

  for (final closeOwner in [true, false]) {
    test(
      'ending a project MCP session ${closeOwner ? 'cancels its own' : 'preserves another client’s'} pending approval',
      () async {
        final fx = ProjectFixture();
        addTearDown(fx.dispose);
        final owner = await _Mcp.start(fx);
        final other = await _Mcp.connect(owner.endpoint, owner.token);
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
        await (closeOwner ? owner : other).endSession();
        final expired = review.expired;
        approval.complete(true);
        expect(expired, closeOwner);
        expect(await pending.timeout(const Duration(seconds: 3)), !closeOwner);
        expect(fx.stub.ops.contains('apply'), !closeOwner);
        final survivor = closeOwner ? other : owner;
        expect((await survivor.call('status'))['project'], 'demo');
        expect(fx.workspace.serving, hasLength(1));
      },
    );
  }

  test(
    'ending a queued client session drops its write before review',
    () async {
      final fx = ProjectFixture();
      addTearDown(fx.dispose);
      final project = await fx.bind();
      final delegate = _ObservedDelegate(fx.workspace.clients.values.single);
      final token = await fx.workspace.token(project);
      final handle = await fx.factory.start(
        port: 0,
        token: token,
        delegate: delegate,
      );
      addTearDown(handle.close);
      fx.port = handle.port;
      final first = await _Mcp.connect(Uri.parse(fx.endpointUrl), token);
      final second = await _Mcp.connect(first.endpoint, token);
      final reviewing = Completer<ProjectReview>();
      final approval = Completer<bool>();
      fx.workspace.onReview = (review) {
        reviewing.complete(review);
        return approval.future;
      };
      final pending = first.apply('first');
      final review = await reviewing.future.timeout(const Duration(seconds: 3));
      final queued = second.apply('queued');
      await delegate.queued.future.timeout(const Duration(seconds: 3));
      await second.endSession();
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
    'changePort',
    'resetToken',
  ]) {
    test(
      '$cause closes active project SSE and revokes the pending HTTP approval',
      () async {
        final fx = ProjectFixture();
        addTearDown(fx.dispose);
        final http = await _Mcp.start(fx);
        final sse = await http.sse();
        final done = utf8.decoder.bind(sse).join();
        final reviewing = Completer<ProjectReview>();
        final approval = Completer<bool>();
        fx.workspace.onReview = (review) {
          reviewing.complete(review);
          return approval.future;
        };
        final pending = http.apply('pending');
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
          case 'resetToken':
            await fx.workspace.resetToken(fx.workspace.projects.single);
          case 'changePort':
            final probe = await ServerSocket.bind(
              InternetAddress.loopbackIPv4,
              0,
            );
            final next = probe.port;
            await probe.close();
            await fx.factory.changePort(next, () async => fx.port = next);
        }
        expect(
          await done.timeout(const Duration(seconds: 3)),
          contains(': connected'),
        );
        expect(review.expired, true);
        approval.complete(true);
        expect(await pending.timeout(const Duration(seconds: 3)), false);
        expect(fx.stub.ops, isNot(contains('apply')));
        await expectLater(http.rpc('ping', {}), throwsA(isA<IOException>()));
        if (cause == 'resetToken') {
          expect(fx.workspace.serving, isEmpty);
          expect(fx.workspace.clients.values.single.connected, isTrue);
          final project = fx.workspace.projects.single;
          final token = await fx.workspace.token(project);
          expect(token, isNot(http.token));
          await fx.workspace.startMcp(project);
          await expectLater(http.rpc('ping', {}), throwsA(isA<IOException>()));
          final replacement = await _Mcp.connect(http.endpoint, token);
          expect((await replacement.call('status'))['project'], 'demo');
          return;
        }
        if (cause == 'changePort') {
          expect(fx.workspace.serving, hasLength(1));
          expect(fx.workspace.clients.values.single.connected, isTrue);
          final moved = _Mcp(Uri.parse(fx.endpointUrl), http.token);
          addTearDown(() => moved._http.close(force: true));
          expect((await moved.call('status'))['project'], 'demo');
          return;
        }
        expect(fx.workspace.serving, isEmpty);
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
    'HTTP MCP with a registered Unicode directory preserves CRLF through edits and rollback',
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
      final http = await _Mcp.start(fx, selector: selector);
      final status = await http.call('status');
      expect(status['project'], 'demo');
      if (RegExp(r'^[A-Za-z]:').hasMatch(selector)) {
        expect(status['os'], 'windows');
      }
      final search = await http.call('search', {
        'kind': 'text',
        'query': '远端读取',
      });
      expect(
        (search['rows'] as List<dynamic>).single,
        containsPair('path', path),
      );
      final read = await http.call('read', {
        'files': [
          {'path': path},
        ],
      });
      final row = (read['files'] as List<dynamic>).single as ProjectJson;
      expect(row['content'], text);
      final preview = await http.call('preview', {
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
      expect((await http.call('apply', change))['count'], 1);
      expect(
        await file.readAsBytes(),
        utf8.encode(text.replaceFirst('读取', '更新')),
      );
      expect((await http.call('rollback', change))['count'], 1);
      expect(await file.readAsBytes(), utf8.encode(text));
      expect(approved, [ProjectTool.apply, ProjectTool.rollback]);
    },
    timeout: const Timeout(Duration(minutes: 3)),
    skip: bin == null
        ? 'Set PAGACODE_BIN to a local PagaCode executable'
        : false,
  );

  test(
    'HTTP MCP via ${useSsh ? 'FRB + SSH' : 'stdio'} and real PagaCode supports search, review, Git, tasks and revocation',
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
      final http = await _Mcp.start(fx);
      expect(fx.opens, 0);
      expect((await http.call('status'))['project'], 'demo');
      expect(fx.opens, 1);
      final graph = await http.call('graph', {
        'symbol': 'sum',
        'direction': 'in',
        'relation': 'calls',
      });
      expect(jsonEncode(graph['nodes']), contains('main'));
      expect(jsonEncode(graph['edges']), contains('calls'));
      expect(
        (await http.call('graph', {
          'symbol': 'sum',
          'direction': 'in',
          'relation': 'calls',
          'if_result_sha256': graph['result_sha256'],
        }))['unchanged'],
        isTrue,
      );
      expect((await http.call('refresh'))['files'], 1);
      final search = await http.call('search', {
        'kind': 'symbol',
        'query': 'sum',
      });
      expect(
        (search['rows'] as List<dynamic>).single,
        containsPair('path', 'demo.c'),
      );
      final unchanged = await http.call('search', {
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
      final read = await http.call('read', files);
      expect(jsonEncode(read), contains('a+b'));
      expect(await http.call('read', files), read);
      final preview = await http.call('preview', {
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
      expect((await http.call('apply', change))['count'], 1);
      expect(await file.readAsString(), contains('a-b'));
      expect(jsonEncode(await http.call('git_status')), contains('demo.c'));
      expect(
        (await http.call('git_diff', {'path': 'demo.c'}))['diff'],
        contains('a-b'),
      );
      expect((await http.call('rollback', change))['rolled_back'], true);
      expect(await file.readAsString(), source);
      final job = await http.call('task_start', {'name': 'check'});
      final start = Stopwatch()..start();
      while (true) {
        final result = await http.call('task_status', {
          'task_id': job['task_id'],
        });
        if (result['state'] == 'succeeded') break;
        expect(start.elapsed, lessThan(const Duration(seconds: 5)));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect((await http.call('task_list'))['tasks'], hasLength(1));
      if (clangd != null) {
        final hover = await http.call('lsp', {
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
      try {
        final failed = await http.rpc('tools/call', {
          'name': 'project_status',
          'arguments': <String, dynamic>{},
        });
        expect(failed['isError'], true);
      } on IOException {
        // Revocation also closes the active listener.
      }
      expect(fx.workspace.clients, isEmpty);
      expect(fx.workspace.serving, isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 3)),
    skip: bin == null
        ? 'Set PAGACODE_BIN to a local PagaCode executable'
        : false,
  );
}
