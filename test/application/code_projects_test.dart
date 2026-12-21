import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/application/ai/agent_api_codec.dart';
import 'package:pagashell/application/ai/agent_controller.dart';
import 'package:pagashell/application/ai/ai_settings_controller.dart';
import 'package:pagashell/application/projects/project_client.dart';
import 'package:pagashell/application/projects/project_mcp_delegate.dart';
import 'package:pagashell/application/projects/project_response.dart';
import 'package:pagashell/application/projects/project_tools.dart';
import 'package:pagashell/domain/ai/ai_model.dart';
import 'package:pagashell/domain/projects/code_project.dart';
import 'package:pagashell/domain/repositories/settings_repository.dart';
import 'package:pagashell/infrastructure/db/app_database.dart';
import 'package:pagashell/infrastructure/db/drift_code_project_repository.dart';
import 'package:pagashell/infrastructure/db/drift_settings_repository.dart';

import '../support/code_project_fixture.dart';
import '../support/fake_ai_connect.dart';
import '../support/in_memory_agent_conversation_repository.dart';
import '../support/in_memory_ai_settings_repository.dart';

void main() {
  late ProjectFixture fx;
  setUp(() {
    fx = ProjectFixture();
  });
  tearDown(() async => fx.dispose());
  test('Drift preserves the remote code preference and ignores former project ports', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final repo = DriftCodeProjectRepository(db);
    final settings = DriftSettingsRepository(db);
    const flag = ExperimentalFeature.remoteCode;
    expect(await settings.readExperimentalFeature(flag), isTrue);
    await db
        .into(db.appSettings)
        .insertOnConflictUpdate(
          AppSettingsCompanion.insert(
            key: 'experimental_code_projects',
            value: 'false',
          ),
        );
    expect(await settings.readExperimentalFeature(flag), isFalse);
    await settings.saveExperimentalFeature(flag, true);
    expect(await settings.readExperimentalFeature(flag), isTrue);
    await db
        .into(db.appSettings)
        .insertOnConflictUpdate(
          AppSettingsCompanion.insert(
            key: 'experimental_code_projects',
            value: 'true',
          ),
        );
    await settings.saveExperimentalFeature(flag, false);
    expect(await settings.readExperimentalFeature(flag), isFalse);
    final p = await fx.bind();
    expect(
      CodeProject.fromJson({...p.toJson(), 'port': 47555}).toJson(),
      p.toJson(),
    );
    expect(p.toJson(), isNot(contains('port')));
    final token = await fx.workspace.token(p);
    await repo.save([p]);
    final raw = (await db.select(db.appSettings).get())
        .map((row) => row.value)
        .join();
    expect(raw, isNot(contains(token)));
    expect(raw, isNot(contains('"${fx.session.id}"')));
    expect(raw, isNot(contains(fx.stub.text)));
    expect((await repo.read()).single.toJson(), p.toJson());
    expect(CodeProject.validSelector(r'C:\work\app'), true);
    expect(CodeProject.validSelector('/home/dev/project'), true);
    expect(CodeProject.validSelector('../outside'), false);
    expect(
      CodeProject.validSelector('https://user:password@example.org'),
      false,
    );
    expect(
      () => CodeProject.fromJson({...p.toJson(), 'access': 'status'}),
      throwsFormatException,
    );
    await expectLater(repo.save([p, p]), throwsFormatException);
  });

  test('exact range cache uses hashes, verifies changes and respects explicit conditional reads', () async {
    final project = await fx.bind();
    final client = fx.workspace.clients[project.id]!;
    final params = {
      'files': [
        {'path': 'demo.rs', 'max_lines': 3},
      ],
    };
    Future<ProjectJson> read() =>
        client.call('project_read', params, caller: ProjectCaller.mcp);
    final initial = await read();
    expect(await read(), initial);
    expect(jsonEncode(fx.stub.frames.last), contains('if_sha256'));
    expect(jsonEncode(params), isNot(contains('if_sha256')));
    fx.stub
      ..text = 'changed'
      ..sha = 'b' * 64;
    expect(jsonEncode(await read()), contains('changed'));
    final small = await client.call('project_read', {
      'files': [
        {'path': 'demo.rs', 'if_sha256': fx.stub.sha},
      ],
    }, caller: ProjectCaller.agent);
    final row = (small['files'] as List<dynamic>).single as ProjectJson;
    expect(row.containsKey('content'), isFalse);
    expect(row['unchanged'], isTrue);
    fx.stub.errors['read'] = 'policy_changed';
    await expectLater(read(), throwsA(isA<ProjectException>()));
    expect(fx.workspace.clients, isEmpty);
    expect(fx.stub.closed, true);
  });

  test('limited project cannot call legacy SSH, request text or promote privileges', () async {
    final p = await fx.bind(access: ProjectAccess.view, run: false);
    final delegate = ProjectMcpDelegate(fx.workspace.clients[p.id]!);
    expect(
      delegate.listTools().map((tool) => tool.name),
      unorderedEquals([
        'project_status',
        'project_search',
        'project_refresh',
        'project_graph',
        'project_git_status',
      ]),
    );
    for (final name in [
      'project_read',
      'project_preview',
      'project_apply',
      'exec_ssh_command',
      'project_task_start',
      'project_search',
      'hello',
    ]) {
      final r = await delegate.callTool(name, {
        'kind': 'text',
        'writable': true,
      });
      expect(r.isError, true);
    }
    expect(fx.stub.ops, ['hello']);
    expect(
      (await delegate.callTool('project_search', {'kind': 'file'})).isError,
      false,
    );
    delegate.revoke();
    expect(delegate.listTools(), isEmpty);
    expect((await delegate.callTool('project_status', {})).isError, true);
  });

  test(
    'apply requires diff review and cannot run after the MCP grant is revoked',
    () async {
      final p = await fx.bind();
      final client = fx.workspace.clients[p.id]!;
      final delegate = ProjectMcpDelegate(client);
      final arg = {'change_id': 'x'};
      expect(
        (await delegate.callTool('project_apply', arg)).text,
        'approval_denied',
      );
      final started = Completer<ProjectReview>();
      final decide = Completer<bool>();
      fx.workspace.onReview = (request) {
        started.complete(request);
        return decide.future;
      };
      final pending = delegate.callTool('project_apply', arg);
      final review = await started.future;
      expect(review.diff, contains('+new'));
      expect(review.caller, ProjectCaller.mcp);
      delegate.revoke();
      decide.complete(true);
      expect((await pending).isError, true);
      expect(fx.stub.ops, isNot(contains('apply')));
      fx.workspace.onReview = (_) async => true;
      final response = await client.call(
        'project_apply',
        arg,
        caller: ProjectCaller.agent,
      );
      expect(response['count'], 1);
      expect(fx.stub.ops.where((op) => op == 'apply'), hasLength(1));
      await expectLater(
        client.call('project_task_start', {
          'name': 'not-approved',
        }, caller: ProjectCaller.agent),
        throwsA(isA<ProjectException>()),
      );
    },
  );

  test('terminal changes preserve the dedicated channel, feature and project edits revoke it', () async {
    final p = await fx.bind();
    final client = fx.workspace.clients[p.id]!;
    final secret = await fx.workspace.token(p);
    expect(await fx.secrets.read(p.tokenRef), secret);
    expect(fx.sessions.sessions, isEmpty);
    fx.sessions.sessions.add(fx.session);
    fx.sessions.sessions[0] = fx.terminal(ProjectStub());
    fx.sessions.sessions.clear();
    await Future<void>.delayed(Duration.zero);
    expect(client.connected, true);
    expect(fx.stub.closed, false);
    await fx.workspace.connect(p);
    expect(fx.opens, 1);
    fx.workspace.enabled.value = false;
    await Future<void>.delayed(Duration.zero);
    expect(fx.workspace.clients, isEmpty);
    expect(fx.stub.closed, true);
    await expectLater(
      fx.workspace.connect(p),
      throwsA(isA<ProjectException>()),
    );
    fx.workspace.enabled.value = true;
    final edited = fx.project(id: p.id, access: ProjectAccess.view);
    await fx.workspace.save(edited);
    expect(await fx.secrets.read(p.tokenRef), isNull);
    expect(await fx.workspace.token(edited), isNot(secret));
    await fx.workspace.remove(edited);
    expect(fx.workspace.projects, isEmpty);
    expect(await fx.secrets.read(p.tokenRef), isNull);
  });

  test('changing the saved service account revokes the project', () async {
    final p = await fx.bind();
    final client = fx.workspace.clients[p.id]!;
    fx.services[0] = fx.session.host.copyWith(username: 'another-user');
    await Future<void>.delayed(Duration.zero);
    expect(fx.workspace.clients, isEmpty);
    expect(client.connected, isFalse);
    expect(fx.stub.closed, isTrue);
    await expectLater(
      fx.workspace.connect(p),
      throwsA(isA<ProjectException>()),
    );
    expect(fx.stub.ops, ['hello']);
  });

  test('a queued write cannot cross a broken transport', () async {
    final p = await fx.bind();
    final client = fx.workspace.clients[p.id]!;
    final delegate = ProjectMcpDelegate(client);
    fx.stub.drop = true;
    final results = await Future.wait([
      delegate.callTool('project_status', {}),
      delegate.callTool('project_apply', {'change_id': 'queued'}),
    ]);
    expect(results.map((v) => v.text), ['connection_lost', 'connection_lost']);
    expect(fx.stub.ops, ['hello', 'status']);
    expect(client.connected, false);
  });

  test(
    'metadata graph rejects invalid endpoints and extra source fields',
    () async {
      for (final extraSource in [true, false]) {
        final p = await fx.bind(access: ProjectAccess.view);
        final delegate = ProjectMcpDelegate(fx.workspace.clients[p.id]!);
        fx.stub.responses['graph'] = {
          'revision': 'b' * 32,
          'result_sha256': 'c' * 64,
          'resolution': 'syntax',
          'roots': [0],
          'nodes': [
            {
              'path': 'demo.rs',
              'lang': 'rust',
              'name': 'hello',
              'kind': 'fn',
              'line': 1,
              'end_line': 1,
              if (extraSource) 'text': 'secret',
            },
          ],
          'edges': [
            {'from': 0, 'to': extraSource ? 0 : 1, 'line': 1, 'kind': 'calls'},
          ],
          'incomplete': false,
          'truncated': false,
        };
        final result = await delegate.callTool('project_graph', {
          'symbol': 'hello',
        });
        expect(result.isError, true);
        expect(result.text, isNot(contains('secret')));
        expect(fx.workspace.clients, isEmpty);
      }
    },
  );

  test('view rejects source fields in a malformed metadata reply', () async {
    final p = await fx.bind(access: ProjectAccess.view);
    final delegate = ProjectMcpDelegate(fx.workspace.clients[p.id]!);
    fx.stub.responses['search'] = {
      'rows': [
        {'path': 'demo.rs', 'bytes': 12, 'text': 'unexpected source'},
      ],
      'skipped': 0,
      'incomplete': false,
      'revision': 'a' * 32,
      'result_sha256': 'b' * 64,
    };
    final result = await delegate.callTool('project_search', {'kind': 'file'});
    expect(result.isError, true);
    expect(result.text, isNot(contains('unexpected source')));
    expect(fx.stub.closed, true);
    expect(fx.workspace.clients, isEmpty);
  });

  test('a helper cannot change platform mid-session', () async {
    final p = await fx.bind();
    final delegate = ProjectMcpDelegate(fx.workspace.clients[p.id]!);
    fx.stub.responses['status'] = {...fx.stub.info, 'os': 'windows'};
    final result = await delegate.callTool('project_status', {});
    expect(result.isError, isTrue);
    expect(fx.stub.closed, isTrue);
    expect(fx.workspace.clients, isEmpty);
  });

  test('an unrequested unchanged reply cannot populate a code range', () async {
    final p = await fx.bind();
    final delegate = ProjectMcpDelegate(fx.workspace.clients[p.id]!);
    fx.stub.responses['read'] = {
      'files': [
        {
          'path': 'demo.rs',
          'encoding': 'utf-8',
          'unchanged': true,
          'sha256': 'a' * 64,
        },
      ],
    };
    final reply = await delegate.callTool('project_read', {
      'files': [
        {'path': 'demo.rs'},
      ],
    });
    expect(reply.isError, true);
    expect(fx.stub.closed, true);
  });

  test('reply ID mismatch closes the transport and never retries', () async {
    final p = await fx.bind();
    final d = ProjectMcpDelegate(fx.workspace.clients[p.id]!);
    fx.stub.mismatch = true;
    expect((await d.callTool('project_status', {})).isError, true);
    expect(fx.stub.ops, ['hello', 'status']);
    expect(fx.stub.closed, true);
    expect(fx.workspace.clients, isEmpty);
  });

  test('Agent exposes only project tools, rejects injected terminal calls and leaves no project history', () async {
    final p = await fx.bind();
    final history = InMemoryAgentConversationRepository();
    final settings = AiSettingsController(
      repository: InMemoryAiSettingsRepository(),
      secretStore: fx.secrets,
    );
    await settings.saveModel(
      name: 'test',
      format: AiApiFormat.openai,
      baseUrl: 'https://fixture.invalid/v1',
      model: 'custom-model',
      apiKey: 'test-key',
    );
    var step = 0;
    final connect = FakeAiConnect(
      (_) => ++step == 1
          ? openAiReply(
              '',
              calls: [
                {
                  'id': 'read',
                  'type': 'function',
                  'function': {
                    'name': 'project_read',
                    'arguments': jsonEncode({
                      'files': [
                        {'path': 'demo.rs'},
                      ],
                    }),
                  },
                },
                {
                  'id': 'legacy',
                  'type': 'function',
                  'function': {'name': 'exec_ssh_command', 'arguments': '{}'},
                },
              ],
            )
          : openAiReply('answer'),
    );
    final agent = AgentController(
      connect: connect,
      settings: settings,
      secretStore: fx.secrets,
      sessions: fx.sessions,
      conversations: history,
      projects: fx.workspace,
    )..onInit();
    addTearDown(() {
      agent.onClose();
      connect.dispose();
      settings.onClose();
    });
    final client = fx.workspace.clients[p.id]!;
    expect(agent.selectProject(client), true);
    await agent.send('inspect');
    expect(agent.error.value, isNull);
    expect(connect.requests, hasLength(2));
    final request = connect.requests.last.body;
    expect(jsonEncode(request['tools']), isNot(contains('exec_ssh_command')));
    expect(jsonEncode(request['messages']), contains('access_denied'));
    expect(
      jsonEncode(request['messages']),
      isNot(contains('private.internal')),
    );
    expect(jsonEncode(request['messages']), contains('fn hello'));
    expect(fx.stub.ops, ['hello', 'read']);
    await agent.historySaved;
    expect(history.items, isEmpty);
    expect(agent.currentConversationId.value, isNull);
    for (final format in AiApiFormat.values) {
      final model = AiModelConfig(
        id: 'fixture',
        name: 'model',
        format: format,
        baseUrl: 'https://example.invalid',
        model: 'test',
        secretRef: 'fixture-ref',
      );
      final body = AgentApiCodec.request(
        model,
        'project',
        [AgentTurn('user', 'help')],
        anthropicMaxTokens: 1024,
        projectTools: [
          for (final tool in client.capabilities.definitions)
            {
              'name': tool.name,
              'description': tool.description,
              'parameters': tool.inputSchema,
            },
        ],
      );
      expect(jsonEncode(body['tools']), contains('project_read'));
      expect(jsonEncode(body['tools']), isNot(contains('read_remote_file')));
      if (format == AiApiFormat.openaiResponses) {
        expect(body['store'], isFalse);
        final definitions = body['tools']! as List<Map<String, Object>>;
        expect(definitions.every((t) => t['strict'] == false), isTrue);
        final read = definitions.singleWhere(
          (t) => t['name'] == 'project_read',
        );
        final schema = read['parameters']! as Map<String, Object>;
        expect(schema['required'], ['files']);
      }
    }
    await fx.workspace.disconnect(p.id);
    await Future<void>.delayed(Duration.zero);
    expect(agent.project, isNull);
    expect(agent.entries, isEmpty);
    await agent.send('normal chat');
    await agent.historySaved;
    expect(history.items, hasLength(1));
    expect(jsonEncode(connect.requests.last.body), isNot(contains('fn hello')));
  });

  test('authenticated HTTP listener serves just its project and stops on token rotation', () async {
    final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    fx.port = socket.port;
    await socket.close();
    final p = await fx.bind();
    final old = await fx.workspace.token(p);
    await fx.workspace.startMcp(p);
    expect(fx.workspace.serving, contains(p.id));
    final http = HttpClient()..findProxy = (_) => 'DIRECT';
    addTearDown(() => http.close(force: true));
    String? session;
    Future<String> rpc(
      String token,
      String method,
      ProjectJson params, {
      int status = 200,
    }) async {
      final req = await http.postUrl(Uri.parse(fx.workspace.endpointUrl));
      req.persistentConnection = false;
      req.headers.contentType = ContentType.json;
      req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
      if (session != null) req.headers.set('MCP-Session-Id', session!);
      req.write(
        jsonEncode({
          'jsonrpc': '2.0',
          'method': method,
          'id': 1,
          'params': params,
        }),
      );
      final res = await req.close();
      expect(res.statusCode, status);
      session ??= res.headers.value('mcp-session-id');
      return utf8.decoder.bind(res).join();
    }

    await rpc('unrelated', 'ping', {}, status: 401);
    final init = await rpc(old, 'initialize', {
      'protocolVersion': '2025-06-18',
      'capabilities': <String, Object>{},
      'clientInfo': {'name': 'fixture', 'version': '1'},
    });
    expect(init, contains(p.clientName));
    expect(session, isNotNull);
    final tools = await rpc(old, 'tools/list', {});
    expect(tools, contains('project_search'));
    expect(tools, isNot(contains('ssh_command')));
    final result = await rpc(old, 'tools/call', {
      'name': 'project_search',
      'arguments': {'kind': 'file'},
    });
    expect(result, contains('demo.rs'));
    await fx.workspace.resetToken(p);
    expect(fx.workspace.serving, isEmpty);
    expect(await fx.workspace.token(p), isNot(old));
    await fx.workspace.startMcp(p);
    session = null;
    await rpc(old, 'ping', {}, status: 401);
    await fx.workspace.stopForExit();
    expect(fx.workspace.clients, isEmpty);
    expect(fx.workspace.serving, isEmpty);
  });

  test('Agent attaches an unconnected project, narrows tools on demand, and reconnects after connection_lost', () async {
    final p = fx.project();
    await fx.workspace.save(p);
    final client = await fx.workspace.forAgent(p);
    expect(client.connected, isFalse);
    expect(fx.opens, 0);

    final history = InMemoryAgentConversationRepository();
    final settings = AiSettingsController(
      repository: InMemoryAiSettingsRepository(),
      secretStore: fx.secrets,
    );
    await settings.saveModel(
      name: 'test',
      format: AiApiFormat.openai,
      baseUrl: 'https://fixture.invalid/v1',
      model: 'custom-model',
      apiKey: 'test-key',
    );
    var step = 0;
    final connect = FakeAiConnect((_) {
      step++;
      if (step == 1 || step == 3 || step == 5) {
        return openAiReply(
          '',
          calls: [
            {
              'id': 'status-$step',
              'type': 'function',
              'function': {'name': 'project_status', 'arguments': '{}'},
            },
          ],
        );
      }
      return openAiReply('step-$step');
    });
    final agent = AgentController(
      connect: connect,
      settings: settings,
      secretStore: fx.secrets,
      sessions: fx.sessions,
      conversations: history,
      projects: fx.workspace,
    )..onInit();
    addTearDown(() {
      agent.onClose();
      connect.dispose();
      settings.onClose();
    });

    expect(agent.selectProject(client), isTrue);
    await agent.send('inspect');
    expect(agent.error.value, isNull);
    expect(fx.opens, 1);
    expect(client.connected, isTrue);
    expect(fx.stub.ops, ['hello', 'status']);

    Map<String, dynamic> taskStartSchema(int requestIndex) {
      final tools =
          (connect.requests[requestIndex].body['tools'] as List<dynamic>)
              .cast<Map<String, dynamic>>();
      final taskStart = tools.singleWhere(
        (t) =>
            (t['function'] as Map<String, dynamic>)['name'] ==
            'project_task_start',
      );
      final params =
          (taskStart['function'] as Map<String, dynamic>)['parameters']
              as Map<String, dynamic>;
      return (params['properties'] as Map<String, dynamic>)['name']
          as Map<String, dynamic>;
    }

    expect(taskStartSchema(0).containsKey('enum'), isFalse);
    expect(taskStartSchema(1)['enum'], ['check']);

    fx.stub.drop = true;
    await agent.send('check again');
    expect(agent.error.value, isNull);
    expect(client.connected, isFalse);
    expect(client.active, isTrue);
    expect(agent.project, same(client));
    expect(
      jsonEncode(connect.requests[3].body['messages']),
      contains('connection_lost'),
    );

    fx.stub.drop = false;
    await agent.send('reconnect');
    expect(agent.error.value, isNull);
    expect(fx.opens, 2);
    expect(client.connected, isTrue);
    expect(fx.stub.ops, ['hello', 'status', 'status', 'hello', 'status']);
  });

  test(
    'queued call revoked while waiting does not dial a new SSH connection',
    () async {
      final stub = ProjectStub();
      final statusEntered = Completer<void>();
      final statusGate = Completer<void>();
      final closing = Completer<void>();
      final closeGate = Completer<void>();
      final channel = _ClosingGateChannel(
        stub,
        statusEntered,
        statusGate,
        closing,
        closeGate,
      );
      final gateFx = ProjectFixture(channel: channel);
      addTearDown(gateFx.dispose);

      final p = gateFx.project();
      await gateFx.workspace.save(p);
      final client = await gateFx.workspace.forAgent(p);

      final call1 = client.call(
        'project_status',
        {},
        caller: ProjectCaller.agent,
      );
      await statusEntered.future.timeout(const Duration(seconds: 3));

      final call3 = client.call(
        'project_status',
        {},
        caller: ProjectCaller.mcp,
      );
      statusGate.complete();
      await closing.future.timeout(const Duration(seconds: 3));

      var allowSecond = true;
      final call2 = client.call(
        'project_status',
        {},
        caller: ProjectCaller.mcp,
        authorized: () => allowSecond,
      );
      allowSecond = false;
      final assertions = Future.wait<void>([
        expectLater(
          call1,
          throwsA(
            isA<ProjectException>().having(
              (e) => e.code,
              'code',
              'connection_lost',
            ),
          ),
        ),
        expectLater(
          call2,
          throwsA(
            isA<ProjectException>().having(
              (e) => e.code,
              'code',
              'disconnected',
            ),
          ),
        ),
        expectLater(
          call3,
          throwsA(
            isA<ProjectException>().having(
              (e) => e.code,
              'code',
              'connection_lost',
            ),
          ),
        ),
      ]);
      closeGate.complete();
      await assertions;
      expect(gateFx.opens, 1);
    },
  );

  test('ProjectClient validates lsp arguments pre-approval and resets on new fatal config codes', () async {
    final p = await fx.bind();
    final client = fx.workspace.clients[p.id]!;
    var reviewCalls = 0;
    fx.workspace.onReview = (review) async {
      reviewCalls++;
      return true;
    };

    for (final badArgs in [
      <String, Object?>{'method': 'hover', 'path': 'demo.rs'},
      <String, Object?>{
        'method': 'definition',
        'path': 'demo.rs',
        'line': 0,
        'column': 1,
      },
      <String, Object?>{
        'method': 'references',
        'path': 'demo.rs',
        'line': 1,
        'column': '2',
      },
    ]) {
      await expectLater(
        client.call('project_lsp', badArgs, caller: ProjectCaller.agent),
        throwsA(
          isA<ProjectException>().having(
            (e) => e.code,
            'code',
            'invalid_arguments',
          ),
        ),
      );
    }
    expect(reviewCalls, 0);
    expect(fx.stub.ops, ['hello']);

    fx.stub.responses['lsp'] = {
      'rows': [
        {'line': 1, 'column': 2, 'message': 'unused', 'severity': 2},
        {'line': 2, 'column': 1, 'message': 'note', 'severity': null},
      ],
      'omitted': 0,
    };
    final diag = await client.call('project_lsp', {
      'method': 'diagnostic',
      'path': 'demo.rs',
    }, caller: ProjectCaller.agent);
    expect(reviewCalls, 1);
    expect(diag['rows'] as List<dynamic>, hasLength(2));

    for (final code in ['absolute_config_required', 'home_unavailable']) {
      final localFx = ProjectFixture();
      addTearDown(localFx.dispose);
      final proj = await localFx.bind();
      final c = localFx.workspace.clients[proj.id]!;
      localFx.stub.errors['read'] = code;
      await expectLater(
        c.call('project_read', {
          'files': [
            {'path': 'demo.rs'},
          ],
        }, caller: ProjectCaller.mcp),
        throwsA(isA<ProjectException>().having((e) => e.code, 'code', code)),
      );
      expect(localFx.workspace.clients, isEmpty);
      expect(localFx.stub.closed, isTrue);
    }
  });

  test('ProjectResponse validates lsp diagnostic severity and non-diagnostic row fields', () async {
    final p = await fx.bind();
    final caps = fx.workspace.clients[p.id]!.capabilities;
    ProjectResponse.validate(
      'lsp',
      {'method': 'diagnostic', 'path': 'demo.rs'},
      {
        'rows': [
          {'line': 1, 'column': 1, 'message': 'warn', 'severity': 2},
          {'line': 2, 'column': 1, 'message': 'info', 'severity': null},
        ],
        'omitted': 0,
      },
      p,
      caps,
    );
    for (final badSeverity in ['error', -1, true]) {
      expect(
        () => ProjectResponse.validate(
          'lsp',
          {'method': 'diagnostic', 'path': 'demo.rs'},
          {
            'rows': [
              {
                'line': 1,
                'column': 1,
                'message': 'warn',
                'severity': badSeverity,
              },
            ],
            'omitted': 0,
          },
          p,
          caps,
        ),
        throwsFormatException,
      );
    }
    expect(
      () => ProjectResponse.validate(
        'lsp',
        {'method': 'definition', 'path': 'demo.rs', 'line': 1, 'column': 1},
        {
          'rows': [
            {'line': 1, 'column': 1, 'path': 'demo.rs', 'severity': 1},
          ],
          'omitted': 0,
        },
        p,
        caps,
      ),
      throwsFormatException,
    );
  });
}

class _ClosingGateChannel implements PagaCodeChannel {
  _ClosingGateChannel(
    this._stub,
    this._statusEntered,
    this._statusGate,
    this._closing,
    this._closeGate,
  );
  final ProjectStub _stub;
  final Completer<void> _statusEntered;
  final Completer<void> _statusGate;
  final Completer<void> _closing;
  final Completer<void> _closeGate;

  @override
  Future<String> exchange(String frame) async {
    final decoded = jsonDecode(frame) as ProjectJson;
    if (decoded['op'] == 'status') {
      if (!_statusEntered.isCompleted) _statusEntered.complete();
      await _statusGate.future;
      _stub.drop = true;
    }
    return _stub.exchange(frame);
  }

  @override
  Future<void> close() async {
    if (!_closing.isCompleted) _closing.complete();
    await _closeGate.future;
    await _stub.close();
  }
}
