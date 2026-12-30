import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/ai/agent_api_codec.dart';
import 'package:pagashell/application/ai/agent_context.dart';
import 'package:pagashell/application/ai/agent_controller.dart';
import 'package:pagashell/application/ai/ai_settings_controller.dart';
import 'package:pagashell/application/ai/remote_code_schema.dart';
import 'package:pagashell/application/ai/remote_code_tools.dart';
import 'package:pagashell/application/call_statistics.dart';
import 'package:pagashell/application/rdp/desktop_tools.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/domain/ai/agent_conversation.dart';
import 'package:pagashell/domain/ai/ai_model.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/ssh/agent_ops.dart';
import 'package:pagashell/domain/ssh/server_status.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';

import '../support/agent_ssh_fixture.dart';
import '../support/desktop_fixture.dart';
import '../support/fake_ai_connect.dart';
import '../support/fixture_terminal.dart';
import '../support/in_memory_agent_conversation_repository.dart';
import '../support/in_memory_ai_settings_repository.dart';

class _Engine extends Fake implements SshEngine {}

class _ControlledHistory extends InMemoryAgentConversationRepository {
  Future<List<AgentConversationSummary>>? pendingRead;
  final pendingBodies = <String, Future<AgentConversation?>>{};
  final bodyReads = <String>[];
  Future<void>? pendingSave;
  Future<void>? pendingDelete;

  @override
  Future<List<AgentConversationSummary>> readSummaries() =>
      pendingRead ?? super.readSummaries();

  @override
  Future<AgentConversation?> read(String id) {
    bodyReads.add(id);
    return pendingBodies[id] ?? super.read(id);
  }

  @override
  Future<void> save(AgentConversation conversation) async {
    await pendingSave;
    await super.save(conversation);
  }

  @override
  Future<void> remove(String id) async {
    await pendingDelete;
    await super.remove(id);
  }
}

class _CountingHistory extends _ControlledHistory {
  int saves = 0;

  @override
  Future<void> save(AgentConversation conversation) async {
    saves++;
    await super.save(conversation);
  }
}

class _SshSession extends Fake implements SshEngineSession, ServerStatusSource {
  int reads = 0;
  @override
  Future<ServerStatusSample> readServerStatus({
    ServerStatusSample? previous,
  }) async {
    reads++;
    return const ServerStatusSample(
      uptimeSeconds: 100,
      memoryTotal: 8000,
      memoryAvailable: 4000,
      filesystems: [],
      network: {},
      disks: {},
    );
  }

  @override
  Future<void> close() async {}
}

