import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' show RxBool;
import 'package:pagashell/application/ai/agent_controller.dart';
import 'package:pagashell/application/ai/ai_settings_controller.dart';
import 'package:pagashell/application/network/app_connect.dart';
import 'package:pagashell/application/rdp/desktop_tools.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/domain/ai/agent_call_log.dart';
import 'package:pagashell/domain/ai/ai_model.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';

import '../support/agent_ssh_fixture.dart';
import '../support/desktop_fixture.dart';
import '../support/fake_ai_connect.dart';
import '../support/fixture_terminal.dart';
import '../support/in_memory_agent_conversation_repository.dart';
import '../support/in_memory_ai_settings_repository.dart';

class _Engine extends Fake implements SshEngine {}

const _toolId = 'stream-tool';
const _summary = '先查阅说明';
const _opening = '正在查阅';
const _answer = 'SFTP uses its own tab.';

Map<String, Object> _chat(Map<String, Object> delta, [String? finish]) => {
  'choices': [
    {'index': 0, 'delta': delta, 'finish_reason': finish},
  ],
};

Map<String, Object> _block(String type, int index, Map<String, Object> data) =>
    {
      'type': 'content_block_$type',
      'index': index,
      if (type == 'start') 'content_block': data,
      if (type == 'delta') 'delta': data,
    };

Map<String, Object> _response(String text, {bool withTool = false}) => {
  'type': 'response.completed',
  'response': {
    'status': 'completed',
    'output': [
      if (withTool)
        {
          'type': 'reasoning',
          'id': 'rs-stream',
          'summary': [
            {'type': 'summary_text', 'text': _summary},
          ],
          'encrypted_content': 'fixture-encrypted',
        },
      {
        'type': 'message',
        'role': 'assistant',
        'id': withTool ? 'msg-opening' : 'msg-answer',
        'content': [
          {'type': 'output_text', 'text': text},
        ],
      },
      if (withTool)
        {
          'type': 'function_call',
          'id': 'fc-stream',
          'call_id': _toolId,
          'name': 'read_skill',
          'arguments': '{"id":"pagashell"}',
        },
    ],
  },
};

Iterable<Map<String, Object>> _openingEvents(AiApiFormat format) =>
    switch (format) {
      AiApiFormat.openai => [
        _chat({'reasoning_content': _summary}, ''),
        _chat({'content': _opening}),
        _chat({
          'tool_calls': [
            {
              'index': 0,
              'id': _toolId,
              'function': {'name': 'read_skill', 'arguments': '{"id":'},
            },
          ],
        }),
      ],
      AiApiFormat.openaiResponses => [
        {'type': 'response.reasoning_summary_text.delta', 'delta': _summary},
        {'type': 'response.output_text.delta', 'delta': _opening},
      ],
      AiApiFormat.anthropic => [
        _block('start', 0, {'type': 'thinking', 'thinking': ''}),
        _block('delta', 0, {'type': 'thinking_delta', 'thinking': _summary}),
        _block('delta', 0, {
          'type': 'signature_delta',
          'signature': 'fixture-signature',
        }),
        _block('stop', 0, {}),
        _block('start', 1, {'type': 'text', 'text': ''}),
        _block('delta', 1, {'type': 'text_delta', 'text': _opening}),
        _block('stop', 1, {}),
        _block('start', 2, {
          'type': 'tool_use',
          'id': _toolId,
          'name': 'read_skill',
          'input': <String, Object>{},
        }),
        _block('delta', 2, {
          'type': 'input_json_delta',
          'partial_json': '{"id":',
        }),
      ],
      AiApiFormat.gemini => [
        geminiChunk([
          {'text': _summary, 'thought': true},
          {'text': _opening},
          {
            'functionCall': {
              'id': _toolId,
              'name': 'read_skill',
              'args': {'id': 'pagashell'},
            },
            'thoughtSignature': 'fixture-gemini-signature',
          },
        ]),
      ],
    };