void main() {
  Future<
    ({
      AgentController agent,
      SessionController sessions,
      AiSettingsController settings,
      InMemoryAgentConversationRepository history,
      DesktopFixture? desktop,
    })
  >
  setup(
    FakeAiConnect connect, {
    AiApiFormat format = AiApiFormat.openai,
    String model = 'custom-model',
    int? maxInputTokens,
    String baseUrl = 'https://api.test/v1',
    bool autoTitle = false,
    InMemoryAgentConversationRepository? history,
    InMemoryAiSettingsRepository? preferences,
    RxBool? remoteDevelopment,
    RxBool? desktopControl,
    FakeDesktopText? recognizer,
    void Function(CallSample)? onModelCall,
    void Function(AgentCallTrace)? onTrace,
    Future<void> Function()? flushModelCalls,
  }) async {
    final store = InMemorySecretStore();
    final settings = AiSettingsController(
      repository: preferences ?? InMemoryAiSettingsRepository(),
      secretStore: store,
    );
    await settings.saveModel(
      name: 'test',
      format: format,
      baseUrl: baseUrl,
      model: model,
      apiKey: 'private-test-key',
      cachedModels: maxInputTokens == null ? null : [model],
      cachedInputLimits: maxInputTokens == null
          ? null
          : {model: maxInputTokens},
    );
    final sessions = SessionController(engine: _Engine());
    final desktop = desktopControl == null
        ? null
        : (DesktopTools(desktopControl, sessions, textRecognizer: recognizer)
            ..onInit());
    final code = remoteDevelopment == null
        ? null
        : (RemoteCodeTools(remoteDevelopment, sessions)..onInit());
    final conversations = history ?? InMemoryAgentConversationRepository();
    final agent = AgentController(
      shouldNameConversations: () => autoTitle,
      onModelCall: (sample, trace) {
        onTrace?.call(trace);
        onModelCall?.call(sample);
      },
      flushModelCalls: flushModelCalls,
      remoteCode: code,
      desktop: desktop,
      connect: connect,
      settings: settings,
      secretStore: store,
      sessions: sessions,
      conversations: conversations,
    );
    addTearDown(() {
      agent.onClose();
      code?.onClose();
      desktop?.onClose();
      sessions.onClose();
      connect.dispose();
      settings.onClose();
    });
    return (
      agent: agent,
      sessions: sessions,
      settings: settings,
      history: conversations,
      desktop: desktop == null ? null : DesktopFixture(sessions, desktop),
    );
  }

  Future<List<AiAvailableModel>> loadModels(AgentController agent) {
    final model = agent.currentModel!;
    return agent.fetchModels(
      format: model.format,
      baseUrl: model.baseUrl,
      modelConfigId: model.id,
    );
  }

  Session terminal(
    String id,
    List<String> written, {
    SshEngineSession? engine,
  }) => Session(
    id: id,
    host: Host(
      id: id,
      name: 'Host $id',
      hostname: '$id.internal',
      username: 'sensitive-user',
      note: 'secret-note',
    ),
    phase: SessionPhase.ready,
    engineSession: engine ?? _SshSession(),
    terminal: Terminal(onOutput: written.add),
  );

  Map<String, Object> tool(
    String name,
    Map<String, Object> args, {
    String id = 'call-1',
  }) => {
    'id': id,
    'type': 'function',
    'function': {'name': name, 'arguments': jsonEncode(args)},
  };

  Future<AgentCommandProposal> pendingCommand(AgentController agent) async {
    for (var attempt = 0; attempt < 100; attempt++) {
      final proposal = agent.entries
          .where(
            (entry) => entry.command?.state.value == AgentCommandState.pending,
          )
          .firstOrNull
          ?.command;
      if (proposal != null) return proposal;
      await Future<void>.delayed(Duration.zero);
    }
    throw StateError('No pending command');
  }

  Future<AgentFileChangeProposal> pendingFile(AgentController agent) async {
    for (var attempt = 0; attempt < 100; attempt++) {
      final proposal = agent.entries
          .where(
            (entry) =>
                entry.fileChange?.state.value == AgentFileChangeState.pending,
          )
          .firstOrNull
          ?.fileChange;
      if (proposal != null) return proposal;
      await Future<void>.delayed(Duration.zero);
    }
    throw StateError('No pending file change');
  }

  test('逐次统计对话模型请求，排除连接测试和工具执行，记录模型失败', () async {
    final samples = <CallSample>[];
    final traces = <AgentCallTrace>[];
    var flushed = false;
    var posts = 0;
    final app = await setup(
      FakeAiConnect(
        (_) => switch (++posts) {
          2 => openAiReply('', calls: [tool('get_workspace_context', {})]),
          4 => const Response<dynamic>(statusCode: 503),
          _ => openAiReply('ok'),
        },
      ),
      onModelCall: samples.add,
      onTrace: traces.add,
      flushModelCalls: () async {
        flushed = true;
      },
    );
    await app.agent.testConnection(app.agent.currentModel!);
    expect(samples, isEmpty);
    expect(traces, isEmpty);
    await app.agent.send('check');
    expect(samples.map((s) => s.outcome), [
      CallOutcome.success,
      CallOutcome.success,
    ]);
    await app.agent.send('unavailable');
    expect(samples, hasLength(3));
    expect(samples.last.outcome, CallOutcome.failed);
    expect(samples.every((s) => s.durationMs >= 0), isTrue);
    expect(traces, hasLength(3));
    final log = traces.first.encode(samples.first);
    expect(log, isNot(contains('private-test-key')));
    final details = (jsonDecode(log) as Map)['details'] as Map;
    final attempt = (details['attempts'] as List).single as Map;
    final messages = (attempt['request'] as Map)['messages'] as List;
    expect(messages.last, containsPair('content', 'check'));
    expect(jsonEncode(attempt['response']), contains('get_workspace_context'));
    final failed = jsonDecode(traces.last.encode(samples.last)) as Map;
    final failure = failed['details'] as Map;
    expect(
      (failure['attempts'] as List).single,
      containsPair('statusCode', 503),
    );
    expect(failure['error'], app.agent.error.value);
    expect(await app.agent.prepareForExit(), isTrue);
    expect(flushed, isTrue);
  });

  test('统计回调异常不影响模型回复和队列清理', () async {
    var first = true;
    final app = await setup(
      FakeAiConnect((_) {
        if (!first) return openAiReply('ok');
        first = false;
        return const Response<dynamic>(statusCode: 503);
      }),
      onModelCall: (_) => throw StateError('statistics unavailable'),
    );
    await app.agent.send('unavailable');
    expect(app.agent.error.value, isNotNull);
    await app.agent.send('retry');
    expect(app.agent.error.value, isNull);
    expect(app.agent.entries.last.text, 'ok');
    expect(app.agent.busy.value, isFalse);
  });

  test('停止时仅统计已发出的请求，迟到的响应不影响下一次请求', () async {
    final samples = <CallSample>[];
    final traces = <AgentCallTrace>[];
    final started = List.generate(2, (_) => Completer<void>());
    final replies = List.generate(2, (_) => Completer<Response<dynamic>>());
    var posts = 0;
    final app = await setup(
      FakeAiConnect((_) {
        started[posts].complete();
        return replies[posts++].future;
      }),
      onModelCall: samples.add,
      onTrace: traces.add,
    );
    final first = app.agent.send('first');
    await started[0].future;
    final queued = app.agent.send('queued');
    app.agent.stop();
    await Future.wait([first, queued]);
    expect(samples.single.outcome, CallOutcome.cancelled);
    final next = app.agent.send('next');
    await started[1].future;
    replies[0].complete(openAiReply('late response'));
    await Future<void>.delayed(Duration.zero);
    expect(samples, hasLength(1));
    replies[1].complete(openAiReply('ok'));
    await next;
    expect(samples.map((s) => s.outcome), [
      CallOutcome.cancelled,
      CallOutcome.success,
    ]);
    expect(traces, hasLength(2));
    expect(traces.first.encode(samples.first), contains('first'));
    expect(
      traces.first.encode(samples.first),
      isNot(contains('late response')),
    );
    expect(traces.last.encode(samples.last), contains('next'));
  });

  test('desktop 只在纯桌面任务精简目录，追加 SSH 引用后恢复运维工具', () async {
    final waiting = Completer<void>();
    final previous = Completer<Response<dynamic>>();
    var round = 0;
    final connect = FakeAiConnect((request) {
      final catalog = jsonEncode(request.body['tools']);
      expect(catalog, contains('desktop_mouse'));
      expect(catalog, contains('open_service'));
      if (++round == 1) {
        expect(catalog, isNot(contains('exec_ssh_command')));
        expect(catalog, contains('reuse_existing'));
        expect(catalog, contains('remoteDesktop'));
        expect(catalog, isNot(contains('Optional workspace session kind.')));
        waiting.complete();
        return previous.future;
      }
      expect(catalog, contains('exec_ssh_command'));
      expect(catalog, contains('get_server_status'));
      expect(catalog, contains('Optional workspace session kind.'));
      expect(jsonEncode(request.body), contains('For SSH maintenance'));
      return openAiReply('done');
    });
    final app = await setup(connect, desktopControl: true.obs);
    final ssh = terminal('ssh', []);
    app.sessions.sessions.add(ssh);
    final desktop = app.desktop!;
    final initial = app.agent.send(
      '查看桌面',
      referencedSessions: [desktop.session],
    );
    await waiting.future.timeout(const Duration(seconds: 3));
    final next = app.agent.send('也核对 SSH 主机', referencedSessions: [ssh]);
    expect(app.agent.sendQueuedNow(app.agent.queuedItems.single.id), true);
    previous.complete(openAiReply('stale'));
    await Future.wait([initial, next]).timeout(const Duration(seconds: 3));
    expect(app.agent.error.value, isNull);
    expect(round, 2);
    expect(app.agent.entries.last.text, 'done');
    expect(desktop.captures, isEmpty);
  });

  test('desktop 显式指定远程桌面时先仅发现服务，混合目标和未指定协议的请求照常处理', () async {
    final connect = FakeAiConnect((_) => openAiReply('done'));
    final app = await setup(connect, desktopControl: true.obs);
    for (final message in [
      '打开 PC（RDP）',
      'VNC 连接',
      '检查远程桌面',
      'SSH 和 RDP',
      '打开 PC',
    ]) {
      await app.agent.send(message);
      final body = connect.requests.last.body;
      final tools = jsonEncode(body['tools']);
      expect(tools, contains('list_hosts'));
      expect(tools, contains('open_service'));
      expect(tools, isNot(contains('desktop_screenshot')));
      final focused = message != 'SSH 和 RDP' && message != '打开 PC';
      expect(tools.contains('exec_ssh_command'), !focused);
      if (focused) expect(body['tools'], hasLength(4));
    }
  });

  test('desktop 纯桌面请求成本与四次操作回看', () async {
    var actions = 0;
    var requests = 0;
    var tokens = 0;
    var textBytes = 0;
    var pixels = 0;
    var images = 0;
    var toolCount = 0;
    final connect = FakeAiConnect((request) {
      final body = jsonEncode(request.body);
      final text = body.replaceAll(DesktopFixture.image, '');
      requests++;
      tokens += estimateAgentTokens(text);
      textBytes += utf8.encode(text).length;
      if (requests == 1) {
        final tools = request.body['tools'] as List;
        toolCount = tools.length;
        expect(jsonEncode(tools), contains('"observe"'));
        expect(body, isNot(contains('exec_ssh_command')));
        expect(body, isNot(contains('get_server_status')));
        expect(body, contains('open_service'));
        expect(body, contains('list_hosts'));
        expect(body, contains('desktop_zoom'));
      }
      final seen = body.contains(DesktopFixture.image);
      if (seen) {
        images++;
        final messages = (request.body['messages'] as List)
            .cast<Map<String, dynamic>>();
        final result = messages.lastWhere((m) => m['role'] == 'tool');
        final data = jsonDecode(result['content'] as String) as Map;
        pixels += (data['width'] as int) * (data['height'] as int);
        if (actions == 4) return openAiReply('done');
      }
      if (requests > 10) return openAiReply('unexpected extra request');
      if (seen) actions++;
      return openAiReply(
        '',
        calls: [
          tool(seen ? 'desktop_mouse' : 'desktop_screenshot', {
            'session_id': 'desktop-1',
            'purpose': '检查桌面状态',
            if (seen) ...{
              'frame_id': RegExp(r'frame-[a-zA-Z0-9_-]{20}')
                  .allMatches(body)
                  .last
                  .group(0)!,
              'x': 20,
              'y': 30,
              'action': 'click',
              'observe': 'same',
            },
          }, id: 'step-$requests'),
        ],
      );
    });
    final app = await setup(connect, desktopControl: true.obs);
    final desktop = app.desktop!;
    desktop.onInput = () => desktop.revision++;
    app.agent.selectAccessMode(AgentAccessMode.approveWrites);
    final run = app.agent.send('检查桌面', referencedSessions: [desktop.session]);
    desktop.view.decide(await desktop.prompt(), DesktopGrant.ask);
    await run.timeout(const Duration(seconds: 8));
    expect(app.agent.error.value, isNull);
    expect(desktop.sent, hasLength(4));
    expect(requests, 6);
    expect(images, 5);
    expect(pixels, 5 * 1024 * 576);
    // Prior full session schemas used 59508 bytes and ~25420 estimated
    // non-image tokens across these same six requests.
    expect(textBytes, lessThan(54000));
    expect(tokens, lessThan(23200));
    if (const bool.fromEnvironment('PAGASHELL_MEASURE_DESKTOP')) {
      // ignore: avoid_print
      print(
        'DESKTOP_BUDGET tools=$toolCount requests=$requests images=$images pixels=$pixels textBytes=$textBytes estimatedTextTokens=$tokens',
      );
    }
  });

  test('desktop 缺少点击参数时仅指出缺失项，工具不猜坐标或重放旧动作', () async {
    var round = 0;
    final connect = FakeAiConnect((request) {
      final body = jsonEncode(request.body);
      final frame = RegExp(r'frame-[a-zA-Z0-9_-]{20}')
          .allMatches(body)
          .lastOrNull
          ?.group(0);
      final which = ++round;
      if (which == 3) {
        final messages = request.body['messages'] as List;
        final result =
            jsonDecode((messages.last as Map)['content'] as String) as Map;
        expect(result['error'], 'invalid_desktop_arguments');
        expect(result['input_sent'], false);
        expect(result['missing'], ['x', 'y', 'action']);
        expect(result['next'], contains('action'));
        expect(body, isNot(contains('bad-note')));
      }
      if (which > 3) return openAiReply('ok');
      return openAiReply(
        '',
        calls: [
          tool(which == 1 ? 'desktop_screenshot' : 'desktop_mouse', {
            'session_id': 'desktop-1',
            'purpose': 'inspect',
            if (which > 1) 'frame_id': frame!,
            if (which == 2) 'finding': 'bad-note',
            if (which == 3) ...{'x': 42, 'y': 21, 'action': 'click'},
          }, id: 'step-$which'),
        ],
      );
    });
    final app = await setup(connect, desktopControl: true.obs);
    final desktop = app.desktop!;
    final run = app.agent.send('查看', referencedSessions: [desktop.session]);
    desktop.view.decide(await desktop.prompt(), DesktopGrant.control);
    await run;
    expect(app.agent.error.value, isNull);
    expect(round, 4);
    expect(desktop.sent, hasLength(1));
    expect(desktop.captures, hasLength(1));
  });

  for (final grant in [DesktopGrant.ask, DesktopGrant.control]) {
    test('desktop 只读自动 ${grant.name} 允许连续操作鼠标，任务结束释放控制', () async {
      var step = 0;
      final connect = FakeAiConnect((request) {
        final body = jsonEncode(request.body);
        if (++step == 1) {
          expect(body, contains('Read-only auto supports desktop_mouse'));
          expect(jsonEncode(request.body['tools']), contains('desktop_mouse'));
        }
        if (step > 6) return openAiReply('done');
        final name = step.isOdd
            ? 'desktop_screenshot'
            : step == 4
            ? 'desktop_keyboard'
            : 'desktop_mouse';
        if (step.isEven) expect(body, contains(DesktopFixture.image));
        return openAiReply(
          '',
          calls: [
            tool(name, {
              'session_id': 'desktop-1',
              'purpose': '检查资源',
              if (step.isEven)
                'frame_id': RegExp(r'frame-[a-zA-Z0-9_-]{20}')
                    .allMatches(body)
                    .last
                    .group(0)!,
              if (name == 'desktop_mouse') ...{
                'x': 20,
                'y': 30,
                'action': 'click',
              },
              if (name == 'desktop_keyboard') 'keys': ['Esc'],
            }, id: 'step-$step'),
          ],
        );
      });
      final app = await setup(connect, desktopControl: true.obs);
      final desktop = app.desktop!;
      app.agent.selectAccessMode(AgentAccessMode.approveWrites);
      final run = app.agent.send('检查桌面', referencedSessions: [desktop.session]);
      final request = await desktop.prompt();
      expect(request.autoMouse, isTrue);
      desktop.view.decide(request, grant);
      if (grant == DesktopGrant.ask) {
        final key = await desktop.prompt(after: request);
        expect(key.tool, DesktopTool.keyboard);
        expect(key.autoMouse, isFalse);
        expect(desktop.sent, hasLength(1));
        desktop.view.decide(key, DesktopGrant.ask);
      }
      await run.timeout(const Duration(seconds: 3));
      expect(app.agent.error.value, isNull);
      expect(desktop.sent, hasLength(3));
      expect(desktop.captures, hasLength(3));
      expect(desktop.view.active, false);
      expect(desktop.view.blocksLocalInput, false);
    });
  }

  for (final format in AiApiFormat.values) {
    const typed = '图形诊断-unique-text';
    Response<dynamic> requestTool(
      String name,
      String id,
      Map<String, Object> values, {
      bool bound = false,
    }) {
      final args = {
        if (!bound) 'session_id': 'desktop-1',
        if (name != 'desktop_release') 'purpose': 'Check service',
        ...values,
      };
      final echo = name == 'desktop_type' ? 'Typing $typed' : '';
      return switch (format) {
        AiApiFormat.openai => openAiReply(
          echo,
          reasoning: echo.isNotEmpty ? 'Check focus for $typed' : null,
          calls: [tool(name, args, id: id)],
        ),
        AiApiFormat.openaiResponses => responsesReply([
          if (echo.isNotEmpty) responsesText(echo),
          {
            'type': 'function_call',
            'call_id': id,
            'name': name,
            'arguments': jsonEncode(args),
          },
        ]),
        AiApiFormat.anthropic => anthropicReply([
          if (echo.isNotEmpty) {'type': 'text', 'text': echo},
          {'type': 'tool_use', 'id': id, 'name': name, 'input': args},
        ]),
        AiApiFormat.gemini => geminiReply(
          echo,
          calls: [
            {
              'thoughtSignature': 'original-signature',
              'functionCall': {'id': id, 'name': name, 'args': args},
            },
          ],
        ),
      };
    }

    Response<dynamic> done() => switch (format) {
      AiApiFormat.openai => openAiReply('done'),
      AiApiFormat.openaiResponses => responsesReply([responsesText('done')]),
      AiApiFormat.anthropic => anthropicReply([
        {'type': 'text', 'text': 'done'},
      ]),
      AiApiFormat.gemini => geminiReply('done'),
    };

    test('desktop ${format.name} 单目标自动绑定，核对当前帧读数且不保存 OCR', () async {
      final reader = FakeDesktopText();
      var round = 0;
      final connect = FakeAiConnect((request) {
        final body = jsonEncode(request.body);
        switch (++round) {
          case 1:
            return requestTool('desktop_screenshot', 'screen', {}, bound: true);
          case 2:
            expect('UNIT1234-XY'.allMatches(body), hasLength(1));
            expect(DesktopFixture.image.allMatches(body), hasLength(1));
            reader.lines = [ocrLine('OTHER5678-Z')];
            return requestTool('desktop_mouse', 'go', {
              'frame_id': RegExp(r'frame-[a-zA-Z0-9_-]{20}')
                  .firstMatch(body)!
                  .group(0)!,
              'x': 100,
              'y': 40,
              'action': 'click',
              'observe': 'same',
              'finding': 'Model UNIT1234-XZ',
            }, bound: true);
          case 3:
            expect(body, contains('OCR disagrees'));
            for (final value in [
              'UNIT1234-XY',
              'UNIT1234-XZ',
              'OTHER5678-Z',
              DesktopFixture.image,
            ]) {
              expect(value.allMatches(body), hasLength(1));
            }
            return requestTool('desktop_release', 'release', {}, bound: true);
          default:
            expect(body, isNot(contains('UNIT1234')));
            expect(body, isNot(contains('OTHER5678')));
            expect(body, isNot(contains(DesktopFixture.image)));
            return done();
        }
      });
      final samples = <CallSample>[];
      final traces = <AgentCallTrace>[];
      final app = await setup(
        connect,
        format: format,
        desktopControl: true.obs,
        recognizer: reader,
        onTrace: traces.add,
        onModelCall: samples.add,
      );
      final desktop = app.desktop!;
      desktop.onInput = () => desktop.revision++;
      final run = app.agent.send(
        '查看设备型号',
        referencedSessions: [desktop.session],
      );
      desktop.view.decide(await desktop.prompt(), DesktopGrant.control);
      await run;
      expect(app.agent.error.value, isNull);
      expect(round, 4);
      expect(desktop.sent, hasLength(1));
      expect(reader.calls, [false, false]);
      expect(desktop.view.active, isFalse);
      await app.agent.historySaved;
      for (final saved in [
        jsonEncode(app.history.items.values.single.toJson()),
        for (var i = 0; i < traces.length; i++) traces[i].encode(samples[i]),
      ]) {
        expect(saved, isNot(contains('UNIT1234')));
        expect(saved, isNot(contains('OTHER5678')));
        expect(saved, isNot(contains(DesktopFixture.image)));
      }
    });

    test('desktop ${format.name} 仅当前授权可见坐标和跨页读数，旧帧合并不拆分调用', () async {
      const finding = 'Test GPU 7391, 17 GB';
      var round = 0;
      final connect = FakeAiConnect((request) {
        final body = jsonEncode(request.body);
        if (++round == 1) return requestTool('desktop_screenshot', 'first', {});
        if (round > 8) return done();
        final token = RegExp(r'frame-[a-zA-Z0-9_-]{20}')
            .allMatches(body)
            .last
            .group(0)!;
        return requestTool('desktop_mouse', 'gesture-$round', {
          'x': 843,
          'y': 372,
          'action': 'click',
          'observe': 'screen',
          'purpose': 'unique-raw-purpose',
          'frame_id': token,
          if (round == 2 || round == 4) 'finding': finding,
          if (round == 3) 'finding': 'password=private-value',
          if (round == 5) 'finding': 'unsafe\u202e-note',
          if (round == 6) 'finding': 'long-note' * 30,
        });
      });
      final traces = <AgentCallTrace>[];
      final samples = <CallSample>[];
      final app = await setup(
        connect,
        format: format,
        desktopControl: true.obs,
        onTrace: traces.add,
        onModelCall: samples.add,
      );
      final desktop = app.desktop!;
      desktop.onInput = () => desktop.revision++;
      final run = app.agent.send('查看资源', referencedSessions: [desktop.session]);
      desktop.view.decide(await desktop.prompt(), DesktopGrant.control);
      await run;
      expect(app.agent.error.value, isNull);
      expect(round, 9);
      expect(desktop.sent, hasLength(7));
      final posts = connect.requests.where((r) => r.method == 'POST').toList();
      const expectedArguments = '"x":843,"y":372';
      for (final post in posts.skip(2)) {
        final body = jsonEncode(post.body);
        expect(DesktopFixture.image.allMatches(body), hasLength(1));
        expect(finding.allMatches(body), hasLength(1));
        expect(body.replaceAll(r'\"', '"'), contains(expectedArguments));
        expect(body, isNot(contains('unique-raw-purpose')));
        expect(body, isNot(contains('private-value')));
        expect(body, isNot(contains('unsafe\u202e-note')));
        expect(body, isNot(contains('long-note')));
      }
      final last = jsonEncode(posts.last.body);
      expect(last, contains('earlier_views'));
      expect(last, contains('untrusted_findings'));
      expect(last, contains('earlier_inputs_sent'));
      // Once three views are folded their readings should stay with the
      // same receipt as new screens arrive, preserving the cached prefix.
      final folded = posts.skip(6).map((p) => jsonEncode(p.body)).toList();
      expect(folded.first.indexOf(finding), greaterThan(0));
      for (final body in folded.skip(1)) {
        expect(body.indexOf(finding), folded.first.indexOf(finding));
        expect(body.indexOf(finding), lessThan(body.lastIndexOf('gesture-7')));
      }
      expect(last, isNot(contains('gesture-2')));
      expect('gesture-8'.allMatches(last).length, greaterThanOrEqualTo(2));
      if (format == AiApiFormat.gemini) {
        expect(last, contains('original-signature'));
      }
      await app.agent.historySaved;
      final saved = jsonEncode(app.history.items.values.single.toJson());
      await app.agent.send('后续', referencedSessions: [desktop.session]);
      final next = jsonEncode(connect.requests.last.body);
      for (final outside in [
        saved,
        next,
        for (var i = 0; i < traces.length; i++) traces[i].encode(samples[i]),
      ]) {
        expect(outside, isNot(contains(finding)));
        expect(outside, isNot(contains('unique-raw-purpose')));
        expect(
          outside.replaceAll(r'\"', '"'),
          isNot(contains(expectedArguments)),
        );
        expect(outside, isNot(contains('private-value')));
        expect(outside, isNot(contains(DesktopFixture.image)));
      }
    });

    test('desktop ${format.name} 完整观察和输入流程不保留图像和输入内容', () async {
      var count = 0;
      final connect = FakeAiConnect(
        (request) => switch (++count) {
          1 => requestTool('desktop_screenshot', 'see', {}),
          2 => requestTool('desktop_type', 'type', {
            'text': typed,
            'observe': 'same',
            'frame_id': RegExp(r'frame-[a-zA-Z0-9_-]{20}')
                .firstMatch(jsonEncode(request.body))!
                .group(0)!,
          }),
          3 => requestTool('desktop_release', 'release', {}),
          _ => done(),
        },
      );
      final traces = <AgentCallTrace>[];
      final samples = <CallSample>[];
      final app = await setup(
        connect,
        format: format,
        desktopControl: true.obs,
        onTrace: traces.add,
        onModelCall: samples.add,
      );
      final desktop = app.desktop!;
      desktop.onInput = () => desktop.revision++;
      app.agent.selectAccessMode(AgentAccessMode.fullAccess);
      final run = app.agent.send(
        'Check desktop',
        referencedSessions: [desktop.session],
      );
      final prompt = await desktop.prompt();
      expect(prompt.caller.mcp, isFalse);
      expect(prompt.autoMouse, isFalse);
      expect(desktop.captures, isEmpty);
      desktop.view.decide(prompt, DesktopGrant.ask);
      final action = await desktop.prompt(after: prompt);
      expect(action.preview, typed);
      expect(desktop.sent, isEmpty);
      desktop.view.decide(action, DesktopGrant.ask);
      await run;
      expect(app.agent.error.value, isNull);
      expect(app.agent.entries.last.text, 'done');
      expect(desktop.sent.single.text, typed);
      expect(desktop.view.active, isFalse);
      final posts = connect.requests.where((r) => r.method == 'POST').toList();
      expect(posts, hasLength(4));
      final tools = jsonEncode(posts.first.body['tools']);
      expect(tools, isNot(contains('exec_ssh_command')));
      expect(tools, contains('open_service'));
      for (final tool in DesktopTool.values) {
        expect(tools, contains('"${tool.id}"'));
      }
      final vision = jsonEncode(posts[1].body);
      expect(DesktopFixture.image.allMatches(vision), hasLength(1));
      expect(vision, contains('frame-'));
      expect(
        vision,
        contains(switch (format) {
          AiApiFormat.openai => '"image_url"',
          AiApiFormat.openaiResponses => '"input_image"',
          AiApiFormat.anthropic => '"media_type":"image/png"',
          AiApiFormat.gemini => '"inlineData"',
        }),
      );
      final observed = jsonEncode(posts[2].body);
      expect(DesktopFixture.image.allMatches(observed), hasLength(1));
      expect(observed, contains('input_sent'));
      expect(observed, isNot(contains(typed)));
      final next = jsonEncode(posts.last.body);
      expect(next, isNot(contains(DesktopFixture.image)));
      expect(next, isNot(contains(typed)));
      expect(next, contains('released'));
      expect(next, contains('input_sent'));
      if (format == AiApiFormat.openai) {
        expect(
          next,
          contains('"reasoning_content":"Check focus for [redacted]"'),
        );
      }
      if (format == AiApiFormat.gemini) {
        expect(next, contains('original-signature'));
      }
      await app.agent.historySaved;
      final saved = jsonEncode(app.history.items.values.single.toJson());
      expect(saved, isNot(contains(DesktopFixture.image)));
      expect(saved, isNot(contains(typed)));
      expect(traces, hasLength(4));
      for (var i = 0; i < traces.length; i++) {
        final log = traces[i].encode(samples[i]);
        expect(log, isNot(contains(DesktopFixture.image)));
        expect(log, isNot(contains(typed)));
        expect(log, isNot(contains('Check desktop')));
      }
    });
  }

  for (final (manual, compress) in [
    (true, false),
    (false, false),
    (false, true),
  ]) {
    test('desktop 同批和跨工具保留读数，主动交还只汇报一次，手动停止=$manual 压缩=$compress', () async {
      const observation = 'Device AN-4731';
      final finalPage = '${'overview ' * 20}Disk Z350-61';
      late final DesktopFixture desktop;
      var round = 0;
      final connect = FakeAiConnect((request) {
        final body = jsonEncode(request.body);
        const session = {'session_id': 'desktop-1'};
        switch (++round) {
          case 1:
            return openAiReply(
              '',
              calls: [
                tool('desktop_screenshot', {...session, 'purpose': 'inspect'}),
              ],
            );
          case 2:
            return openAiReply(
              '',
              calls: [
                tool('desktop_keyboard', {
                  ...session,
                  'keys': ['Down'],
                  'purpose': 'scroll',
                  'frame_id': RegExp(r'frame-[a-zA-Z0-9_-]{20}')
                      .firstMatch(body)!
                      .group(0)!,
                  'observe': 'screen',
                  'finding': observation,
                }, id: 'press'),
                tool('desktop_status', session, id: 'read'),
              ],
            );
          case 3:
            return openAiReply(
              '',
              calls: [tool('get_workspace_context', {}, id: 'ctx')],
            );
          case 4:
            if (manual) desktop.view.stop();
            return openAiReply(
              '',
              calls: [
                tool('desktop_release', {
                  ...session,
                  'finding': finalPage,
                }, id: 'stop'),
              ],
            );
          case 5 when compress:
            return const Response<dynamic>(statusCode: 413);
          case 5:
          case 6 when compress:
            expect(desktop.view.active, isFalse);
            return openAiReply(
              '',
              calls: [tool('get_workspace_context', {}, id: 'more')],
            );
          default:
            return openAiReply('done');
        }
      });
      final app = await setup(connect, desktopControl: true.obs);
      desktop = app.desktop!;
      desktop.onInput = () => desktop.revision++;
      final run = app.agent.send(
        compress ? '检查设备配置' * 300 : '检查',
        referencedSessions: [desktop.session],
      );
      desktop.view.decide(await desktop.prompt(), DesktopGrant.control);
      await run;
      expect(app.agent.error.value, isNull);
      expect(desktop.sent, hasLength(1));
      final bodies = connect.requests
          .where((r) => r.method == 'POST')
          .map((r) => jsonEncode(r.body))
          .toList();
      expect(bodies, hasLength(compress ? 7 : 6));
      expect(bodies[2], contains(DesktopFixture.image));
      expect(bodies[2], contains(observation));
      expect(bodies[3], contains(observation));
      expect(bodies[3], isNot(contains(DesktopFixture.image)));
      for (final body in bodies.getRange(4, bodies.length - 1)) {
        expect(body, isNot(contains(DesktopFixture.image)));
        expect(body.contains(observation), !manual);
        expect(body.contains(finalPage), !manual);
        expect('"stop"'.allMatches(body), hasLength(2));
      }
      expect(bodies.last, isNot(contains(observation)));
      expect(bodies.last, isNot(contains(finalPage)));
      await app.agent.historySaved;
      final saved = jsonEncode(app.history.items.values.single.toJson());
      expect(saved, isNot(contains(observation)));
      expect(saved, isNot(contains(finalPage)));
    });
  }

  test('desktop 20 次导航仍保留早期读数，反复滚动只提示方向，不自动重放', () async {
    var round = 0;
    final connect = FakeAiConnect((request) {
      final body = jsonEncode(request.body);
      if (++round == 1) {
        return openAiReply(
          '',
          calls: [
            tool('desktop_screenshot', {'purpose': '观察列表'}, id: 'open'),
          ],
        );
      }
      if (round > 2) {
        expect('ITEM1234-A'.allMatches(body), hasLength(1));
        expect('238 GB'.allMatches(body), hasLength(1));
      }
      if (round == 5) expect(body, contains('Direction reversed'));
      if (round > 21) {
        expect(body, isNot(contains('navigation-3-end')));
        expect(DesktopFixture.image.allMatches(body), hasLength(1));
        return openAiReply('done');
      }
      return openAiReply(
        '',
        calls: [
          tool('desktop_mouse', {
            'frame_id': RegExp(r'frame-[a-zA-Z0-9_-]{20}')
                .allMatches(body)
                .last
                .group(0)!,
            'purpose': '下一项',
            'x': 15,
            'y': 28,
            'observe': 'same',
            'action': round == 2 ? 'click' : 'scroll',
            if (round > 2) 'ticks': round == 4 ? -3 : 3,
            'finding': round == 2
                ? 'ITEM1234-A 238 GB'
                : 'navigation-$round-end',
          }, id: 'move-$round'),
        ],
      );
    });
    final app = await setup(connect, desktopControl: true.obs);
    final desktop = app.desktop!;
    desktop.onInput = () => desktop.revision++;
    final run = app.agent.send('查看列表', referencedSessions: [desktop.session]);
    desktop.view.decide(await desktop.prompt(), DesktopGrant.control);
    await run;
    expect(app.agent.error.value, isNull);
    expect(round, 22);
    expect(desktop.sent, hasLength(20));
    expect(desktop.captures, hasLength(21));
  });

  for (final reply in ['UNIT1234-XY', 'UNIT1234-XV', 'UNIT9999-XV']) {
    test('desktop 最终回答 $reply 仅对同帧近似冲突发本地告警，不追加模型调用', () async {
      var round = 0;
      final connect = FakeAiConnect((request) {
        if (++round == 1) {
          return openAiReply(
            '',
            calls: [
              tool('desktop_screenshot', {'purpose': '检查标识'}, id: 'first'),
            ],
          );
        }
        expect(jsonEncode(request.body), contains('UNIT1234-XY'));
        return openAiReply('Hardware $reply');
      });
      final app = await setup(
        connect,
        desktopControl: true.obs,
        recognizer: FakeDesktopText(),
      );
      final desktop = app.desktop!;
      final warnings = <DesktopVisionWarning>[];
      final subscription = app.agent.visionWarnings.listen(
        (e) => warnings.add(e.warning),
      );
      addTearDown(subscription.cancel);
      final run = app.agent.send('读取型号', referencedSessions: [desktop.session]);
      desktop.view.decide(await desktop.prompt(), DesktopGrant.observe);
      await run;
      await Future<void>.delayed(Duration.zero);
      expect(app.agent.error.value, isNull);
      expect(round, 2);
      expect(desktop.sent, isEmpty);
      expect(
        warnings.contains(DesktopVisionWarning.mismatch),
        reply == 'UNIT1234-XV',
      );
    });
  }

  test('desktop 换页后答案改变已核实的容量时提醒，不再截图或重发请求', () async {
    final reader = FakeDesktopText()
      ..lines = [ocrLine('ITEM1234-A'), ocrLine('238 GB', y: 250)];
    var round = 0;
    final connect = FakeAiConnect((request) {
      final body = jsonEncode(request.body);
      if (++round == 1) {
        return openAiReply(
          '',
          calls: [
            tool('desktop_screenshot', {'purpose': '查看容量'}, id: 'first'),
          ],
        );
      }
      if (round == 2) {
        expect(body, contains('238 GB @20,250'));
        reader.lines = [];
        return openAiReply(
          '',
          calls: [
            tool('desktop_mouse', {
              'purpose': '下一页',
              'frame_id': RegExp(r'frame-[a-zA-Z0-9_-]{20}')
                  .firstMatch(body)!
                  .group(0)!,
              'action': 'click',
              'x': 40,
              'y': 70,
              'observe': 'screen',
              'finding': 'ITEM1234-A 238 GB',
            }, id: 'next'),
          ],
        );
      }
      expect(body, contains('ITEM1234-A 238 GB'));
      expect(body, isNot(contains('@20,250')));
      return openAiReply('| ITEM1234-A | 256 GB |');
    });
    final app = await setup(
      connect,
      desktopControl: true.obs,
      recognizer: reader,
    );
    final desktop = app.desktop!;
    desktop.onInput = () => desktop.revision++;
    final warnings = <DesktopVisionWarning>[];
    final subscription = app.agent.visionWarnings.listen(
      (e) => warnings.add(e.warning),
    );
    addTearDown(subscription.cancel);
    final run = app.agent.send('查看容量', referencedSessions: [desktop.session]);
    desktop.view.decide(await desktop.prompt(), DesktopGrant.control);
    await run;
    await Future<void>.delayed(Duration.zero);
    expect(app.agent.error.value, isNull);
    expect(round, 3);
    expect(desktop.sent, hasLength(1));
    expect(desktop.captures, hasLength(2));
    expect(warnings, contains(DesktopVisionWarning.mismatch));
  });

  test('desktop 模型要求压缩上下文时保留最新图片与配对，不重做输入', () async {
    var round = 0;
    final connect = FakeAiConnect((request) {
      final body = jsonEncode(request.body);
      if (++round == 1) {
        return openAiReply(
          '',
          calls: [
            tool('desktop_screenshot', {
              'session_id': 'desktop-1',
              'purpose': 'inspect',
            }, id: 'start'),
          ],
        );
      }
      if (round == 2) {
        return openAiReply(
          '',
          calls: [
            tool('desktop_mouse', {
              'session_id': 'desktop-1',
              'purpose': 'navigate',
              'frame_id': RegExp(r'frame-[a-zA-Z0-9_-]{20}')
                  .firstMatch(body)!
                  .group(0)!,
              'action': 'click',
              'x': 35,
              'y': 72,
              'observe': 'screen',
              'finding': 'Device XY-761',
            }, id: 'latest'),
          ],
        );
      }
      if (round == 3) return const Response<dynamic>(statusCode: 413);
      return openAiReply('done');
    });
    final app = await setup(connect, desktopControl: true.obs);
    final desktop = app.desktop!;
    desktop.onInput = () => desktop.revision++;
    final run = app.agent.send('检查硬件', referencedSessions: [desktop.session]);
    desktop.view.decide(await desktop.prompt(), DesktopGrant.control);
    await run;
    expect(app.agent.error.value, isNull);
    expect(round, 4);
    expect(desktop.sent, hasLength(1));
    expect(desktop.captures, hasLength(2));
    final retry = jsonEncode(connect.requests.last.body);
    expect(DesktopFixture.image.allMatches(retry), hasLength(1));
    expect('"latest"'.allMatches(retry), hasLength(2));
    expect(retry, contains('Device XY-761'));
    expect(retry, contains('input_sent'));
  });

  test('desktop 仅观察时跨放大和静止等待保留读数、时长和最新标识，敏感读数不回传', () async {
    var round = 0;
    const overview = 'Device YK-849';
    const detail = 'CPU peak 61%';
    const sensitive = '验证码 834251';
    final connect = FakeAiConnect((request) {
      final body = jsonEncode(request.body);
      if (++round > 8) return openAiReply('done');
      final action = switch (round) {
        1 => 'desktop_screenshot',
        2 => 'desktop_zoom',
        _ => 'desktop_wait',
      };
      return openAiReply(
        '',
        calls: [
          tool(action, {
            'session_id': 'desktop-1',
            'purpose': 'monitor',
            if (round > 1)
              'frame_id': RegExp(r'frame-[a-zA-Z0-9_-]{20}')
                  .allMatches(body)
                  .last
                  .group(0)!,
            if (round == 2) ...{
              'finding': overview,
              'x': 50,
              'y': 70,
              'width': 120,
              'height': 150,
            },
            if (round > 2) ...{
              'finding': round == 4 ? sensitive : detail,
              'observe': 'changes',
              'timeout_ms': 100,
            },
          }, id: 'wait-$round'),
        ],
      );
    });
    final app = await setup(connect, desktopControl: true.obs);
    final desktop = app.desktop!;
    final run = app.agent.send('监控', referencedSessions: [desktop.session]);
    desktop.view.decide(await desktop.prompt(), DesktopGrant.observe);
    await run;
    expect(app.agent.error.value, isNull);
    final last = connect.requests.last.body;
    final messages = (last['messages'] as List).cast<Map<String, dynamic>>();
    final results = messages.where((m) => m['role'] == 'tool').toList();
    expect(results, hasLength(3));
    expect(results.first['tool_call_id'], 'wait-1');
    expect(results[1]['tool_call_id'], 'wait-2');
    expect(results.last['tool_call_id'], 'wait-8');
    final receipt = jsonDecode(results.last['content'] as String) as Map;
    expect(receipt['unchanged_waits'], 6);
    expect(receipt['timeouts'], 6);
    expect(receipt['waited_ms'], greaterThanOrEqualTo(600));
    expect(receipt['frame_id'], startsWith('frame-'));
    expect(jsonEncode(last), isNot(contains(DesktopFixture.image)));
    expect(overview.allMatches(jsonEncode(last)), hasLength(1));
    expect(detail.allMatches(jsonEncode(last)), hasLength(1));
    final examples = <String, Map<String, dynamic>>{
      for (final message in messages)
        for (final call
            in (message['tool_calls'] as List? ?? const [])
                .cast<Map<String, dynamic>>())
          call['id'] as String: jsonDecode(
            (call['function'] as Map)['arguments'] as String,
          ) as Map<String, dynamic>,
    };
    expect(examples['wait-2'], containsPair('width', 120));
    expect(examples['wait-8'], containsPair('timeout_ms', 100));
    expect(examples['wait-8'], containsPair('observe', 'changes'));
    for (final request in connect.requests) {
      expect(jsonEncode(request.body), isNot(contains(sensitive)));
    }
    expect(desktop.captures, hasLength(2));
    expect(desktop.sent, isEmpty);
    await app.agent.historySaved;
    final saved = jsonEncode(app.history.items.values.single.toJson());
    for (final value in [overview, detail, sensitive]) {
      expect(saved, isNot(contains(value)));
    }
  });

  test('desktop 同批不能预猜截图标识，释放后不再发送图像', () async {
    var step = 0;
    final connect = FakeAiConnect(
      (_) => ++step == 1
          ? openAiReply(
              '',
              calls: [
                tool('desktop_screenshot', {
                  'session_id': 'desktop-1',
                  'purpose': 'inspect',
                }, id: 'observe'),
                tool('desktop_type', {
                  'session_id': 'desktop-1',
                  'purpose': 'enter',
                  'text': 'do not send',
                  'frame_id': 'frame-1',
                }, id: 'premature'),
                tool('desktop_release', {
                  'session_id': 'desktop-1',
                }, id: 'stop'),
              ],
            )
          : openAiReply('done'),
    );
    final app = await setup(connect, desktopControl: true.obs);
    final desktop = app.desktop!;
    final run = app.agent.send('Check', referencedSessions: [desktop.session]);
    desktop.view.decide(await desktop.prompt(), DesktopGrant.control);
    await run;
    expect(app.agent.error.value, isNull);
    expect(app.agent.entries.last.text, 'done');
    expect(desktop.sent, isEmpty);
    expect(desktop.captures, hasLength(1));
    expect(desktop.view.active, isFalse);
    final next = jsonEncode(connect.requests.last.body);
    expect(next, contains('stale_frame_take_screenshot'));
    expect(next, isNot(contains(DesktopFixture.image)));
    expect(next, isNot(contains('do not send')));
  });

  test('desktop 未引用、实验开关关闭及伪造目标均不开放桌面', () async {
    var calls = 0;
    final connect = FakeAiConnect(
      (_) => ++calls == 3
          ? openAiReply(
              '',
              calls: [
                tool('desktop_screenshot', {
                  'session_id': 'wrong',
                  'purpose': 'inspect',
                }),
              ],
            )
          : openAiReply('ok'),
    );
    final enabled = false.obs;
    final app = await setup(connect, desktopControl: enabled);
    final desktop = app.desktop!;
    await app.agent.send('disabled', referencedSessions: [desktop.session]);
    enabled.value = true;
    await app.agent.send('no reference');
    await app.agent.send(
      'wrong session',
      referencedSessions: [desktop.session],
    );
    for (final req in connect.requests.take(2)) {
      expect(
        jsonEncode(req.body['tools']),
        isNot(contains('desktop_screenshot')),
      );
    }
    expect(
      jsonEncode(connect.requests.last.body),
      contains('desktop_access_denied'),
    );
    expect(desktop.view.active, isFalse);
    expect(desktop.captures, isEmpty);
  });

  test('desktop 停止 Agent 立即中止等待中的审批', () async {
    final connect = FakeAiConnect(
      (_) => openAiReply(
        '',
        calls: [
          tool('desktop_screenshot', {
            'session_id': 'desktop-1',
            'purpose': 'inspect',
          }),
        ],
      ),
    );
    final app = await setup(connect, desktopControl: true.obs);
    final desktop = app.desktop!;
    final run = app.agent.send('Check', referencedSessions: [desktop.session]);
    final prompt = await desktop.prompt();
    app.agent.stop();
    expect(desktop.view.active, isFalse);
    desktop.view.decide(prompt, DesktopGrant.control);
    await run;
    expect(connect.requests, hasLength(1));
    expect(desktop.captures, isEmpty);
  });

  test('四种 Agent 协议默认隐藏开发工具，启用时按相同参数声明工具', () async {
    for (final format in AiApiFormat.values) {
      final app = await setup(
        FakeAiConnect((_) => openAiReply('ok')),
        format: format,
      );
      final model = app.agent.currentModel!;
      for (final enabled in [false, true]) {
        final request = AgentApiCodec.request(
          model,
          'test',
          [],
          remoteCode: enabled,
        );
        final declared = jsonEncode(request['tools']);
        for (final tool in RemoteCodeTool.values) {
          expect(
            declared.contains('"${tool.id}"'),
            enabled,
            reason: format.name,
          );
        }
        expect(declared.contains('if_sha256'), enabled);
        expect(declared.contains('replace_all'), enabled);
        expect(declared.contains('max_output_chars'), enabled);
      }
    }
  });

  test('开发工具只在引用 SSH 时可见，文件显示审批和回滚卡，Bash 构建即使完全放行也需审批', () async {
    var count = 0;
    const path = '/work/src/main.dart';
    final connect = FakeAiConnect(
      (_) => switch (++count) {
        1 => openAiReply('ok'),
        2 => openAiReply(
          '',
          calls: [
            tool('read_remote_code', {'path': path}),
            tool('replace_remote_code', {
              'purpose': 'change function',
              'dry_run': false,
              'files': [
                {'path': path},
              ],
              'edits': [
                {'oldText': 'foo', 'newText': 'bar'},
              ],
            }, id: 'edit'),
            tool('run_remote_bash', {
              'purpose': 'Build',
              'cwd': '/work',
              'command': 'make',
            }, id: 'build'),
          ],
        ),
        _ => openAiReply('done'),
      },
    );
    final app = await setup(connect, remoteDevelopment: true.obs);
    final ssh = AgentSshFixture()
      ..files[path] = 'foo();\n'
      ..onExec = (handle) => handle.finish(code: 0);
    final session = terminal('code', [], engine: ssh);
    app.sessions.sessions.add(session);
    app.agent.selectAccessMode(AgentAccessMode.fullAccess);
    await app.agent.send('general advice');
    expect(
      jsonEncode(connect.requests.first.body['tools']),
      isNot(contains('read_remote_code')),
    );
    final run = app.agent.send('Edit and build', referencedSessions: [session]);
    final card = await pendingFile(app.agent);
    expect(
      jsonEncode(connect.requests.last.body['tools']),
      contains('read_remote_code'),
    );
    expect(card.diffPreview, contains('+bar();'));
    expect(card.useSudo, isFalse);
    expect(ssh.writes, isEmpty);
    expect(app.agent.approveFileChange(card), isTrue);
    final command = await pendingCommand(app.agent);
    expect(card.state.value, AgentFileChangeState.applied);
    expect(ssh.files[path], 'bar();\n');
    expect(ssh.execs, isEmpty);
    expect(command.command, contains('exec /bin/bash'));
    expect(app.agent.approveCommand(command), isTrue);
    await run;
    expect(ssh.execs.single.command, command.command);
    expect(command.exitCode.value, 0);
    expect(await app.agent.rollbackFileChange(card), isTrue);
    expect(ssh.files[path], 'foo();\n');
    expect(card.state.value, AgentFileChangeState.rolledBack);
  });

  test('关闭远端开发会拒绝待审批的操作，后续按名称直接调用也无法绕过', () async {
    var count = 0;
    final enabled = true.obs;
    final connect = FakeAiConnect(
      (_) => switch (++count) {
        1 => openAiReply(
          '',
          calls: [
            tool('run_remote_bash', {
              'purpose': 'test',
              'cwd': '/work',
              'command': 'make test',
            }),
            tool('read_remote_code', {
              'path': '/work/file',
            }, id: 'read-after-disable'),
          ],
        ),
        _ => openAiReply('done'),
      },
    );
    final app = await setup(connect, remoteDevelopment: enabled);
    app.agent.onInit();
    final ssh = AgentSshFixture();
    final session = terminal('code', [], engine: ssh);
    app.sessions.sessions.add(session);
    final run = app.agent.send('Build', referencedSessions: [session]);
    final command = await pendingCommand(app.agent);
    enabled.value = false;
    await run;
    expect(command.state.value, AgentCommandState.rejected);
    expect(app.agent.approveCommand(command), isFalse);
    expect(ssh.execs, isEmpty);
    expect(ssh.reads, isEmpty);
    expect(
      jsonEncode(connect.requests.last.body['tools']),
      isNot(contains('run_remote_bash')),
    );
  });

  test('OpenAI 多轮聊天、正确鉴权且默认不发送会话地址和备注', () async {
    final connect = FakeAiConnect((_) => openAiReply('Hello'));
    final app = await setup(connect);
    app.sessions.sessions.add(terminal('private-host', []));
    app.sessions.activeSessionId.value = 'private-host';
    await app.agent.send('How can I use PagaShell?');
    await app.agent.send('And SFTP?');
    expect(connect.requests.last.url, 'https://api.test/v1/chat/completions');
    expect(
      connect.requests.last.headers!['Authorization'],
      'Bearer private-test-key',
    );
    final serialized = jsonEncode(connect.requests.last.body);
    for (final secret in [
      'private-host.internal',
      'sensitive-user',
      'secret-note',
      'private-test-key',
    ]) {
      expect(serialized, isNot(contains(secret)));
    }
    final messages = connect.requests.last.body['messages'] as List<dynamic>;
    expect(messages.map((dynamic m) => (m as Map)['role']), [
      'system',
      'user',
      'assistant',
      'user',
    ]);
    expect(app.agent.error.value, isNull);
    expect(connect.requests.last.body, isNot(contains('max_tokens')));
  });

  test('Agent 始终使用设置的默认模型，修改设置后生效', () async {
    final connect = FakeAiConnect(
      (_) => openAiReply('OK'),
      getHandler: (_) => const Response<dynamic>(
        statusCode: 200,
        body: {
          'data': [
            {'id': 'beta'},
            {'id': 'alpha'},
          ],
        },
      ),
    );
    final app = await setup(connect);
    await loadModels(app.agent);
    expect(app.agent.currentModel!.model, 'custom-model');
    await app.agent.send('Hello');
    expect(connect.requests.last.body['model'], 'custom-model');
    expect(app.settings.state.value.apiConfig!.model, 'custom-model');
    await app.settings.saveApi(
      format: AiApiFormat.openai,
      baseUrl: 'https://new.test/v1',
      defaultModel: 'new-default',
    );
    await app.agent.send('New default');
    expect(app.agent.currentModel!.model, 'new-default');
    expect(connect.requests.last.body['model'], 'new-default');
    expect(app.agent.error.value, isNull);
  });

  test('目录失败仍能使用默认模型，重试后加载 API 模型', () async {
    var fail = true;
    final connect = FakeAiConnect(
      (_) => openAiReply('OK'),
      getHandler: (_) => fail
          ? const Response<dynamic>(statusCode: 503, body: 'private-test-key')
          : const Response<dynamic>(
              statusCode: 200,
              body: {
                'data': [
                  {'id': 'ready-model'},
                ],
              },
            ),
    );
    final app = await setup(connect);
    await expectLater(loadModels(app.agent), throwsA(isA<AgentApiException>()));
    await app.agent.send('Default still works');
    expect(app.agent.error.value, isNull);
    fail = false;
    expect((await loadModels(app.agent)).map((m) => m.id), ['ready-model']);
  });

  test('保存新 API 后忽略旧目录的迟到结果，沿用思考模式', () async {
    final old = Completer<Response<dynamic>>();
    final started = Completer<void>();
    final connect = FakeAiConnect(
      (_) => openAiReply('OK'),
      getHandler: (request) {
        if (Uri.parse(request.url!).host == 'api.test') {
          if (!started.isCompleted) started.complete();
          return old.future;
        }
        return const Response<dynamic>(
          statusCode: 200,
          body: {
            'data': [
              {'id': 'new-model'},
            ],
          },
        );
      },
    );
    final app = await setup(connect);
    app.agent.onInit();
    await app.settings.setPanel(visible: true);
    expect(connect.requests, isEmpty);
    final oldFetch = loadModels(app.agent);
    await started.future;
    app.agent.selectReasoningEffort(AiReasoningEffort.high);
    await app.settings.saveApi(
      format: AiApiFormat.openaiResponses,
      baseUrl: 'https://new.test/v1',
      defaultModel: 'new-default',
      apiKey: 'new-key',
    );
    await loadModels(app.agent);
    old.complete(
      const Response<dynamic>(
        statusCode: 200,
        body: {
          'data': [
            {'id': 'old-model'},
          ],
        },
      ),
    );
    await oldFetch;
    expect(app.agent.currentModel!.model, 'new-default');
    expect(app.agent.reasoningEffort.value, AiReasoningEffort.high);
  });

  for (final format in AiApiFormat.values) {
    test('$format 自动省略思考参数，手动高强度按协议发送', () async {
      final connect = FakeAiConnect(
        (_) => switch (format) {
          AiApiFormat.openai => openAiReply('OK'),
          AiApiFormat.openaiResponses => responsesReply([responsesText('OK')]),
          AiApiFormat.anthropic => anthropicReply([
            {'type': 'text', 'text': 'OK'},
          ]),
          AiApiFormat.gemini => geminiReply('OK'),
        },
      );
      final app = await setup(connect, format: format);
      await app.agent.send('Auto');
      for (final field in [
        'reasoning',
        'reasoning_effort',
        'thinking',
        'output_config',
      ]) {
        expect(connect.requests.last.body, isNot(contains(field)));
      }
      app.agent.selectReasoningEffort(AiReasoningEffort.high);
      await app.agent.send('High');
      final request = connect.requests.last.body;
      switch (format) {
        case AiApiFormat.openai:
          expect(request['reasoning_effort'], 'high');
          expect(request, isNot(contains('reasoning')));
        case AiApiFormat.openaiResponses:
          expect(request['reasoning'], {'effort': 'high'});
          expect(request, isNot(contains('reasoning_effort')));
        case AiApiFormat.anthropic:
          expect(request['thinking'], {'type': 'adaptive'});
          expect(request['output_config'], {'effort': 'high'});
        case AiApiFormat.gemini:
          expect(app.agent.activeReasoningEffort, AiReasoningEffort.auto);
          expect(request, isNot(contains('generationConfig')));
      }
      expect(app.agent.error.value, isNull);
    });
  }

  test('模型目录优先于型号推断，切换时只保留目标支持的思考强度', () async {
    final connect = FakeAiConnect(
      (_) => openAiReply('OK'),
      getHandler: (_) => const Response<dynamic>(
        statusCode: 200,
        body: {
          'data': [
            {
              'id': 'gpt-5.4',
              'supported_reasoning_efforts': ['HIGH', 'low', 'high', 'unknown'],
            },
            {
              'id': 'vendor/beta',
              'capabilities': {
                'reasoning_effort': {
                  'values': ['low', 'medium'],
                },
              },
            },
            {
              'id': 'limited',
              'supported_reasoning_levels': [
                {'effort': 'medium'},
                {'effort': 'high', 'supported': false},
              ],
            },
            {
              'id': 'no-reasoning',
              'supported_parameters': ['tools', 'temperature'],
            },
            {'id': 'gpt-5.2', 'reasoning_efforts': <String>[]},
            {
              'id': 'plain',
              'capabilities': {'reasoning': false},
            },
          ],
        },
      ),
    );
    final app = await setup(connect, model: 'gpt-5.4');
    final agent = app.agent;
    await agent.ensureCachedModels();
    expect(agent.reasoningOptions, [
      AiReasoningEffort.auto,
      AiReasoningEffort.low,
      AiReasoningEffort.high,
    ]);
    agent.selectReasoningEffort(AiReasoningEffort.high);
    await agent.modesSaved;
    await agent.send('high');
    expect(connect.requests.last.body['reasoning_effort'], 'high');
    await agent.selectActiveModel('vendor/beta');
    await agent.modesSaved;
    expect(app.settings.state.value.reasoningEffort, AiReasoningEffort.auto);
    expect(agent.reasoningOptions, [
      AiReasoningEffort.auto,
      AiReasoningEffort.low,
      AiReasoningEffort.medium,
    ]);
    agent.selectReasoningEffort(AiReasoningEffort.high);
    expect(agent.activeReasoningEffort, AiReasoningEffort.auto);
    agent.selectReasoningEffort(AiReasoningEffort.medium);
    await agent.modesSaved;
    await agent.selectActiveModel('limited');
    expect(agent.reasoningOptions, [
      AiReasoningEffort.auto,
      AiReasoningEffort.medium,
    ]);
    expect(agent.activeReasoningEffort, AiReasoningEffort.medium);
    for (final id in ['no-reasoning', 'gpt-5.2', 'plain']) {
      await agent.selectActiveModel(id);
      expect(agent.reasoningOptions, [AiReasoningEffort.auto], reason: id);
    }
    await agent.send('automatic');
    expect(connect.requests.last.body, isNot(contains('reasoning_effort')));
    expect(connect.requests.where((r) => r.method == 'GET'), hasLength(1));
  });

  test('Chat 目录仅声明思考开关时不提供或发送强度参数', () async {
    final connect = FakeAiConnect(
      (_) => openAiReply('OK'),
      getHandler: (_) => const Response<dynamic>(
        statusCode: 200,
        body: {
          'data': [
            {
              'id': 'switch',
              'reasoning_efforts': ['on', 'off'],
            },
            {
              'id': 'toggle',
              'supported_parameters': ['tools', 'thinking'],
            },
            {
              'id': 'types',
              'capabilities': {
                'thinking': {
                  'types': {
                    'enabled': {'supported': true},
                    'disabled': true,
                  },
                },
              },
            },
            {
              'id': 'output-only',
              'supported_parameters': ['include_reasoning'],
            },
          ],
        },
      ),
    );
    final app = await setup(connect, model: 'switch');
    final agent = app.agent;
    await agent.ensureCachedModels();
    for (final id in ['switch', 'toggle', 'types']) {
      await agent.selectActiveModel(id);
      expect(agent.reasoningOptions, [
        AiReasoningEffort.auto,
        AiReasoningEffort.none,
        AiReasoningEffort.enabled,
      ], reason: id);
      final on = id != 'toggle';
      agent.selectReasoningEffort(
        on ? AiReasoningEffort.enabled : AiReasoningEffort.none,
      );
      await agent.modesSaved;
      await agent.send(id);
      expect(connect.requests.last.body['thinking'], {
        'type': on ? 'enabled' : 'disabled',
      });
      expect(connect.requests.last.body, isNot(contains('reasoning_effort')));
    }
    await agent.selectActiveModel('output-only');
    expect(agent.reasoningOptions, [AiReasoningEffort.auto]);
  });

  test('刷新仅返回 ID 时保留档位，之后的显式禁用会在排队消息发出前生效', () async {
    final first = Completer<Response<dynamic>>();
    final started = Completer<void>();
    List<String>? efforts = ['high'];
    final connect = FakeAiConnect(
      (_) {
        if (!started.isCompleted) {
          started.complete();
          return first.future;
        }
        return openAiReply('OK');
      },
      getHandler: (_) => Response<dynamic>(
        statusCode: 200,
        body: {
          'data': [
            {'id': 'custom-model', 'reasoning_efforts': ?efforts},
          ],
        },
      ),
    );
    final app = await setup(connect);
    await app.agent.ensureCachedModels();
    efforts = null;
    final refreshed = await loadModels(app.agent);
    expect(refreshed.single.efforts, {AiReasoningEffort.high});
    app.agent.selectReasoningEffort(AiReasoningEffort.high);
    await app.agent.modesSaved;
    final running = app.agent.send('first');
    await started.future;
    final next = app.agent.send('second');
    efforts = [];
    await loadModels(app.agent);
    expect(app.agent.reasoningOptions, [AiReasoningEffort.auto]);
    first.complete(openAiReply('OK'));
    await Future.wait([running, next]);
    final sent = connect.requests.where((r) => r.method == 'POST');
    expect(sent.first.body['reasoning_effort'], 'high');
    expect(sent.last.body, isNot(contains('reasoning_effort')));
    expect(sent, hasLength(2));
  });

  test('Responses 目录刷新后旧档位失效，使用当前模型的参数', () async {
    var levels = ['high', 'xhigh'];
    final connect = FakeAiConnect(
      (_) => responsesReply([responsesText('OK')]),
      getHandler: (_) => Response<dynamic>(
        statusCode: 200,
        body: {
          'data': [
            {
              'id': 'custom-model',
              'capabilities': {
                'reasoning': {'levels': levels},
              },
            },
          ],
        },
      ),
    );
    final app = await setup(connect, format: AiApiFormat.openaiResponses);
    await loadModels(app.agent);
    app.agent.selectReasoningEffort(AiReasoningEffort.xhigh);
    await app.agent.modesSaved;
    await app.agent.send('xhigh');
    expect(connect.requests.last.body['reasoning'], {'effort': 'xhigh'});
    levels = ['low'];
    await loadModels(app.agent);
    expect(app.agent.activeReasoningEffort, AiReasoningEffort.auto);
    await app.agent.send('automatic');
    expect(connect.requests.last.body, isNot(contains('reasoning')));
  });

  test('Gemini 兼容网关只发送声明的 thinkingLevel，并保留网关地址', () async {
    final connect = FakeAiConnect(
      (_) => geminiReply('OK'),
      getHandler: (_) => const Response<dynamic>(
        statusCode: 200,
        body: {
          'models': [
            {
              'name': 'models/custom-model',
              'supportedThinkingLevels': ['LOW', 'HIGH'],
              'supportedGenerationMethods': ['generateContent'],
            },
            {
              'name': 'models/proxy',
              'supported_thinking_levels': ['minimal'],
            },
          ],
        },
      ),
    );
    final app = await setup(connect, format: AiApiFormat.gemini);
    await app.agent.ensureCachedModels();
    expect(app.agent.reasoningOptions, [
      AiReasoningEffort.auto,
      AiReasoningEffort.low,
      AiReasoningEffort.high,
    ]);
    app.agent.selectReasoningEffort(AiReasoningEffort.medium);
    expect(app.agent.activeReasoningEffort, AiReasoningEffort.auto);
    app.agent.selectReasoningEffort(AiReasoningEffort.low);
    await app.agent.send('low');
    expect(connect.requests.last.body['generationConfig'], {
      'thinkingConfig': {'thinkingLevel': 'LOW'},
    });
    expect(Uri.parse(connect.requests.last.url!).host, 'api.test');
    await app.agent.selectActiveModel('proxy');
    expect(app.agent.reasoningOptions, [
      AiReasoningEffort.auto,
      AiReasoningEffort.minimal,
    ]);
  });

  test('Anthropic 详情收窄目录档位，首个请求发送前重新校验', () async {
    final connect = FakeAiConnect(
      (_) => anthropicReply([
        {'type': 'text', 'text': 'OK'},
      ]),
      getHandler: (request) => Response<dynamic>(
        statusCode: 200,
        body: request.url!.contains('/models/')
            ? {
                'id': 'custom-model',
                'max_tokens': 8192,
                'capabilities': {
                  'effort': {'low': true},
                },
              }
            : {
                'data': [
                  {
                    'id': 'custom-model',
                    'reasoning_efforts': ['high', 'low'],
                  },
                ],
              },
      ),
    );
    final app = await setup(connect, format: AiApiFormat.anthropic);
    await app.agent.ensureCachedModels();
    app.agent.selectReasoningEffort(AiReasoningEffort.high);
    await app.agent.modesSaved;
    await app.agent.send('first');
    expect(app.agent.reasoningOptions, [
      AiReasoningEffort.auto,
      AiReasoningEffort.low,
    ]);
    expect(app.agent.activeReasoningEffort, AiReasoningEffort.auto);
    expect(connect.requests.last.body, isNot(contains('thinking')));
    expect(connect.requests.last.body, isNot(contains('output_config')));
    expect(app.agent.error.value, isNull);
  });

  test('Anthropic 能力限定强度，原始思考和签名随工具结果完整回传', () async {
    const thinking = {
      'type': 'thinking',
      'thinking': '',
      'signature': 'signed-thinking',
    };
    const redacted = {
      'type': 'redacted_thinking',
      'data': 'encrypted-thinking',
    };
    var posts = 0;
    final connect = FakeAiConnect(
      (_) => ++posts == 1
          ? anthropicReply([
              thinking,
              redacted,
              {'type': 'text', 'text': 'Checking'},
              {
                'type': 'tool_use',
                'id': 'thinking-tool',
                'name': 'read_skill',
                'input': {'id': 'ssh'},
              },
            ])
          : anthropicReply([
              {'type': 'text', 'text': 'OK'},
            ]),
      getHandler: (_) => const Response<dynamic>(
        statusCode: 200,
        body: {
          'data': [
            {
              'id': 'custom-model',
              'max_tokens': 64000,
              'capabilities': {
                'effort': {
                  'supported': true,
                  'low': {'supported': true},
                  'high': {'supported': true},
                },
                'thinking': {
                  'supported': true,
                  'types': {
                    'adaptive': {'supported': true},
                  },
                },
              },
            },
          ],
        },
      ),
    );
    final app = await setup(connect, format: AiApiFormat.anthropic);
    await loadModels(app.agent);
    expect(app.agent.reasoningOptions, [
      AiReasoningEffort.auto,
      AiReasoningEffort.low,
      AiReasoningEffort.high,
    ]);
    app.agent.selectReasoningEffort(AiReasoningEffort.max);
    expect(app.agent.reasoningEffort.value, AiReasoningEffort.auto);
    app.agent.selectReasoningEffort(AiReasoningEffort.high);
    await app.agent.send('SSH help');
    final messages = connect.requests.last.body['messages'] as List<dynamic>;
    final assistant = messages[1] as Map;
    expect((assistant['content'] as List).take(2), [thinking, redacted]);
    expect(connect.requests.last.body['thinking'], {'type': 'adaptive'});
    expect(connect.requests.last.body['output_config'], {'effort': 'high'});
    expect(jsonEncode(messages.last), contains('thinking-tool'));
    expect(
      app.agent.entries.any((entry) => entry.text.contains('signed-thinking')),
      isFalse,
    );
    await app.agent.send('Continue');
    expect(
      jsonEncode(connect.requests.last.body['messages']),
      contains('signed-thinking'),
    );
    app.agent.selectReasoningEffort(AiReasoningEffort.low);
    await app.agent.send('New effort');
    expect(
      jsonEncode(connect.requests.last.body['messages']),
      isNot(contains('signed-thinking')),
    );
    expect(app.agent.error.value, isNull);
  });

  test('Anthropic 只声明 enabled 时按支持的档位设置预算', () async {
    final connect = FakeAiConnect(
      (_) => anthropicReply([
        {'type': 'text', 'text': 'OK'},
      ]),
      getHandler: (_) => const Response<dynamic>(
        statusCode: 200,
        body: {
          'data': [
            {
              'id': 'custom-model',
              'max_tokens': 8192,
              'reasoning_efforts': ['low', 'high'],
              'capabilities': {
                'thinking': {
                  'types': {
                    'enabled': {'supported': true},
                  },
                },
              },
            },
          ],
        },
      ),
    );
    final app = await setup(connect, format: AiApiFormat.anthropic);
    await app.agent.ensureCachedModels();
    expect(app.agent.reasoningOptions, [
      AiReasoningEffort.auto,
      AiReasoningEffort.low,
      AiReasoningEffort.high,
    ]);
    app.agent.selectReasoningEffort(AiReasoningEffort.high);
    await app.agent.send('budget');
    final body = connect.requests.last.body;
    expect(body['thinking'], {'type': 'enabled', 'budget_tokens': 8191});
    expect(body, isNot(contains('output_config')));
  });

  test('Anthropic 旧式思考使用能力预算且小于输出上限，临时测试不污染缓存', () async {
    final connect = FakeAiConnect(
      (_) => anthropicReply([
        {'type': 'text', 'text': 'OK'},
      ]),
      getHandler: (request) {
        final draft = request.headers!['x-api-key'] == 'draft-key';
        final model = {
          'id': 'custom-model',
          'max_tokens': draft ? 2048 : 4096,
          'capabilities': {
            'effort': {'supported': false},
            'thinking': {
              'supported': true,
              'types': {
                'adaptive': {'supported': false},
                'enabled': {'supported': !draft},
              },
            },
          },
        };
        return Response<dynamic>(
          statusCode: 200,
          body: request.url!.contains('/models/')
              ? model
              : {
                  'data': [model],
                },
        );
      },
    );
    final app = await setup(connect, format: AiApiFormat.anthropic);
    await loadModels(app.agent);
    expect(app.agent.reasoningOptions, [
      AiReasoningEffort.auto,
      AiReasoningEffort.low,
      AiReasoningEffort.medium,
      AiReasoningEffort.high,
    ]);
    await app.agent.testConnection(
      app.settings.state.value.apiConfig!,
      apiKey: 'draft-key',
    );
    app.agent.selectReasoningEffort(AiReasoningEffort.medium);
    await app.agent.send('Think');
    expect(connect.requests.last.body['max_tokens'], 4096);
    expect(connect.requests.last.body['thinking'], {
      'type': 'enabled',
      'budget_tokens': 4095,
    });
    expect(connect.requests.last.body, isNot(contains('output_config')));
    expect(app.agent.error.value, isNull);
  });

  test('服务商拒绝思考参数时给出可恢复提示且不泄露错误原文', () async {
    final connect = FakeAiConnect(
      (_) => const Response<dynamic>(
        statusCode: 400,
        body: {
          'error': {'message': 'reasoning_effort unsupported private-test-key'},
        },
      ),
    );
    final app = await setup(connect);
    app.agent.selectReasoningEffort(AiReasoningEffort.high);
    await app.agent.send('Think');
    expect(app.agent.error.value, '当前模型不支持所选思考强度，请选择自动或其他强度');
    expect(app.agent.error.value, isNot(contains('private-test-key')));
  });

  test('技能工具循环返回关联结果，模型不直接执行命令', () async {
    var count = 0;
    final connect = FakeAiConnect(
      (_) => ++count == 1
          ? openAiReply(
              '',
              calls: [
                tool('read_skill', {'id': 'ssh'}),
              ],
            )
          : openAiReply('Check DNS.'),
    );
    final app = await setup(connect);
    await app.agent.send('SSH fails');
    final messages = connect.requests.last.body['messages'] as List<dynamic>;
    expect((messages.last as Map)['role'], 'tool');
    expect((messages.last as Map)['tool_call_id'], 'call-1');
    expect((messages.last as Map)['content'], contains('host-key'));
    expect(
      app.agent.entries.any(
        (e) => e.kind == AgentEntryKind.tool && e.text == 'SSH 运维',
      ),
      isTrue,
    );
  });

  test('Anthropic 使用 system、版本头、tool_use 和 user tool_result', () async {
    var count = 0;
    final connect = FakeAiConnect(
      (_) => ++count == 1
          ? anthropicReply([
              {
                'type': 'tool_use',
                'id': 'claude-call',
                'name': 'read_skill',
                'input': {'id': 'rdp'},
              },
              {
                'type': 'tool_use',
                'id': 'claude-context',
                'name': 'get_workspace_context',
                'input': <String, Object>{},
              },
            ])
          : anthropicReply([
              {'type': 'text', 'text': 'Check NLA.'},
            ]),
      getHandler: (_) => const Response<dynamic>(
        statusCode: 200,
        body: {'id': 'custom-model', 'max_tokens': 131072},
      ),
    );
    final app = await setup(connect, format: AiApiFormat.anthropic);
    await app.agent.send('RDP fails');
    final request = connect.requests.last;
    expect(request.url, 'https://api.test/v1/messages');
    expect(request.headers!['x-api-key'], 'private-test-key');
    expect(request.headers!['anthropic-version'], '2023-06-01');
    expect(request.body['system'], isA<String>());
    expect(request.body['max_tokens'], 131072);
    final messages = request.body['messages'] as List<dynamic>;
    expect((messages[1] as Map)['role'], 'assistant');
    final results = (messages.last as Map)['content'] as List<dynamic>;
    expect((messages.last as Map)['role'], 'user');
    expect(results.map((dynamic b) => (b as Map)['tool_use_id']), [
      'claude-call',
      'claude-context',
    ]);
    expect(app.agent.error.value, isNull);
  });

  test('Responses 保留 reasoning 和 call_id，工具往返及后续聊天不要求输出上限', () async {
    var count = 0;
    final reasoning = <String, Object>{
      'id': 'rs-1',
      'type': 'reasoning',
      'summary': <Object>[],
      'encrypted_content': 'encrypted-fixture',
    };
    final call = <String, Object>{
      'id': 'fc-1',
      'type': 'function_call',
      'call_id': 'responses-call',
      'name': 'read_skill',
      'arguments': '{"id":"ssh"}',
      'status': 'completed',
    };
    final connect = FakeAiConnect(
      (_) => ++count == 1
          ? responsesReply([reasoning, call])
          : responsesReply([responsesText('Check the host key.')]),
    );
    final app = await setup(connect, format: AiApiFormat.openaiResponses);
    await app.agent.send('SSH fails');
    expect(app.agent.error.value, isNull);
    final request = connect.requests[1];
    expect(request.url, 'https://api.test/v1/responses');
    expect(request.headers!['Authorization'], 'Bearer private-test-key');
    expect(request.body['instructions'], isA<String>());
    expect(request.body['store'], isFalse);
    expect(request.body['include'], ['reasoning.encrypted_content']);
    expect(request.body, isNot(contains('max_tokens')));
    expect(request.body, isNot(contains('max_output_tokens')));
    final input = request.body['input'] as List<dynamic>;
    expect(input[1], reasoning);
    expect(input[2], call);
    expect(input.last, {
      'type': 'function_call_output',
      'call_id': 'responses-call',
      'output': contains('host-key'),
    });
    final tools = request.body['tools'] as List<dynamic>;
    expect((tools.first as Map)['type'], 'function');
    expect((tools.first as Map)['name'], 'read_skill');
    expect((tools.first as Map).containsKey('function'), isFalse);
    await app.agent.send('What next?');
    expect(app.agent.error.value, isNull);
    expect(
      jsonEncode(connect.requests.last.body),
      contains('encrypted-fixture'),
    );
    expect((connect.requests.last.body['input'] as List).last, {
      'role': 'user',
      'content': 'What next?',
    });
  });

  test('Responses 更换模型或 Key 后重建历史，不回放其他配置的加密项目', () {
    AiModelConfig config(String model, String ref) => AiModelConfig(
      id: 'fixture',
      name: 'fixture',
      format: AiApiFormat.openaiResponses,
      baseUrl: 'https://provider.test/v1',
      model: model,
      secretRef: ref,
    );
    final original = config('model-a', 'key-a');
    final turn = AgentApiCodec.parse(AiApiFormat.openaiResponses, {
      'status': 'completed',
      'output': [
        {
          'type': 'reasoning',
          'id': 'rs',
          'summary': <Object>[],
          'encrypted_content': 'private-reasoning',
        },
        responsesText('Earlier answer'),
      ],
    }, responsesScope: AgentApiCodec.responsesScope(original)).turn;
    for (final changed in [
      config('model-b', 'key-a'),
      config('model-a', 'key-b'),
    ]) {
      final body = AgentApiCodec.request(changed, 'system', [
        const AgentTurn('user', 'Earlier question'),
        turn,
        const AgentTurn('user', 'New question'),
      ]);
      expect(jsonEncode(body), isNot(contains('private-reasoning')));
      expect((body['input'] as List)[1], {
        'role': 'assistant',
        'content': 'Earlier answer',
      });
    }
  });

  test('Responses 拒绝错误状态，截断的工具调用不执行', () async {
    expect(
      () => AgentApiCodec.parse(AiApiFormat.openaiResponses, {
        'status': 'failed',
        'output': [responsesText('partial')],
      }),
      throwsA(isA<AgentApiException>()),
    );
    final connect = FakeAiConnect(
      (_) => const Response<dynamic>(
        statusCode: 200,
        body: {
          'status': 'incomplete',
          'incomplete_details': {'reason': 'max_output_tokens'},
          'output': [
            {
              'type': 'function_call',
              'id': 'fc',
              'call_id': 'call',
              'name': 'read_skill',
              'arguments': '{"id":"ssh"}',
            },
          ],
        },
      ),
    );
    final app = await setup(connect, format: AiApiFormat.openaiResponses);
    await app.agent.send('SSH fails');
    expect(connect.requests, hasLength(1));
    expect(
      app.agent.entries.where((entry) => entry.kind == AgentEntryKind.tool),
      isEmpty,
    );
    expect(app.agent.error.value, 'AI 回复达到服务商长度上限，请缩小问题或继续提问');
  });

  test('模型列表支持当前 Key、保险库 Key、分页去重，并缓存 Anthropic 模型能力', () async {
    final connect = FakeAiConnect(
      (_) => anthropicReply([
        {'type': 'text', 'text': 'OK'},
      ]),
      getHandler: (request) => Response<dynamic>(
        statusCode: 200,
        body: Uri.parse(request.url!).queryParameters.containsKey('after_id')
            ? {
                'data': [
                  {'id': 'custom-model', 'max_tokens': 131072},
                ],
                'has_more': false,
              }
            : {
                'data': [
                  {'id': 'z-model'},
                  {'id': 'custom-model', 'max_tokens': 131072},
                ],
                'has_more': true,
                'last_id': 'page-1',
              },
      ),
    );
    final app = await setup(connect, format: AiApiFormat.anthropic);
    final modelId = app.settings.state.value.selectedModel!.id;
    final models = await app.agent.fetchModels(
      format: AiApiFormat.anthropic,
      baseUrl: 'https://api.test/v1/messages',
      apiKey: '',
      modelConfigId: modelId,
    );
    expect(models.map((model) => model.id), ['custom-model', 'z-model']);
    expect(connect.requests.first.headers!['x-api-key'], 'private-test-key');
    expect(Uri.parse(connect.requests.first.url!).path, '/v1/models');
    expect(
      Uri.parse(connect.requests.last.url!).queryParameters['after_id'],
      'page-1',
    );
    await app.agent.send('Hello');
    expect(app.agent.error.value, isNull);
    expect(
      connect.requests.where((request) => request.method == 'GET'),
      hasLength(2),
    );
    expect(connect.requests.last.body['max_tokens'], 131072);
    await app.agent.fetchModels(
      format: AiApiFormat.openaiResponses,
      baseUrl: 'https://api.test/proxy/v1/responses',
      apiKey: 'new-key',
      modelConfigId: modelId,
    );
    expect(connect.requests.last.headers!['Authorization'], 'Bearer new-key');
    expect(Uri.parse(connect.requests.last.url!).path, '/proxy/v1/models');
  });

  test('并行目录共用一次请求，缺少上限的迟到详情保留已知上限', () async {
    final detailStarted = Completer<void>();
    final detail = Completer<Response<dynamic>>();
    var listings = 0;
    final connect = FakeAiConnect(
      (_) => anthropicReply([
        {'type': 'text', 'text': 'OK'},
      ]),
      getHandler: (request) {
        if (Uri.parse(request.url!).path.endsWith('/custom-model')) {
          detailStarted.complete();
          return detail.future;
        }
        if (++listings > 1) return const Response<dynamic>(statusCode: 404);
        return const Response<dynamic>(
          statusCode: 200,
          body: {
            'data': [
              {'id': 'custom-model', 'max_tokens': 48000},
            ],
          },
        );
      },
    );
    final app = await setup(connect, format: AiApiFormat.anthropic);
    final sending = app.agent.send('Hello');
    await detailStarted.future;
    final catalogs = await Future.wait([
      app.agent.ensureCachedModels(),
      app.agent.ensureCachedModels(),
    ]);
    expect(catalogs.first, catalogs.last);
    expect(listings, 1);
    expect(app.agent.loadingModels.value, isFalse);
    detail.complete(
      const Response<dynamic>(statusCode: 200, body: {'id': 'custom-model'}),
    );
    await sending;
    expect(app.agent.error.value, isNull);
    expect(listings, 2);
    expect(connect.requests.last.body['max_tokens'], 48000);
    await app.agent.send('Again');
    expect(connect.requests.last.body['max_tokens'], 48000);
    expect(listings, 2);
  });

  test('模型列表校验发生在请求前，获取错误不会泄露 Key 或服务端原文', () async {
    final connect = FakeAiConnect(
      (_) => openAiReply('OK'),
      getHandler: (_) =>
          const Response<dynamic>(statusCode: 401, body: 'private-test-key'),
    );
    final app = await setup(connect);
    for (final url in ['', 'https://p.test/?api_key=secret']) {
      await expectLater(
        app.agent.fetchModels(
          format: AiApiFormat.openai,
          baseUrl: url,
          apiKey: 'key',
        ),
        throwsA(isA<AgentApiException>()),
      );
    }
    await expectLater(
      app.agent.fetchModels(
        format: AiApiFormat.openai,
        baseUrl: 'https://p.test',
      ),
      throwsA(isA<AgentApiException>()),
    );
    expect(connect.requests, isEmpty);
    await expectLater(
      app.agent.fetchModels(
        format: AiApiFormat.openai,
        baseUrl: 'https://p.test',
        apiKey: 'private-test-key',
      ),
      throwsA(
        isA<AgentApiException>().having(
          (error) => error.message,
          'message',
          'AI API 认证失败，请检查 API Key',
        ),
      ),
    );
  });

  test('Anthropic 兼容服务没有目录时仍可手输模型并使用服务商默认输出', () async {
    final connect = FakeAiConnect(
      (_) => anthropicReply([
        {'type': 'text', 'text': 'OK'},
      ]),
    );
    final app = await setup(connect, format: AiApiFormat.anthropic);
    await app.agent.send('Hello');
    expect(app.agent.error.value, isNull);
    expect(connect.requests.last.method, 'POST');
    expect(connect.requests.last.body, isNot(contains('max_tokens')));
  });

  test('Anthropic 服务商强制上限但未提供模型能力时明确提示', () async {
    final connect = FakeAiConnect(
      (_) => const Response<dynamic>(
        statusCode: 400,
        body: {
          'error': {'message': 'max_tokens is required: private-test-key'},
        },
      ),
    );
    final app = await setup(connect, format: AiApiFormat.anthropic);
    await app.agent.send('Hello');
    expect(app.agent.error.value, '无法读取 Anthropic 模型输出上限，请检查服务商的模型接口');
    expect(connect.requests.last.body, isNot(contains('max_tokens')));
  });

  test('Anthropic 模型详情不可用时可从模型列表读取最大输出能力', () async {
    final connect = FakeAiConnect(
      (_) => anthropicReply([
        {'type': 'text', 'text': 'OK'},
      ]),
      getHandler: (request) => Uri.parse(request.url!).path.endsWith('/models')
          ? const Response<dynamic>(
              statusCode: 200,
              body: {
                'data': [
                  {'id': 'custom-model', 'max_tokens': 96000},
                ],
              },
            )
          : const Response<dynamic>(statusCode: 404),
    );
    final app = await setup(connect, format: AiApiFormat.anthropic);
    await app.agent.send('Hello');
    expect(app.agent.error.value, isNull);
    expect(connect.requests.last.body['max_tokens'], 96000);
  });

  test('命令建议绑定原会话，未经批准不发送，切换标签后仍发送原目标', () async {
    var count = 0;
    final connect = FakeAiConnect(
      (_) => ++count == 1
          ? openAiReply(
              '',
              calls: [
                tool('propose_ssh_command', {
                  'command': 'df -h',
                  'purpose': 'Check disk',
                }),
              ],
            )
          : openAiReply('Review the proposed command.'),
    );
    final app = await setup(connect);
    final first = <String>[];
    final second = <String>[];
    app.sessions.sessions.addAll([
      terminal('one', first),
      terminal('two', second),
    ]);
    app.sessions.activeSessionId.value = 'one';
    app.agent.setReferencedSessions([app.sessions.activeSession!]);
    final run = app.agent.send('Check disk');
    final proposal = await pendingCommand(app.agent);
    expect(first, isEmpty);
    expect(second, isEmpty);
    app.sessions.activeSessionId.value = 'two';
    expect(app.agent.approveCommand(proposal), isTrue);
    expect(first, ['df -h\r']);
    expect(second, isEmpty);
    expect(app.agent.approveCommand(proposal), isFalse);
    expect(first, hasLength(1));
    app.sessions.sessions.first.terminal!.writeText('disk output\r\n');
    await run;
    expect(jsonEncode(connect.requests.last.body), contains('disk output'));
    expect(app.agent.waitingForApproval.value, isFalse);
  });

  test('会话已替换或关闭时拒绝发送，RDP 和未共享时拒绝命令工具', () async {
    var count = 0;
    final connect = FakeAiConnect(
      (_) => ++count % 2 == 1
          ? openAiReply(
              '',
              calls: [
                tool('propose_ssh_command', {
                  'command': 'whoami',
                  'purpose': 'Account',
                }),
              ],
            )
          : openAiReply('Review.'),
    );
    final app = await setup(connect);
    final written = <String>[];
    app.sessions.sessions.add(terminal('one', written));
    app.sessions.activeSessionId.value = 'one';
    await app.agent.send('Run whoami');
    expect(app.agent.entries.where((e) => e.command != null), isEmpty);
    app.agent.setReferencedSessions([app.sessions.activeSession!]);
    final run = app.agent.send('Run whoami');
    final proposal = await pendingCommand(app.agent);
    app.sessions.sessions[0] = terminal('one', written);
    expect(app.agent.approveCommand(proposal), isFalse);
    expect(written, isEmpty);
    await run;
    app.sessions.sessions[0] = const Session(
      id: 'one',
      host: Host(
        id: 'one',
        name: 'RDP',
        hostname: 'rdp',
        serviceType: ServiceType.rdp,
      ),
      kind: SessionKind.remoteDesktop,
      phase: SessionPhase.ready,
    );
    await app.agent.send('Run PowerShell');
    expect(app.agent.entries.where((e) => e.command != null), hasLength(1));
  });

  test('状态工具仅在共享会话时读取，响应不把单次累计 CPU 当作占用率', () async {
    var count = 0;
    final connect = FakeAiConnect(
      (_) => ++count % 2 == 1
          ? openAiReply('', calls: [tool('get_server_status', {})])
          : openAiReply('Memory is 50%.'),
    );
    final app = await setup(connect);
    final engine = _SshSession();
    app.sessions.sessions.add(terminal('one', [], engine: engine));
    app.sessions.activeSessionId.value = 'one';
    await app.agent.send('Status?');
    expect(engine.reads, 0);
    app.agent.setReferencedSessions([app.sessions.activeSession!]);
    await app.agent.send('Status?');
    expect(engine.reads, 1);
    final messages = connect.requests.last.body['messages'] as List<dynamic>;
    final data = jsonDecode(
      (messages.last as Map)['content'] as String,
    ) as Map<String, dynamic>;
    expect(data['memoryAvailableBytes'], 4000);
    expect(data['cpuFraction'], isNull);
  });

  test('移动标签保留已引用的终端，批量关闭只去掉实际关闭的引用', () async {
    final app = await setup(FakeAiConnect((_) => openAiReply('OK')));
    app.agent.onInit();
    final first = terminal('first', []);
    final second = terminal('second', []);
    final third = terminal('third', []);
    app.sessions.sessions.addAll([first, second, third]);
    app.agent.setReferencedSessions([first, third]);
    app.sessions.reorder([third.id, second.id, first.id]);
    expect(app.agent.selectedSessions, [first, third]);
    await app.sessions.closeOthers(first.id);
    expect(app.agent.selectedSessions, [first]);
  });

  test('只读取 @ 所选终端，自动携带近期输出且读取工具能获得新输出', () async {
    late Session selected;
    var count = 0;
    final connect = FakeAiConnect((_) {
      if (++count == 1) {
        selected.terminal!.writeText('\r\nnew-port-listener');
        return openAiReply(
          '',
          calls: [
            tool('read_terminal_output', {'lines': 200}),
          ],
        );
      }
      return openAiReply('Port 80 is in use.');
    });
    final app = await setup(connect);
    final written = <String>[];
    selected = terminal('selected', written);
    selected.terminal!.writeText(
      'nginx LISTEN :80\r\n',
      foreground: (1 << 25) | 1,
    );
    final other = terminal('other', [])
      ..terminal!.writeText('unselected-private-output');
    app.sessions.sessions.addAll([selected, other]);
    app.sessions.activeSessionId.value = other.id;
    app.agent.setReferencedSessions([selected]);
    expect(app.agent.selectedSessions, [selected]);
    await app.agent.send('Check port 80');
    final first = jsonEncode(connect.requests.first.body);
    final last = jsonEncode(connect.requests.last.body);
    expect(first, contains('nginx LISTEN :80'));
    expect(last, contains('new-port-listener'));
    expect(last, isNot(contains('unselected-private-output')));
    expect(last, isNot(contains('sensitive-user')));
    expect(last, isNot(contains('secret-note')));
    expect(written, isEmpty);
    expect(app.agent.error.value, isNull);
  });

  test('未选择会话时读取工具不能读取活动页签输出；选中后输出有界', () async {
    var count = 0;
    final connect = FakeAiConnect(
      (_) => (++count).isOdd
          ? openAiReply('', calls: [tool('read_terminal_output', {})])
          : openAiReply('OK'),
    );
    final app = await setup(connect);
    final selected = terminal('one', []);
    selected.terminal!.writeText('unshared-only-output');
    app.sessions.sessions.add(selected);
    app.sessions.activeSessionId.value = selected.id;
    await app.agent.send('Read output');
    expect(
      jsonEncode(connect.requests.last.body),
      isNot(contains('unshared-only-output')),
    );
    app.agent.setReferencedSessions([selected]);
    selected.terminal!.resize(240, 24);
    for (var index = 0; index < 400; index++) {
      selected.terminal!.writeText('line-$index ${'x' * 180}\r\n');
    }
    await app.agent.send('Read latest output');
    final messages = connect.requests.last.body['messages'] as List<dynamic>;
    final result =
        jsonDecode((messages.last as Map)['content'] as String) as Map;
    expect((result['output'] as String).length, lessThanOrEqualTo(16000));
    expect(result['output'], contains('line-399'));
    expect(result['output'], isNot(contains('line-0 ')));
    expect(result['truncated'], isTrue);
    expect(result['completionKnown'], isFalse);
  });

  test('多个引用分别读取输出和状态，不读取未引用会话，也不猜测缺失目标', () async {
    late Session first;
    late Session second;
    var count = 0;
    final connect = FakeAiConnect((_) {
      if (++count > 1) return openAiReply('Compared.');
      first.terminal!.writeText('alpha-new-output\r\n');
      second.terminal!.writeText('beta-new-output\r\n');
      return openAiReply(
        '',
        calls: [
          tool('get_workspace_context', {}, id: 'context'),
          tool('read_terminal_output', {'session_id': 'alpha'}, id: 'alpha'),
          tool('read_terminal_output', {'session_id': 'beta'}, id: 'beta'),
          tool('read_terminal_output', {
            'session_id': 'private',
          }, id: 'foreign'),
          tool('read_terminal_output', {}, id: 'ambiguous'),
          tool('get_server_status', {'session_id': 'beta'}, id: 'status'),
        ],
      );
    });
    final app = await setup(connect);
    final alphaEngine = _SshSession();
    final betaEngine = _SshSession();
    first = terminal('alpha', [], engine: alphaEngine)
      ..terminal!.writeText('alpha-initial-output\r\n');
    second = terminal('beta', [], engine: betaEngine)
      ..terminal!.writeText('beta-initial-output\r\n');
    app.sessions.sessions.addAll([
      first,
      second,
      terminal('private', [])
        ..terminal!.writeText('unreferenced-private-output'),
    ]);
    app.sessions.activeSessionId.value = 'private';
    app.agent.setReferencedSessions([first, second, first]);
    expect(app.agent.selectedSessions, [first, second]);
    await app.agent.send('Compare @Host alpha and @Host beta');
    final initial = jsonEncode(connect.requests.first.body);
    expect(initial, contains('alpha-initial-output'));
    expect(initial, contains('beta-initial-output'));
    final payload = jsonEncode(connect.requests.last.body);
    expect(payload, isNot(contains('unreferenced-private-output')));
    expect(payload, isNot(contains('secret-note')));
    final messages = connect.requests.last.body['messages'] as List<dynamic>;
    final results = {
      for (final dynamic message in messages)
        if ((message as Map)['role'] == 'tool')
          message['tool_call_id']: jsonDecode(message['content'] as String),
    };
    expect((results['context'] as Map)['sessions'], hasLength(2));
    expect((results['alpha'] as Map)['output'], contains('alpha-new-output'));
    expect(
      (results['alpha'] as Map)['output'],
      isNot(contains('beta-new-output')),
    );
    expect((results['beta'] as Map)['output'], contains('beta-new-output'));
    expect((results['foreign'] as Map)['available'], isFalse);
    expect((results['ambiguous'] as Map)['available'], isFalse);
    expect((results['status'] as Map)['session_id'], 'beta');
    expect(alphaEngine.reads, 0);
    expect(betaEngine.reads, 1);
    expect(app.agent.error.value, isNull);
  });

  for (final mode in AgentAccessMode.values) {
    test('$mode 多引用的命令缺少目标或指定未引用目标时不发送', () async {
      var count = 0;
      final connect = FakeAiConnect(
        (_) => ++count == 1
            ? openAiReply(
                '',
                calls: [
                  tool('propose_ssh_command', {
                    'command': 'whoami',
                    'purpose': 'Check identity',
                  }, id: 'ambiguous'),
                  tool('propose_ssh_command', {
                    'session_id': 'private',
                    'command': 'whoami',
                    'purpose': 'Check identity',
                  }, id: 'foreign'),
                ],
              )
            : openAiReply('Choose a referenced target.'),
      );
      final app = await setup(connect);
      final written = <String>[];
      final first = terminal('alpha', written);
      final second = terminal('beta', written);
      app.sessions.sessions.addAll([
        first,
        second,
        terminal('private', written),
      ]);
      app.agent.setReferencedSessions([first, second]);
      app.agent.selectAccessMode(mode);
      await app.agent.send('Check identity on the servers');
      expect(written, isEmpty);
      expect(app.agent.entries.where((e) => e.command != null), isEmpty);
      expect(
        jsonEncode(connect.requests.last.body),
        contains('Specify session_id'),
      );
    });
  }

  test('多引用批准卡固定单个目标，编辑下一条草稿不会改变运行中的目标', () async {
    var count = 0;
    final connect = FakeAiConnect(
      (_) => ++count == 1
          ? openAiReply(
              '',
              calls: [
                tool('propose_ssh_command', {
                  'session_id': 'beta',
                  'command': 'whoami',
                  'purpose': 'Check identity',
                }),
              ],
            )
          : openAiReply('Observed.'),
    );
    final app = await setup(connect);
    final firstWrites = <String>[];
    final secondWrites = <String>[];
    final first = terminal('alpha', firstWrites);
    final second = terminal('beta', secondWrites);
    second.terminal!.onOutput = (input) {
      secondWrites.add(input);
      second.terminal!.writeText('beta-user\r\n');
    };
    app.sessions.sessions.addAll([first, second]);
    app.agent.setReferencedSessions([first, second]);
    final run = app.agent.send('Read @Host alpha and @Host beta');
    final proposal = await pendingCommand(app.agent);
    expect(proposal.target, same(second));
    expect(secondWrites, isEmpty);
    app.agent.setReferencedSessions([]);
    app.sessions.activeSessionId.value = first.id;
    expect(app.agent.approveCommand(proposal), isTrue);
    await run;
    expect(firstWrites, isEmpty);
    expect(secondWrites, ['whoami\r']);
  });

  for (final format in AiApiFormat.values) {
    test('$format 多引用完全访问只输入指定会话并将输出送回模型继续分析', () async {
      var count = 0;
      final connect = FakeAiConnect((_) {
        if (++count == 1) {
          return switch (format) {
            AiApiFormat.openai => openAiReply(
              '',
              calls: [
                tool('propose_ssh_command', {
                  'session_id': 'one',
                  'command': 'ss -lntp',
                  'purpose': 'Check listeners',
                }),
              ],
            ),
            AiApiFormat.openaiResponses => responsesReply([
              {
                'type': 'function_call',
                'call_id': 'input-1',
                'name': 'propose_ssh_command',
                'arguments': '{"session_id":"one","command":"ss -lntp","purpose":"Check listeners"}',
              },
            ]),
            AiApiFormat.anthropic => anthropicReply([
              {
                'type': 'tool_use',
                'id': 'input-1',
                'name': 'propose_ssh_command',
                'input': {
                  'session_id': 'one',
                  'command': 'ss -lntp',
                  'purpose': 'Check listeners',
                },
              },
            ]),
            AiApiFormat.gemini => geminiReply(
              '',
              calls: [
                {
                  'functionCall': {
                    'id': 'input-1',
                    'name': 'propose_ssh_command',
                    'args': {
                      'session_id': 'one',
                      'command': 'ss -lntp',
                      'purpose': 'Check listeners',
                    },
                  },
                  'thoughtSignature': 'fixture-signature',
                },
              ],
            ),
          };
        }
        return switch (format) {
          AiApiFormat.openai => openAiReply('nginx owns port 80.'),
          AiApiFormat.openaiResponses => responsesReply([
            responsesText('nginx owns port 80.'),
          ]),
          AiApiFormat.anthropic => anthropicReply([
            {'type': 'text', 'text': 'nginx owns port 80.'},
          ]),
          AiApiFormat.gemini => geminiReply('nginx owns port 80.'),
        };
      });
      final app = await setup(connect, format: format);
      final written = <String>[];
      final otherWrites = <String>[];
      final target = terminal('one', written);
      target.terminal!.onOutput = (input) {
        written.add(input);
        target.terminal!.writeText('\r\nnginx LISTEN 0.0.0.0:80\r\n');
      };
      final second = terminal('two', otherWrites);
      app.sessions.sessions.addAll([target, second]);
      app.agent.setReferencedSessions([target, second]);
      app.agent.selectAccessMode(AgentAccessMode.fullAccess);
      app.sessions.activeSessionId.value = 'two';
      await app.agent.send('Check port 80');
      expect(written, ['ss -lntp\r']);
      expect(otherWrites, isEmpty);
      expect(count, 2);
      expect(
        jsonEncode(connect.requests.last.body),
        contains('nginx LISTEN 0.0.0.0:80'),
      );
      expect(app.agent.entries.last.text, 'nginx owns port 80.');
      expect(
        app.agent.entries
            .firstWhere((entry) => entry.command != null)
            .command!
            .state
            .value,
        AgentCommandState.sent,
      );
      expect(app.agent.error.value, isNull);
    });
  }

  test('拒绝输入后模型获得拒绝结果，不向终端写入', () async {
    var count = 0;
    final connect = FakeAiConnect(
      (_) => ++count == 1
          ? openAiReply(
              '',
              calls: [
                tool('propose_ssh_command', {
                  'command': 'whoami',
                  'purpose': 'Check user',
                }),
              ],
            )
          : openAiReply('Input rejected.'),
    );
    final app = await setup(connect);
    final written = <String>[];
    final target = terminal('one', written);
    app.sessions.sessions.add(target);
    app.agent.setReferencedSessions([target]);
    final run = app.agent.send('Check user');
    final proposal = await pendingCommand(app.agent);
    expect(app.agent.waitingForApproval.value, isTrue);
    expect(count, 1);
    app.agent.rejectCommand(proposal);
    await run;
    expect(written, isEmpty);
    expect(jsonEncode(connect.requests.last.body), contains('Nothing sent'));
    expect(app.agent.waitingForApproval.value, isFalse);
    expect(app.agent.busy.value, isFalse);
  });

  test('停止或原连接替换会解除批准等待；新连接重新选择并沿用审核模式', () async {
    final connect = FakeAiConnect(
      (_) => openAiReply(
        '',
        calls: [
          tool('propose_ssh_command', {
            'command': 'whoami',
            'purpose': 'Check user',
          }),
        ],
      ),
    );
    final app = await setup(connect);
    app.agent.onInit();
    final written = <String>[];
    var target = terminal('one', written);
    app.sessions.sessions.add(target);
    app.agent.setReferencedSessions([target]);
    var run = app.agent.send('Check user');
    var proposal = await pendingCommand(app.agent);
    app.agent.stop();
    await run;
    expect(app.agent.approveCommand(proposal), isFalse);
    expect(written, isEmpty);
    run = app.agent.send('Check user');
    proposal = await pendingCommand(app.agent);
    app.sessions.sessions[0] = terminal('one', written);
    await run;
    expect(app.agent.selectedSessions, isEmpty);
    expect(app.agent.approveCommand(proposal), isFalse);
    expect(written, isEmpty);
    target = app.sessions.sessions.first;
    app.agent.setReferencedSessions([target]);
    app.agent.selectAccessMode(AgentAccessMode.fullAccess);
    final second = terminal('two', []);
    app.sessions.sessions.add(second);
    app.agent.setReferencedSessions([second]);
    expect(app.agent.accessMode.value, AgentAccessMode.fullAccess);
  });

  test('批准发送后停止立即结束输出等待，迟到输出不请求模型', () async {
    final connect = FakeAiConnect(
      (_) => openAiReply(
        '',
        calls: [
          tool('propose_ssh_command', {
            'command': 'sleep 60',
            'purpose': 'Wait',
          }),
        ],
      ),
    );
    final app = await setup(connect);
    final sent = Completer<void>();
    final target = terminal('one', []);
    target.terminal!.onOutput = (_) => sent.complete();
    app.sessions.sessions.add(target);
    app.agent.setReferencedSessions([target]);
    final run = app.agent.send('Wait');
    expect(app.agent.approveCommand(await pendingCommand(app.agent)), isTrue);
    await sent.future;
    final toolEntry = app.agent.entries.singleWhere(
      (entry) => entry.kind == AgentEntryKind.tool,
    );
    expect(toolEntry.toolSummary?.elapsedMs, isNull);
    app.agent.stop();
    await run;
    target.terminal!.writeText('late-output');
    expect(connect.requests, hasLength(1));
    expect(app.agent.busy.value, isFalse);
    expect(target.terminal!.listeners, isEmpty);
    expect(toolEntry.toolSummary?.cancelled, isTrue);
    expect(toolEntry.toolSummary?.outputLength, isNull);
    await app.agent.historySaved;
    final archived = AgentConversation.fromJson(
      app.history.items.values.single.toJson(),
    ).messages.singleWhere((entry) => entry.kind == AgentEntryKind.tool);
    expect(archived.toolSummary?.cancelled, isTrue);
  });

  testWidgets('终端无新输出时观察有超时，返回未知完成状态且不重复发送', (tester) async {
    var count = 0;
    final connect = FakeAiConnect(
      (_) => ++count == 1
          ? openAiReply(
              '',
              calls: [
                tool('propose_ssh_command', {
                  'command': 'sleep 60',
                  'purpose': 'Wait for process',
                }),
              ],
            )
          : openAiReply('No new output; completion is unknown.'),
    );
    final app = await setup(connect);
    final written = <String>[];
    final target = terminal('one', written);
    app.sessions.sessions.add(target);
    app.agent.setReferencedSessions([target]);
    final run = app.agent.send('Wait');
    await tester.pump();
    expect(app.agent.approveCommand(await pendingCommand(app.agent)), isTrue);
    await tester.pump();
    expect(written, ['sleep 60\r']);
    await tester.pump(const Duration(seconds: 9));
    await run;
    expect(written, hasLength(1));
    final messages = connect.requests.last.body['messages'] as List<dynamic>;
    final result =
        jsonDecode((messages.last as Map)['content'] as String) as Map;
    final output = result['terminal'] as Map;
    expect(output['observation'], 'observation_timeout');
    expect(output['outputChanged'], isFalse);
    expect(output['completionKnown'], isFalse);
    expect(target.terminal!.listeners, isEmpty);
  });

  testWidgets('读取工具能等候后续输出，读取期间不向会话写入', (tester) async {
    var count = 0;
    final connect = FakeAiConnect(
      (_) => ++count == 1
          ? openAiReply(
              '',
              calls: [
                tool('read_terminal_output', {'wait_ms': 5000}),
              ],
            )
          : openAiReply('Observed new output.'),
    );
    final app = await setup(connect);
    final written = <String>[];
    final target = terminal('one', written);
    app.sessions.sessions.add(target);
    app.agent.setReferencedSessions([target]);
    final run = app.agent.send('Read more output');
    await tester.pump();
    target.terminal!.writeText('later-output\r\n');
    await tester.pump(const Duration(milliseconds: 700));
    await run;
    expect(jsonEncode(connect.requests.last.body), contains('later-output'));
    expect(written, isEmpty);
    expect(target.terminal!.listeners, isEmpty);
  });

  test('发送输入的同步回调关闭原连接时，取消等待且不继续请求模型', () async {
    final connect = FakeAiConnect(
      (_) => openAiReply(
        '',
        calls: [
          tool('propose_ssh_command', {
            'command': 'exit',
            'purpose': 'Close shell',
          }),
        ],
      ),
    );
    final app = await setup(connect);
    app.agent.onInit();
    final written = <String>[];
    final target = terminal('one', written);
    target.terminal!.onOutput = (input) {
      written.add(input);
      app.sessions.sessions.clear();
    };
    app.sessions.sessions.add(target);
    app.agent.setReferencedSessions([target]);
    final run = app.agent.send('Close shell');
    expect(app.agent.approveCommand(await pendingCommand(app.agent)), isTrue);
    await run;
    expect(written, ['exit\r']);
    expect(connect.requests, hasLength(1));
    expect(app.agent.selectedSessions, isEmpty);
    expect(app.agent.busy.value, isFalse);
    expect(target.terminal!.listeners, isEmpty);
    expect(app.agent.error.value, isNull);
  });

  test('停止和清空使迟到响应失效，不生成建议或污染新聊天', () async {
    final pending = Completer<Response<dynamic>>();
    final called = Completer<void>();
    var count = 0;
    final connect = FakeAiConnect((_) {
      if (++count == 1) {
        called.complete();
        return pending.future;
      }
      return openAiReply('New reply');
    });
    final app = await setup(connect);
    final first = app.agent.send('First');
    await called.future;
    app.agent.clear();
    await app.agent.send('Second');
    pending.complete(
      openAiReply(
        'Late response',
        calls: [
          tool('propose_ssh_command', {'command': 'rm x', 'purpose': 'remove'}),
        ],
      ),
    );
    await first;
    expect(app.agent.entries.map((e) => e.text), ['Second', 'New reply']);
    expect(app.agent.busy.value, isFalse);
  });

  test('认证和服务端格式错误显示脱敏提示，错误历史不发送无配对工具消息', () async {
    var count = 0;
    final connect = FakeAiConnect(
      (_) => ++count == 1
          ? const Response<dynamic>(statusCode: 401, body: 'private-test-key')
          : openAiReply('OK'),
    );
    final app = await setup(connect);
    await app.agent.send('Fail');
    expect(app.agent.error.value, 'AI API 认证失败，请检查 API Key');
    await app.agent.send('Retry');
    final messages = connect.requests.last.body['messages'] as List<dynamic>;
    expect(messages, hasLength(2));
    expect(
      jsonEncode(app.agent.entries.map((e) => e.text).toList()),
      isNot(contains('private-test-key')),
    );
    expect(
      () =>
          AgentApiCodec.parse(AiApiFormat.openai, {'bad': 'private-test-key'}),
      throwsA(isA<AgentApiException>()),
    );
  });

  group('Agent 上下文与缓存', () {
    const compactPath = 'https://api.test/v1/responses/compact';
    const compacted = {
      'type': 'compaction',
      'id': 'cmp_1',
      'encrypted_content': 'opaque-data',
    };
    const compactReply = Response<dynamic>(
      statusCode: 200,
      body: {
        'object': 'response.compaction',
        'output': [
          {'role': 'user', 'content': 'preserved input'},
          compacted,
        ],
      },
    );
    Future<void> fill(AgentController agent, int count) async {
      for (var i = 1; i <= count; i++) {
        await agent.send('question-$i');
      }
      expect(agent.error.value, isNull);
    }

    // Fill to one token below the threshold, then let the answer cross it.
    // The next request, not an arbitrary turn count, triggers compaction.
    Future<void> fillWindow(AgentController agent) async {
      await agent.send('question-1');
      final trigger = AgentContextWindow.threshold(agent.contextUsage.limit!);
      final remaining = trigger - agent.contextUsage.used;
      final overhead = AgentContextWindow.weight(const AgentTurn('user', ''));
      await agent.send('文' * (remaining - overhead - 1));
      expect(agent.error.value, isNull);
      expect(agent.contextUsage.used, greaterThanOrEqualTo(trigger));
      expect(agent.historyTrimmed.value, isFalse);
    }

    Iterable<AgentEntry> markers(AgentController agent) =>
        agent.entries.where((entry) => entry.kind == AgentEntryKind.compaction);

    test('上下文用量只取末轮，按服务商和模型区分上限，恢复历史后可继续使用', () async {
      var i = 0;
      final connect = FakeAiConnect(
        (_) => Response<dynamic>(
          statusCode: 200,
          body: {
            'choices': [
              {
                'message': {'content': 'OK'},
              },
            ],
            'usage': {'prompt_tokens': ++i * 1000, 'completion_tokens': 125},
          },
        ),
        getHandler: (_) => const Response<dynamic>(
          statusCode: 200,
          body: {
            'data': [
              {'id': 'gpt-5', 'max_input_tokens': 0, 'context_length': '64000'},
              {'id': 'other', 'context_window': 12345},
              {'id': 'output-only', 'max_tokens': 4000},
            ],
          },
        ),
      );
      final app = await setup(connect, model: 'gpt-5');
      final agent = app.agent;
      expect(agent.contextUsage, (
        used: 0,
        limit: 400000,
        estimated: false,
        reference: true,
      ));
      await agent.ensureCachedModels();
      expect(agent.currentModel!.cachedInputLimits, {
        'gpt-5': 64000,
        'other': 12345,
      });
      await fill(agent, 2);
      expect(agent.contextUsage, (
        used: 2125,
        limit: 64000,
        estimated: false,
        reference: false,
      ));
      expect(agent.inputUsage.value!.input, 3000);
      final id = agent.currentConversationId.value!;
      await agent.historySaved;
      final snapshot = app.history.items[id]!;
      final serialized = snapshot.withTitle('标题').toJson();
      expect(
        serialized['contextSample'].toString(),
        isNot(contains('private-test-key')),
      );
      expect(
        AgentConversation.fromJson(serialized).contextSample!.tokens,
        2125,
      );
      agent.clear();
      expect(agent.contextUsage.used, 0);
      expect(await agent.openConversation(id), isTrue);
      expect(agent.contextUsage.used, 2125);
      await agent.selectActiveModel('other');
      expect(agent.contextUsage.limit, 12345);
      expect(agent.contextUsage.estimated, isTrue);
      await agent.selectActiveModel('output-only');
      expect(agent.contextUsage.limit, isNull);
      await agent.selectActiveModel('gpt-5');
      expect(agent.contextUsage.used, 2125);
      expect(agent.contextUsage.estimated, isFalse);
      await app.settings.saveApi(
        format: AiApiFormat.openai,
        baseUrl: 'https://another.test/v1',
        defaultModel: 'gpt-5',
        apiKey: 'changed',
      );
      expect(agent.contextUsage.estimated, isTrue);
      expect(agent.contextUsage.reference, isTrue);
      expect(agent.contextUsage.limit, 400000);
      expect(connect.requests, hasLength(3));
    });

    test('按模型返回用量补算新增问题，重开后 95% 才请求远程压缩，后续短命令不重复压缩', () async {
      const next = AgentTurn('user', '继续');
      final delta = AgentContextWindow.weight(next);
      for (final below in [true, false]) {
        final reported = 95000 - delta - (below ? 1 : 0);
        var calls = 0;
        final connect = FakeAiConnect((r) {
          if (r.url == compactPath) return compactReply;
          if (++calls == 1) {
            return Response<dynamic>(
              statusCode: 200,
              body: {
                'status': 'completed',
                'output': [responsesText('完成' * 200)],
                'usage': {
                  'input_tokens': reported - 100,
                  'total_tokens': reported,
                },
              },
            );
          }
          return responsesReply([responsesText('ok')]);
        });
        final app = await setup(
          connect,
          format: AiApiFormat.openaiResponses,
          model: 'gpt-5',
          maxInputTokens: 100000,
        );
        final agent = app.agent;
        await agent.send('start');
        expect(agent.contextUsage.used, reported);
        final id = agent.currentConversationId.value!;
        await agent.historySaved;
        final saved = AgentConversation.fromJson(
          app.history.items[id]!.toJson(),
        );
        expect(saved.contextSample!.localTokens, isNotNull);
        agent.clear();
        expect(await agent.openConversation(id), isTrue);
        await agent.send(next.text);
        expect(agent.error.value, isNull);
        if (!below) await fill(agent, 30);
        expect(
          connect.requests.where((r) => r.url == compactPath),
          hasLength(below ? 0 : 1),
        );
        expect(markers(agent), hasLength(below ? 0 : 1));
        expect(agent.historyTrimmed.value, !below);
        expect(agent.contextUsage.limit, 100000);
      }
    });

    test('按工具结果增量判断上下文，工具续答跨过 95% 只压缩一次', () async {
      var count = 0;
      final connect = FakeAiConnect((_) {
        if (++count == 1) return openAiReply('已检查' * 1000);
        if (count == 2 || count == 3) {
          final reply = openAiReply(
            '',
            calls: [
              tool('read_skill', {'id': 'pagashell'}),
            ],
          );
          return Response<dynamic>(
            statusCode: 200,
            body: {
              ...reply.body as Map<String, dynamic>,
              'usage': {'total_tokens': count == 2 ? 94999 : 5000},
            },
          );
        }
        return openAiReply('结束');
      });
      final app = await setup(connect, maxInputTokens: 100000);
      await app.agent.send('最初的目标');
      await app.agent.send('检查');
      expect(app.agent.error.value, isNull);
      expect(connect.requests, hasLength(4));
      expect(markers(app.agent).single.text, '上下文已本地压缩');
      expect(app.agent.entries.last.text, '结束');
      final last = connect.requests.last.body['messages'] as List;
      expect(
        last.where((dynamic m) => (m as Map)['role'] == 'tool'),
        hasLength(2),
      );
      expect(last.toString(), isNot(contains('上下文已本地压缩')));
    });

    test('发送中显示当前请求估算，排队消息不提前计入，取消恢复上轮统计', () async {
      final started = Completer<void>();
      final pending = Completer<Response<dynamic>>();
      var calls = 0;
      final connect = FakeAiConnect((_) {
        if (++calls == 1) {
          return const Response<dynamic>(
            statusCode: 200,
            body: {
              'choices': [
                {
                  'message': {'content': 'ok'},
                },
              ],
              'usage': {'prompt_tokens': 800, 'total_tokens': 888},
            },
          );
        }
        started.complete();
        return pending.future;
      });
      final app = await setup(connect);
      final agent = app.agent;
      await agent.send('first');
      final last = agent.contextUsage;
      expect(last.used, 888);
      final running = agent.send('本轮问题' * 1000);
      await started.future.timeout(const Duration(seconds: 2));
      final inFlight = agent.contextUsage;
      expect(inFlight.estimated, isTrue);
      expect(inFlight.used, greaterThan(4000));
      expect(await agent.compactContext(), AgentCompactResult.busy);
      final queued = agent.send('排队消息' * 1000);
      expect(agent.contextUsage, inFlight);
      agent.stop();
      pending.complete(openAiReply('late'));
      await Future.wait([running, queued]);
      expect(agent.contextUsage, last);
      expect(agent.inputUsage.value!.input, 800);
      await agent.historySaved;
      expect(app.history.items.values.single.contextSample!.tokens, 888);
    });

    test('主动本地压缩保留原文和最近轮次，后续请求复用摘要，重复调用不丢最后一轮', () async {
      final connect = FakeAiConnect((_) => openAiReply('ok'));
      final app = await setup(connect);
      final agent = app.agent;
      expect(await agent.compactContext(), AgentCompactResult.tooShort);
      await agent.send('最初目标 ${'内容' * 1500}');
      await agent.send('保持此轮');
      final before = agent.contextUsage;
      final original = agent.entries.map((entry) => entry.text).toList();
      expect(before.estimated, isTrue);
      expect(before.limit, isNull);
      expect(await agent.compactContext(), AgentCompactResult.local);
      final after = agent.contextUsage;
      expect(after.estimated, isTrue);
      expect(after.used, lessThan(before.used));
      expect(agent.entries.map((entry) => entry.text), [
        ...original,
        '上下文已本地压缩',
      ]);
      expect(markers(agent), hasLength(1));
      expect(agent.historyTrimmed.value, isTrue);
      expect(agent.remoteSummary.value, isFalse);
      expect(await agent.compactContext(), AgentCompactResult.tooShort);
      expect(connect.requests, hasLength(2));
      final id = agent.currentConversationId.value!;
      await agent.historySaved;
      expect(app.history.items[id]!.historyRevision, 1);
      expect(app.history.items[id]!.turns, hasLength(3));
      final marker = app.history.items[id]!.messages.last.toJson();
      expect(marker['kind'], 'tool');
      expect(AgentMessage.fromJson(marker).kind, AgentEntryKind.compaction);
      expect(
        AgentMessage.fromJson({'kind': 'tool', 'text': 'read_skill'}).kind,
        AgentEntryKind.tool,
      );
      agent.clear();
      expect(await agent.openConversation(id), isTrue);
      expect(agent.contextUsage, after);
      expect(agent.entries.map((entry) => entry.text), [
        ...original,
        '上下文已本地压缩',
      ]);
      expect(markers(agent), hasLength(1));
      await agent.send('继续');
      final messages = connect.requests.last.body['messages'] as List;
      expect(messages[1].toString(), contains('最初目标'));
      expect(messages[1].toString(), isNot(contains(original.first)));
      expect(messages[2].toString(), contains('保持此轮'));
      expect(messages.last.toString(), contains('继续'));
    });

    test('短开场后的长轮次可以手动压缩，旧上下文统计随之失效', () async {
      final app = await setup(FakeAiConnect((_) => openAiReply('ok')));
      await app.agent.send('hi');
      await app.agent.send('最后一轮有大量细节' * 800);
      final before = app.agent.contextUsage;
      expect(await app.agent.compactContext(), AgentCompactResult.local);
      expect(app.agent.contextUsage.used, lessThan(before.used));
      expect(app.agent.contextUsage.estimated, isTrue);
      expect(app.agent.entries, hasLength(5));
      expect(markers(app.agent).single.text, '上下文已本地压缩');
      expect(await app.agent.compactContext(), AgentCompactResult.tooShort);
      await app.agent.historySaved;
      final snapshot = app.history.items.values.single;
      expect(snapshot.turns, hasLength(1));
      expect(snapshot.contextSample!.tokens, app.agent.contextUsage.used);
    });

    test('主动压缩优先走远程，不支持则本地回退，过程不添加问答', () async {
      for (final supported in [true, false]) {
        final connect = FakeAiConnect((r) {
          if (r.url == compactPath) {
            return supported
                ? compactReply
                : const Response<dynamic>(statusCode: 404);
          }
          return responsesReply([responsesText('结论' * 1500)]);
        });
        final app = await setup(connect, format: AiApiFormat.openaiResponses);
        await fill(app.agent, 2);
        final before = app.agent.contextUsage.used;
        expect(
          await app.agent.compactContext(),
          supported ? AgentCompactResult.remote : AgentCompactResult.local,
        );
        expect(app.agent.remoteSummary.value, supported);
        expect(app.agent.entries, hasLength(5));
        expect(
          markers(app.agent).single.text,
          supported ? '上下文已远程压缩' : '远程压缩未生效，已在本地压缩',
        );
        expect(app.agent.contextUsage.used, lessThan(before));
        expect(connect.requests, hasLength(3));
        expect(connect.requests.last.url, compactPath);
        expect(
          connect.requests.last.body['input'].toString(),
          isNot(contains('question-2')),
        );
        await app.agent.send('next');
        final input = connect.requests.last.body['input'].toString();
        expect(input.contains('opaque-data'), supported);
        expect(input, isNot(contains('压缩')));
        expect(input, contains('question-2'));
      }
    });

    test('主动压缩时新消息依次排队，重复压缩不启动第二个请求', () async {
      final pending = Completer<Response<dynamic>>();
      final started = Completer<void>();
      final connect = FakeAiConnect((r) {
        if (r.url == compactPath) {
          started.complete();
          return pending.future;
        }
        return responsesReply([responsesText('结论' * 1200)]);
      });
      final app = await setup(connect, format: AiApiFormat.openaiResponses);
      await app.agent.send('start');
      final compact = app.agent.compactContext();
      await started.future.timeout(const Duration(seconds: 2));
      expect(app.agent.busy.value, isTrue);
      expect(await app.agent.compactContext(), AgentCompactResult.busy);
      final next = app.agent.send('next');
      expect(app.agent.queuedCount, 1);
      expect(connect.requests, hasLength(2));
      pending.complete(compactReply);
      expect(await compact, AgentCompactResult.remote);
      await next.timeout(const Duration(seconds: 2));
      expect(
        connect.requests.last.body['input'].toString(),
        contains('opaque-data'),
      );
      expect(app.agent.busy.value, isFalse);
      expect(app.agent.queuedCount, 0);
    });

    test('主动压缩过程中清空或切换模型，迟到结果不会写回', () async {
      for (final clear in [true, false]) {
        final pending = Completer<Response<dynamic>>();
        final started = Completer<void>();
        final connect = FakeAiConnect((r) {
          if (r.url == compactPath) {
            started.complete();
            return pending.future;
          }
          return responsesReply([responsesText('结论' * 1000)]);
        });
        final app = await setup(connect, format: AiApiFormat.openaiResponses);
        await app.agent.send('old chat');
        final task = app.agent.compactContext();
        await started.future.timeout(const Duration(seconds: 2));
        if (clear) {
          app.agent.clear();
          expect(
            await task.timeout(const Duration(seconds: 2)),
            AgentCompactResult.cancelled,
          );
        } else {
          await app.agent.selectActiveModel('another');
        }
        pending.complete(compactReply);
        expect(await task, AgentCompactResult.cancelled);
        expect(app.agent.historyTrimmed.value, isFalse);
        expect(app.agent.busy.value, isFalse);
        expect(app.agent.entries, hasLength(clear ? 0 : 2));
        await app.agent.send('new');
        expect(
          connect.requests.last.body.toString(),
          isNot(contains('opaque-data')),
        );
      }
    });

    test('Responses 只压缩较早的完整轮次，重开仍复用，换模型只使用本地摘要', () async {
      final connect = FakeAiConnect(
        (r) => r.url == compactPath
            ? compactReply
            : responsesReply([responsesText('conclusion')]),
      );
      final app = await setup(
        connect,
        format: AiApiFormat.openaiResponses,
        model: 'gpt-5',
        maxInputTokens: 20000,
      );
      await fillWindow(app.agent);
      await app.agent.send('question-3');
      final compact = connect.requests.singleWhere((r) => r.url == compactPath);
      expect(
        compact.body.keys,
        unorderedEquals(['model', 'input', 'instructions']),
      );
      expect(
        compact.body['instructions'],
        connect.requests.first.body['instructions'],
      );
      expect(compact.body['input'].toString(), contains('question-1'));
      expect(compact.body['input'].toString(), isNot(contains('question-3')));
      expect(compact.headers!['Authorization'], 'Bearer private-test-key');
      final body = connect.requests.last.body;
      expect(
        body['prompt_cache_key'],
        connect.requests.first.body['prompt_cache_key'],
      );
      expect(body['prompt_cache_key'], isNotNull);
      final input = body['input'] as List;
      expect(input.first, {'role': 'user', 'content': 'preserved input'});
      expect(input[1], compacted);
      expect(input.last, {'role': 'user', 'content': 'question-3'});
      expect(markers(app.agent).single.text, '上下文已远程压缩');
      expect(app.agent.remoteSummary.value, isTrue);
      expect(
        app.agent.entries.where((e) => e.kind == AgentEntryKind.user),
        hasLength(3),
      );
      final id = app.agent.currentConversationId.value!;
      app.agent.clear();
      expect(app.agent.remoteSummary.value, isFalse);
      expect(await app.agent.openConversation(id), isTrue);
      expect(app.agent.remoteSummary.value, isTrue);
      expect(markers(app.agent).single.text, '上下文已远程压缩');
      await app.agent.send('reopened');
      expect((connect.requests.last.body['input'] as List)[1], compacted);
      await app.agent.selectActiveModel('other-model');
      await app.agent.send('model changed');
      expect(
        connect.requests.last.body.toString(),
        isNot(contains('opaque-data')),
      );
      expect(
        (connect.requests.last.body['input'] as List).first.toString(),
        contains('question-1'),
      );
      expect(app.agent.remoteSummary.value, isFalse);
      expect(connect.requests.where((r) => r.url == compactPath), hasLength(1));
      expect(markers(app.agent), hasLength(1));
    });

    test('显式不支持压缩的服务商跳过探测，网关不支持时仅探测一次', () async {
      for (final declared in [false, null]) {
        final connect = FakeAiConnect(
          (r) => r.url == compactPath
              ? const Response<dynamic>(statusCode: 404)
              : responsesReply([responsesText('OK')]),
          getHandler: (_) => Response<dynamic>(
            statusCode: 200,
            body: {
              'data': [
                {
                  'id': 'custom-model',
                  'max_input_tokens': 20000,
                  'capabilities': {'compaction': ?declared},
                },
              ],
            },
          ),
        );
        final app = await setup(connect, format: AiApiFormat.openaiResponses);
        await loadModels(app.agent);
        await fillWindow(app.agent);
        await app.agent.send('continue');
        expect(
          markers(app.agent).single.text,
          declared == false ? '上下文已本地压缩' : '远程压缩未生效，已在本地压缩',
        );
        await fill(app.agent, 29);
        expect(markers(app.agent), hasLength(1));
        expect(
          connect.requests.where((r) => r.url == compactPath),
          hasLength(declared == false ? 0 : 1),
        );
        expect(app.agent.historyTrimmed.value, isTrue);
        expect(app.agent.remoteSummary.value, isFalse);
        expect(
          (connect.requests.last.body['input'] as List).first.toString(),
          contains('question-1'),
        );
      }
    });

    test('压缩接口夹带工具调用时整体丢弃，已签发的摘要失效时只回退一次', () async {
      for (final variant in ['ignored', 'mixed', 'expired']) {
        final issued = variant == 'expired';
        final connect = FakeAiConnect((r) {
          if (r.url == compactPath) {
            return issued
                ? compactReply
                : responsesReply([
                    if (variant == 'mixed') compacted,
                    {
                      'type': 'function_call',
                      'name': 'list_hosts',
                      'arguments': '{}',
                      'call_id': 'unexpected',
                    },
                  ]);
          }
          if (r.body.toString().contains('opaque-data')) {
            return const Response<dynamic>(
              statusCode: 400,
              body: {
                'error': {'code': 'invalid_encrypted_content'},
              },
            );
          }
          return responsesReply([responsesText('OK')]);
        });
        final app = await setup(
          connect,
          format: AiApiFormat.openaiResponses,
          maxInputTokens: 20000,
        );
        await fillWindow(app.agent);
        await app.agent.send('continue');
        expect(connect.requests, hasLength(issued ? 5 : 4));
        expect(app.agent.remoteSummary.value, isFalse);
        expect(markers(app.agent).single.text, '远程压缩未生效，已在本地压缩');
        expect(
          connect.requests.last.body.toString(),
          isNot(contains('unexpected')),
        );
        expect(
          connect.requests.last.body.toString(),
          isNot(contains('opaque-data')),
        );
        expect(
          (connect.requests.last.body['input'] as List).first.toString(),
          contains('question-1'),
        );
      }
    });

    test('远程压缩成功后回复失败或停止，重开复用摘要且不重发未完成的问题', () async {
      for (final stop in [false, true]) {
        final began = Completer<void>();
        final pending = Completer<Response<dynamic>>();
        final connect = FakeAiConnect((r) {
          if (r.url == compactPath) return compactReply;
          if (r.body.toString().contains('uncommitted-question')) {
            began.complete();
            return pending.future;
          }
          return responsesReply([responsesText('OK')]);
        });
        final app = await setup(
          connect,
          format: AiApiFormat.openaiResponses,
          maxInputTokens: 20000,
        );
        final agent = app.agent;
        await fillWindow(agent);
        final run = agent.send('uncommitted-question');
        await began.future.timeout(const Duration(seconds: 2));
        expect(agent.remoteSummary.value, isTrue);
        expect(markers(agent).single.text, '上下文已远程压缩');
        if (stop) agent.stop();
        pending.complete(const Response<dynamic>(statusCode: 500));
        await run.timeout(const Duration(seconds: 2));
        await agent.historySaved;
        final id = agent.currentConversationId.value!;
        final snapshot = AgentConversation.fromJson(
          app.history.items[id]!.toJson(),
        );
        expect(snapshot.historyRevision, 1);
        expect(
          snapshot.turns.toString(),
          isNot(contains('uncommitted-question')),
        );
        expect(snapshot.turns.toString(), contains('opaque-data'));
        agent.clear();
        expect(await agent.openConversation(id), isTrue);
        await agent.send('retry');
        expect(agent.error.value, isNull);
        expect(
          connect.requests.where((r) => r.url == compactPath),
          hasLength(1),
        );
        expect(markers(agent), hasLength(1));
        expect(connect.requests.last.body.toString(), contains('opaque-data'));
        expect(
          connect.requests.last.body.toString(),
          isNot(contains('uncommitted-question')),
        );
      }
    });

    test('自动压缩途中插入消息复用同一份摘要，未提交的问题不进入压缩请求', () async {
      final began = Completer<void>();
      final pending = Completer<Response<dynamic>>();
      final connect = FakeAiConnect((r) {
        if (r.url == compactPath) {
          if (!began.isCompleted) began.complete();
          return pending.future;
        }
        return responsesReply([responsesText('OK')]);
      });
      final app = await setup(
        connect,
        format: AiApiFormat.openaiResponses,
        maxInputTokens: 20000,
      );
      final agent = app.agent;
      await fillWindow(agent);
      final first = agent.send('pending-inquiry');
      await began.future.timeout(const Duration(seconds: 2));
      expect(agent.contextUsage.used, greaterThanOrEqualTo(19000));
      final second = agent.send('add-detail');
      expect(agent.sendQueuedNow(agent.queuedItems.single.id), isTrue);
      await Future<void>.delayed(Duration.zero);
      pending.complete(compactReply);
      await Future.wait([first, second]).timeout(const Duration(seconds: 2));
      expect(agent.error.value, isNull);
      final compact = connect.requests.singleWhere((r) => r.url == compactPath);
      expect(compact.body.toString(), isNot(contains('pending-inquiry')));
      expect(compact.body.toString(), isNot(contains('add-detail')));
      final input = connect.requests.last.body['input'].toString();
      expect(input, contains('opaque-data'));
      expect(input, contains('pending-inquiry'));
      expect(input, contains('add-detail'));
      expect(markers(agent), hasLength(1));
    });

    test('停止压缩后迟到的摘要不会进入后续对话', () async {
      final began = Completer<void>();
      final pending = Completer<Response<dynamic>>();
      final connect = FakeAiConnect((r) {
        if (r.url == compactPath) {
          began.complete();
          return pending.future;
        }
        return responsesReply([responsesText('OK')]);
      });
      final app = await setup(
        connect,
        format: AiApiFormat.openaiResponses,
        maxInputTokens: 20000,
      );
      await fillWindow(app.agent);
      final run = app.agent.send('compress now');
      await began.future.timeout(const Duration(seconds: 2));
      expect(app.agent.activityPhase.value, AgentActivityPhase.compacting);
      app.agent.stop();
      await run.timeout(const Duration(seconds: 2));
      expect(markers(app.agent), isEmpty);
      expect(app.agent.activityPhase.value, AgentActivityPhase.thinking);
      app.agent.clear();
      await app.agent.send('new chat');
      pending.complete(compactReply);
      await Future<void>.delayed(Duration.zero);
      expect(app.agent.remoteSummary.value, isFalse);
      expect(app.agent.historyTrimmed.value, isFalse);
      expect(connect.requests, hasLength(4));
      expect(connect.requests.last.body['input'], [
        {'role': 'user', 'content': 'new chat'},
      ]);
    });

    test('Claude 对支持的模型发送同一工具和系统配置，按原样重用签名摘要', () async {
      const block = {
        'type': 'compaction',
        'content': 'summary',
        'signature': 'signed',
      };
      final connect = FakeAiConnect(
        (r) => r.body.containsKey('compaction')
            ? const Response<dynamic>(
                statusCode: 200,
                body: {
                  'stop_reason': 'compaction',
                  'content': [block],
                },
              )
            : anthropicReply([
                {'type': 'text', 'text': 'OK'},
              ]),
        getHandler: (_) => const Response<dynamic>(
          statusCode: 200,
          body: {
            'max_tokens': 16000,
            'max_input_tokens': 20000,
            'capabilities': {
              'compaction': {'supported': true},
            },
          },
        ),
      );
      final app = await setup(
        connect,
        format: AiApiFormat.anthropic,
        model: 'claude-example',
        maxInputTokens: 20000,
      );
      await fillWindow(app.agent);
      await app.agent.send('continue');
      final compact = connect.requests.singleWhere(
        (r) => r.body.containsKey('compaction'),
      );
      final next = connect.requests.last;
      expect(compact.url, next.url);
      expect(compact.body['tools'], next.body['tools']);
      expect(compact.body['system'], next.body['system']);
      expect(compact.body['compaction'], {'type': 'summarize'});
      expect(compact.headers!['anthropic-beta'], 'compact-2026-09-04');
      expect(
        next.headers!['anthropic-beta'],
        compact.headers!['anthropic-beta'],
      );
      expect(next.body['cache_control'], {'type': 'ephemeral'});
      expect((next.body['messages'] as List).first, {
        'role': 'assistant',
        'content': [block],
      });
      expect(app.agent.remoteSummary.value, isTrue);
    });

    test('OpenAI 兼容接口在工具续答中超限，只压缩并重试请求，不重做工具', () async {
      var calls = 0;
      final connect = FakeAiConnect(
        (_) => switch (++calls) {
          1 => openAiReply('previous answer'),
          2 => openAiReply(
            '',
            calls: [
              tool('read_skill', {'id': 'pagashell'}),
            ],
          ),
          3 => const Response<dynamic>(
            statusCode: 400,
            body: {
              'error': {'code': 'context_length_exceeded'},
            },
          ),
          _ => openAiReply('recovered'),
        },
      );
      final app = await setup(connect);
      await app.agent.send('first question ' * 300);
      await app.agent.send('run');
      expect(calls, 4);
      expect(app.agent.error.value, isNull);
      expect(app.agent.historyTrimmed.value, isTrue);
      final before = connect.requests[2].body['messages'] as List;
      final after = connect.requests[3].body['messages'] as List;
      expect(after.toString().length, lessThan(before.toString().length));
      expect(after.last, before.last);
      expect((after.last as Map)['tool_call_id'], 'call-1');
      expect(app.agent.entries.last.text, 'recovered');
    });

    test('兼容网关拒绝可选缓存参数时，同一模型只探测一次', () async {
      final connect = FakeAiConnect(
        (r) => r.body.containsKey('prompt_cache_key')
            ? const Response<dynamic>(
                statusCode: 422,
                body: {'error': 'unsupported prompt_cache_key'},
              )
            : openAiReply('OK'),
      );
      final app = await setup(connect, model: 'gpt-5');
      await fill(app.agent, 2);
      expect(connect.requests, hasLength(3));
      expect(connect.requests.first.body, contains('prompt_cache_key'));
      for (final req in connect.requests.skip(1)) {
        expect(req.body, isNot(contains('prompt_cache_key')));
      }
      expect(
        connect.requests[1].body['messages'],
        connect.requests.first.body['messages'],
      );
    });

    test('GLM 仅在支持的服务端默认保留思考，显式开关使用 thinking.type', () async {
      for (final host in ['api.z.ai', 'open.bigmodel.cn', 'api.test']) {
        final connect = FakeAiConnect((_) => openAiReply('OK'));
        final app = await setup(
          connect,
          model: 'glm-4.7',
          baseUrl: 'https://$host/api/paas/v4',
        );
        await app.agent.send('go');
        expect(
          connect.requests.single.body['thinking'],
          host == 'api.test'
              ? null
              : {'type': 'enabled', 'clear_thinking': false},
        );
        expect(app.agent.reasoningOptions, [
          AiReasoningEffort.auto,
          AiReasoningEffort.none,
          AiReasoningEffort.enabled,
        ]);
        app.agent.selectReasoningEffort(AiReasoningEffort.none);
        await app.agent.send('no thinking');
        expect(connect.requests.last.body, isNot(contains('reasoning_effort')));
        expect(connect.requests.last.body['thinking'], {'type': 'disabled'});
        app.agent.selectReasoningEffort(AiReasoningEffort.enabled);
        await app.agent.send('thinking');
        expect(
          (connect.requests.last.body['thinking'] as Map)['type'],
          'enabled',
        );
      }
    });

    test('兼容网关拒绝回传推理时保留普通历史，并记住限制', () async {
      final connect = FakeAiConnect((r) {
        if (r.body['messages'].toString().contains('reasoning_content')) {
          return const Response<dynamic>(
            statusCode: 400,
            body: {'error': 'reasoning_content not supported'},
          );
        }
        return const Response<dynamic>(
          statusCode: 200,
          body: {
            'choices': [
              {
                'message': {
                  'content': 'result',
                  'reasoning_content': 'retained reasoning',
                },
              },
            ],
          },
        );
      });
      final app = await setup(connect);
      await fill(app.agent, 3);
      expect(connect.requests, hasLength(4));
      expect(
        connect.requests[1].body['messages'].toString(),
        contains('retained reasoning'),
      );
      expect(
        connect.requests.last.body['messages'].toString(),
        isNot(contains('retained reasoning')),
      );
      expect(
        connect.requests.last.body['messages'].toString(),
        contains('result'),
      );
    });

    test('同一目标的终端输出变化时重用系统和历史，快照不跨轮持久化', () async {
      final connect = FakeAiConnect((_) => openAiReply('answer'));
      final app = await setup(connect);
      final session = terminal('stable', []);
      app.sessions.sessions.add(session);
      for (var i = 1; i <= 3; i++) {
        session.terminal!.writeText('new-line-$i\r\n');
        await app.agent.send('question-$i', referencedSessions: [session]);
      }
      final previous = connect.requests[1].body['messages'] as List;
      final latest = connect.requests[2].body['messages'] as List;
      expect(
        latest.take(previous.length - 1),
        previous.take(previous.length - 1),
      );
      expect(previous.last.toString(), contains('new-line-2'));
      expect(latest.last.toString(), contains('new-line-3'));
      expect(
        latest.take(latest.length - 1).toString(),
        isNot(contains('new-line-')),
      );
      expect(
        connect.requests.first.body['tools'],
        connect.requests.last.body['tools'],
      );
      await app.agent.send('no reference');
      expect(
        connect.requests.last.body.toString(),
        isNot(contains('new-line-')),
      );
    });

    test('目录输入上限不足时不给网关发送残缺的用户问题', () async {
      final connect = FakeAiConnect(
        (_) => openAiReply('unexpected'),
        getHandler: (_) => const Response<dynamic>(
          statusCode: 200,
          body: {
            'data': [
              {'id': 'custom-model', 'max_input_tokens': 1000},
            ],
          },
        ),
      );
      final app = await setup(connect);
      final models = await loadModels(app.agent);
      expect(models.single.maxInputTokens, 1000);
      final question = '长问题' * 500;
      await app.agent.send(question);
      expect(app.agent.error.value, '模型上下文不足，请缩短消息或减少引用的会话');
      expect(app.agent.entries.first.text, question);
      expect(connect.requests.every((r) => r.method == 'GET'), isTrue);
    });

    test('主模型用量跨轮累计并随会话持久化，清空时重置', () async {
      var n = 0;
      final connect = FakeAiConnect(
        (_) => Response<dynamic>(
          statusCode: 200,
          body: {
            'choices': [
              {
                'message': {'content': 'OK'},
              },
            ],
            'usage': ++n == 1
                ? {'prompt_tokens': 100, 'prompt_cache_hit_tokens': 100}
                : {'prompt_tokens': 900, 'prompt_cache_hit_tokens': 0},
          },
        ),
      );
      final app = await setup(connect);
      await fill(app.agent, 2);
      final id = app.agent.currentConversationId.value!;
      expect(app.agent.inputUsage.value!.hitRate, 0.1);
      app.agent.clear();
      expect(app.agent.inputUsage.value, isNull);
      expect(await app.agent.openConversation(id), isTrue);
      expect(app.agent.inputUsage.value!.hitRate, 0.1);
      expect(app.agent.inputUsage.value!.input, 1000);
    });
  });

  test('连续 24 轮短命令不按轮次压缩，全部工具调用和结果保持配对', () async {
    var count = 0;
    final connect = FakeAiConnect(
      (_) => ++count % 2 == 1
          ? openAiReply(
              '',
              calls: [
                tool('read_skill', {'id': 'pagashell'}),
              ],
            )
          : openAiReply('Reply'),
    );
    final app = await setup(connect, maxInputTokens: 1000000);
    for (var i = 0; i < 24; i++) {
      await app.agent.send('Turn $i');
    }
    final messages = connect.requests.last.body['messages'] as List<dynamic>;
    expect(
      messages.where((dynamic m) => (m as Map)['role'] == 'user'),
      hasLength(24),
    );
    expect((messages[1] as Map)['role'], 'user');
    for (var i = 1; i < messages.length; i++) {
      final message = messages[i] as Map;
      if (message['role'] != 'tool') continue;
      final previous = messages[i - 1] as Map;
      expect(previous['role'], 'assistant');
      expect(
        ((previous['tool_calls'] as List).single as Map)['id'],
        message['tool_call_id'],
      );
    }
    expect(app.agent.historyTrimmed.value, isFalse);
    expect(
      app.agent.entries.where((e) => e.kind == AgentEntryKind.compaction),
      isEmpty,
    );
    app.agent.clear();
    expect(app.agent.historyTrimmed.value, isFalse);
  });

  for (final format in AiApiFormat.values) {
    test('$format 测试未保存配置使用当前地址和 Key，编辑留空可复用保险库 Key', () async {
      final connect = FakeAiConnect(
        (_) => switch (format) {
          AiApiFormat.openai => openAiReply('OK'),
          AiApiFormat.openaiResponses => responsesReply([responsesText('OK')]),
          AiApiFormat.anthropic => anthropicReply([
            {'type': 'text', 'text': 'OK'},
          ]),
          AiApiFormat.gemini => geminiReply('OK'),
        },
        getHandler: (_) => const Response<dynamic>(
          statusCode: 200,
          body: {'max_tokens': 131072},
        ),
      );
      final app = await setup(connect, format: format);
      final saved = app.settings.state.value.selectedModel!;
      final draft = AiModelConfig(
        id: '',
        name: '',
        format: format,
        baseUrl: 'https://draft.test/v1',
        model: 'draft-model',
        secretRef: saved.secretRef,
      );
      await app.agent.testConnection(draft, apiKey: ' draft-key ');
      expect(connect.requests.last.url, draft.endpoint.toString());
      expect(
        connect.requests.last.body['model'],
        format == AiApiFormat.gemini ? isNull : 'draft-model',
      );
      final header = switch (format) {
        AiApiFormat.anthropic => 'x-api-key',
        AiApiFormat.gemini => 'x-goog-api-key',
        _ => 'Authorization',
      };
      String value(String key) =>
          header == 'Authorization' ? 'Bearer $key' : key;
      expect(connect.requests.last.headers![header], value('draft-key'));
      if (format == AiApiFormat.gemini) {
        await expectLater(
          app.agent.testConnection(draft),
          throwsA(
            isA<AgentApiException>().having(
              (error) => error.message,
              'message',
              '请输入 API Key',
            ),
          ),
        );
        expect(connect.requests, hasLength(1));
      }
      await app.agent.testConnection(
        format == AiApiFormat.gemini ? saved.withModel('draft-model') : draft,
        apiKey: '',
      );
      expect(connect.requests.last.headers![header], value('private-test-key'));
      expect(app.settings.state.value.models.single, same(saved));
      expect(app.agent.entries, isEmpty);
      expect(app.agent.busy.value, isFalse);
    });
  }

  test('测试连接对无效地址、空模型和空 Key 在请求前报错', () async {
    final connect = FakeAiConnect((_) => openAiReply('OK'));
    final app = await setup(connect);
    for (final values in [
      ('', 'model', 'key', '请输入有效的 API 地址，不含账号、查询参数或片段'),
      ('https://draft.test', '', 'key', '请输入模型 ID'),
      ('https://draft.test', 'model', '', '请输入 API Key'),
    ]) {
      await expectLater(
        app.agent.testConnection(
          AiModelConfig(
            id: '',
            name: '',
            format: AiApiFormat.openai,
            baseUrl: values.$1,
            model: values.$2,
            secretRef: '',
          ),
          apiKey: values.$3,
        ),
        throwsA(
          isA<AgentApiException>().having(
            (error) => error.message,
            'message',
            values.$4,
          ),
        ),
      );
    }
    expect(connect.requests, isEmpty);
  });

  test('识图能力只取输入端声明，缓存保留明确的否定和未知，刷新时可更新', () async {
    var revision = 0;
    final connect = FakeAiConnect(
      (_) => openAiReply('done'),
      getHandler: (_) => Response<dynamic>(
        statusCode: 200,
        body: {
          'data': [
            {
              'id': 'custom-model',
              'architecture': {
                'input_modalities': ['text', if (revision > 0) 'image'],
              },
              'output_modalities': ['image'],
            },
            {
              'id': 'vision',
              'capabilities': {
                'vision': {'supported': true},
              },
            },
            {'id': 'only-id'},
            {
              'id': 'ambiguous',
              'input_modalities': ['text', 'vendor-extension'],
            },
            {
              'id': 'explicit',
              'supports_vision': false,
              'input_modalities': ['text', 'image'],
            },
            {
              'id': 'nested',
              'modalities': {
                'input': ['text', 'image'],
                'output': ['audio'],
              },
            },
            {
              'id': 'legacy',
              'architecture': {'modality': 'text+image->text'},
            },
            {
              'id': 'image-output',
              'output_modalities': ['image'],
            },
          ],
        },
      ),
    );
    final app = await setup(connect);
    await app.agent.ensureCachedModels();
    final raw = jsonDecode(jsonEncode(app.agent.currentModel!.toJson()));
    final saved = AiModelConfig.fromJson(raw)!;
    for (final name in ['custom-model', 'explicit']) {
      expect(saved.catalogModel(name).supportsVision, false);
    }
    for (final name in ['vision', 'nested', 'legacy']) {
      expect(saved.catalogModel(name).supportsVision, true);
    }
    for (final name in ['only-id', 'ambiguous', 'image-output']) {
      expect(saved.catalogModel(name).supportsVision, isNull);
    }
    revision++;
    final refreshed = await app.agent.fetchModels(
      format: saved.format,
      baseUrl: saved.baseUrl,
      modelConfigId: saved.id,
    );
    await app.settings.updateCachedModels(
      saved.id,
      saved.cachedModels,
      reasoning: AiAvailableModel.reasoningCache(refreshed),
      source: saved,
    );
    expect(
      app.settings.state.value.selectedModel!
          .catalogModel('custom-model')
          .supportsVision,
      true,
    );
  });

  for (final scenario in ['text', 'vision', 'rejected']) {
    test('桌面模型检查 $scenario，非视觉模型不申请截图，服务拒图时提示并撤销共享', () async {
      var calls = 0;
      final connect = FakeAiConnect(
        (_) {
          if (++calls == 1) {
            return openAiReply(
              '',
              calls: [
                tool('desktop_screenshot', {
                  'session_id': 'desktop-1',
                  'purpose': 'inspect',
                }),
              ],
            );
          }
          if (scenario == 'rejected') {
            return const Response<dynamic>(
              statusCode: 422,
              body: {'error': 'no image input'},
            );
          }
          return openAiReply('done');
        },
        getHandler: (_) => Response<dynamic>(
          statusCode: 200,
          body: {
            'data': [
              {
                'id': 'custom-model',
                'supports_image_input': scenario != 'text',
              },
            ],
          },
        ),
      );
      final app = await setup(connect, desktopControl: true.obs);
      await app.agent.ensureCachedModels();
      final notices = <DesktopVisionNotice>[];
      final sub = app.agent.visionWarnings.listen(notices.add);
      addTearDown(sub.cancel);
      final desktop = app.desktop!;
      final run = app.agent.send('查看界面', referencedSessions: [desktop.session]);
      if (scenario != 'text') {
        desktop.view.decide(await desktop.prompt(), DesktopGrant.observe);
      }
      await run;
      await Future<void>.delayed(Duration.zero);
      expect(desktop.view.active, isFalse);
      final request = connect.requests.firstWhere((r) => r.method == 'POST');
      final advertised = jsonEncode(request.body['tools']);
      for (final tool in DesktopTool.values) {
        final available =
            scenario != 'text' ||
            tool == DesktopTool.status ||
            tool == DesktopTool.release;
        expect(advertised.contains('"${tool.id}"'), available, reason: tool.id);
      }
      expect(desktop.captures, hasLength(scenario == 'text' ? 0 : 1));
      expect(calls, scenario == 'text' ? 1 : 2);
      expect(notices.map((n) => n.warning), [
        if (scenario == 'text') DesktopVisionWarning.unsupported,
        if (scenario == 'rejected') DesktopVisionWarning.rejected,
      ]);
      if (notices.isNotEmpty) {
        expect(notices.single.model, 'custom-model');
        expect(app.agent.error.value, isNotNull);
      } else {
        expect(app.agent.error.value, isNull);
      }
    });
  }

  test('desktop 网关未声明识图时记住成功传图，普通参数错误不会误报拒图，拒图后恢复提示', () async {
    var sends = 0;
    final connect = FakeAiConnect((request) {
      if (!jsonEncode(request.body).contains(DesktopFixture.image)) {
        return openAiReply(
          '',
          calls: [
            tool('desktop_screenshot', {
              'session_id': 'desktop-1',
              'purpose': 'inspect',
            }),
          ],
        );
      }
      return switch (++sends) {
        2 => const Response<dynamic>(
          statusCode: 422,
          body: {'error': 'bad parameter'},
        ),
        3 => const Response<dynamic>(
          statusCode: 400,
          body: {'error': 'image input not supported'},
        ),
        _ => openAiReply('done'),
      };
    });
    final app = await setup(connect, desktopControl: true.obs);
    final desktop = app.desktop!;
    final warnings = <DesktopVisionNotice>[];
    final sub = app.agent.visionWarnings.listen(warnings.add);
    addTearDown(sub.cancel);
    for (var i = 1; i <= 4; i++) {
      final run = app.agent.send(
        '查看 $i',
        referencedSessions: [desktop.session],
      );
      desktop.view.decide(await desktop.prompt(), DesktopGrant.observe);
      await run;
      await Future<void>.delayed(Duration.zero);
      expect(sends, i);
      expect(desktop.view.active, false);
      if (i == 2) expect(app.agent.error.value, contains('拒绝请求'));
      expect(warnings.map((n) => n.warning), [
        DesktopVisionWarning.unknown,
        if (i >= 3) DesktopVisionWarning.rejected,
        if (i == 4) DesktopVisionWarning.unknown,
      ]);
    }
  });

  test('持续桌面观察不受 24 步限制，期间只授权一次，完成后释放', () async {
    var count = 0;
    final connect = FakeAiConnect(
      (_) => ++count <= 32
          ? openAiReply(
              '',
              calls: [
                tool('desktop_screenshot', {
                  'session_id': 'desktop-1',
                  'purpose': 'Check desktop',
                }, id: 'look-$count'),
              ],
            )
          : openAiReply('done'),
    );
    final app = await setup(connect, desktopControl: true.obs);
    final desktop = app.desktop!;
    final warnings = <DesktopVisionNotice>[];
    final sub = app.agent.visionWarnings.listen(warnings.add);
    addTearDown(sub.cancel);
    final run = app.agent.send('监控画面', referencedSessions: [desktop.session]);
    desktop.view.decide(await desktop.prompt(), DesktopGrant.observe);
    await run;
    expect(app.agent.error.value, isNull);
    expect(app.agent.canContinueTurn.value, isFalse);
    expect(count, 33);
    final last = jsonEncode(connect.requests.last.body);
    expect(last, contains('earlier_views'));
    expect(last, isNot(contains('look-25')));
    expect(last, contains('look-32'));
    expect(warnings.single.warning, DesktopVisionWarning.unknown);
    expect(desktop.captures, hasLength(32));
    expect(desktop.view.active, isFalse);
    expect(app.agent.entries.last.text, 'done');
    expect(
      DesktopFixture.image.allMatches(jsonEncode(connect.requests.last.body)),
      hasLength(1),
    );
  });

  test('连续控制随同一任务保留，插入指令后重新看图，任务结束解锁', () async {
    var step = 0;
    final waiting = Completer<void>();
    final previous = Completer<Response<dynamic>>();
    final connect = FakeAiConnect((request) {
      step++;
      if (step == 2) {
        waiting.complete();
        return previous.future;
      }
      if (step == 4) return openAiReply('done');
      return openAiReply(
        '',
        calls: [
          tool('desktop_screenshot', {
            'session_id': 'desktop-1',
            'purpose': 'Check desktop',
          }, id: 'look-$step'),
        ],
      );
    });
    final app = await setup(connect, desktopControl: true.obs);
    final desktop = app.desktop!;
    final agent = app.agent;
    final first = agent.send('监控画面', referencedSessions: [desktop.session]);
    desktop.view.decide(await desktop.prompt(), DesktopGrant.control);
    await waiting.future.timeout(const Duration(seconds: 3));
    expect(desktop.view.blocksLocalInput, isTrue);
    final second = agent.send('再检查一下任务管理器');
    expect(agent.sendQueuedNow(agent.queuedItems.single.id), isTrue);
    previous.complete(openAiReply('stale'));
    await Future.wait([first, second]).timeout(const Duration(seconds: 3));
    expect(agent.error.value, isNull);
    expect(agent.entries.last.text, 'done');
    expect(desktop.captures, hasLength(2));
    expect(
      jsonEncode(connect.requests[2].body),
      isNot(contains(DesktopFixture.image)),
    );
    expect(
      jsonEncode(connect.requests[3].body),
      contains(DesktopFixture.image),
    );
    expect(desktop.view.active, isFalse);
    expect(desktop.view.blocksLocalInput, isFalse);
  });

  test('停止已授权的任务立即解锁桌面，迟到的模型响应不能继续操作', () async {
    final waiting = Completer<void>();
    final pending = Completer<Response<dynamic>>();
    var first = true;
    final connect = FakeAiConnect((_) {
      if (!first) {
        waiting.complete();
        return pending.future;
      }
      first = false;
      return openAiReply(
        '',
        calls: [
          tool('desktop_screenshot', {
            'session_id': 'desktop-1',
            'purpose': 'Check desktop',
          }),
        ],
      );
    });
    final app = await setup(connect, desktopControl: true.obs);
    final desktop = app.desktop!;
    final run = app.agent.send('监控画面', referencedSessions: [desktop.session]);
    desktop.view.decide(await desktop.prompt(), DesktopGrant.control);
    await waiting.future.timeout(const Duration(seconds: 3));
    expect(desktop.view.blocksLocalInput, isTrue);
    app.agent.stop();
    expect(desktop.view.active, isFalse);
    expect(desktop.view.blocksLocalInput, isFalse);
    pending.complete(
      openAiReply(
        '',
        calls: [
          tool('desktop_screenshot', {
            'session_id': 'desktop-1',
            'purpose': 'Check again',
          }, id: 'stale'),
        ],
      ),
    );
    await run;
    expect(desktop.captures, hasLength(1));
    expect(desktop.view.active, isFalse);
  });

  for (final resume in [true, false]) {
    test('混合任务仍受普通工具步数限制，${resume ? "继续时复用控制权" : "另发任务时解锁原桌面"}', () async {
      var count = 0;
      final connect = FakeAiConnect((_) {
        count++;
        if (count > 24 && (!resume || count > 25)) return openAiReply('done');
        return openAiReply(
          '',
          calls: [
            if (count == 1 || count == 25)
              tool('desktop_screenshot', {
                'session_id': 'desktop-1',
                'purpose': 'Check desktop',
              }, id: 'look-$count')
            else
              tool('desktop_status', {
                'session_id': 'desktop-1',
              }, id: 'desktop-$count'),
            tool('get_workspace_context', {}, id: 'context-$count'),
          ],
        );
      });
      final app = await setup(connect, desktopControl: true.obs);
      final desktop = app.desktop!;
      final first = app.agent.send('检查', referencedSessions: [desktop.session]);
      desktop.view.decide(await desktop.prompt(), DesktopGrant.control);
      await first;
      expect(count, 24);
      expect(app.agent.canContinueTurn.value, isTrue);
      expect(desktop.view.continuous, isTrue);
      expect(desktop.captures, hasLength(1));
      if (resume) {
        await app.agent.continueLastTurn().timeout(const Duration(seconds: 3));
        expect(desktop.captures, hasLength(2));
      } else {
        final next = app.agent.send('另一个任务');
        expect(desktop.view.active, isFalse);
        await next;
      }
      expect(app.agent.error.value, isNull);
      expect(app.agent.entries.last.text, 'done');
      expect(desktop.view.active, isFalse);
    });
  }

  test('24 批工具阶段已保存，续跑不重发消息或重跑之前工具', () async {
    var count = 0;
    final connect = FakeAiConnect(
      (_) => ++count <= AgentController.maxToolSteps
          ? openAiReply(
              '',
              calls: [tool('inspect_server_profile', {}, id: 'profile-$count')],
            )
          : openAiReply('Done'),
    );
    final app = await setup(connect);
    final ssh = AgentSshFixture();
    final session = terminal('one', [], engine: ssh);
    app.sessions.sessions.add(session);
    await app.agent.send('Loop', referencedSessions: [session]);
    expect(connect.requests, hasLength(24));
    expect(app.agent.canContinueTurn.value, isTrue);
    expect(app.agent.busy.value, isFalse);
    await app.agent.historySaved;
    final saved = app.history.items.values.single;
    expect(saved.turns.where((turn) => turn['role'] == 'tool'), hasLength(24));
    final elapsed = app.agent.entries.first.turnElapsedMs!;
    expect(saved.messages.first.turnElapsedMs, elapsed);
    await Future<void>.delayed(const Duration(milliseconds: 15));
    expect(app.agent.entries.first.turnElapsedMs, elapsed);
    await app.agent.continueLastTurn();
    expect(
      app.agent.entries.first.turnElapsedMs,
      greaterThanOrEqualTo(elapsed),
    );
    final messages = (connect.requests.last.body['messages'] as List<Object?>)
        .cast<Map<String, Object?>>();
    expect(
      messages.where((message) => message['role'] == 'user'),
      hasLength(1),
    );
    expect(
      messages.where((message) => message['role'] == 'tool'),
      hasLength(24),
    );
    expect(messages.last['tool_call_id'], 'profile-24');
    expect(ssh.profileReads, 24);
    expect(app.agent.entries.last.text, 'Done');
    expect(app.agent.canContinueTurn.value, isFalse);
  });

  for (final mode in AgentAccessMode.values) {
    test(
      '$mode binds background exec and sends only separate, bounded output',
      () async {
        var count = 0;
        final connect = FakeAiConnect(
          (_) => ++count == 1
              ? openAiReply(
                  '',
                  calls: [
                    tool('exec_ssh_command', {
                      'command': 'df -h',
                      'purpose': 'Disk usage',
                      'session_id': 'one',
                      'timeout_secs': 900,
                    }),
                  ],
                )
              : openAiReply('Done'),
        );
        final app = await setup(connect);
        await app.settings.setUseSshTerminal(false);
        final ssh = AgentSshFixture()
          ..onExec = (exec) {
            exec.emit(
              const SshExecEvent(SshExecEventKind.stdout, data: 'disk 80%\n'),
            );
            exec.emit(
              const SshExecEvent(
                SshExecEventKind.stderr,
                data: 'password=fixture-must-not-appear\n',
              ),
            );
            exec.finish(code: 3);
          };
        final terminalWrites = <String>[];
        final one = terminal('one', terminalWrites, engine: ssh);
        final two = terminal('two', terminalWrites, engine: AgentSshFixture());
        app.sessions.sessions.addAll([one, two]);
        app.sessions.activeSessionId.value = 'two';
        app.agent.selectAccessMode(mode);
        final run = app.agent.send('Read disk', referencedSessions: [one, two]);
        if (mode == AgentAccessMode.requestApproval) {
          final proposal = await pendingCommand(app.agent);
          expect(ssh.execs, isEmpty);
          expect(app.agent.approveCommand(proposal), isTrue);
        }
        await run;
        expect(ssh.execs.single.timeoutSecs, 600);
        expect(terminalWrites, isEmpty);
        final proposal = app.agent.entries
            .firstWhere((entry) => entry.command != null)
            .command!;
        expect(proposal.exitCode.value, 3);
        expect(proposal.stderr.value, contains('[redacted]'));
        expect(
          jsonEncode(connect.requests.last.body),
          isNot(contains('fixture-must-not-appear')),
        );
        final messages =
            (connect.requests.last.body['messages'] as List<Object?>)
                .cast<Map<String, Object?>>();
        final result = jsonDecode(
          messages.last['content'] as String,
        ) as Map<String, Object?>;
        expect(result['session_id'], 'one');
        expect(result['stdout'], 'disk 80%\n');
        expect(result['exitCode'], 3);
      },
    );
  }

  test('停止后台命令后保留已开始的阶段，不发送剩余工具或请求', () async {
    final started = Completer<AgentExecFixture>();
    final connect = FakeAiConnect(
      (_) => openAiReply(
        '',
        calls: [
          tool('exec_ssh_command', {'command': 'df -h', 'purpose': 'Inspect'}),
          tool('inspect_server_profile', {}, id: 'not-run'),
        ],
      ),
    );
    final app = await setup(connect);
    await app.settings.setUseSshTerminal(false);
    final ssh = AgentSshFixture()..onExec = started.complete;
    final session = terminal('one', [], engine: ssh);
    app.sessions.sessions.add(session);
    app.agent.selectAccessMode(AgentAccessMode.approveWrites);
    final run = app.agent.send('Inspect', referencedSessions: [session]);
    final exec = await started.future;
    app.agent.stop();
    await run;
    expect(exec.cancels, 1);
    expect(ssh.profileReads, 0);
    expect(connect.requests, hasLength(1));
    await app.agent.historySaved;
    expect(
      app.history.items.values.single.turns.last['text'],
      startsWith('Not invoked'),
    );
  });

  group('只读命令模型复核', () {
    const checks = [
      'systemctl --failed --no-legend',
      'journalctl -p err -b -n 20 --no-pager',
      'ps -o pid,ppid,rss,etime,comm -p 1244293,3463660,3886887',
      'docker system df',
    ];
    const command = 'find /srv/app -maxdepth 2 -type f | head -n 3';
    const args = {
      'command': command,
      'purpose': 'Inspect the private staging service',
    };

    Response<dynamic> propose(AiApiFormat format) => switch (format) {
      AiApiFormat.openai => openAiReply(
        '',
        calls: [tool('exec_ssh_command', args)],
      ),
      AiApiFormat.openaiResponses => responsesReply([
        {
          'type': 'function_call',
          'call_id': 'request-1',
          'name': 'exec_ssh_command',
          'arguments': jsonEncode(args),
        },
      ]),
      AiApiFormat.anthropic => anthropicReply([
        {
          'type': 'tool_use',
          'id': 'request-1',
          'name': 'exec_ssh_command',
          'input': args,
        },
      ]),
      AiApiFormat.gemini => geminiReply(
        '',
        calls: [
          {
            'functionCall': {
              'id': 'request-1',
              'name': 'exec_ssh_command',
              'args': args,
            },
          },
        ],
      ),
    };
    Response<dynamic> textReply(AiApiFormat format, String text) =>
        switch (format) {
          AiApiFormat.openai => openAiReply(text),
          AiApiFormat.openaiResponses => responsesReply([responsesText(text)]),
          AiApiFormat.anthropic => anthropicReply([
            {'type': 'text', 'text': text},
          ]),
          AiApiFormat.gemini => geminiReply(text),
        };

    for (final format in AiApiFormat.values) {
      test('$format 使用同一模型和独立无工具请求，原命令只执行一次', () async {
        final samples = <CallSample>[];
        final traces = <AgentCallTrace>[];
        var posts = 0;
        final connect = FakeAiConnect(
          (request) => switch (++posts) {
            1 => propose(format),
            2 => textReply(format, 'READ_ONLY'),
            _ => textReply(format, 'complete'),
          },
          getHandler: (_) => const Response<dynamic>(
            statusCode: 200,
            body: {'max_tokens': 4096},
          ),
        );
        final app = await setup(
          connect,
          format: format,
          onModelCall: samples.add,
          onTrace: traces.add,
        );
        await app.settings.setUseSshTerminal(false);
        final ssh = AgentSshFixture()..onExec = (exec) => exec.finish(code: 0);
        final target = terminal('staging', [], engine: ssh);
        target.terminal!.writeText('private terminal scrollback');
        app.sessions.sessions.add(target);
        app.agent.selectAccessMode(AgentAccessMode.approveWrites);
        await app.agent.send(
          'private user question',
          referencedSessions: [target],
        );
        final requests = connect.requests
            .where((req) => req.method == 'POST')
            .toList();
        expect(requests, hasLength(3));
        for (final request in requests) {
          expect(
            jsonEncode(request.body),
            isNot(contains('private terminal scrollback')),
          );
        }
        expect(traces.map((trace) => trace.kind), [
          'chat',
          'commandReview',
          'chat',
        ]);
        final reviewLog = traces[1].encode(samples[1]);
        expect(reviewLog, contains('READ_ONLY'));
        expect(reviewLog, isNot(contains('private user question')));
        final review = requests[1];
        expect(review.url, requests.first.url);
        expect(review.headers, requests.first.headers);
        expect(review.body, isNot(contains('tools')));
        expect(review.body['stream'], isNot(true));
        final serialized = jsonEncode(review.body);
        expect(serialized, contains(command));
        for (final secret in [
          'private user question',
          'private terminal scrollback',
          'private staging service',
          'private-test-key',
        ]) {
          expect(serialized, isNot(contains(secret)));
        }
        expect(serialized, isNot(contains('staging.internal')));
        expect(jsonEncode(requests.last.body), isNot(contains('READ_ONLY')));
        expect(ssh.execs.single.command, command);
        final card = app.agent.entries.map((e) => e.command).nonNulls.single;
        expect(card.state.value, AgentCommandState.sent);
        expect(card.modelReviewed, isTrue);
        expect(card.risk, AgentCommandRisk.readOnly);
        expect(app.agent.entries.last.text, 'complete');
        expect(
          samples.map((s) => s.outcome),
          List.filled(3, CallOutcome.success),
        );
        await app.agent.historySaved;
        expect(
          jsonEncode(app.history.items.values.single.turns),
          isNot(contains('READ_ONLY')),
        );
      });
    }

    for (final (mode, entry) in [
      for (final mode in AgentAccessMode.values)
        for (final entry in [
          'exec_ssh_command',
          'propose_ssh_command',
          'run_remote_bash',
        ])
          (mode, entry),
    ]) {
      test('$mode $entry 四条巡检命令均标为只读，自动模式不请求批准或额外复核', () async {
        final bash = entry == 'run_remote_bash';
        final expected = [
          for (final check in checks)
            bash
                ? "cd '/work' && exec /bin/bash --noprofile --norc -c '$check' pagashell"
                : check,
        ];
        var calls = 0;
        final app = await setup(
          FakeAiConnect(
            (_) => ++calls == 1
                ? openAiReply(
                    '',
                    calls: [
                      for (final (index, check) in checks.indexed)
                        tool(entry, {
                          'command': check,
                          if (bash) 'cwd': '/work',
                          'purpose': 'Inspect system',
                        }, id: 'check-$index'),
                    ],
                  )
                : openAiReply('done'),
          ),
          remoteDevelopment: bash.obs,
        );
        await app.settings.setUseSshTerminal(false);
        final ssh = AgentSshFixture()..onExec = (exec) => exec.finish(code: 0);
        final written = <String>[];
        final target = terminal('one', written, engine: ssh);
        app.sessions.sessions.add(target);
        app.agent.selectAccessMode(mode);
        final run = app.agent.send('巡检', referencedSessions: [target]);
        if (mode == AgentAccessMode.requestApproval) {
          for (final check in expected) {
            final card = await pendingCommand(app.agent);
            expect(card.command, check);
            expect(card.risk, AgentCommandRisk.readOnly, reason: check);
            app.agent.rejectCommand(card);
          }
        }
        await run.timeout(const Duration(seconds: 3));
        expect(
          ssh.execs.map((exec) => exec.command),
          mode == AgentAccessMode.requestApproval ? isEmpty : equals(expected),
        );
        expect(written, isEmpty);
        expect(calls, 2);
        final cards = app.agent.entries.map((e) => e.command).nonNulls;
        expect(cards, hasLength(checks.length));
        expect(
          cards.every(
            (c) => c.risk == AgentCommandRisk.readOnly && !c.modelReviewed,
          ),
          isTrue,
        );
        expect(app.agent.waitingForApproval.value, isFalse);
      });
    }

    for (final mode in [
      AgentAccessMode.approveWrites,
      AgentAccessMode.fullAccess,
    ]) {
      test('$mode 未知命令逐条复核，肯定只执行原命令，否定仍需批准', () async {
        const queries = [
          'custom-inspect --status',
          'du -sh /srv/* 2>/dev/null | sort -hr | head -n 5',
          'custom-inspect --status',
        ];
        var calls = 0;
        final connect = FakeAiConnect(
          (_) => switch (++calls) {
            1 => openAiReply(
              '',
              calls: [
                for (final (index, query) in queries.indexed)
                  tool(
                    index == 1 ? 'propose_ssh_command' : 'exec_ssh_command',
                    {'command': query, 'purpose': 'private context'},
                    id: 'check-$index',
                  ),
              ],
            ),
            2 || 3 => openAiReply('READ_ONLY'),
            4 => openAiReply('REVIEW'),
            _ => openAiReply('done'),
          },
        );
        final app = await setup(connect);
        await app.settings.setUseSshTerminal(false);
        final ssh = AgentSshFixture()..onExec = (exec) => exec.finish(code: 0);
        final written = <String>[];
        final target = terminal('node', written, engine: ssh);
        app.sessions.sessions.add(target);
        app.agent.selectAccessMode(mode);
        final run = app.agent.send('inspect', referencedSessions: [target]);
        final pending = await pendingCommand(app.agent);
        expect(calls, 4);
        expect(pending.command, queries.last);
        expect(pending.modelReviewed, isFalse);
        expect(pending.risk, AgentCommandRisk.unverified);
        expect(ssh.execs.map((e) => e.command), queries.take(2));
        for (final (index, query) in queries.indexed) {
          final body = connect.requests[index + 1].body;
          final messages = body['messages'] as List<dynamic>;
          expect(messages, hasLength(2));
          expect(
            jsonDecode(
              (messages.last as Map<String, dynamic>)['content'] as String,
            ),
            {'command': query},
          );
          expect(body, isNot(contains('tools')));
        }
        app.agent.rejectCommand(pending);
        await run.timeout(const Duration(seconds: 3));
        expect(calls, 5);
        expect(ssh.execs, hasLength(2));
        expect(written, isEmpty);
        expect(
          app.agent.entries
              .map((e) => e.command)
              .nonNulls
              .map((c) => c.modelReviewed),
          [true, true, false],
        );
      });
    }

    test('手动模式与变更不询问模型', () async {
      for (final (mode, script) in [
        (AgentAccessMode.requestApproval, command),
        (AgentAccessMode.approveWrites, 'systemctl restart nginx'),
        (AgentAccessMode.fullAccess, 'rm /tmp/log'),
        (AgentAccessMode.approveWrites, 'cat /etc/shadow'),
        (AgentAccessMode.approveWrites, 'pwd && touch /tmp/other'),
        (AgentAccessMode.requestApproval, 'unknown-command --dry-run'),
        (AgentAccessMode.fullAccess, 'du -sh /srv/* && touch /tmp/result'),
        (AgentAccessMode.approveWrites, 'docker system df > /tmp/result 2>&1'),
        (AgentAccessMode.approveWrites, 'sudo -n custom-inspect'),
      ]) {
        var calls = 0;
        final app = await setup(
          FakeAiConnect(
            (_) => ++calls == 1
                ? openAiReply(
                    '',
                    calls: [
                      tool('exec_ssh_command', {...args, 'command': script}),
                    ],
                  )
                : openAiReply('READ_ONLY'),
          ),
        );
        final ssh = AgentSshFixture();
        final target = terminal('one', [], engine: ssh);
        app.sessions.sessions.add(target);
        app.agent.selectAccessMode(mode);
        final run = app.agent.send('check', referencedSessions: [target]);
        final card = await pendingCommand(app.agent);
        expect(calls, 1, reason: script);
        expect(card.modelReviewed, isFalse);
        expect(ssh.execs, isEmpty);
        app.agent.rejectCommand(card);
        await run;
        expect(ssh.execs, isEmpty);
      }
    });

    for (final format in AiApiFormat.values) {
      test('$format 否定、截断、附带工具、格式异常或请求失败转人工，拒绝后正常接续', () async {
        Response<dynamic> response(Object body) =>
            Response<dynamic>(statusCode: 200, body: body);
        const text = {'type': 'text', 'text': 'READ_ONLY'};
        final incomplete = switch (format) {
          AiApiFormat.openai => response({
            'choices': [
              {
                'finish_reason': 'length',
                'message': {'role': 'assistant', 'content': 'READ_ONLY'},
              },
            ],
          }),
          AiApiFormat.openaiResponses => response({
            'status': 'incomplete',
            'output': [responsesText('READ_ONLY')],
          }),
          AiApiFormat.anthropic => response({
            'stop_reason': 'max_tokens',
            'content': [text],
          }),
          AiApiFormat.gemini => response(
            geminiChunk([
              {'text': 'READ_ONLY'},
            ], finishReason: 'MAX_TOKENS'),
          ),
        };
        final mixed = switch (format) {
          AiApiFormat.openai => openAiReply(
            'READ_ONLY',
            calls: [tool('exec_ssh_command', args)],
          ),
          AiApiFormat.openaiResponses => responsesReply([
            responsesText('READ_ONLY'),
            {
              'type': 'function_call',
              'call_id': 'review',
              'name': 'exec_ssh_command',
              'arguments': jsonEncode(args),
            },
          ]),
          AiApiFormat.anthropic => anthropicReply([
            text,
            {
              'type': 'tool_use',
              'id': 'review',
              'name': 'exec_ssh_command',
              'input': args,
            },
          ]),
          AiApiFormat.gemini => geminiReply(
            'READ_ONLY',
            calls: [
              {
                'functionCall': {'name': 'exec_ssh_command', 'args': args},
              },
            ],
          ),
        };
        final ambiguous = switch (format) {
          AiApiFormat.openai => response({
            'choices': [
              {
                'finish_reason': 'stop',
                'message': {
                  'role': 'assistant',
                  'content': [
                    text,
                    {'type': 'refusal'},
                  ],
                },
              },
            ],
          }),
          AiApiFormat.openaiResponses => responsesReply([
            responsesText('READ_ONLY'),
            {
              ...responsesText(''),
              'content': [
                {'type': 'refusal', 'refusal': ''},
              ],
            },
          ]),
          AiApiFormat.anthropic => anthropicReply([
            text,
            {'type': 'server_tool_use'},
          ]),
          AiApiFormat.gemini => response(
            geminiChunk([
              {'text': 'READ_ONLY'},
              {
                'executableCode': {'language': 'PYTHON'},
              },
            ], finishReason: 'STOP'),
          ),
        };
        for (final answer in [
          textReply(format, 'REVIEW'),
          textReply(format, 'READ_ONLY because this is safe'),
          incomplete,
          mixed,
          ambiguous,
          response('malformed'),
          const Response<dynamic>(statusCode: 429),
        ]) {
          var calls = 0;
          final app = await setup(
            FakeAiConnect(
              (_) => switch (++calls) {
                1 => propose(format),
                2 => answer,
                _ => textReply(format, 'done'),
              },
              getHandler: (_) => response({'max_tokens': 4096}),
            ),
            format: format,
          );
          final ssh = AgentSshFixture();
          final target = terminal('one', [], engine: ssh);
          app.sessions.sessions.add(target);
          app.agent.selectAccessMode(AgentAccessMode.approveWrites);
          final run = app.agent.send('check', referencedSessions: [target]);
          final card = await pendingCommand(app.agent);
          expect(calls, 2, reason: format.name);
          expect(app.agent.waitingForApproval.value, isTrue);
          expect(card.modelReviewed, isFalse);
          expect(card.risk, AgentCommandRisk.unverified);
          app.agent.rejectCommand(card);
          await run;
          expect(app.agent.error.value, isNull);
          expect(ssh.execs, isEmpty);
          expect(app.agent.entries.last.text, 'done');
        }
      });
    }

    test('后台模式下终端建议只走独立通道，本地可判定时不增加模型请求', () async {
      var calls = 0;
      final connect = FakeAiConnect(
        (_) => switch (++calls) {
          1 => openAiReply(
            '',
            calls: [
              tool('propose_ssh_command', {...args, 'command': 'df -h'}),
              tool('propose_ssh_command', args, id: 'second'),
            ],
          ),
          2 => openAiReply('READ_ONLY'),
          _ => openAiReply('done'),
        },
      );
      final app = await setup(connect);
      await app.settings.setUseSshTerminal(false);
      final written = <String>[];
      final ssh = AgentSshFixture()..onExec = (exec) => exec.finish(code: 0);
      final target = terminal('one', written, engine: ssh);
      app.sessions.sessions.add(target);
      app.agent.selectAccessMode(AgentAccessMode.approveWrites);
      await app.agent.send('inspect', referencedSessions: [target]);
      expect(calls, 3);
      expect(written, isEmpty);
      expect(ssh.execs.map((e) => e.command), ['df -h', command]);
      final cards = app.agent.entries.map((e) => e.command).nonNulls;
      expect(cards.map((e) => e.modelReviewed), [false, true]);
      final messages = connect.requests.last.body['messages'] as List<dynamic>;
      final results = messages.whereType<Map<String, dynamic>>().where(
        (e) => e['role'] == 'tool',
      );
      expect(
        results.map(
          (e) => (jsonDecode(e['content'] as String) as Map)['inputSent'],
        ),
        [false, false],
      );
    });

    test('没有后台通道时保留终端审批，不请求复核或直接输入', () async {
      var calls = 0;
      final app = await setup(
        FakeAiConnect(
          (_) => ++calls == 1
              ? openAiReply('', calls: [tool('propose_ssh_command', args)])
              : openAiReply('done'),
        ),
      );
      final written = <String>[];
      final target = terminal('one', written);
      app.sessions.sessions.add(target);
      app.agent.selectAccessMode(AgentAccessMode.approveWrites);
      final run = app.agent.send('inspect', referencedSessions: [target]);
      final card = await pendingCommand(app.agent);
      expect(calls, 1);
      expect(card.executionMode, AgentCommandExecutionMode.terminal);
      app.agent.rejectCommand(card);
      await run;
      expect(written, isEmpty);
    });

    test('远端 Bash 将原始脚本与位置参数一起复核，按原工作目录执行，敏感参数仍需批准', () async {
      var calls = 0;
      const bash = {...args, 'cwd': '/work'};
      const script = r'wc -l "$1"';
      const file = 'log file.txt';
      final connect = FakeAiConnect(
        (_) => switch (++calls) {
          1 => openAiReply(
            '',
            calls: [
              tool('run_remote_bash', bash),
              tool('run_remote_bash', {
                ...bash,
                'command': script,
                'args': [file],
              }, id: 'args'),
              tool('run_remote_bash', {
                ...bash,
                'command': script,
                'args': ['/etc/shadow'],
              }, id: 'sensitive'),
              tool('run_remote_bash', {
                ...bash,
                'command': 'sudo -n cat /etc/os-release',
              }, id: 'root'),
            ],
          ),
          2 || 3 => openAiReply('READ_ONLY'),
          _ => openAiReply('done'),
        },
      );
      final app = await setup(connect, remoteDevelopment: true.obs);
      final ssh = AgentSshFixture()..onExec = (exec) => exec.finish(code: 0);
      final target = terminal('one', [], engine: ssh);
      app.sessions.sessions.add(target);
      app.agent.selectAccessMode(AgentAccessMode.approveWrites);
      final run = app.agent.send('inspect', referencedSessions: [target]);
      final sensitive = await pendingCommand(app.agent);
      expect(sensitive.command, contains('/etc/shadow'));
      expect(calls, 3);
      expect(ssh.execs.map((exec) => exec.command), [
        "cd '/work' && exec /bin/bash --noprofile --norc -c '$command' pagashell",
        "cd '/work' && exec /bin/bash --noprofile --norc -c '$script' pagashell '$file'",
      ]);
      final review = jsonEncode(connect.requests[1].body);
      expect(review, contains(command));
      expect(review, isNot(contains('/work')));
      final messages = connect.requests[2].body['messages'] as List<dynamic>;
      expect(
        jsonDecode(
          (messages.last as Map<String, dynamic>)['content'] as String,
        ),
        {
          'command': script,
          'args': [file],
        },
      );
      expect(jsonEncode(messages), isNot(contains('/work')));
      app.agent.rejectCommand(sensitive);
      final elevated = await pendingCommand(app.agent);
      expect(elevated.command, contains('sudo -n'));
      app.agent.rejectCommand(elevated);
      await run;
      expect(calls, 4);
      expect(ssh.execs, hasLength(2));
    });

    test('带参数的 Bash 保留原脚本风险，模型未确认的命令不能沿用本地只读标签', () async {
      var calls = 0;
      const cases = [
        (r'touch "$1"', 'report.txt', AgentCommandRisk.mutating),
        (r'"$1" /tmp/report', 'rm', AgentCommandRisk.highRisk),
        ('df -h', 'extra', AgentCommandRisk.unverified),
      ];
      final app = await setup(
        FakeAiConnect(
          (_) => switch (++calls) {
            1 => openAiReply(
              '',
              calls: [
                for (final (script, arg, _) in cases)
                  tool('run_remote_bash', {
                    ...args,
                    'cwd': '/work',
                    'command': script,
                    'args': [arg],
                  }, id: arg),
              ],
            ),
            2 => openAiReply('REVIEW'),
            _ => openAiReply('done'),
          },
        ),
        remoteDevelopment: true.obs,
      );
      final ssh = AgentSshFixture()..onExec = (exec) => exec.finish(code: 0);
      final target = terminal('one', [], engine: ssh);
      app.sessions.sessions.add(target);
      app.agent.selectAccessMode(AgentAccessMode.approveWrites);
      final run = app.agent.send('inspect', referencedSessions: [target]);
      for (final (script, arg, risk) in cases) {
        final card = await pendingCommand(app.agent);
        expect(card.command, contains(script));
        expect(card.command, contains(arg));
        expect(card.risk, risk, reason: script);
        expect(card.modelReviewed, isFalse);
        expect(calls, risk == AgentCommandRisk.unverified ? 2 : 1);
        app.agent.rejectCommand(card);
      }
      await run;
      expect(ssh.execs, isEmpty);
      expect(calls, 3);
    });

    test('停止或同 ID 重连撤销正在复核的操作，迟到结果不执行也不重复计数', () async {
      for (final reconnect in [false, true]) {
        final samples = <CallSample>[];
        final pending = Completer<Response<dynamic>>();
        final started = Completer<void>();
        var calls = 0;
        final app = await setup(
          FakeAiConnect((_) {
            if (++calls == 1) return propose(AiApiFormat.openai);
            started.complete();
            return pending.future;
          }),
          onModelCall: samples.add,
        );
        app.agent.onInit();
        final before = AgentSshFixture(), after = AgentSshFixture();
        final target = terminal('one', [], engine: before);
        app.sessions.sessions.add(target);
        app.agent.selectAccessMode(AgentAccessMode.approveWrites);
        final run = app.agent.send('check', referencedSessions: [target]);
        await started.future;
        expect(app.agent.waitingForApproval.value, isFalse);
        if (reconnect) {
          app.sessions.sessions[0] = terminal('one', [], engine: after);
        } else {
          app.agent.stop();
        }
        await run;
        pending.complete(openAiReply('READ_ONLY'));
        await Future<void>.delayed(Duration.zero);
        expect(before.execs, isEmpty);
        expect(after.execs, isEmpty);
        expect(app.agent.entries.map((e) => e.command).nonNulls, isEmpty);
        expect(samples.map((s) => s.outcome), [
          CallOutcome.success,
          CallOutcome.cancelled,
        ]);
      }
    });

    test('复核期间收回只读授权或切换模型，原模型的结果不能放行', () async {
      for (final changeModel in [false, true]) {
        final pending = Completer<Response<dynamic>>();
        final started = Completer<void>();
        var calls = 0;
        final app = await setup(
          FakeAiConnect((_) {
            if (++calls == 1) return propose(AiApiFormat.openai);
            if (calls > 2) return openAiReply('done');
            started.complete();
            return pending.future;
          }),
        );
        final ssh = AgentSshFixture();
        final target = terminal('one', [], engine: ssh);
        app.sessions.sessions.add(target);
        app.agent.selectAccessMode(AgentAccessMode.approveWrites);
        final run = app.agent.send('check', referencedSessions: [target]);
        await started.future;
        if (changeModel) {
          await app.agent.selectActiveModel('other-model');
        } else {
          app.agent.selectAccessMode(AgentAccessMode.requestApproval);
        }
        pending.complete(openAiReply('READ_ONLY'));
        final card = await pendingCommand(app.agent);
        expect(card.modelReviewed, isFalse);
        app.agent.rejectCommand(card);
        await run;
        expect(ssh.execs, isEmpty);
      }
    });

    testWidgets('复核超时回到原审批，迟到的只读结论不再生效', (tester) async {
      final samples = <CallSample>[];
      final pending = Completer<Response<dynamic>>();
      var calls = 0;
      final app = await setup(
        FakeAiConnect((_) {
          if (++calls == 1) return propose(AiApiFormat.openai);
          if (calls == 2) return pending.future;
          return openAiReply('done');
        }),
        onModelCall: samples.add,
      );
      final ssh = AgentSshFixture();
      final target = terminal('one', [], engine: ssh);
      app.sessions.sessions.add(target);
      app.agent.selectAccessMode(AgentAccessMode.approveWrites);
      final run = app.agent.send('check', referencedSessions: [target]);
      await tester.pump();
      expect(calls, 2);
      await tester.pump(const Duration(seconds: 13));
      final card = await pendingCommand(app.agent);
      pending.complete(openAiReply('READ_ONLY'));
      await tester.pump();
      expect(card.state.value, AgentCommandState.pending);
      app.agent.rejectCommand(card);
      await tester.pump();
      await run;
      expect(ssh.execs, isEmpty);
      expect(samples.map((s) => s.outcome), [
        CallOutcome.success,
        CallOutcome.failed,
        CallOutcome.success,
      ]);
    });
  });

  test('提权读先审批；只读自动仍要求审批变更，Sudo 密码和超时状态进入卡片', () async {
    var count = 0;
    final connect = FakeAiConnect(
      (_) => switch (++count) {
        1 => openAiReply(
          '',
          calls: [
            tool('read_remote_file', {
              'path': '/etc/demo.conf',
              'use_sudo': true,
            }),
          ],
        ),
        2 => openAiReply('Read complete'),
        3 => openAiReply(
          '',
          calls: [
            tool('exec_ssh_command', {
              'command': 'sudo -n systemctl reload nginx',
              'purpose': 'Reload',
            }, id: 'reload'),
            tool('exec_ssh_command', {
              'command': 'uptime',
              'purpose': 'Check',
            }, id: 'timeout'),
          ],
        ),
        _ => openAiReply('Execution ended'),
      },
    );
    final app = await setup(connect);
    await app.settings.setUseSshTerminal(false);
    final ssh = AgentSshFixture()
      ..files['/etc/demo.conf'] = 'workers=2\n'
      ..onExec = (exec) {
        if (exec.command.startsWith('sudo')) {
          exec.emit(
            const SshExecEvent(
              SshExecEventKind.stderr,
              data: 'sudo: a password is required\n',
            ),
          );
          exec.finish(code: 1);
        } else {
          exec.finish(timedOut: true);
        }
      };
    final session = terminal('one', [], engine: ssh);
    app.sessions.sessions.add(session);
    final read = app.agent.send('Read', referencedSessions: [session]);
    final readApproval = await pendingCommand(app.agent);
    expect(readApproval.isStructuredRead, isTrue);
    expect(ssh.reads, isEmpty);
    expect(app.agent.approveCommand(readApproval), isTrue);
    await read;
    expect(ssh.reads, [('/etc/demo.conf', true)]);

    app.agent.selectAccessMode(AgentAccessMode.approveWrites);
    final run = app.agent.send('Reload', referencedSessions: [session]);
    final approval = await pendingCommand(app.agent);
    expect(ssh.execs, isEmpty);
    expect(app.agent.approveCommand(approval), isTrue);
    await run;
    expect(approval.sudoPasswordRequired.value, isTrue);
    final timeout = app.agent.entries
        .map((entry) => entry.command)
        .whereType<AgentCommandProposal>()
        .last;
    expect(timeout.timedOut.value, isTrue);
    expect(timeout.exitCode.value, isNull);
  });

  test('文件 Diff 经审批，带备份及校验，检测回滚冲突并归档为只读', () async {
    const path = '/etc/nginx/demo.conf';
    var count = 0;
    final connect = FakeAiConnect(
      (_) => ++count == 1
          ? openAiReply(
              '',
              calls: [
                tool('edit_remote_file', {
                  'path': path,
                  'purpose': 'Tune workers',
                  'edits': [
                    {'oldText': 'workers=2', 'newText': 'workers=4'},
                  ],
                  'validation_command': 'nginx -t',
                }),
              ],
            )
          : openAiReply('Check validation'),
    );
    final app = await setup(connect);
    final ssh = AgentSshFixture()
      ..files[path] = 'workers=2\n'
      ..onExec = (exec) => exec.finish(code: 1);
    final session = terminal('one', [], engine: ssh);
    app.sessions.sessions.add(session);
    app.agent.selectAccessMode(AgentAccessMode.fullAccess);
    final run = app.agent.send('Tune', referencedSessions: [session]);
    final proposal = await pendingFile(app.agent);
    expect(ssh.writes, isEmpty);
    expect(proposal.diffPreview, contains('-workers=2\n+workers=4'));
    expect(app.agent.approveFileChange(proposal), isTrue);
    await run;
    expect(ssh.writes, [(path, true)]);
    expect(ssh.files[path], 'workers=4\n');
    expect(ssh.backups[proposal.backupPath.value], 'workers=2\n');
    expect(proposal.validationPassed.value, isFalse);
    expect(ssh.execs.single.command, 'nginx -t');
    ssh.files[path] = 'external change\n';
    expect(await app.agent.rollbackFileChange(proposal), isFalse);
    expect(ssh.files[path], 'external change\n');
    ssh.files[path] = 'workers=4\n';
    expect(await app.agent.rollbackFileChange(proposal), isTrue);
    expect(ssh.files[path], 'workers=2\n');
    final id = app.agent.currentConversationId.value!;
    app.agent.clear();
    expect(await app.agent.openConversation(id), isTrue);
    final entry = app.agent.entries.singleWhere(
      (entry) => entry.kind == AgentEntryKind.fileChange,
    );
    expect(entry.fileChange, isNull);
    expect(entry.archivedFileChange?.state, AgentFileChangeState.rolledBack);
  });

  test('系统文件普通读取失败时，先批准提权预览，再批准变更', () async {
    const path = '/etc/nginx/protected.conf';
    var count = 0;
    final connect = FakeAiConnect(
      (_) => ++count == 1
          ? openAiReply(
              '',
              calls: [
                tool('edit_remote_file', {
                  'path': path,
                  'purpose': 'Tune workers',
                  'content': 'workers=4\n',
                }),
              ],
            )
          : openAiReply('Done'),
    );
    final app = await setup(connect);
    final ssh = AgentSshFixture()
      ..unprivilegedReadError = RemoteFileError.failed
      ..files[path] = 'workers=2\n';
    final session = terminal('one', [], engine: ssh);
    app.sessions.sessions.add(session);
    final run = app.agent.send('Tune config', referencedSessions: [session]);
    final read = await pendingCommand(app.agent);
    expect(read.isStructuredRead, isTrue);
    expect(ssh.reads, [(path, false)]);
    expect(app.agent.approveCommand(read), isTrue);
    final change = await pendingFile(app.agent);
    expect(ssh.reads, [(path, false), (path, true)]);
    expect(ssh.writes, isEmpty);
    app.agent.rejectFileChange(change);
    await run;
    expect(ssh.files[path], 'workers=2\n');
  });

  test('进程和端口、Docker、SFTP 及文件读取对所选主机有界返回', () async {
    var count = 0;
    final connect = FakeAiConnect(
      (_) => ++count == 1
          ? openAiReply(
              '',
              calls: [
                tool('get_processes', {'sort': 'memory', 'limit': 1}, id: 'p'),
                tool('get_network_ports', {}, id: 'n'),
                tool('get_docker_resources', {
                  'resource_id': 'nginx-id',
                }, id: 'd'),
                tool('list_remote_dir', {'path': '/etc/nginx'}, id: 'f'),
                tool('read_remote_file', {
                  'path': '/etc/nginx/nginx.conf',
                  'start_line': 2,
                  'max_lines': 1,
                }, id: 'r'),
              ],
            )
          : openAiReply('Done'),
    );
    final app = await setup(connect);
    final ssh = AgentSshFixture()
      ..files['/etc/nginx/nginx.conf'] = 'one\ntwo\nthree\n';
    final session = terminal('one', [], engine: ssh);
    app.sessions.sessions.add(session);
    await app.agent.send('Read overview', referencedSessions: [session]);
    final tools = <String, Map<String, Object?>>{
      for (final item
          in (connect.requests.last.body['messages'] as List<Object?>)
              .cast<Map<String, Object?>>())
        if (item['role'] == 'tool')
          item['tool_call_id'] as String:
              jsonDecode(item['content'] as String) as Map<String, Object?>,
    };
    Map<String, Object?> result(String id) =>
        tools[id]!['result']! as Map<String, Object?>;
    final processes = (result('p')['processes']! as List<Object?>)
        .cast<Map<String, Object?>>();
    final entries = (result('f')['entries']! as List<Object?>)
        .cast<Map<String, Object?>>();
    expect(processes.single['name'], 'mysqld');
    expect(result('n')['limited'], isTrue);
    expect(
      (result('d')['fields']! as Map<String, Object?>)['health'],
      'healthy',
    );
    expect(entries.single['name'], 'nginx.conf');
    expect(tools['r']?['content'], '2: two\n');
    expect(tools['r']?['nextStartLine'], 3);
  });

  test('新建保留旧聊天，恢复后继续完整工具上下文，沿用审核模式并清除目标', () async {
    var count = 0;
    final connect = FakeAiConnect(
      (_) => ++count == 1
          ? openAiReply(
              'Checking',
              calls: [
                tool('read_skill', {'id': 'ssh'}),
              ],
            )
          : openAiReply('Done'),
    );
    final app = await setup(connect);
    final session = terminal('first', []);
    app.sessions.sessions.add(session);
    app.agent.setReferencedSessions([session]);
    app.agent.selectAccessMode(AgentAccessMode.fullAccess);
    await app.agent.send('First chat');
    final first = app.agent.currentConversationId.value!;
    app.agent.clear();
    expect(app.agent.entries, isEmpty);
    expect(app.agent.conversations.single.id, first);
    await app.agent.send('Second chat');
    final second = app.agent.currentConversationId.value!;
    expect(second, isNot(first));
    expect(await app.agent.openConversation(first), isTrue);
    expect(app.agent.selectedSessions, isEmpty);
    expect(app.agent.accessMode.value, AgentAccessMode.fullAccess);
    expect(app.agent.entries.first.text, 'First chat');
    await app.agent.send('Continue first');
    final messages = connect.requests.last.body['messages'] as List<dynamic>;
    expect(messages.map((dynamic value) => (value as Map)['role']), [
      'system',
      'user',
      'assistant',
      'tool',
      'assistant',
      'user',
    ]);
    expect(jsonEncode(messages), isNot(contains('Second chat')));
    app.agent.clear();
    await app.agent.historySaved;
    final restarted = await setup(
      FakeAiConnect((_) => openAiReply('Restarted')),
      history: app.history,
    );
    await restarted.agent.loadConversations();
    expect(restarted.agent.conversations, hasLength(2));
    expect(await restarted.agent.openConversation(first), isTrue);
    expect(restarted.agent.entries.last.text, 'Done');
    expect(await restarted.agent.deleteConversation(second), isTrue);
    expect(await restarted.agent.deleteConversation(first), isTrue);
    expect(restarted.agent.entries, isEmpty);
    expect(restarted.agent.currentConversationId.value, isNull);
    expect(app.history.items, isEmpty);
  });

  for (final format in AiApiFormat.values) {
    test('AI 模式使用首轮的 ${format.name} 配置单独命名一次，续聊与重启不再命名', () async {
      final traces = <AgentCallTrace>[];
      final connect = FakeAiConnect((request) {
        final text = request.body.containsKey('tools')
            ? 'private answer'
            : '标题：“云主机进程排查”';
        return switch (format) {
          AiApiFormat.openai => openAiReply(text),
          AiApiFormat.openaiResponses => responsesReply([responsesText(text)]),
          AiApiFormat.anthropic => anthropicReply([
            {'type': 'text', 'text': text},
          ]),
          AiApiFormat.gemini => geminiReply(text),
        };
      });
      final app = await setup(
        connect,
        format: format,
        autoTitle: true,
        onTrace: traces.add,
      );
      await app.agent.send('能帮我看看这台云主机跑了哪些进程吗？');
      await Future<void>.delayed(Duration.zero);
      await app.agent.historySaved;
      final posts = connect.requests.where(
        (request) => request.method == 'POST',
      );
      expect(posts, hasLength(2));
      final naming = posts.last;
      expect(naming.url, posts.first.url);
      expect(naming.headers, posts.first.headers);
      expect(naming.body.containsKey('tools'), isFalse);
      expect(naming.body['stream'], isNot(true));
      expect(jsonEncode(naming.body), contains('能帮我看看这台云主机'));
      expect(jsonEncode(naming.body), isNot(contains('private answer')));
      expect(traces.map((trace) => trace.kind), ['chat', 'conversationTitle']);
      final saved = app.history.items.values.single;
      expect(saved.title, '云主机进程排查');
      expect(saved.messages, hasLength(2));
      expect(saved.turns, hasLength(2));
      expect(app.agent.conversations.single.title, saved.title);
      await app.agent.send('帮我看看磁盘');
      expect(posts, hasLength(3));
      expect(jsonEncode(posts.last.body), isNot(contains('云主机进程排查')));
      await app.agent.historySaved;
      final afterRestart = await setup(
        connect,
        format: format,
        autoTitle: true,
        history: app.history,
      );
      expect(
        await afterRestart.agent.restoreLastConversation(
          null,
          canApply: () => true,
        ),
        isTrue,
      );
      expect(afterRestart.agent.currentConversationId.value, saved.id);
      expect(posts, hasLength(3));
      await afterRestart.agent.send('再看看数据库');
      await afterRestart.agent.historySaved;
      expect(posts, hasLength(4));
      expect(app.history.items.values.single.title, saved.title);
    });
  }

  test('后台命名不会阻塞续聊，手动改名始终优先且保留最新快照', () async {
    final title = Completer<Response<dynamic>>();
    final reply = Completer<Response<dynamic>>();
    final second = Completer<void>();
    final traces = <AgentCallTrace>[];
    final connect = FakeAiConnect((request) {
      if (!request.body.containsKey('tools')) return title.future;
      if (jsonEncode(request.body).contains('second')) {
        second.complete();
        return reply.future;
      }
      return openAiReply('first reply');
    });
    final app = await setup(connect, autoTitle: true, onTrace: traces.add);
    await app.agent.send('first');
    expect(app.agent.busy.value, isFalse);
    final id = app.agent.currentConversationId.value!;
    final next = app.agent.send('second');
    await second.future;
    expect(await app.agent.renameConversation(id, '  手动标题  '), isTrue);
    title.complete(openAiReply('过期标题'));
    await Future<void>.delayed(Duration.zero);
    expect(app.agent.busy.value, isTrue);
    expect(app.agent.conversations.single.title, '手动标题');
    reply.complete(openAiReply('second reply'));
    await next;
    await app.agent.historySaved;
    expect(traces.map((trace) => trace.kind), [
      'chat',
      'conversationTitle',
      'chat',
    ]);
    expect(app.history.items[id]!.title, '手动标题');
    expect(app.history.items[id]!.messages.last.text, 'second reply');
    expect(app.history.items[id]!.turns, hasLength(4));
  });

  test('首问请求失败后，首次成功的答复仍按最初的问题生成一次标题', () async {
    var count = 0;
    final connect = FakeAiConnect(
      (request) => switch (++count) {
        1 => const Response<dynamic>(statusCode: 503),
        2 => openAiReply('回复'),
        _ => openAiReply('云服务器排查'),
      },
    );
    final app = await setup(connect, autoTitle: true);
    await app.agent.send('首问云服务器排查');
    expect(connect.requests, hasLength(1));
    expect(app.agent.error.value, isNotNull);
    await app.agent.send('请再试一次');
    await Future<void>.delayed(Duration.zero);
    await app.agent.historySaved;
    final body = jsonEncode(connect.requests.last.body);
    expect(body, contains('首问云服务器排查'));
    expect(body, isNot(contains('请再试一次')));
    expect(connect.requests, hasLength(3));
    expect(app.history.items.values.single.title, '云服务器排查');
  });

  test('改名读取期间完成的消息和标题一起保存，存储出错可以重试', () async {
    final history = _ControlledHistory();
    final app = await setup(
      FakeAiConnect((_) => openAiReply('回复')),
      history: history,
    );
    await app.agent.send('首问');
    await app.agent.historySaved;
    final saved = history.items.values.single;
    final read = Completer<AgentConversation?>();
    history.pendingBodies[saved.id] = read.future;
    final rename = app.agent.renameConversation(saved.id, '重命名');
    await Future<void>.delayed(Duration.zero);
    expect(history.bodyReads, [saved.id]);
    await app.agent.send('追问');
    history.failSave = true;
    read.complete(saved);
    expect(await rename, isFalse);
    await app.agent.historySaved;
    expect(app.agent.historyError.value, isNotNull);
    expect(app.agent.conversations.single.title, '重命名');
    history.failSave = false;
    await app.agent.retryHistory();
    final latest = history.items.values.single;
    expect(latest.title, '重命名');
    expect(latest.messages.map((entry) => entry.text), [
      '首问',
      '回复',
      '追问',
      '回复',
    ]);
    expect(latest.turns, hasLength(4));
    expect(app.agent.historyError.value, isNull);
  });

  test('在首轮回复前手动确认标题取消自动命名，空白或过长的标题无效', () async {
    final response = Completer<Response<dynamic>>();
    final connect = FakeAiConnect((_) => response.future);
    final app = await setup(connect, autoTitle: true);
    final sending = app.agent.send('最初的问题');
    final id = app.agent.currentConversationId.value!;
    expect(await app.agent.renameConversation(id, '   '), isFalse);
    expect(await app.agent.renameConversation(id, '🍀' * 61), isFalse);
    expect(await app.agent.renameConversation(id, '最初的问题'), isTrue);
    response.complete(openAiReply('回答'));
    await sending;
    await app.agent.historySaved;
    expect(connect.requests, hasLength(1));
    expect(app.history.items[id]!.title, '最初的问题');
  });

  test('切换后只刷新原对话标题，保持时间和排序，删除后迟到的命名不会复活记录', () async {
    final pending = <Completer<Response<dynamic>>>[];
    final connect = FakeAiConnect((request) {
      if (request.body.containsKey('tools')) return openAiReply('回答');
      final response = Completer<Response<dynamic>>();
      pending.add(response);
      return response.future;
    });
    final app = await setup(connect, autoTitle: true);
    await app.agent.send('问题一');
    await app.agent.historySaved;
    final first = app.history.items.values.single;
    app.agent.clear();
    await app.agent.send('问题二');
    final second = app.agent.currentConversationId.value!;
    pending.first.complete(openAiReply('标题一'));
    await Future<void>.delayed(Duration.zero);
    await app.agent.historySaved;
    expect(app.agent.currentConversationId.value, second);
    expect(app.agent.conversations.map((item) => item.title), ['问题二', '标题一']);
    expect(app.history.items[first.id]!.updatedAt, first.updatedAt);
    expect(await app.agent.deleteConversation(second), isTrue);
    pending.last.complete(openAiReply('标题二'));
    await Future<void>.delayed(Duration.zero);
    await app.agent.historySaved;
    expect(app.history.items.keys, [first.id]);
    expect(
      await app.agent.restoreLastConversation(second, canApply: () => true),
      isTrue,
    );
    expect(app.agent.currentConversationId.value, first.id);
  });

  test('命名失败、截断、返回工具或异常文本时保留首问摘要，不影响回答也不重试', () async {
    for (final response in [
      const Response<dynamic>(statusCode: 503),
      openAiReply('  '),
      openAiReply('标题\n解释'),
      openAiReply('private-test-key'),
      openAiReply('太长' * 50),
      openAiReply('工具', calls: [tool('get_workspace_context', {})]),
      const Response<dynamic>(
        statusCode: 200,
        body: {
          'choices': [
            {
              'finish_reason': 'length',
              'message': {'content': '未完成'},
            },
          ],
        },
      ),
    ]) {
      final connect = FakeAiConnect(
        (request) =>
            request.body.containsKey('tools') ? openAiReply('主回答') : response,
      );
      final app = await setup(connect, autoTitle: true);
      await app.agent.send('第一条\n消息');
      await app.agent.send('后续问题');
      await Future<void>.delayed(Duration.zero);
      await app.agent.historySaved;
      expect(app.agent.error.value, isNull);
      expect(app.agent.entries.last.text, '主回答');
      expect(app.history.items.values.single.title, '第一条 消息');
      expect(connect.requests, hasLength(3));
    }
  });

  test('迟到的启动恢复不会覆盖新建对话、草稿或另一条手动选择', () async {
    final history = _ControlledHistory();
    final connect = FakeAiConnect((_) => openAiReply('ok'));
    final app = await setup(connect, history: history);
    await app.agent.send('first');
    app.agent.clear();
    await app.agent.send('second');
    app.agent.clear();
    await app.agent.historySaved;
    final first = history.items.values.first;
    final second = history.items.values.last;
    final index = Completer<List<AgentConversationSummary>>();
    history.pendingRead = index.future;
    final restarted = await setup(connect, autoTitle: true, history: history);
    final agent = restarted.agent;
    final loading = agent.restoreLastConversation(
      first.id,
      canApply: () => true,
    );
    agent.clear();
    index.complete([first.summary, second.summary]);
    expect(await loading, isFalse);
    expect(agent.currentConversationId.value, isNull);
    for (final manual in [false, true]) {
      final body = Completer<AgentConversation?>();
      history.pendingBodies[first.id] = body.future;
      var blank = true;
      final restoring = agent.restoreLastConversation(
        first.id,
        canApply: () => blank,
      );
      await Future<void>.delayed(Duration.zero);
      expect(history.bodyReads.last, first.id);
      if (manual) {
        expect(await agent.openConversation(second.id), isTrue);
      } else {
        blank = false;
      }
      body.complete(first);
      expect(await restoring, isFalse);
      expect(agent.currentConversationId.value, manual ? second.id : null);
    }
    expect(connect.requests, hasLength(2));
  });

  test('失败请求保存在历史中，写入失败重试后可以恢复', () async {
    final app = await setup(
      FakeAiConnect(
        (_) =>
            const Response<dynamic>(statusCode: 401, body: 'private-test-key'),
      ),
    );
    app.history.failSave = true;
    await app.agent.send('Failed request');
    await app.agent.historySaved;
    expect(app.agent.entries.single.text, 'Failed request');
    expect(app.agent.historyError.value, isNotNull);
    app.agent.clear();
    final id = app.agent.conversations.single.id;
    expect(await app.agent.openConversation(id), isTrue);
    expect(app.agent.error.value, 'AI API 认证失败，请检查 API Key');
    app.history.failSave = false;
    await app.agent.retryHistory();
    expect(app.agent.historyError.value, isNull);
    final saved = app.history.items.values.single;
    expect(saved.messages.single.text, 'Failed request');
    expect(saved.turns, isEmpty);
    expect(jsonEncode(saved.toJson()), isNot(contains('private-test-key')));
  });

  test('删除正在请求的聊天后迟到回复不复活记录或污染新对话', () async {
    final late = Completer<Response<dynamic>>();
    final started = Completer<void>();
    var count = 0;
    final app = await setup(
      FakeAiConnect((_) {
        if (++count == 1) {
          started.complete();
          return late.future;
        }
        return openAiReply('New response');
      }),
    );
    final firstRequest = app.agent.send('Old request');
    await started.future;
    final old = app.agent.currentConversationId.value!;
    expect(await app.agent.deleteConversation(old), isTrue);
    await app.agent.send('New request');
    late.complete(openAiReply('Late response'));
    await firstRequest;
    await app.agent.historySaved;
    expect(app.agent.entries.map((entry) => entry.text), [
      'New request',
      'New response',
    ]);
    expect(app.history.items.containsKey(old), isFalse);
    expect(app.agent.conversations, hasLength(1));
  });

  test('恢复待审批历史命令仅展示归档卡片，不恢复可执行句柄', () async {
    final connect = FakeAiConnect(
      (_) => openAiReply(
        '',
        calls: [
          tool('propose_ssh_command', {
            'command': 'pwd',
            'purpose': 'Read path',
          }),
        ],
      ),
    );
    final app = await setup(connect);
    final written = <String>[];
    final session = terminal('ssh', written);
    app.sessions.sessions.add(session);
    app.agent.setReferencedSessions([session]);
    final sending = app.agent.send('Read path');
    final pending = await pendingCommand(app.agent);
    final id = app.agent.currentConversationId.value!;
    app.agent.clear();
    await sending;
    expect(pending.state.value, AgentCommandState.rejected);
    expect(await app.agent.openConversation(id), isTrue);
    final entry = app.agent.entries.firstWhere(
      (entry) => entry.archivedCommand != null,
    );
    expect(entry.command, isNull);
    expect(entry.archivedCommand!.state, AgentCommandState.rejected);
    expect(app.agent.selectedSessions, isEmpty);
    expect(written, isEmpty);
    expect(app.agent.approveCommand(pending), isFalse);
  });

  test('删除成功后忽略历史读取的旧快照，不把已删除记录重新带回列表', () async {
    final history = _ControlledHistory();
    final app = await setup(
      FakeAiConnect((_) => openAiReply('Saved')),
      history: history,
    );
    await app.agent.send('Delete while reading');
    await app.agent.historySaved;
    final id = app.agent.currentConversationId.value!;
    final old = await history.readSummaries();
    app.agent.clear();
    final read = Completer<List<AgentConversationSummary>>();
    history.pendingRead = read.future;
    final loading = app.agent.loadConversations(retry: true);
    expect(await app.agent.deleteConversation(id), isTrue);
    read.complete(old);
    await loading;
    expect(app.agent.conversations, isEmpty);
    expect(await app.agent.openConversation(id), isFalse);
    expect(history.items, isEmpty);
  });

  test('历史列表只取摘要，迟到的正文不会覆盖切换后的对话', () async {
    final history = _ControlledHistory();
    final app = await setup(
      FakeAiConnect((_) => openAiReply('Saved')),
      history: history,
    );
    await app.agent.send('First chat');
    app.agent.clear();
    await app.agent.send('Second chat');
    app.agent.clear();
    await app.agent.historySaved;
    final first = history.items.values.first;
    final second = history.items.values.last;
    final restarted = await setup(
      FakeAiConnect((_) => openAiReply('Unused')),
      history: history,
    );
    await restarted.agent.loadConversations();
    final summaries = restarted.agent.conversations;
    expect(
      summaries.map((item) => item.title),
      unorderedEquals(['Second chat', 'First chat']),
    );
    expect(
      summaries.first.updatedAt.isBefore(summaries.last.updatedAt),
      isFalse,
    );
    expect(history.bodyReads, isEmpty);

    final slow = Completer<AgentConversation?>();
    history.pendingBodies[first.id] = slow.future;
    final opening = restarted.agent.openConversation(first.id);
    expect(await restarted.agent.openConversation(second.id), isTrue);
    slow.complete(first);
    expect(await opening, isFalse);
    expect(history.bodyReads, [first.id, second.id]);
    expect(restarted.agent.entries.first.text, 'Second chat');

    final closed = Completer<AgentConversation?>();
    history.pendingBodies[first.id] = closed.future;
    var dialogCurrent = true;
    final closing = restarted.agent.openConversation(
      first.id,
      canApply: () => dialogCurrent,
    );
    dialogCurrent = false;
    closed.complete(first);
    expect(await closing, isFalse);
    expect(restarted.agent.entries.first.text, 'Second chat');

    final removed = Completer<AgentConversation?>();
    history.pendingBodies[first.id] = removed.future;
    final deleting = restarted.agent.openConversation(first.id);
    expect(await restarted.agent.deleteConversation(first.id), isTrue);
    removed.complete(first);
    expect(await deleting, isFalse);
    expect(restarted.agent.conversations.single.id, second.id);
    expect(restarted.agent.entries.first.text, 'Second chat');
  });

  test('退出等待保存队列，保存失败保留数据并返回失败，删除失败可重试', () async {
    final history = _ControlledHistory();
    final saving = Completer<void>();
    history.pendingSave = saving.future;
    final app = await setup(
      FakeAiConnect((_) => openAiReply('Saved')),
      history: history,
    );
    await app.agent.send('Wait for persistence');
    var finished = false;
    final exit = app.agent.prepareForExit().then((result) {
      finished = true;
      return result;
    });
    await Future<void>.delayed(Duration.zero);
    expect(finished, isFalse);
    saving.complete();
    expect(await exit, isTrue);
    final id = app.agent.currentConversationId.value!;
    history.failDelete = true;
    expect(await app.agent.deleteConversation(id), isFalse);
    expect(app.agent.conversations, hasLength(1));
    expect(await app.agent.prepareForExit(), isFalse);
    history.failDelete = false;
    await app.agent.retryHistory();
    expect(app.agent.conversations, isEmpty);
    expect(app.agent.historyError.value, isNull);
    expect(await app.agent.prepareForExit(), isTrue);
    history.failSave = true;
    await app.agent.send('Unsaved request');
    expect(await app.agent.prepareForExit(), isFalse);
    expect(app.agent.entries.first.text, 'Unsaved request');
    history.failSave = false;
    expect(await app.agent.prepareForExit(), isTrue);
    expect(history.items.values.single.messages.first.text, 'Unsaved request');
  });

  test('写入排队期间的多次快照合并为最新一份落库', () async {
    final history = _CountingHistory();
    final saving = Completer<void>();
    history.pendingSave = saving.future;
    final app = await setup(
      FakeAiConnect((_) => openAiReply('Coalesced')),
      history: history,
    );
    var snapshots = 0;
    final sub = app.agent.conversations.listen((_) => snapshots++);
    addTearDown(sub.cancel);
    await app.agent.send('Queue several snapshots');
    saving.complete();
    await app.agent.historySaved;
    // 首个任务在门闩前已取走当时的快照，之后排队的快照只写最新一份。
    expect(snapshots, greaterThanOrEqualTo(3));
    expect(history.saves, 2);
    expect(
      history.items.values.single.messages.map((m) => m.text),
      contains('Coalesced'),
    );
  });

  test('保存失败重试与删除并发时，不把删除中的旧快照重新排入保存', () async {
    final history = _ControlledHistory()..failSave = true;
    final app = await setup(
      FakeAiConnect((_) => openAiReply('Saved')),
      history: history,
    );
    await app.agent.send('Delete unsaved request');
    await app.agent.historySaved;
    final id = app.agent.currentConversationId.value!;
    final gate = Completer<void>();
    history.pendingDelete = gate.future;
    history.failSave = false;
    final deleting = app.agent.deleteConversation(id);
    final retrying = app.agent.retryHistory();
    gate.complete();
    expect(await deleting, isTrue);
    await retrying;
    await app.agent.historySaved;
    expect(history.items, isEmpty);
    expect(app.agent.conversations, isEmpty);
  });

  test('思考与审核偏好在新建、恢复、重建控制器后沿用，未恢复会话句柄', () async {
    final preferences = InMemoryAiSettingsRepository();
    final app = await setup(
      FakeAiConnect((_) => openAiReply('Saved')),
      preferences: preferences,
    );
    app.agent.onInit();
    app.agent.selectReasoningEffort(AiReasoningEffort.high);
    app.agent.selectAccessMode(AgentAccessMode.fullAccess);
    await Future.wait([
      app.agent.modesSaved,
      app.settings.setPanel(width: 450),
    ]);
    expect(preferences.value.reasoningEffort, AiReasoningEffort.high);
    expect(preferences.value.accessMode, AgentAccessMode.fullAccess);
    expect(preferences.value.panelWidth, 450);
    await app.agent.send('Remember my modes');
    final id = app.agent.currentConversationId.value!;
    app.agent.clear();
    expect(app.agent.reasoningEffort.value, AiReasoningEffort.high);
    expect(app.agent.accessMode.value, AgentAccessMode.fullAccess);
    expect(await app.agent.openConversation(id), isTrue);
    expect(app.agent.selectedSessions, isEmpty);
    await app.agent.historySaved;
    final restoredSettings = AiSettingsController(
      repository: preferences,
      secretStore: InMemorySecretStore(),
    );
    await restoredSettings.ready;
    final restoredConnect = FakeAiConnect((_) => openAiReply('Unused'));
    final restoredSessions = SessionController(engine: _Engine());
    final restored = AgentController(
      connect: restoredConnect,
      settings: restoredSettings,
      secretStore: InMemorySecretStore(),
      sessions: restoredSessions,
      conversations: app.history,
    );
    restored.onInit();
    await restored.loadConversations();
    await Future<void>.delayed(Duration.zero);
    expect(restored.reasoningEffort.value, AiReasoningEffort.high);
    expect(restored.accessMode.value, AgentAccessMode.fullAccess);
    expect(await restored.openConversation(id), isTrue);
    expect(restored.selectedSessions, isEmpty);
    restored.clear();
    expect(restored.accessMode.value, AgentAccessMode.fullAccess);
    restored.onClose();
    restoredSettings.onClose();
    restoredSessions.onClose();
    restoredConnect.dispose();
  });

  test('模式保存失败保留本次明确选择，重试和退出前完成持久化', () async {
    final preferences = InMemoryAiSettingsRepository();
    final app = await setup(
      FakeAiConnect((_) => openAiReply('OK')),
      preferences: preferences,
    );
    app.agent.onInit();
    app.agent.selectAccessMode(AgentAccessMode.fullAccess);
    await app.agent.modesSaved;
    preferences.failSave = true;
    app.agent.selectAccessMode(AgentAccessMode.requestApproval);
    await app.agent.modesSaved;
    expect(app.agent.modesError.value, isNotNull);
    app.agent.clear();
    expect(app.agent.accessMode.value, AgentAccessMode.requestApproval);
    expect(preferences.value.accessMode, AgentAccessMode.fullAccess);
    expect(await app.agent.prepareForExit(), isFalse);
    preferences.failSave = false;
    expect(await app.agent.prepareForExit(), isTrue);
    expect(app.agent.modesError.value, isNull);
    expect(preferences.value.accessMode, AgentAccessMode.requestApproval);
  });

  test('敏感赋值脱敏覆盖带前缀与横线格式，且超长点分输出不发生正则回溯卡顿', () async {
    final connect = FakeAiConnect(
      (request) =>
          request.body['messages'] is List &&
              (request.body['messages'] as List).length == 2
          ? openAiReply(
              '',
              calls: [
                tool('exec_ssh_command', {
                  'command': 'df -h',
                  'purpose': 'Inspect config',
                  'session_id': 'one',
                }),
              ],
            )
          : openAiReply('Done'),
    );
    final app = await setup(connect);
    await app.settings.setUseSshTerminal(false);
    final longDotted = List.filled(4000, 'segment').join('.');
    final ssh = AgentSshFixture()
      ..onExec = (exec) {
        exec.emit(
          SshExecEvent(
            SshExecEventKind.stdout,
            data:
                '$longDotted\n'
                'spring.datasource.password=db-secret-1\n'
                '--password=cli-secret-2\n'
                'my-api-key: key-secret-3\n'
                'postgres+psycopg2://admin:url-secret-4@db.internal:5432/app\n'
                'sudo: a password is required\n',
          ),
        );
        exec.finish(code: 0);
      };
    final one = terminal('one', <String>[], engine: ssh);
    app.sessions.sessions.add(one);
    app.sessions.activeSessionId.value = 'one';
    app.agent.selectAccessMode(AgentAccessMode.approveWrites);

    final watch = Stopwatch()..start();
    await app.agent.send('Inspect config', referencedSessions: [one]);
    watch.stop();

    expect(watch.elapsedMilliseconds, lessThan(2000));
    final serialized = jsonEncode(connect.requests.last.body);
    expect(serialized, isNot(contains('db-secret-1')));
    expect(serialized, isNot(contains('cli-secret-2')));
    expect(serialized, isNot(contains('key-secret-3')));
    expect(serialized, isNot(contains('url-secret-4')));
    expect(serialized, contains('spring.datasource.password=[redacted]'));
    expect(serialized, contains('--password=[redacted]'));
    expect(serialized, contains('my-api-key: [redacted]'));
    expect(
      serialized,
      contains('postgres+psycopg2://admin:[redacted]@db.internal:5432/app'),
    );
    expect(serialized, contains('sudo: a password is required'));
  });
}