Iterable<Map<String, Object>> _finishToolTurn(AiApiFormat format) =>
    switch (format) {
      AiApiFormat.openai => [
        _chat({
          'tool_calls': [
            {
              'index': 0,
              'function': {'arguments': '"pagashell"}'},
            },
          ],
        }),
        _chat({}, 'tool_calls'),
      ],
      AiApiFormat.openaiResponses => [_response(_opening, withTool: true)],
      AiApiFormat.anthropic => [
        _block('delta', 2, {
          'type': 'input_json_delta',
          'partial_json': '"pagashell"}',
        }),
        _block('stop', 2, {}),
        {
          'type': 'message_delta',
          'delta': {'stop_reason': 'tool_use'},
        },
        {'type': 'message_stop'},
      ],
      AiApiFormat.gemini => [
        geminiChunk([
          {
            'functionCall': {
              'name': 'read_skill',
              'args': {'id': 'ssh'},
            },
          },
        ]),
        geminiChunk([], finishReason: 'STOP'),
      ],
    };

Iterable<Map<String, Object>> _answerEvents(AiApiFormat format) =>
    switch (format) {
      AiApiFormat.openai => [
        {
          'id': 'stream-answer',
          ..._chat({'content': _answer.substring(0, 7)}, ''),
        },
        _chat({'content': _answer.substring(7)}),
        {
          'usage': {'total_tokens': 123},
          ..._chat({}, 'stop'),
        },
      ],
      AiApiFormat.openaiResponses => [_response(_answer)],
      AiApiFormat.anthropic => [
        _block('start', 0, {'type': 'text', 'text': ''}),
        _block('delta', 0, {'type': 'text_delta', 'text': _answer}),
        _block('stop', 0, {}),
        {
          'type': 'message_delta',
          'delta': {'stop_reason': 'end_turn'},
        },
        {'type': 'message_stop'},
      ],
      AiApiFormat.gemini => [
        geminiChunk([
          {'text': _answer.substring(0, 7)},
        ]),
        geminiChunk([
          {'text': _answer.substring(7)},
        ]),
        geminiChunk([
          {'text': '', 'thoughtSignature': 'fixture-text-signature'},
        ], finishReason: 'STOP'),
      ],
    };

void _write(HttpResponse response, Iterable<Map<String, Object>> events) {
  for (final event in events) {
    response.write('data: ${jsonEncode(event)}\r\n\r\n');
  }
}

Future<(AgentController, HttpServer)> _fixture(
  AiApiFormat format, {
  Session? target,
  bool useSshTerminal = true,
  List<Map<String, Object?>>? logs,
  void Function(DesktopFixture)? attachDesktop,
}) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final connect = AppConnect(timeout: const Duration(seconds: 5));
  final store = InMemorySecretStore();
  final settings = AiSettingsController(
    repository: InMemoryAiSettingsRepository(),
    secretStore: store,
  );
  final sessions = SessionController(engine: _Engine());
  if (target != null) sessions.sessions.add(target);
  final tools = attachDesktop == null
      ? null
      : (DesktopTools(RxBool(true), sessions)..onInit());
  if (tools != null) attachDesktop!(DesktopFixture(sessions, tools));
  final agent = AgentController(
    desktop: tools,
    onModelCall: (sample, trace) {
      logs?.add(jsonDecode(trace.encode(sample)) as Map<String, Object?>);
    },
    connect: connect,
    settings: settings,
    secretStore: store,
    sessions: sessions,
    conversations: InMemoryAgentConversationRepository(),
  );
  addTearDown(() async {
    agent.onClose();
    tools?.onClose();
    settings.onClose();
    sessions.onClose();
    connect.dispose();
    await server.close(force: true);
  });
  await settings.saveModel(
    name: 'Stream fixture',
    format: format,
    baseUrl: 'http://127.0.0.1:${server.port}',
    model: 'fixture-model',
    apiKey: 'fixture-key',
  );
  if (!useSshTerminal) await settings.setUseSshTerminal(false);
  return (agent, server);
}

Future<void> _waitForPreview(AgentController agent) async {
  final watch = Stopwatch()..start();
  while (watch.elapsed < const Duration(seconds: 3) && agent.busy.value) {
    if (agent.entries.any((entry) => entry.text == _opening)) return;
    await Future<void>.delayed(const Duration(milliseconds: 15));
  }
  fail('响应保持打开时没有看到流式文字：${agent.error.value}');
}

void main() {
  test('desktop 真实流式 HTTP 以 JSON 对象发送图片，工具图像不落日志', () async {
    late DesktopFixture desktop;
    final logs = <Map<String, Object?>>[];
    final (agent, server) = await _fixture(
      AiApiFormat.openai,
      logs: logs,
      attachDesktop: (d) => desktop = d,
    );
    final bodies = <Map<String, dynamic>>[];
    server.listen((req) async {
      bodies.add(
        jsonDecode(await utf8.decoder.bind(req).join()) as Map<String, dynamic>,
      );
      final response = req.response;
      response.headers.contentType = ContentType(
        'text',
        'event-stream',
        charset: 'utf-8',
      );
      if (bodies.length == 1) {
        _write(response, [
          _chat({
            'tool_calls': [
              {
                'index': 0,
                'id': 'screenshot-call',
                'type': 'function',
                'function': {
                  'name': 'desktop_screenshot',
                  'arguments': jsonEncode(desktop.args(DesktopTool.screenshot)),
                },
              },
            ],
          }, 'tool_calls'),
        ]);
      } else {
        _write(response, _answerEvents(AiApiFormat.openai));
      }
      await response.close();
    });
    final sending = agent.send('Look', referencedSessions: [desktop.session]);
    desktop.view.decide(await desktop.prompt(), DesktopGrant.observe);
    await sending.timeout(const Duration(seconds: 6));
    expect(agent.error.value, isNull);
    expect(bodies, hasLength(2));
    final messages = bodies.last['messages'] as List;
    expect(
      messages[messages.length - 2],
      containsPair('tool_call_id', 'screenshot-call'),
    );
    expect(
      jsonEncode(messages.last),
      contains('data:image/png;base64,${DesktopFixture.image}'),
    );
    expect(logs, hasLength(2));
    expect(jsonEncode(logs), isNot(contains(DesktopFixture.image)));
    expect(desktop.view.active, isFalse);
  });

  for (final format in AiApiFormat.values) {
    test('$format 通过真实 HTTP 逐步显示文字，完成后使用工具并继续回复', () async {
      final gemini = format == AiApiFormat.gemini;
      final logs = <Map<String, Object?>>[];
      final (agent, server) = await _fixture(format, logs: logs);
      final finish = Completer<void>();
      final bodies = <Map<String, dynamic>>[];
      server.listen((request) async {
        final response = request.response;
        if (request.method == 'GET') {
          response.headers.contentType = ContentType.json;
          response.write('{"id":"fixture-model","max_tokens":256}');
        } else {
          if (gemini) {
            expect(
              request.uri.path,
              '/v1beta/models/fixture-model:streamGenerateContent',
            );
            expect(request.uri.queryParameters, {'alt': 'sse'});
            expect(request.headers.value('x-goog-api-key'), 'fixture-key');
            expect(request.headers.value('authorization'), isNull);
          }
          bodies.add(
            jsonDecode(await utf8.decoder.bind(request).join())
                as Map<String, dynamic>,
          );
          response.bufferOutput = false;
          response.headers.contentType = ContentType(
            'text',
            'event-stream',
            charset: 'utf-8',
          );
          if (bodies.length == 1) {
            _write(response, _openingEvents(format));
            await response.flush();
            await finish.future;
            _write(response, _finishToolTurn(format));
          } else {
            _write(response, _answerEvents(format));
          }
        }
        await response.close();
      });

      final sending = agent.send('Explain file transfer');
      try {
        await _waitForPreview(agent);
        expect(agent.entries.any((entry) => entry.text == _summary), isTrue);
        expect(
          agent.entries.where((e) => e.kind == AgentEntryKind.tool),
          isEmpty,
        );
        expect(bodies, hasLength(1));
      } finally {
        finish.complete();
        await sending.timeout(const Duration(seconds: 5));
      }
      expect(agent.error.value, isNull);
      expect(
        bodies.map((body) => body['stream']),
        gemini ? [null, null] : [true, true],
      );
      expect(
        agent.entries.where((e) => e.kind == AgentEntryKind.tool),
        hasLength(gemini ? 2 : 1),
      );
      expect(agent.entries.last.text, _answer);
      expect(logs, hasLength(2));
      expect(jsonEncode(logs), isNot(contains('fixture-key')));
      expect(jsonEncode(logs.first), contains(_toolId));
      final last = logs.last['details'] as Map;
      final attempt = (last['attempts'] as List).single as Map;
      expect(attempt['stream'], isTrue);
      expect(attempt['statusCode'], 200);
      expect(jsonEncode(attempt['response']), contains('SFTP'));
      expect(jsonEncode(attempt['response']), contains('own tab.'));
      if (format == AiApiFormat.openai) {
        expect(attempt['response'], containsPair('id', 'stream-answer'));
        expect(
          attempt['response'],
          containsPair('usage', {'total_tokens': 123}),
        );
      }
      expect(attempt.containsKey('partialText'), isFalse);
      final continuation = jsonEncode(bodies.last);
      expect(continuation, contains(_toolId));
      expect(continuation, contains('PagaShell'));
      if (format == AiApiFormat.anthropic) {
        expect(continuation, contains('fixture-signature'));
      } else if (format == AiApiFormat.openaiResponses) {
        expect(continuation, contains('fixture-encrypted'));
      } else if (gemini) {
        final contents = bodies.last['contents'] as List<dynamic>;
        final calls = (contents[1] as Map)['parts'] as List;
        expect(
          (calls[2] as Map)['thoughtSignature'],
          'fixture-gemini-signature',
        );
        expect((calls[3] as Map)['thoughtSignature'], isNull);
        final responseTurn = contents.last as Map;
        expect(responseTurn['role'], 'user');
        final outputs = (responseTurn['parts'] as List<dynamic>)
            .map((dynamic part) => (part as Map)['functionResponse'] as Map)
            .toList();
        expect(outputs.map((output) => output['name']), [
          'read_skill',
          'read_skill',
        ]);
        expect(outputs.map((output) => output['id']), [_toolId, null]);
        expect(
          jsonEncode(outputs[0]),
          contains('PagaShell is a local desktop'),
        );
        expect(
          jsonEncode(outputs[1]),
          contains('Work from the current SSH context'),
        );
        final id = agent.currentConversationId.value!;
        await agent.historySaved;
        agent.clear();
        expect(await agent.openConversation(id), isTrue);
        await agent.send('Follow up');
        expect(agent.error.value, isNull);
        expect(
          jsonEncode(bodies.last['contents']),
          contains('fixture-text-signature'),
        );
      }
    });
  }

  for (final format in [AiApiFormat.openai, AiApiFormat.gemini]) {
    test('$format 流式工具调用使用独立 HTTP 复核，只执行一次并恢复流式回复', () async {
      const command = 'du -sh /srv/* 2>/dev/null | sort -hr | head -n 5';
      const args = {'command': command, 'purpose': 'private diagnostic'};
      final ssh = AgentSshFixture()..onExec = (exec) => exec.finish(code: 0);
      final session = Session(
        id: 'ssh',
        host: const Host(id: 'one', name: 'Node', hostname: 'node.internal'),
        phase: SessionPhase.ready,
        engineSession: ssh,
        terminal: Terminal()..writeText('private screen'),
      );
      final (agent, server) = await _fixture(
        format,
        target: session,
        useSshTerminal: false,
      );
      final gemini = format == AiApiFormat.gemini;
      final bodies = <Map<String, dynamic>>[];
      final paths = <String>[];
      server.listen((request) async {
        paths.add(request.uri.path);
        bodies.add(
          jsonDecode(await utf8.decoder.bind(request).join())
              as Map<String, dynamic>,
        );
        final response = request.response;
        if (bodies.length == 2) {
          response.headers.contentType = ContentType.json;
          final verdict = gemini
              ? geminiReply('READ_ONLY')
              : openAiReply('READ_ONLY');
          response.write(jsonEncode(verdict.body));
        } else {
          response.headers.contentType = ContentType(
            'text',
            'event-stream',
            charset: 'utf-8',
          );
          if (bodies.length == 1) {
            const call = {'id': _toolId, 'name': 'exec_ssh_command'};
            _write(
              response,
              gemini
                  ? [
                      geminiChunk([
                        {
                          'functionCall': {...call, 'args': args},
                          'thoughtSignature': 'private-signature',
                        },
                      ], finishReason: 'STOP'),
                    ]
                  : [
                      _chat({
                        'tool_calls': [
                          {
                            'index': 0,
                            'id': _toolId,
                            'function': {
                              'name': 'exec_ssh_command',
                              'arguments': jsonEncode(args),
                            },
                          },
                        ],
                      }),
                      _chat({}, 'tool_calls'),
                    ],
            );
          } else {
            _write(response, _answerEvents(format));
          }
        }
        await response.close();
      });
      agent.selectAccessMode(AgentAccessMode.approveWrites);
      await agent
          .send('private prompt', referencedSessions: [session])
          .timeout(const Duration(seconds: 5));
      expect(agent.error.value, isNull);
      expect(ssh.execs.single.command, command);
      expect(bodies, hasLength(3));
      if (gemini) {
        expect(paths.first, endsWith(':streamGenerateContent'));
        expect(paths[1], endsWith(':generateContent'));
        expect(paths.last, paths.first);
        expect(jsonEncode(bodies.last), contains('private-signature'));
      } else {
        expect(bodies.map((body) => body['stream']), [true, false, true]);
      }
      final review = jsonEncode(bodies[1]);
      expect(review, contains(command));
      expect(review, isNot(contains('private ')));
      expect(review, isNot(contains('private-signature')));
      expect(review, isNot(contains('node.internal')));
      expect(bodies[1], isNot(contains('tools')));
      expect(jsonEncode(bodies.last), isNot(contains('READ_ONLY')));
      expect(agent.entries.last.text, _answer);
    });

    test('$format 关闭未完成的 SSE 后保留已显示文字，不触发工具调用', () async {
      final logs = <Map<String, Object?>>[];
      final (agent, server) = await _fixture(format, logs: logs);
      server.listen((request) async {
        await request.drain<void>();
        request.response.headers.contentType = ContentType(
          'text',
          'event-stream',
          charset: 'utf-8',
        );
        _write(request.response, _openingEvents(format));
        await request.response.close();
      });

      await agent
          .send('Explain file transfer')
          .timeout(const Duration(seconds: 5));
      expect(agent.error.value, 'AI 回复流意外中断，请重试');
      final partial = agent.entries.singleWhere(
        (entry) => entry.kind == AgentEntryKind.assistant,
      );
      expect(partial.text, _opening);
      expect(partial.requestState.value, AgentRequestState.failed);
      expect(
        logs.single['audit'],
        containsPair('status', CallOutcome.failed.name),
      );
      final details = logs.single['details'] as Map;
      expect(
        (details['attempts'] as List).single,
        containsPair('partialText', _opening),
      );
      expect(
        agent.entries.where((e) => e.kind == AgentEntryKind.tool),
        isEmpty,
      );
    });
  }

  test('停止回复后，迟到的流不会使用工具或影响下一次请求', () async {
    const format = AiApiFormat.openai;
    final (agent, server) = await _fixture(format);
    final finish = Completer<void>();
    final oldResponseDone = Completer<void>();
    var requests = 0;
    server.listen((request) async {
      await request.drain<void>();
      final response = request.response
        ..bufferOutput = false
        ..headers.contentType = ContentType(
          'text',
          'event-stream',
          charset: 'utf-8',
        );
      if (++requests == 1) {
        _write(response, _openingEvents(format));
        await response.flush();
        await finish.future;
        try {
          _write(response, _finishToolTurn(format));
          await response.close();
        } on IOException {
          // The cancelled request may have closed its connection already.
        } finally {
          oldResponseDone.complete();
        }
      } else {
        _write(response, _answerEvents(format));
        await response.close();
      }
    });

    final sending = agent.send('Explain file transfer');
    try {
      await _waitForPreview(agent);
      agent.stop();
      await sending.timeout(const Duration(seconds: 5));
      expect(
        agent.entries.first.requestState.value,
        AgentRequestState.cancelled,
      );
      final partial = agent.entries.singleWhere(
        (entry) => entry.kind == AgentEntryKind.assistant,
      );
      expect(partial.text, _opening);
      expect(partial.requestState.value, AgentRequestState.cancelled);
      await agent.send('Try again').timeout(const Duration(seconds: 5));
    } finally {
      finish.complete();
      await oldResponseDone.future.timeout(const Duration(seconds: 5));
    }
    expect(requests, 2);
    expect(agent.error.value, isNull);
    expect(agent.entries.where((e) => e.kind == AgentEntryKind.tool), isEmpty);
    expect(agent.entries.last.text, _answer);
  });

  test('流式错误保留服务商错误和已接收正文，密钥跨片段回显仍脱敏', () async {
    final logs = <Map<String, Object?>>[];
    final (agent, server) = await _fixture(AiApiFormat.openai, logs: logs);
    server.listen((request) async {
      await request.drain<void>();
      request.response.headers.contentType = ContentType(
        'text',
        'event-stream',
        charset: 'utf-8',
      );
      _write(request.response, [
        _chat({'content': 'partial fixture-'}),
        _chat({'content': 'key'}),
        {
          'error': {'code': 'provider_error', 'message': 'failed: fixture-key'},
        },
      ]);
      await request.response.close();
    });

    await agent.send('check stream').timeout(const Duration(seconds: 5));
    expect(logs.single['audit'], containsPair('status', 'failed'));
    final details = logs.single['details'] as Map;
    final attempt = (details['attempts'] as List).single as Map;
    expect(attempt['partialText'], 'partial [redacted]');
    expect(jsonEncode(attempt['streamError']), contains('provider_error'));
    expect(jsonEncode(logs), isNot(contains('fixture-key')));
  });

  for (final supported in [true, false]) {
    test('流式用量兼容网关 include_usage=$supported，保留 SSE 并读取末尾用量帧', () async {
      final (agent, server) = await _fixture(AiApiFormat.openai);
      final requests = <Map<String, dynamic>>[];
      server.listen((request) async {
        final body = jsonDecode(
          await utf8.decoder.bind(request).join(),
        ) as Map<String, dynamic>;
        requests.add(body);
        final response = request.response;
        if (!supported && body.containsKey('stream_options')) {
          response.statusCode = 422;
          response.headers.contentType = ContentType.json;
          response.write('{"error":"unknown field include_usage"}');
        } else {
          response.headers.contentType = ContentType('text', 'event-stream');
          response.write(
            'data: ${jsonEncode(_chat({'content': _answer}, 'stop'))}\n\n',
          );
          await response.flush();
          if (supported) {
            response.write(
              'data: {"choices":[],"usage":{"prompt_tokens":300,"prompt_tokens_details":{"cached_tokens":120}}}\n\n',
            );
          }
          response.write('data: [DONE]\n\n');
        }
        await response.close();
      });
      for (final question in ['one', 'two']) {
        await agent.send(question).timeout(const Duration(seconds: 5));
        expect(agent.error.value, isNull);
        expect(agent.entries.last.text, _answer);
      }
      expect(requests, hasLength(supported ? 2 : 3));
      expect(requests.every((r) => r['stream'] == true), isTrue);
      expect(requests.first['stream_options'], {'include_usage': true});
      if (supported) {
        expect(agent.inputUsage.value!.cached, 240);
        expect(agent.inputUsage.value!.hitRate, 0.4);
      } else {
        expect(
          requests.skip(1).every((r) => !r.containsKey('stream_options')),
          isTrue,
        );
        expect(agent.inputUsage.value, isNull);
      }
    });
  }

  test('先拒绝流式再拒绝缓存提示时，普通请求可继续且只生成一次', () async {
    final (agent, server) = await _fixture(AiApiFormat.openai);
    await agent.selectActiveModel('gpt-gateway');
    final attempts = <(bool, bool)>[];
    server.listen((request) async {
      final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
      final stream = body['stream'] == true;
      final hint = body.containsKey('prompt_cache_key');
      attempts.add((stream, hint));
      final response = request.response;
      response.headers.contentType = ContentType.json;
      if (stream || hint) {
        response.statusCode = 400;
        response.write(
          jsonEncode({
            'error': stream
                ? 'stream is unsupported'
                : 'unknown prompt_cache_key',
          }),
        );
      } else {
        response.write(jsonEncode(openAiReply('done').body));
      }
      await response.close();
    });
    await agent.send('go').timeout(const Duration(seconds: 5));
    expect(agent.error.value, isNull);
    expect(attempts, [(true, true), (false, true), (false, false)]);
    expect(agent.entries.last.text, 'done');
  });

  test('兼容端点明确拒绝流式请求时退回普通 JSON', () async {
    final logs = <Map<String, Object?>>[];
    final (agent, server) = await _fixture(AiApiFormat.openai, logs: logs);
    final modes = <Object?>[];
    server.listen((request) async {
      final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
      final response = request.response;
      modes.add(body['stream']);
      response.headers.contentType = ContentType.json;
      if (body['stream'] == true) {
        response.statusCode = 400;
        response.write('{"error":{"message":"stream is unsupported"}}');
      } else {
        response.write(
          jsonEncode({
            'choices': [
              {
                'message': {'content': _answer},
                'finish_reason': 'stop',
              },
            ],
          }),
        );
      }
      await response.close();
    });

    await agent
        .send('Explain file transfer')
        .timeout(const Duration(seconds: 5));
    expect(agent.error.value, isNull);
    expect(modes, [true, false]);
    expect(agent.entries.last.text, _answer);
    final details = logs.single['details'] as Map;
    final attempts = (details['attempts'] as List).cast<Map<String, Object?>>();
    expect(attempts.map((attempt) => attempt['stream']), [true, false]);
    expect(attempts.map((attempt) => attempt['statusCode']), [400, 200]);
    expect(
      jsonEncode(attempts.first['response']),
      contains('stream is unsupported'),
    );
    expect(jsonEncode(attempts.last['response']), contains(_answer));
  });

  test('Gemini 网关只提供 generateContent 时使用普通 JSON', () async {
    final (agent, server) = await _fixture(AiApiFormat.gemini);
    final routes = <String>[];
    server.listen((request) async {
      await request.drain<void>();
      routes.add(request.uri.toString());
      final response = request.response..headers.contentType = ContentType.json;
      if (routes.length == 1) {
        response.statusCode = 404;
      } else {
        response.write(
          jsonEncode(
            geminiChunk([
              {'text': _answer},
            ], finishReason: 'STOP'),
          ),
        );
      }
      await response.close();
    });
    await agent.send('Explain file transfer');
    expect(agent.error.value, isNull);
    expect(agent.entries.last.text, _answer);
    expect(routes, [
      '/v1beta/models/fixture-model:streamGenerateContent?alt=sse',
      '/v1beta/models/fixture-model:generateContent',
    ]);
  });

  test(
    'Anthropic 多分片 thinking、signature 与 text 通过 StringBuffer 准确拼接',
    () async {
      final (agent, server) = await _fixture(AiApiFormat.anthropic);
      final bodies = <Map<String, dynamic>>[];
      const chunks = 400;
      final expectedThinking =
          'T0${List.generate(chunks, (i) => 't$i ').join()}';
      final expectedSignature =
          'S0${List.generate(chunks, (i) => 's$i').join()}';
      final expectedText = 'A0${List.generate(chunks, (i) => 'a$i ').join()}';

      server.listen((request) async {
        final response = request.response;
        if (request.method == 'GET') {
          response.headers.contentType = ContentType.json;
          response.write('{"id":"fixture-model","max_tokens":4096}');
        } else {
          bodies.add(
            jsonDecode(await utf8.decoder.bind(request).join())
                as Map<String, dynamic>,
          );
          response.bufferOutput = false;
          response.headers.contentType = ContentType(
            'text',
            'event-stream',
            charset: 'utf-8',
          );
          if (bodies.length == 1) {
            _write(response, [
              _block('start', 0, {
                'type': 'thinking',
                'thinking': 'T0',
                'signature': 'S0',
              }),
              for (var i = 0; i < chunks; i++)
                _block('delta', 0, {
                  'type': 'thinking_delta',
                  'thinking': 't$i ',
                }),
              for (var i = 0; i < chunks; i++)
                _block('delta', 0, {
                  'type': 'signature_delta',
                  'signature': 's$i',
                }),
              _block('stop', 0, {}),
              _block('start', 1, {'type': 'text', 'text': 'A0'}),
              for (var i = 0; i < chunks; i++)
                _block('delta', 1, {'type': 'text_delta', 'text': 'a$i '}),
              _block('stop', 1, {}),
              {
                'type': 'message_delta',
                'delta': {'stop_reason': 'end_turn'},
              },
              {'type': 'message_stop'},
            ]);
          } else {
            _write(response, _answerEvents(AiApiFormat.anthropic));
          }
        }
        await response.close();
      });

      await agent.send('First turn').timeout(const Duration(seconds: 5));
      expect(agent.error.value, isNull);
      expect(
        agent.entries.lastWhere((e) => e.kind == AgentEntryKind.assistant).text,
        expectedText,
      );
      expect(
        agent.entries.lastWhere((e) => e.kind == AgentEntryKind.reasoning).text,
        expectedThinking,
      );

      await agent.send('Second turn').timeout(const Duration(seconds: 5));
      final historyMessages = bodies[1]['messages'] as List<dynamic>;
      final previousAssistant = historyMessages[1] as Map<String, dynamic>;
      final blocks = previousAssistant['content'] as List<dynamic>;
      expect(blocks[0], {
        'type': 'thinking',
        'thinking': expectedThinking,
        'signature': expectedSignature,
      });
    },
  );
}
