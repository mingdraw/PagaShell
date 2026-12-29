import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/ai/agent_controller.dart';
import 'package:pagashell/application/ai/ai_settings_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/network/app_connect.dart';
import 'package:pagashell/application/projects/code_projects_controller.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/domain/ai/agent_conversation.dart';
import 'package:pagashell/domain/ai/ai_model.dart';
import 'package:pagashell/domain/entities/app_theme_mode.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/workspace_preferences.dart';
import 'package:pagashell/domain/projects/code_project.dart';
import 'package:pagashell/domain/repositories/known_host_repository.dart';
import 'package:pagashell/domain/ssh/agent_ops.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/presentation/ai/agent_action_cards.dart';
import 'package:pagashell/presentation/ai/agent_input_controller.dart';
import 'package:pagashell/presentation/ai/agent_message_body.dart';
import 'package:pagashell/presentation/ai/agent_panel.dart';
import 'package:pagashell/presentation/ai/agent_session_input.dart';
import 'package:pagashell/presentation/ai/agent_workspace.dart';
import 'package:pagashell/presentation/components/app_text_form_field.dart';
import 'package:pagashell/presentation/shell/widgets/window_controls.dart';
import 'package:pagashell/presentation/shell/widgets/workspace.dart';
import 'package:pagashell/presentation/terminal/terminal_side_panel.dart';
import 'package:pagashell/presentation/theme/app_theme.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'support/agent_ssh_fixture.dart';
import 'support/fake_ai_connect.dart';
import 'support/fake_rdp_engine.dart';
import 'support/fixture_terminal.dart';
import 'support/in_memory_agent_conversation_repository.dart';
import 'support/in_memory_binding.dart';
import 'support/settings_page_driver.dart';
import 'support/shadcn_test_app.dart';
import 'support/widget_capture.dart';

class _DelayedAgentHistory extends InMemoryAgentConversationRepository {
  final reads = <String, Completer<AgentConversation?>>{};

  @override
  Future<AgentConversation?> read(String id) =>
      (reads[id] = Completer<AgentConversation?>()).future;
}

class _NoRdpTrust extends Fake implements KnownHostRepository {
  @override
  Future<SshHostKey?> find(
    String hostname,
    int port, {
    ServerIdentityProtocol protocol = ServerIdentityProtocol.ssh,
  }) async => null;
}

class _Binding extends InMemoryBinding {
  _Binding(
    this.connect, {
    SshEngine? sshEngine,
    super.rdpEngine,
    super.knownHosts,
    super.createAgentTurnTimer,
    super.agentHistory,
  }) : super(sshEngine: sshEngine ?? const _StubEngine());
  final GetConnect connect;
  @override
  void dependencies() {
    super.dependencies();
    Get.replace<GetConnect>(connect, tag: 'ai');
  }
}

class _FakeStopwatch implements Stopwatch {
  _FakeStopwatch(this._now);

  final DateTime Function() _now;
  DateTime? _startedAt;
  Duration _accumulated = Duration.zero;

  void advance(Duration delta) {
    _accumulated += delta;
  }

  @override
  int get frequency => 1000000;

  @override
  bool get isRunning => _startedAt != null;

  @override
  Duration get elapsed =>
      _accumulated +
      (_startedAt == null ? Duration.zero : _now().difference(_startedAt!));

  @override
  int get elapsedMicroseconds => elapsed.inMicroseconds;

  @override
  int get elapsedMilliseconds => elapsed.inMilliseconds;

  @override
  int get elapsedTicks => elapsed.inMicroseconds;

  @override
  void start() {
    _startedAt ??= _now();
  }

  @override
  void stop() {
    if (_startedAt case final started?) {
      _accumulated += _now().difference(started);
      _startedAt = null;
    }
  }

  @override
  void reset() {
    _accumulated = Duration.zero;
    if (_startedAt != null) _startedAt = _now();
  }
}

class _StubEngine implements SshEngine {
  const _StubEngine();
  @override
  Future<SshEngineSession> connect(
    Host host,
    SshCredentials credentials, {
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
  }) => Future.error(const SshEngineException('stub engine'));
}

class _DragSshSession extends Fake
    implements SshEngineSession, TerminalScreenSource {
  final _frames = StreamController<TerminalFrame>.broadcast();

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
  Future<void> close() async {
    await _frames.close();
  }
}

class _DragSshEngine implements SshEngine {
  final delays = <String, Completer<void>>{};

  @override
  Future<SshEngineSession> connect(
    Host host,
    SshCredentials credentials, {
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
  }) async {
    if (delays[host.id] case final delay?) await delay.future;
    return _DragSshSession();
  }
}

class _SshSession extends Fake implements SshEngineSession {
  @override
  Future<void> close() async {}
}

class _StreamAiConnect extends AppConnect {
  final streamClient = _StreamAiHttp();

  @override
  GetHttpClient get httpClient => streamClient;
}

class _StreamAiHttp extends Fake implements GetHttpClient {
  final responses = <StreamController<List<int>>>[];

  @override
  Future<Response<T>> post<T>(
    String? url, {
    dynamic body,
    String? contentType,
    Map<String, String>? headers,
    Map<String, dynamic>? query,
    Decoder<T>? decoder,
    ResponseInterceptor<T>? responseInterceptor,
    Progress? uploadProgress,
  }) async {
    final response = StreamController<List<int>>();
    responses.add(response);
    return Response<T>(
      statusCode: 200,
      headers: const {'content-type': 'text/event-stream'},
      bodyBytes: response.stream,
    );
  }

  @override
  void close() {
    for (final response in responses) {
      unawaited(response.close());
    }
  }
}

void _streamText(StreamController<List<int>> response, String text) {
  final delta = jsonEncode({
    'choices': [
      {
        'delta': {'content': text},
      },
    ],
  });
  response.add(utf8.encode('data: $delta\n\n'));
}

void main() {
  setUpAll(() async {
    // 尺寸与溢出断言始终使用应用字体，不依赖是否导出截图。
    for (final entry in {
      'packages/shadcn_flutter/GeistSans':
          'packages/shadcn_flutter/lib/fonts/Geist-Regular.otf',
      'Segoe UI': 'packages/shadcn_flutter/lib/fonts/Geist-Regular.otf',
      geistMono.$1: geistMono.$2,
      'packages/shadcn_flutter/LucideIcons':
          'packages/shadcn_flutter/lib/icons/LucideIcons.ttf',
      'Cascadia Mono': 'assets/fonts/CascadiaMono-Regular.ttf',
    }.entries) {
      await (FontLoader(
        entry.key,
      )..addFont(rootBundle.load(entry.value))).load();
    }
    final cjk = File('/System/Library/Fonts/STHeiti Light.ttc');
    if (cjk.existsSync()) {
      final bytes = await cjk.readAsBytes();
      for (final family in ['PingFang SC', 'Microsoft YaHei UI']) {
        await (FontLoader(
          family,
        )..addFont(Future.value(ByteData.sublistView(bytes)))).load();
      }
    }
  });
  tearDown(() async {
    Get.reset();
    Get.locale = null;
    Get.fallbackLocale = null;
    Get.clearTranslations();
  });

  Future<GlobalKey> pump(
    WidgetTester tester, {
    Size size = const Size(1280, 800),
    InMemoryAgentConversationRepository? history,
    GetConnect? connect,
    SshEngine? sshEngine,
    FakeRdpEngine? rdpEngine,
    Stopwatch Function()? createTurnTimer,
    TargetPlatform platform = TargetPlatform.macOS,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final key = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: key,
        child: PagaShellApp(
          binding: _Binding(
            connect ?? FakeAiConnect((_) => openAiReply('Hello')),
            agentHistory: history,
            sshEngine: sshEngine,
            rdpEngine: rdpEngine,
            knownHosts: rdpEngine == null ? null : _NoRdpTrust(),
            createAgentTurnTimer: createTurnTimer,
          ),
          platform: platform,
        ),
      ),
    );
    await tester.pumpAndSettle();
    return key;
  }

  Finder agentSettingsButton() => find.descendant(
    of: find.byKey(const ValueKey('agent-panel')),
    matching: findAppIconButton('AI 设置'),
  );

  Finder messageText(String text) => find.descendant(
    of: find.byKey(const ValueKey('agent-messages')),
    matching: find.text(text),
  );

  Future<void> openModelEditor(WidgetTester tester) async {
    await tester.tap(findAppIconButton('设置'));
    await tester.pumpAndSettle();
    await tapSettingsNav(tester, SettingsTab.ai);
    await tester.ensureVisible(find.text('AI 模型配置'));
    await tester.pumpAndSettle();
  }

  Future<void> pumpModelOptions(WidgetTester tester) async {
    // shadcn 锚定弹层打开时持续追踪位置，不会进入 pumpAndSettle 的静止状态。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 300));
  }

  Future<void> configure(WidgetTester tester) async {
    await openModelEditor(tester);
    await tester.enterText(
      find.byKey(const ValueKey('ai-model-url')),
      'https://api.test/v1',
    );
    await tester.enterText(
      find.byKey(const ValueKey('ai-model-id')),
      'test-model',
    );
    await tester.enterText(
      find.byKey(const ValueKey('ai-model-key')),
      'test-key',
    );
    final save = find.byKey(const ValueKey('ai-model-save'));
    await tester.ensureVisible(save);
    await tester.pumpAndSettle();
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(Get.find<AiSettingsController>().state.value.models, hasLength(1));
    await closeSettingsTab(tester);
  }

  testWidgets('按服务名打开桌面，在 Agent 消息区核对证书，文本模型收到悬浮警告', (tester) async {
    var posted = 0;
    final second = Completer<Response<dynamic>>();
    final connect = FakeAiConnect((request) {
      if (++posted == 1) {
        return openAiReply(
          '',
          calls: [
            {
              'id': 'open',
              'type': 'function',
              'function': {
                'name': 'open_service',
                'arguments': '{"name":"PC","kind":"remoteDesktop"}',
              },
            },
          ],
        );
      }
      return second.future;
    });
    final rdp = FakeRdpEngine(
      identity: const SshHostKey(
        hostname: 'pc.test',
        port: 3389,
        protocol: ServerIdentityProtocol.rdp,
        keyType: 'X.509 SHA-256',
        fingerprint: 'SHA256:example-fingerprint',
        certificateError: 'unknownIssuer',
      ),
    );
    final capture = await pump(tester, connect: connect, rdpEngine: rdp);
    final hosts = Get.find<HostController>();
    await hosts.save(
      const Host(
        id: 'pc',
        name: 'PC',
        hostname: 'pc.test',
        username: 'tester',
        port: 3389,
        serviceType: ServiceType.rdp,
      ),
    );
    await hosts.savePassword('pc', 'fixture-only');
    await Get.find<AiSettingsController>().saveApi(
      format: AiApiFormat.openai,
      baseUrl: 'https://api.test/v1',
      defaultModel: 'text-only',
      apiKey: 'test-key',
      cachedModels: const ['text-only'],
      cachedReasoning: const {
        'text-only': AiAvailableModel('text-only', supportsVision: false),
      },
    );
    await tester.tap(find.byKey(const ValueKey('agent-toggle')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('agent-input')),
      '打开 PC 检查资源占用',
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('agent-send')));
    await pumpModelOptions(tester);
    expect(
      find.byKey(const ValueKey('desktop-rdp-certificate')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('agent-rdp-certificate')), findsOneWidget);
    expect(find.textContaining('fixture-only'), findsNothing);
    expect(rdp.authentications, 0);
    await captureWidget(tester, capture, 'desktop-review');
    await tester.tap(find.byKey(const ValueKey('agent-rdp-approve')));
    await pumpModelOptions(tester);
    expect(rdp.authentications, 1);
    expect(find.byKey(const ValueKey('agent-rdp-certificate')), findsNothing);
    expect(find.byKey(const ValueKey('desktop-rdp-certificate')), findsNothing);
    expect(find.textContaining('模型「text-only」不支持图像输入'), findsOneWidget);
    expect(Get.find<AgentController>().busy.value, isTrue);
    await captureWidget(tester, capture, 'desktop-warning');
    await tester.tap(find.byKey(const ValueKey('app-notice-close')));
    second.complete(openAiReply('已连接，请切换到视觉模型以查看画面。'));
    await pumpModelOptions(tester);
    await Get.find<SessionController>().closeAll();
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(find.textContaining('模型「text-only」不支持图像输入'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('从 Agent 面板发送消息后工作区自动更新，收起面板后仍保留统计', (tester) async {
    await pump(tester);
    await Get.find<AiSettingsController>().saveApi(
      format: AiApiFormat.openai,
      baseUrl: 'https://api.test/v1',
      defaultModel: 'test-model',
      apiKey: 'test-key',
    );
    final count = find.byKey(const ValueKey('workbench-agent-count'));
    expect(tester.widget<Text>(count).data, '0');
    final toggle = find.byKey(const ValueKey('agent-toggle'));
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('agent-input')), 'Hi');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('agent-send')));
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(count).data, '1');
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(count).data, '1');
    expect(find.text('成功 1'), findsOneWidget);
  });

  testWidgets('对话区仅在有服务商用量时显示统计，压缩标记和命中率随会话重置', (tester) async {
    var calls = 0;
    final connect = FakeAiConnect(
      (_) => Response<dynamic>(
        statusCode: 200,
        body: {
          'choices': [
            {
              'message': {'content': 'ok'},
            },
          ],
          'usage': {
            'prompt_tokens': 1000,
            if (++calls > 1) 'prompt_cache_hit_tokens': 625,
          },
        },
      ),
    );
    await pump(tester, connect: connect);
    await Get.find<AiSettingsController>().saveApi(
      format: AiApiFormat.openai,
      baseUrl: 'https://api.test/v1',
      defaultModel: 'test-model',
      apiKey: 'test-key',
    );
    await tester.tap(find.byKey(const ValueKey('agent-toggle')));
    await tester.pumpAndSettle();
    final agent = Get.find<AgentController>();
    final info = find.byKey(const ValueKey('agent-context-info'));
    expect(info, findsNothing);
    await agent.send('first');
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(info).data, '累计输入 1000 Token');
    await agent.send('second');
    agent.historyTrimmed.value = true;
    await Get.find<AiSettingsController>().setPanel(width: 620);
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(info).data, '上下文已本地压缩 · 缓存命中 62.5%');
    agent.remoteSummary.value = true;
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(info).data, '上下文已远程压缩 · 缓存命中 62.5%');
    agent.clear();
    await tester.pumpAndSettle();
    expect(info, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('标准模式会话标题随改名和历史切换，缓存命中率与工具按钮同一行', (tester) async {
    final capture = await pump(
      tester,
      connect: FakeAiConnect(
        (_) => Response<dynamic>(
          statusCode: 200,
          body: {
            'choices': [
              {
                'message': {'content': '当前内存使用率为 42%，磁盘可用空间为 128 GB。'},
              },
            ],
            'usage': {'prompt_tokens': 1000, 'prompt_cache_hit_tokens': 952},
          },
        ),
      ),
    );
    final settings = Get.find<AiSettingsController>();
    await settings.saveApi(
      format: AiApiFormat.openai,
      baseUrl: 'https://api.test/v1',
      defaultModel: 'test-model',
      apiKey: 'test-key',
    );
    Get.find<SettingsController>().themeMode.value = AppThemeMode.glass;
    await settings.setPanel(visible: true, width: 400);
    await tester.pumpAndSettle();
    final agent = Get.find<AgentController>();
    final title = find.byKey(const ValueKey('agent-conversation-title'));
    final toolbar = find.byKey(const ValueKey('agent-standard-toolbar'));
    final info = find.byKey(const ValueKey('agent-context-info'));
    final history = find.byKey(const ValueKey('agent-history'));
    final height = tester.getSize(toolbar).height;
    expect(tester.widget<Text>(title).data, 'AI助手');
    expect(info, findsNothing);
    await agent.send('检查这台电脑的内存和磁盘使用情况');
    await agent.historySaved;
    await tester.pumpAndSettle();
    final id = agent.currentConversationId.value!;
    expect(tester.widget<Text>(title).data, agent.currentConversation!.title);
    expect(await agent.renameConversation(id, '远程桌面资源检查'), isTrue);
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(title).data, '远程桌面资源检查');
    expect(tester.widget<Text>(info).data, '缓存命中 95.2%');
    void checkHeader() {
      expect(tester.getSize(toolbar).height, height);
      expect(
        tester.getCenter(info).dy,
        closeTo(tester.getCenter(history).dy, 1),
      );
      expect(tester.getRect(title).right, lessThan(tester.getRect(info).left));
      expect(
        tester.getRect(info).right,
        lessThan(tester.getRect(history).left),
      );
      expect(
        tester.getRect(toolbar).bottom,
        lessThanOrEqualTo(
          tester.getRect(find.byKey(const ValueKey('agent-messages'))).top,
        ),
      );
      expect(history.hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    }

    checkHeader();
    await captureWidget(tester, capture, 'standard-cache-toolbar');
    const longTitle = '远程桌面资源使用情况和应用服务运行状态检查';
    expect(await agent.renameConversation(id, longTitle), isTrue);
    await settings.setPanel(width: 300);
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(title).data, longTitle);
    expect(tester.widget<Text>(title).overflow, TextOverflow.ellipsis);
    expect(tester.widget<Text>(info).data, contains('95.2%'));
    checkHeader();
    await captureWidget(tester, capture, 'standard-cache-compact');
    tester.platformDispatcher.textScaleFactorTestValue = 1.5;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(info).data, '95.2%');
    expect(tester.widget<Text>(info).semanticsLabel, '缓存命中 95.2%');
    expect(tester.getRect(title).right, lessThan(tester.getRect(info).left));
    expect(history.hitTestable(), findsOneWidget);
    await captureWidget(tester, capture, 'standard-cache-scaled');
    tester.platformDispatcher.clearTextScaleFactorTestValue();
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('agent-new-chat')));
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(title).data, 'AI助手');
    expect(info, findsNothing);
    expect(await agent.openConversation(id), isTrue);
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(title).data, longTitle);
    expect(tester.widget<Text>(info).data, contains('95.2%'));
    checkHeader();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Agent 上下文用量环显示本轮占比和模型上限，点击可压缩且保留草稿', (tester) async {
    final connect = FakeAiConnect(
      (_) => Response<dynamic>(
        statusCode: 200,
        body: {
          'choices': [
            {
              'message': {
                'content': '已完成检查，服务运行正常。',
                'reasoning_content': '检查服务状态。' * 300,
              },
            },
          ],
          'usage': {'prompt_tokens': 198000, 'completion_tokens': 1000},
        },
      ),
    );
    final capture = await pump(tester, connect: connect);
    await Get.find<AiSettingsController>().saveApi(
      format: AiApiFormat.openai,
      baseUrl: 'https://api.test/v1',
      defaultModel: 'test-model',
      apiKey: 'test-key',
      cachedModels: ['test-model'],
      cachedInputLimits: {'test-model': 258000},
    );
    final agent = Get.find<AgentController>();
    await agent.send('检查服务运行状态');
    await agent.send('请确认服务是否恢复');
    final original = agent.entries.toList();
    final settings = Get.find<SettingsController>();
    await settings.setWorkspacePreferences(mode: WorkspaceMode.ai);
    await tester.pumpAndSettle();
    final ring = find.byKey(const ValueKey('agent-context-usage'));
    expect(
      tester.getRect(ring).right,
      lessThanOrEqualTo(
        tester.getRect(find.byKey(const ValueKey('agent-model-select'))).left,
      ),
    );
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer();
    addTearDown(mouse.removePointer);
    for (final mode in [
      AppThemeMode.light,
      AppThemeMode.dark,
      AppThemeMode.glass,
    ]) {
      settings.themeMode.value = mode;
      await tester.pumpAndSettle();
      await mouse.moveTo(tester.getCenter(ring));
      await tester.pump(const Duration(seconds: 1));
      await pumpModelOptions(tester);
      await pumpModelOptions(tester);
      final title = find.text('上下文窗口');
      final status = find.text('77% 已用');
      final count = find.text('已用 199k Token，共 258k');
      expect(title, findsOneWidget);
      expect(status, findsOneWidget);
      expect(count, findsOneWidget);
      expect(find.text('达到 95% 时自动压缩'), findsOneWidget);
      final context = tester.element(count);
      final colors = shadcn.Theme.of(context).colorScheme;
      final surface =
          tester
                  .widget<Container>(
                    find
                        .ancestor(of: title, matching: find.byType(Container))
                        .first,
                  )
                  .decoration!
              as BoxDecoration;
      expect(AppTheme.isGlass(context), mode == AppThemeMode.glass);
      expect(
        surface.color!.withValues(alpha: 1),
        mode == AppThemeMode.glass
            ? colors.popover
            : AppTheme.workbenchHoverCard(context),
      );
      expect(
        surface.border,
        Border.all(color: AppTheme.workbenchBorder(context)),
      );
      expect(
        DefaultTextStyle.of(context).style.color,
        colors.popoverForeground,
      );
      expect(
        tester.widget<Text>(status).style!.color,
        AppTheme.workbenchAccent(context),
      );
      await captureWidget(tester, capture, 'agent-context-${mode.name}');
      await mouse.moveTo(Offset.zero);
      await tester.pumpAndSettle();
    }
    final input = find.byKey(const ValueKey('agent-input'));
    await tester.enterText(input, '待发送的草稿');
    await tester.tap(ring);
    await pumpModelOptions(tester);
    await tester.tap(find.textContaining('/compact').hitTestable());
    await pumpModelOptions(tester);
    expect(tester.widget<AppTextFormField>(input).controller.text, '待发送的草稿');
    expect(agent.historyTrimmed.value, isTrue);
    expect(agent.contextUsage.used, lessThan(199000));
    expect(agent.contextUsage.estimated, isTrue);
    expect(agent.inputUsage.value!.input, 396000);
    expect(agent.entries.take(original.length), orderedEquals(original));
    expect(agent.entries.last.kind, AgentEntryKind.compaction);
    expect(agent.entries.last.text, '上下文已本地压缩');
    expect(connect.requests, hasLength(2));
    await tester.pump(const Duration(seconds: 6));
    expect(tester.takeException(), isNull);
  });

  testWidgets('Agent 会话在远程压缩期间显示进度，完成后保留一条独立记录', (tester) async {
    final pending = Completer<Response<dynamic>>();
    var calls = 0;
    final connect = FakeAiConnect((r) {
      if (r.url!.endsWith('/compact')) return pending.future;
      if (++calls == 1) {
        return Response<dynamic>(
          statusCode: 200,
          body: {
            'status': 'completed',
            'output': [responsesText('检查完成。系统负载正常，内存使用率为 62%，磁盘剩余空间为 47 GB。')],
            'usage': {'input_tokens': 94900, 'total_tokens': 95000},
          },
        );
      }
      if (calls == 2) return responsesReply([responsesText('服务器运行状态检查')]);
      return responsesReply([responsesText('最近一小时没有新的错误日志。')]);
    });
    final capture = await pump(tester, connect: connect);
    await Get.find<AiSettingsController>().saveApi(
      format: AiApiFormat.openaiResponses,
      baseUrl: 'https://api.test/v1',
      defaultModel: 'test-model',
      apiKey: 'test-key',
      cachedModels: ['test-model'],
      cachedInputLimits: {'test-model': 100000},
    );
    await Get.find<SettingsController>().setWorkspacePreferences(
      mode: WorkspaceMode.ai,
    );
    await tester.pumpAndSettle();
    final agent = Get.find<AgentController>();
    await agent.send('检查这台服务器的运行状态');
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('agent-compacting')), findsNothing);
    final task = agent.send('再检查最近一小时的错误日志');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final messages = find.byKey(const ValueKey('agent-messages'));
    Finder inChat(String text) =>
        find.descendant(of: messages, matching: find.text(text));
    expect(inChat('正在远程压缩上下文'), findsOneWidget);
    expect(inChat('上下文已远程压缩'), findsNothing);
    expect(find.byKey(const ValueKey('agent-stop')), findsOneWidget);
    await captureWidget(tester, capture, 'agent-compacting');
    pending.complete(
      const Response<dynamic>(
        statusCode: 200,
        body: {
          'object': 'response.compaction',
          'output': [
            {
              'type': 'compaction',
              'id': 'cmp_1',
              'encrypted_content': 'opaque-data',
            },
          ],
        },
      ),
    );
    await task;
    await tester.pumpAndSettle();
    expect(inChat('正在远程压缩上下文'), findsNothing);
    expect(inChat('上下文已远程压缩'), findsOneWidget);
    expect(find.text('上下文已远程压缩'), findsOneWidget);
    expect(agent.entries.last.text, '最近一小时没有新的错误日志。');
    expect(agent.entries[3].kind, AgentEntryKind.compaction);
    expect(
      connect.requests.where((r) => r.url!.endsWith('/compact')),
      hasLength(1),
    );
    await captureWidget(tester, capture, 'agent-compacted');
    expect(tester.takeException(), isNull);
  });

  testWidgets('Agent 斜杠菜单支持键盘筛选、模型和思考模式切换，普通路径正常发送', (tester) async {
    final connect = FakeAiConnect((_) => openAiReply('完成'));
    final capture = await pump(tester, connect: connect);
    final settings = Get.find<AiSettingsController>();
    await settings.saveApi(
      format: AiApiFormat.openai,
      baseUrl: 'https://api.test/v1',
      defaultModel: 'alpha',
      apiKey: 'test-key',
      cachedModels: ['alpha', 'vendor/beta'],
      cachedInputLimits: {'alpha': 64000, 'vendor/beta': 128000},
      cachedReasoning: const {
        'alpha': AiAvailableModel(
          'alpha',
          efforts: {AiReasoningEffort.low, AiReasoningEffort.medium},
        ),
        'vendor/beta': AiAvailableModel(
          'vendor/beta',
          efforts: {AiReasoningEffort.high},
        ),
      },
    );
    await tester.tap(find.byKey(const ValueKey('agent-toggle')));
    await tester.pumpAndSettle();
    final agent = Get.find<AgentController>();
    final input = find.byKey(const ValueKey('agent-input'));
    final draft = tester.widget<AppTextFormField>(input).controller;
    Future<void> enter(String text) async {
      await tester.enterText(input, text);
      await pumpModelOptions(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await pumpModelOptions(tester);
    }

    await tester.enterText(input, '/');
    await pumpModelOptions(tester);
    expect(find.text('/model'), findsOneWidget);
    expect(find.text('/reasoning'), findsOneWidget);
    expect(find.text('/compact'), findsOneWidget);
    await captureWidget(tester, capture, 'agent-slash-commands');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await pumpModelOptions(tester);
    expect(find.byKey(const ValueKey('agent-slash-commands')), findsNothing);
    expect(draft.text, '/');
    await tester.enterText(input, '/mo');
    await pumpModelOptions(tester);
    expect(find.text('/compact'), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await pumpModelOptions(tester);
    expect(draft.text, '/model ');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await pumpModelOptions(tester);
    await tester.tap(
      find.byKey(const ValueKey('agent-model-option-vendor/beta')),
    );
    await tester.pumpAndSettle();
    expect(agent.currentModel!.model, 'vendor/beta');
    expect(agent.contextUsage.limit, 128000);
    await tester.enterText(input, '/');
    await pumpModelOptions(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await pumpModelOptions(tester);
    expect(find.text('中').hitTestable(), findsNothing);
    expect(find.text('最高').hitTestable(), findsNothing);
    await tester.tap(find.text('高').hitTestable());
    await tester.pumpAndSettle();
    expect(agent.activeReasoningEffort, AiReasoningEffort.high);
    expect(settings.state.value.reasoningEffort, AiReasoningEffort.high);
    await enter('/模型 alpha');
    expect(agent.currentModel!.model, 'alpha');
    expect(agent.contextUsage.limit, 64000);
    expect(agent.activeReasoningEffort, AiReasoningEffort.auto);
    await enter('/reasoning high');
    expect(draft.text, '/reasoning high');
    expect(agent.activeReasoningEffort, AiReasoningEffort.auto);
    await enter('/思考 中');
    expect(agent.activeReasoningEffort, AiReasoningEffort.medium);
    await enter('/effort low');
    expect(agent.activeReasoningEffort, AiReasoningEffort.low);
    await enter('/model vendor/beta');
    await enter('/reasoning high');
    expect(agent.entries, isEmpty);
    expect(connect.requests, isEmpty);
    await enter('/var/log/pagashell.log');
    expect(connect.requests.single.body['model'], 'vendor/beta');
    expect(connect.requests.single.body['reasoning_effort'], 'high');
    expect(agent.entries.first.text, '/var/log/pagashell.log');
    await enter('/model unknown-id');
    expect(draft.text, '/model unknown-id');
    await enter('/reasoning invalid');
    expect(agent.activeReasoningEffort, AiReasoningEffort.high);
    expect(connect.requests, hasLength(1));
    await enter(' /compact');
    await enter('/model\n第二行');
    expect(connect.requests, hasLength(3));
    expect(
      agent.entries
          .where((e) => e.kind == AgentEntryKind.user)
          .map((e) => e.text),
      ['/var/log/pagashell.log', '/compact', '/model\n第二行'],
    );
    await tester.pump(const Duration(seconds: 6));
    expect(tester.takeException(), isNull);
  });

  testWidgets('AI 模式斜杠指令支持鼠标和中文组词，窗口上限区分参考值与未知', (tester) async {
    final connect = FakeAiConnect((_) => openAiReply('ok'));
    final capture = await pump(tester, connect: connect);
    await Get.find<AiSettingsController>().saveApi(
      format: AiApiFormat.openai,
      baseUrl: 'https://api.test/v1',
      defaultModel: 'deepseek-v4.1-flash',
      cachedModels: ['deepseek-v4.1-flash', 'custom-model'],
      apiKey: 'test-key',
    );
    final settings = Get.find<SettingsController>();
    await settings.setWorkspacePreferences(mode: WorkspaceMode.ai);
    settings.themeMode.value = AppThemeMode.dark;
    await tester.pumpAndSettle();
    final agent = Get.find<AgentController>();
    final input = find.byKey(const ValueKey('agent-input'));
    final ring = find.byKey(const ValueKey('agent-context-usage'));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer();
    addTearDown(mouse.removePointer);
    Future<void> hoverRing() async {
      await mouse.moveTo(tester.getCenter(ring));
      await tester.pump(const Duration(seconds: 1));
      await pumpModelOptions(tester);
      await pumpModelOptions(tester);
    }

    await hoverRing();
    expect(find.text('上限参考模型公开规格'), findsOneWidget);
    expect(find.text('已用 0 Token，共 1M'), findsOneWidget);
    await mouse.moveTo(Offset.zero);
    await tester.pumpAndSettle();
    await tester.showKeyboard(input);
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: '/思考',
        selection: TextSelection.collapsed(offset: 3),
        composing: TextRange(start: 1, end: 3),
      ),
    );
    await pumpModelOptions(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await pumpModelOptions(tester);
    expect(find.byKey(const ValueKey('agent-slash-commands')), findsNothing);
    expect(find.text('最高').hitTestable(), findsNothing);
    expect(agent.entries, isEmpty);
    await tester.enterText(input, '/');
    await pumpModelOptions(tester);
    await captureWidget(tester, capture, 'ai-slash-commands');
    await tester.tap(find.byKey(const ValueKey('agent-slash-model')));
    await pumpModelOptions(tester);
    await tester.tap(
      find.byKey(const ValueKey('agent-model-option-custom-model')),
    );
    await tester.pumpAndSettle();
    expect(agent.currentModel!.model, 'custom-model');
    await hoverRing();
    expect(find.text('模型未提供上限'), findsOneWidget);
    expect(find.text('0% 已用'), findsNothing);
    expect(find.text('已用 0 Token'), findsOneWidget);
    expect(connect.requests, isEmpty);
    await mouse.moveTo(Offset.zero);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('Agent 斜杠压缩中英文指令仅更新后续上下文，支持按钮和回车', (tester) async {
    final connect = FakeAiConnect((_) => openAiReply('回复' * 1000));
    await pump(tester, connect: connect);
    await Get.find<AiSettingsController>().saveApi(
      format: AiApiFormat.openai,
      baseUrl: 'https://api.test/v1',
      defaultModel: 'test-model',
      apiKey: 'test-key',
    );
    await tester.tap(find.byKey(const ValueKey('agent-toggle')));
    await tester.pumpAndSettle();
    final agent = Get.find<AgentController>();
    final input = find.byKey(const ValueKey('agent-input'));
    for (final command in ['/压缩', '/compact', '/']) {
      agent.clear();
      await agent.send('长对话');
      await tester.pumpAndSettle();
      await tester.enterText(input, command);
      await pumpModelOptions(tester);
      if (command == '/压缩') {
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      } else if (command == '/') {
        await tester.tap(find.byKey(const ValueKey('agent-slash-compact')));
      } else {
        await tester.tap(find.byKey(const ValueKey('agent-send')));
      }
      await pumpModelOptions(tester);
      expect(agent.historyTrimmed.value, isTrue);
      expect(agent.entries, hasLength(3));
      expect(agent.entries.last.kind, AgentEntryKind.compaction);
      expect(agent.entries.last.text, '上下文已本地压缩');
      expect(tester.widget<AppTextFormField>(input).controller.text, isEmpty);
    }
    expect(connect.requests, hasLength(3));
    await tester.pump(const Duration(seconds: 6));
    expect(tester.takeException(), isNull);
  });

  testWidgets('Agent 重试历史消息保留阅读位置，发送新消息恢复跟随', (tester) async {
    final connect = FakeAiConnect((_) => openAiReply('收到新回复'));
    await pump(tester, connect: connect);
    await Get.find<AiSettingsController>().saveApi(
      format: AiApiFormat.openai,
      baseUrl: 'https://api.test/v1',
      defaultModel: 'test-model',
      apiKey: 'test-key',
    );
    await tester.tap(find.byKey(const ValueKey('agent-toggle')));
    await tester.pumpAndSettle();

    final agent = Get.find<AgentController>();
    agent.entries.assignAll([
      for (var i = 0; i < 24; i++)
        AgentEntry(
          i.isEven ? AgentEntryKind.user : AgentEntryKind.assistant,
          '历史消息 $i',
        ),
      AgentEntry(
        AgentEntryKind.user,
        '之前的提问',
        requestState: AgentRequestState.failed,
        requestError: '网络超时',
      ),
      AgentEntry(AgentEntryKind.assistant, '较晚的一条回复'),
    ]);
    await tester.pumpAndSettle();

    final list = find.byKey(const ValueKey('agent-messages'));
    final position = tester.widget<ListView>(list).controller!.position;
    await tester.sendEventToBinding(
      PointerScrollEvent(
        kind: PointerDeviceKind.mouse,
        position: tester.getCenter(list),
        scrollDelta: const Offset(0, -32),
      ),
    );
    await tester.pumpAndSettle();
    final readingOffset = position.pixels;
    expect(readingOffset, lessThan(position.maxScrollExtent));

    final retry = find.byKey(const ValueKey('agent-entry-retry')).hitTestable();
    expect(retry, findsOneWidget);
    await tester.tap(retry);
    await tester.pumpAndSettle();
    expect(connect.requests, hasLength(1));
    expect(position.pixels, readingOffset);
    expect(find.byKey(const ValueKey('agent-scroll-bottom')), findsOneWidget);

    await tester.enterText(
      find.byKey(const ValueKey('agent-input')),
      '翻阅历史时的新提问',
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('agent-send')));
    await tester.pumpAndSettle();
    expect(connect.requests, hasLength(2));
    expect(position.pixels, position.maxScrollExtent);
    expect(find.byKey(const ValueKey('agent-scroll-bottom')), findsNothing);
  });

  testWidgets('Agent 流式 Markdown 在结束前排版标题、表格和未闭合代码块，结束时保持组件', (tester) async {
    final connect = _StreamAiConnect();
    final capture = await pump(tester, connect: connect);
    await Get.find<AiSettingsController>().saveApi(
      format: AiApiFormat.openai,
      baseUrl: 'https://api.test/v1',
      defaultModel: 'test-model',
      apiKey: 'test-key',
    );
    await tester.tap(find.byKey(const ValueKey('agent-toggle')));
    await tester.pumpAndSettle();
    final agent = Get.find<AgentController>();
    final request = agent.send('怎么查看项目所在磁盘的剩余空间？');
    await tester.pump();
    final stream = connect.streamClient.responses.single;
    Future<void> append(String text) async {
      _streamText(stream, text);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump();
    }

    await append('## 检查磁盘空间\n\n**第一');
    final body = find.byType(AgentMessageBody);
    final state = tester.state(body);
    final heading = find.descendant(of: body, matching: find.text('检查磁盘空间'));
    expect(tester.widget<Text>(heading).style?.fontSize, 19);
    expect(tester.widget<AgentMessageBody>(body).streaming, isTrue);
    expect(
      find.descendant(of: body, matching: find.byType(EditableText)),
      findsNothing,
    );
    await append('步** 在终端运行以下命令。\n\n```sh\ndf -h');
    final block = find.byType(AgentCodeBlock);
    final insert = find.byKey(const ValueKey('code-insert-terminal'));
    expect(tester.widget<AgentCodeBlock>(block).code, 'df -h');
    expect(tester.widget<AgentCodeBlock>(block).language, 'sh');
    expect(insert, findsNothing);
    await append(
      ' /srv/app\n```\n\n| 字段 | 含义 |\n| --- | --- |\n'
      '| Avail | 剩余空间 |\n| Use% | 已用比例 |\n\n- 重点查看 **Avail** 列。',
    );
    expect(tester.widget<AgentCodeBlock>(block).code, 'df -h /srv/app');
    expect(
      find.descendant(of: body, matching: find.byType(Table)),
      findsOneWidget,
    );
    expect(find.text('•'), findsOneWidget);
    expect(insert, findsNothing);
    expect(agent.busy.value, isTrue);
    expect(tester.state(body), same(state));
    await captureWidget(
      tester,
      capture,
      'agent-stream-markdown',
      pixelRatio: 2,
    );
    stream.add(
      utf8.encode(
        'data: {"choices":[{"delta":{},"finish_reason":"stop"}]}\n\ndata: [DONE]\n\n',
      ),
    );
    unawaited(stream.close());
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();
    await request;
    expect(agent.entries.last.requestState.value, AgentRequestState.completed);
    expect(tester.state(body), same(state));
    expect(tester.widget<AgentMessageBody>(body).streaming, isFalse);
    expect(find.byKey(const ValueKey('agent-process-toggle')), findsNothing);
    expect(insert, findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Agent 流式增量保留选区和复制反馈，长回复中断仍可从底部重试', (tester) async {
    final connect = _StreamAiConnect();
    await pump(tester, connect: connect);
    await Get.find<AiSettingsController>().saveApi(
      format: AiApiFormat.openai,
      baseUrl: 'https://api.test/v1',
      defaultModel: 'test-model',
      apiKey: 'test-key',
    );
    await tester.tap(find.byKey(const ValueKey('agent-toggle')));
    await tester.pumpAndSettle();
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );

    final agent = Get.find<AgentController>();
    final earlier = AgentEntry(AgentEntryKind.assistant, '**Earlier reply**');
    agent.entries.assignAll([
      AgentEntry(AgentEntryKind.user, 'Earlier question'),
      earlier,
    ]);
    final running = agent.send('Long reply question');
    await tester.pump();
    final stream = connect.streamClient.responses.single;
    const opening = '**Partial reply**';
    _streamText(stream, opening);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump();

    final reply = find.byKey(ObjectKey(agent.entries.last));
    final earlierMarkdown = find.descendant(
      of: find.byKey(ObjectKey(earlier)),
      matching: find.byType(AgentMessageBody),
    );
    final savedWidget = tester.widget<AgentMessageBody>(earlierMarkdown);
    final copyButton = find.descendant(
      of: reply,
      matching: findAppIconButton('复制回复'),
    );
    await tester.tap(copyButton);
    await tester.pump();
    expect(copied, opening);
    final live = find.descendant(
      of: reply,
      matching: find.byType(AgentMessageBody),
    );
    final body = tester.state(live);
    expect(tester.widget<AgentMessageBody>(live).streaming, isTrue);
    final paragraph = find.descendant(
      of: live,
      matching: find.text('Partial reply'),
    );
    final span = tester.widget<Text>(paragraph).textSpan! as TextSpan;
    expect(span.children!.single.style?.fontWeight, FontWeight.w600);
    final bounds = tester.getRect(paragraph);
    final mouse = await tester.startGesture(
      bounds.centerLeft + const Offset(1, 0),
      kind: PointerDeviceKind.mouse,
    );
    await mouse.moveTo(bounds.centerRight - const Offset(1, 0));
    await mouse.up();
    await tester.pump();

    _streamText(stream, ' continues.\n\nAnother paragraph');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump();
    expect(tester.widget<AgentMessageBody>(earlierMarkdown), same(savedWidget));
    expect(tester.state(live), same(body));
    expect(find.text('Another paragraph'), findsOneWidget);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pump();
    expect(copied, 'Partial reply');
    expect(
      find.descendant(of: copyButton, matching: findAppIcon(AppIcons.check)),
      findsOneWidget,
    );

    _streamText(
      stream,
      List.generate(40, (i) => '\n\nParagraph $i continues.').join(),
    );
    stream.addError(const SocketException('The fixture disconnected'));
    await tester.pump();
    // Let the stream subscription complete cancellation outside the test clock.
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();
    await running;
    unawaited(stream.close());
    expect(find.byKey(ObjectKey(agent.entries[2])).hitTestable(), findsNothing);
    expect(
      find.byKey(const ValueKey('agent-reply-interrupted')),
      findsOneWidget,
    );
    expect(find.text('Partial reply continues.'), findsOneWidget);
    final error = find.byKey(const ValueKey('agent-error'));
    expect(tester.widget<Text>(error).data, 'AI 回复流意外中断，请重试');
    final retry = find.byKey(const ValueKey('agent-error-retry')).hitTestable();
    expect(retry, findsOneWidget);
    await tester.tap(retry);
    await tester.pump();
    expect(connect.streamClient.responses, hasLength(2));

    // Stop before the 45 ms preview timer, but after the SSE delta arrived.
    final retried = connect.streamClient.responses.last;
    _streamText(retried, 'Received just before stop');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('agent-stop')));
    await tester.pumpAndSettle();
    expect(agent.entries.last.text, 'Received just before stop');
    expect(agent.entries.last.requestState.value, AgentRequestState.cancelled);
    expect(find.text('Received just before stop'), findsOneWidget);
    unawaited(retried.close());
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: const TargetPlatformVariant({TargetPlatform.macOS}));

  testWidgets('模型配置支持 Responses、空地址、Key 前置、刷新选择和手动输入', (tester) async {
    final connect = FakeAiConnect(
      (_) => responsesReply([responsesText('OK')]),
      getHandler: (_) => const Response<dynamic>(
        statusCode: 200,
        body: {
          'data': [
            {'id': 'provider-beta'},
            {'id': 'provider-alpha'},
          ],
        },
      ),
    );
    final capture = await pump(tester, connect: connect);
    await openModelEditor(tester);
    final url = find.byKey(const ValueKey('ai-model-url'));
    final key = find.byKey(const ValueKey('ai-model-key'));
    final model = find.byKey(const ValueKey('ai-model-id'));
    expect(tester.widget<AppTextFormField>(url).controller.text, isEmpty);
    expect(find.text('https://api.openai.com/v1'), findsWidgets);
    expect(tester.getRect(key).top, lessThan(tester.getRect(model).top));
    final modelInput = tester.getRect(
      find.descendant(of: model, matching: find.byType(shadcn.TextField)),
    );
    for (final field in [url, key]) {
      final input = tester.getRect(
        find.descendant(of: field, matching: find.byType(shadcn.TextField)),
      );
      expect(modelInput.height, closeTo(input.height, 0.01));
      expect(modelInput.width, input.width);
    }
    final refresh = tester.getRect(
      find.byKey(const ValueKey('ai-model-refresh')),
    );
    expect(refresh.center.dy, tester.getRect(find.text('默认模型 ID')).center.dy);
    expect(refresh.right, modelInput.right);
    expect(refresh.bottom, lessThan(modelInput.top));
    expect(
      find.byKey(const ValueKey('ai-model-test')).hitTestable(),
      findsOneWidget,
    );
    expect(find.text('最大输出 Token'), findsNothing);
    await tester.tap(find.byType(shadcn.Select<AiApiFormat>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('OpenAI Responses').last);
    await tester.pumpAndSettle();
    expect(tester.widget<AppTextFormField>(url).controller.text, isEmpty);
    expect(find.byKey(const ValueKey('ai-add-model')), findsNothing);
    expect(find.byKey(const ValueKey('ai-model-name')), findsNothing);
    await tester.enterText(url, 'https://provider.test/custom/v1/responses');
    await tester.enterText(key, 'draft-key');
    await captureWidget(tester, capture, 'ai-model-form-responses');
    await tester.tap(find.byKey(const ValueKey('ai-model-refresh')));
    await pumpModelOptions(tester);
    expect(connect.requests.single.method, 'GET');
    expect(Uri.parse(connect.requests.single.url!).path, '/custom/v1/models');
    expect(
      connect.requests.single.headers!['Authorization'],
      'Bearer draft-key',
    );
    expect(find.text('provider-beta').hitTestable(), findsOneWidget);
    await captureWidget(tester, capture, 'ai-model-dropdown');
    await tester.tap(find.text('provider-beta').hitTestable());
    await tester.pumpAndSettle();
    expect(
      tester.widget<AppTextFormField>(model).controller.text,
      'provider-beta',
    );
    expect(find.text('provider-alpha').hitTestable(), findsNothing);
    await tester.tap(find.byKey(const ValueKey('ai-model-options')));
    await pumpModelOptions(tester);
    expect(find.text('provider-alpha').hitTestable(), findsOneWidget);
    await tester.tap(find.text('provider-alpha').hitTestable());
    await tester.pumpAndSettle();
    await tester.enterText(model, 'manual-model-id');
    await tester.tap(find.byKey(const ValueKey('ai-model-save')));
    await tester.pumpAndSettle();
    final saved = Get.find<AiSettingsController>().state.value.selectedModel!;
    expect(saved.format, AiApiFormat.openaiResponses);
    expect(saved.model, 'manual-model-id');
    expect(saved.toJson(), isNot(contains('maxTokens')));
    expect(find.text('AI 设置已保存').hitTestable(), findsOneWidget);
    expect(tester.widget<AppTextFormField>(key).controller.text, isEmpty);
    await tester.tap(find.byKey(const ValueKey('ai-model-refresh')));
    await pumpModelOptions(tester);
    expect(connect.requests.last.headers!['Authorization'], 'Bearer draft-key');
    await tester.tap(find.text('provider-beta').hitTestable());
    await tester.pumpAndSettle();
    await closeSettingsTab(tester);
    expect(
      Get.find<AiSettingsController>().state.value.selectedModel!.model,
      'manual-model-id',
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Gemini 选项使用填写的网关地址和鉴权，保存后恢复设置', (tester) async {
    final connect = FakeAiConnect((_) => geminiReply('OK'));
    await pump(tester, connect: connect);
    await openModelEditor(tester);
    final url = find.byKey(const ValueKey('ai-model-url'));
    await tester.tap(find.byType(shadcn.Select<AiApiFormat>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Gemini').last);
    await tester.pumpAndSettle();
    expect(tester.widget<AppTextFormField>(url).controller.text, isEmpty);

    await tester.enterText(url, 'https://relay.test/gemini/v1beta');
    await tester.tap(find.byType(shadcn.Select<GeminiApiKeyHeader>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Authorization: Bearer').last);
    await tester.pumpAndSettle();
    final key = find.byKey(const ValueKey('ai-model-key'));
    await tester.ensureVisible(key);
    await tester.enterText(key, 'relay-key');
    final model = find.byKey(const ValueKey('ai-model-id'));
    await tester.ensureVisible(model);
    await tester.enterText(model, 'models/provider-model');
    final testButton = find.byKey(const ValueKey('ai-model-test'));
    await tester.ensureVisible(testButton);
    await tester.pumpAndSettle();
    await tester.tap(testButton);
    await tester.pumpAndSettle();
    expect(
      connect.requests.single.url,
      'https://relay.test/gemini/v1beta/models/provider-model:generateContent',
    );
    expect(
      connect.requests.single.headers!['Authorization'],
      'Bearer relay-key',
    );
    expect(connect.requests.single.headers, isNot(contains('x-goog-api-key')));
    expect(Get.find<AiSettingsController>().state.value.models, isEmpty);

    await tester.tap(find.byKey(const ValueKey('ai-model-save')));
    await tester.pumpAndSettle();
    final saved = Get.find<AiSettingsController>().state.value.apiConfig!;
    expect(saved.format, AiApiFormat.gemini);
    expect(saved.baseUrl, 'https://relay.test/gemini/v1beta');
    expect(saved.model, 'provider-model');
    expect(saved.geminiApiKeyHeader, GeminiApiKeyHeader.bearer);
    await closeSettingsTab(tester);
    await openModelEditor(tester);
    expect(tester.widget<AppTextFormField>(url).controller.text, saved.baseUrl);
    expect(find.text('Authorization: Bearer'), findsOneWidget);
    expect(tester.widget<AppTextFormField>(key).controller.text, isEmpty);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('底部测试使用未保存配置，显示结果且不保存模型，可在测试中取消', (tester) async {
    final pending = Completer<Response<dynamic>>();
    final lateReply = Completer<Response<dynamic>>();
    var requests = 0;
    final connect = FakeAiConnect(
      (_) => switch (++requests) {
        1 => pending.future,
        2 => const Response<dynamic>(statusCode: 401, body: 'private-key'),
        _ => lateReply.future,
      },
    );
    final capture = await pump(tester, connect: connect);
    await openModelEditor(tester);
    final testButton = find.byKey(const ValueKey('ai-model-test'));
    await tester.tap(testButton);
    await tester.pumpAndSettle();
    expect(connect.requests, isEmpty);
    expect(find.text('请输入有效的 API 地址，不含账号、查询参数或片段'), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey('ai-model-url')),
      'https://draft.test/v1',
    );
    await tester.enterText(
      find.byKey(const ValueKey('ai-model-key')),
      'private-key',
    );
    await tester.enterText(
      find.byKey(const ValueKey('ai-model-id')),
      'draft-model',
    );
    // 测试直接使用当前表单，无需先保存。
    await tester.tap(testButton);
    await tester.pumpAndSettle();
    expect(find.text('正在测试'), findsOneWidget);
    expect(tester.widget<shadcn.OutlineButton>(testButton).onPressed, isNull);
    expect(
      tester
          .widget<shadcn.PrimaryButton>(
            find.byKey(const ValueKey('ai-model-save')),
          )
          .onPressed,
      isNull,
    );
    expect(connect.requests, hasLength(1));
    expect(
      connect.requests.single.url,
      'https://draft.test/v1/chat/completions',
    );
    expect(connect.requests.single.body['model'], 'draft-model');
    expect(
      connect.requests.single.headers!['Authorization'],
      'Bearer private-key',
    );
    expect(Get.find<AiSettingsController>().state.value.models, isEmpty);
    pending.complete(openAiReply('OK'));
    await tester.pumpAndSettle();
    expect(find.text('AI 模型连接成功').hitTestable(), findsOneWidget);
    expect(Get.find<AgentController>().entries, isEmpty);
    await captureWidget(tester, capture, 'ai-model-connection-success');
    await tester.enterText(
      find.byKey(const ValueKey('ai-model-id')),
      'another-model',
    );
    await tester.pumpAndSettle();
    expect(find.text('AI 模型连接成功'), findsNothing);
    await tester.tap(testButton);
    await tester.pumpAndSettle();
    expect(find.text('AI API 认证失败，请检查 API Key'), findsOneWidget);
    expect(
      find.byWidgetPredicate(
        (widget) =>
            widget is Text && (widget.data?.contains('private-key') ?? false),
      ),
      findsNothing,
    );
    expect(Get.find<AiSettingsController>().state.value.models, isEmpty);
    await tester.tap(testButton);
    await tester.pumpAndSettle();
    await closeSettingsTab(tester);
    lateReply.complete(openAiReply('Late OK'));
    await tester.pumpAndSettle();
    expect(find.text('AI 模型连接成功'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('同一服务的模型目录刷新失败后保存仍保留档位和上下文限制', (tester) async {
    await pump(
      tester,
      connect: FakeAiConnect(
        (_) => openAiReply('OK'),
        getHandler: (_) => const Response<dynamic>(statusCode: 503),
      ),
    );
    final settings = Get.find<AiSettingsController>();
    await settings.saveApi(
      format: AiApiFormat.openai,
      baseUrl: 'https://api.test/v1',
      defaultModel: 'agent',
      apiKey: 'test-key',
      cachedModels: ['agent'],
      cachedInputLimits: {'agent': 32000},
      cachedReasoning: const {
        'agent': AiAvailableModel('agent', efforts: {AiReasoningEffort.low}),
      },
    );
    await openModelEditor(tester);
    await tester.tap(find.byKey(const ValueKey('ai-model-refresh')));
    await tester.pumpAndSettle();
    expect(find.text('模型列表获取失败，请检查 API 地址或手动填写模型 ID'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('ai-model-save')));
    await tester.pumpAndSettle();
    final saved = settings.state.value.apiConfig!;
    expect(saved.cachedInputLimits, {'agent': 32000});
    expect(saved.catalogModel('agent').efforts, {AiReasoningEffort.low});
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('切换 API 配置丢弃迟到模型列表，刷新失败仍可手动保存', (tester) async {
    final pending = Completer<Response<dynamic>>();
    var requests = 0;
    final connect = FakeAiConnect(
      (_) => openAiReply('OK'),
      getHandler: (_) => ++requests == 1
          ? pending.future
          : const Response<dynamic>(statusCode: 404, body: 'private-key'),
    );
    await pump(tester, connect: connect);
    await openModelEditor(tester);
    await tester.enterText(
      find.byKey(const ValueKey('ai-model-url')),
      'https://old.test/v1',
    );
    await tester.enterText(
      find.byKey(const ValueKey('ai-model-key')),
      'private-key',
    );
    await tester.tap(find.byKey(const ValueKey('ai-model-refresh')));
    await tester.pump();
    await tester.enterText(
      find.byKey(const ValueKey('ai-model-url')),
      'https://new.test/v1',
    );
    pending.complete(
      const Response<dynamic>(
        statusCode: 200,
        body: {
          'data': [
            {'id': 'old-model'},
          ],
        },
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('old-model'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('ai-model-refresh')));
    await tester.pumpAndSettle();
    expect(find.text('模型列表获取失败，请检查 API 地址或手动填写模型 ID'), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey('ai-model-id')),
      'typed-model',
    );
    await tester.tap(find.byKey(const ValueKey('ai-model-save')));
    await tester.pumpAndSettle();
    expect(
      Get.find<AiSettingsController>().state.value.selectedModel!.model,
      'typed-model',
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final dark in [false, true]) {
    testWidgets('Agent ${dark ? '深色' : '浅色'}窄栏回复使用 Markdown，恢复历史继续显示格式', (
      tester,
    ) async {
      tester.platformDispatcher.platformBrightnessTestValue = dark
          ? Brightness.dark
          : Brightness.light;
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      const reply = '''
### 检查结果

**SSH** 已连接，*建议*按步骤排查。

1. 查看 `systemctl status sshd`
2. 检查防火墙规则

> 终端输出不等于命令已经执行成功。

| 检查项 | 状态 |
| :--- | ---: |
| SSH | 正常 |
| RDP | 待检查 |

```sh
df -h
ss -lntp
```
''';
      final capture = await pump(
        tester,
        size: const Size(800, 600),
        connect: FakeAiConnect((_) => openAiReply(reply)),
      );
      await configure(tester);
      await tester.tap(find.byKey(const ValueKey('agent-toggle')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('agent-input')),
        '**保留我的原文**',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('agent-send')));
      await tester.pumpAndSettle();
      expect(find.text('检查结果'), findsOneWidget);
      expect(find.byType(Table), findsOneWidget);
      expect(
        tester.widget<AgentCodeBlock>(find.byType(AgentCodeBlock)).code,
        'df -h\nss -lntp',
      );
      final scrollable = tester.state<ScrollableState>(
        find
            .descendant(
              of: find.byKey(const ValueKey('agent-messages')),
              matching: find.byWidgetPredicate(
                (widget) =>
                    widget is Scrollable &&
                    widget.axisDirection == AxisDirection.down,
              ),
            )
            .first,
      );
      await captureWidget(
        tester,
        capture,
        'agent-markdown-bottom-${dark ? 'dark' : 'light'}',
      );
      scrollable.position.jumpTo(0);
      await tester.pumpAndSettle();
      expect(messageText('**保留我的原文**'), findsOneWidget);
      await captureWidget(
        tester,
        capture,
        'agent-markdown-top-${dark ? 'dark' : 'light'}',
      );
      final agent = Get.find<AgentController>();
      final saved = agent.currentConversationId.value!;
      await tester.tap(find.byKey(const ValueKey('agent-new-chat')));
      await tester.pumpAndSettle();
      expect(await agent.openConversation(saved), isTrue);
      await tester.pumpAndSettle();
      expect(find.text('检查结果'), findsOneWidget);
      expect(find.byType(Table), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('设置创建模型后聊天可发送，左右收缩保留输入和聊天，拖动保存宽度', (tester) async {
    final key = await pump(
      tester,
      connect: FakeAiConnect(
        (_) => openAiReply('Use a separate SFTP tab.\n```sh\ndf -h\n```'),
      ),
    );
    await configure(tester);
    await tester.tap(find.byKey(const ValueKey('agent-toggle')).first);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('agent-panel')).hitTestable(),
      findsOneWidget,
    );
    final input = find.byKey(const ValueKey('agent-input'));
    await tester.enterText(input, 'Explain SFTP');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('agent-send')));
    await tester.pumpAndSettle();
    expect(messageText('Explain SFTP'), findsOneWidget);
    final title = find.byKey(const ValueKey('agent-conversation-title'));
    expect(tester.widget<Text>(title).data, 'Explain SFTP');
    expect(find.byType(AgentCodeBlock), findsOneWidget);
    await tester.enterText(input, 'Unsent draft');
    final width = tester
        .getSize(find.byKey(const ValueKey('agent-panel')))
        .width;
    await tester.dragFrom(
      tester.getRect(find.byType(Workspace)).centerRight,
      const Offset(-60, 0),
    );
    await tester.pumpAndSettle();
    expect(
      Get.find<AiSettingsController>().state.value.panelWidth,
      greaterThan(width),
    );
    await captureWidget(tester, key, 'agent-workspace');
    await tester.tap(findAppIconButton('收起 Agent'));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('agent-panel')).hitTestable(),
      findsNothing,
    );
    await captureWidget(tester, key, 'agent-collapsed');
    await tester.tap(find.byKey(const ValueKey('agent-toggle')).first);
    await tester.pumpAndSettle();
    expect(
      tester.widget<AppTextFormField>(input).controller.text,
      'Unsent draft',
    );
    expect(messageText('Explain SFTP'), findsOneWidget);
    expect(tester.widget<Text>(title).data, 'Explain SFTP');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('输入框支持切换模型并缓存模型列表，可在 AI 设置重新拉取，并可选择思考强度', (tester) async {
    var modelFetchCount = 0;
    final connect = FakeAiConnect(
      (_) => openAiReply('OK'),
      getHandler: (_) {
        modelFetchCount++;
        return Response<dynamic>(
          statusCode: 200,
          body: {
            'data': modelFetchCount == 1
                ? [
                    {'id': 'api-beta'},
                    {'id': 'api-alpha'},
                  ]
                : [
                    {
                      'id': 'api-gamma',
                      'supported_reasoning_efforts': ['low', 'high'],
                    },
                    {'id': 'api-beta'},
                  ],
          },
        );
      },
    );
    final capture = await pump(tester, connect: connect);
    await configure(tester);
    await tester.tap(find.byKey(const ValueKey('agent-toggle')));
    await tester.pumpAndSettle();
    final agent = Get.find<AgentController>();
    expect(agent.currentModel!.model, 'test-model');
    expect(modelFetchCount, 0);
    expect(find.byKey(const ValueKey('agent-model-select')), findsOneWidget);
    expect(find.byKey(const ValueKey('agent-model-name')), findsOneWidget);
    expect(find.byKey(const ValueKey('agent-model-refresh')), findsNothing);
    final title = tester.getRect(find.text('AI助手').first);
    final addContext = find.byKey(const ValueKey('agent-add-context'));
    final modelSelect = find.byKey(const ValueKey('agent-model-select'));
    final reasoningSelect = find.byKey(
      const ValueKey('agent-reasoning-select'),
    );
    final accessSelect = find.byKey(const ValueKey('agent-access-select'));
    final input = find.descendant(
      of: find.byKey(const ValueKey('agent-input')),
      matching: find.byType(shadcn.TextField),
    );
    expect(
      tester.getRect(input).contains(tester.getCenter(modelSelect)),
      isTrue,
    );
    expect(tester.getRect(modelSelect).top, greaterThan(title.bottom));
    // 模型选择器位于「+」与思考模式之间，且整行保持单行紧密排列不换行。
    final addRect = tester.getRect(addContext);
    final modelRect = tester.getRect(modelSelect);
    final reasoningRect = tester.getRect(reasoningSelect);
    final accessRect = tester.getRect(accessSelect);
    expect(addRect.right, lessThanOrEqualTo(modelRect.left));
    expect(modelRect.right, lessThanOrEqualTo(reasoningRect.left));
    expect(reasoningRect.right, lessThanOrEqualTo(accessRect.left));
    expect(
      (addRect.center.dy - modelRect.center.dy).abs(),
      lessThanOrEqualTo(4),
    );
    expect(
      (modelRect.center.dy - reasoningRect.center.dy).abs(),
      lessThanOrEqualTo(4),
    );
    expect(
      (reasoningRect.center.dy - accessRect.center.dy).abs(),
      lessThanOrEqualTo(4),
    );
    expect(
      tester
          .widget<Text>(find.byKey(const ValueKey('agent-model-name')))
          .overflow,
      TextOverflow.ellipsis,
    );
    expect(
      find.byKey(const ValueKey('agent-history')).hitTestable(),
      findsOneWidget,
    );

    // 首次点击输入框模型选择器：懒加载一次并缓存，可切换到 api-beta。
    await tester.tap(modelSelect);
    await pumpModelOptions(tester);
    expect(modelFetchCount, 1);
    expect(find.byKey(const ValueKey('agent-model-popover')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('agent-model-open-settings')),
      findsNothing,
    );
    expect(find.text('api-alpha').hitTestable(), findsOneWidget);
    expect(find.text('api-beta').hitTestable(), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('agent-model-option-api-beta')));
    await tester.pumpAndSettle();
    expect(agent.currentModel!.model, 'api-beta');
    expect(
      Get.find<AiSettingsController>().state.value.apiConfig!.model,
      'api-beta',
    );
    expect(
      Get.find<AiSettingsController>().state.value.apiConfig!.cachedModels,
      ['api-alpha', 'api-beta'],
    );

    // 输入框聚焦状态下再次打开模型选择器：直接读取缓存，且未选中项不继承输入框的悬停底色。
    final editable = find.descendant(
      of: input,
      matching: find.byType(EditableText),
    );
    await tester.tap(editable);
    await tester.pumpAndSettle();
    expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isTrue);
    await tester.tap(modelSelect);
    await pumpModelOptions(tester);
    expect(modelFetchCount, 1);
    expect(find.text('api-alpha').hitTestable(), findsOneWidget);
    final unselectedOption = find.byKey(
      const ValueKey('agent-model-option-api-alpha'),
    );
    final selectedOption = find.byKey(
      const ValueKey('agent-model-option-api-beta'),
    );
    final unselectedStates = shadcn.Data.maybeOf<shadcn.WidgetStatesData>(
      tester.element(unselectedOption),
    )?.states;
    expect(unselectedStates?.contains(WidgetState.hovered) ?? false, isFalse);
    final unselectedBox = tester.widget<shadcn.OverflowDecoratedBox>(
      find.descendant(
        of: unselectedOption,
        matching: find.byType(shadcn.OverflowDecoratedBox),
      ),
    );
    final selectedBox = tester.widget<shadcn.OverflowDecoratedBox>(
      find.descendant(
        of: selectedOption,
        matching: find.byType(shadcn.OverflowDecoratedBox),
      ),
    );
    final unselectedColor = (unselectedBox.decoration as BoxDecoration).color;
    final selectedColor = (selectedBox.decoration as BoxDecoration).color;
    expect(unselectedColor, isNot(selectedColor));
    expect(unselectedColor?.a ?? 0, 0);
    expect(selectedColor?.a ?? 0, greaterThan(0));

    // 从 Agent 顶部进入 AI 设置重新拉取模型列表，立即刷新缓存。
    await tester.tap(selectedOption);
    await tester.pumpAndSettle();
    await tester.tap(agentSettingsButton());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('ai-model-refresh')));
    await pumpModelOptions(tester);
    expect(modelFetchCount, 2);
    // 先关闭 AutoComplete 候选层，再关闭设置标签（不点击保存）。
    await tester.tap(find.text('api-gamma').hitTestable());
    await tester.pumpAndSettle();
    await closeSettingsTab(tester);
    expect(find.byKey(const ValueKey('settings-tabs')), findsNothing);

    // 重新打开输入框模型选择器：已看到新拉取的 api-gamma，且无额外请求。
    await tester.tap(modelSelect);
    await pumpModelOptions(tester);
    expect(modelFetchCount, 2);
    expect(find.text('api-gamma').hitTestable(), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey('agent-model-option-api-gamma')),
    );
    await tester.pumpAndSettle();
    expect(agent.currentModel!.model, 'api-gamma');

    final reasoning = find.byKey(const ValueKey('agent-reasoning-select'));
    expect(tester.getRect(input).contains(tester.getCenter(reasoning)), isTrue);
    await tester.tap(reasoning);
    await pumpModelOptions(tester);
    expect(find.text('最高').hitTestable(), findsNothing);
    expect(find.text('中').hitTestable(), findsNothing);
    expect(find.text('低').hitTestable(), findsOneWidget);
    expect(agent.currentModel!.cachedReasoning['api-gamma']!.efforts, {
      AiReasoningEffort.low,
      AiReasoningEffort.high,
    });
    await captureWidget(tester, capture, 'agent-reasoning-options');
    await tester.tap(find.text('高').hitTestable());
    await tester.pumpAndSettle();
    expect(find.text('高').hitTestable(), findsOneWidget);
    await tester.enterText(
      find.byKey(const ValueKey('agent-input')),
      'Think about SSH',
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('agent-send')));
    await tester.pumpAndSettle();
    expect(connect.requests.last.body['model'], 'api-gamma');
    expect(connect.requests.last.body['reasoning_effort'], 'high');
    await captureWidget(tester, capture, 'agent-model-reasoning');
    // 窄窗口 + 超长模型名称时仍单行展示不换行，由模型名称省略号截断。
    await agent.selectActiveModel(
      'deepseek-v4.1-flash-ultra-long-preview-edition-20261124',
    );
    tester.view.physicalSize = const Size(800, 600);
    await tester.pumpAndSettle();
    final narrowAdd = tester.getRect(addContext);
    final narrowModel = tester.getRect(modelSelect);
    final narrowReasoning = tester.getRect(reasoningSelect);
    final narrowAccess = tester.getRect(accessSelect);
    final narrowSend = tester.getRect(find.byKey(const ValueKey('agent-send')));
    expect(narrowAdd.right, lessThanOrEqualTo(narrowModel.left));
    expect(narrowModel.right, lessThanOrEqualTo(narrowReasoning.left));
    expect(narrowReasoning.right, lessThanOrEqualTo(narrowAccess.left));
    expect(narrowAccess.right, lessThanOrEqualTo(narrowSend.left));
    expect(
      (narrowModel.center.dy - narrowReasoning.center.dy).abs(),
      lessThanOrEqualTo(4),
    );
    expect(
      (narrowReasoning.center.dy - narrowAccess.center.dy).abs(),
      lessThanOrEqualTo(4),
    );
    expect(narrowModel.width, lessThan(180));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('历史打开乱序完成时只切换到最后一次选择，返回后忽略迟到的读取', (tester) async {
    final history = _DelayedAgentHistory();
    for (final id in ['first', 'second']) {
      history.items[id] = AgentConversation(
        id: id,
        title: id,
        createdAt: DateTime(2026),
        updatedAt: DateTime(2026),
        model: 'test-model',
        messages: const [],
        turns: const [],
      );
    }
    await pump(tester, history: history);
    await tester.tap(find.byKey(const ValueKey('agent-toggle')).first);
    await tester.pumpAndSettle();
    final agent = Get.find<AgentController>();
    Future<void> open(String key) async {
      await tester.tap(find.byKey(ValueKey('agent-history-open-$key')));
      await tester.pump();
    }

    final historyButton = find.byKey(const ValueKey('agent-history'));
    await tester.tap(historyButton);
    await tester.pumpAndSettle();
    await open('first');
    await open('second');
    expect(history.reads.keys, ['first', 'second']);
    history.reads['second']!.complete(history.items['second']);
    await tester.pumpAndSettle();
    history.reads['first']!.completeError(StateError('stale'));
    await tester.pumpAndSettle();
    expect(agent.currentConversationId.value, 'second');
    expect(agent.historyError.value, isNull);
    await tester.tap(historyButton);
    await tester.pumpAndSettle();
    await open('first');
    await tester.tap(find.byKey(const ValueKey('agent-history-back')));
    await tester.pumpAndSettle();
    history.reads['first']!.complete(history.items['first']);
    await tester.pumpAndSettle();
    expect(agent.currentConversationId.value, 'second');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final english in [false, true]) {
    testWidgets('历史对话可找回续聊和删除，800×600 ${english ? '英文' : '中文'}布局', (
      tester,
    ) async {
      final connect = FakeAiConnect((_) => openAiReply('Saved reply'));
      final capture = await pump(
        tester,
        connect: connect,
        size: const Size(800, 600),
      );
      await configure(tester);
      if (english) {
        unawaited(Get.updateLocale(const Locale('en', 'US')));
        await tester.pumpAndSettle();
      }
      await tester.tap(find.byKey(const ValueKey('agent-toggle')));
      await tester.pumpAndSettle();
      final agent = Get.find<AgentController>();
      await tester.enterText(
        find.byKey(const ValueKey('agent-input')),
        'First saved chat',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('agent-send')));
      await tester.pumpAndSettle();
      final first = agent.currentConversationId.value!;
      await tester.tap(find.byKey(const ValueKey('agent-new-chat')));
      await tester.pumpAndSettle();
      expect(agent.entries, isEmpty);
      await tester.enterText(
        find.byKey(const ValueKey('agent-input')),
        'Second saved chat',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('agent-send')));
      await tester.pumpAndSettle();
      final second = agent.currentConversationId.value!;
      final input = find.byKey(const ValueKey('agent-input'));
      await tester.enterText(input, 'Unsent draft');
      await tester.tap(find.byKey(const ValueKey('agent-history')));
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('Unsent draft').hitTestable(), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('agent-history')));
      await tester.pumpAndSettle();
      expect(find.text('First saved chat').hitTestable(), findsOneWidget);
      expect(find.text('Second saved chat').hitTestable(), findsOneWidget);
      final back = find.byKey(const ValueKey('agent-history-back'));
      expect(back.hitTestable(), findsOneWidget);
      await captureWidget(
        tester,
        capture,
        'agent-history-${english ? 'en' : 'zh'}',
      );
      await tester.tap(find.byKey(ValueKey('agent-history-open-$first')));
      await tester.pumpAndSettle();
      expect(agent.currentConversationId.value, first);
      expect(agent.entries.first.text, 'First saved chat');
      await tester.enterText(
        find.byKey(const ValueKey('agent-input')),
        'Continue saved chat',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('agent-send')));
      await tester.pumpAndSettle();
      expect(
        jsonEncode(connect.requests.last.body),
        contains('First saved chat'),
      );
      expect(
        jsonEncode(connect.requests.last.body),
        isNot(contains('Second saved chat')),
      );
      await tester.tap(find.byKey(const ValueKey('agent-history')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey('agent-history-delete-$first')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('agent-history-confirm-delete')),
      );
      await tester.pumpAndSettle();
      expect(agent.currentConversationId.value, isNull);
      expect(agent.entries, isEmpty);
      expect(find.byKey(ValueKey('agent-history-open-$first')), findsNothing);
      await tester.tap(find.byKey(ValueKey('agent-history-delete-$second')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('agent-history-confirm-delete')),
      );
      await tester.pumpAndSettle();
      expect(
        find.text(english ? 'No chat history yet' : '暂无历史对话'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await tester.tap(back);
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('插入排队消息前的回复，保持原有活动组展开且不展开新组', (tester) async {
    await pump(tester);
    await tester.tap(find.byKey(const ValueKey('agent-toggle')).first);
    await tester.pumpAndSettle();
    final entries = Get.find<AgentController>().entries;
    entries.addAll([
      AgentEntry(AgentEntryKind.user, 'first'),
      AgentEntry(AgentEntryKind.tool, 'first tool'),
      AgentEntry(AgentEntryKind.tool, 'continued'),
      AgentEntry(AgentEntryKind.user, 'queued'),
    ]);
    await tester.pumpAndSettle();
    final toggle = find.byKey(const ValueKey('agent-activity-timeline-toggle'));
    expect(toggle, findsOneWidget);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.text('continued'), findsOneWidget);
    entries.insertAll(1, [
      AgentEntry(AgentEntryKind.tool, 'new tool'),
      AgentEntry(AgentEntryKind.assistant, 'reply'),
    ]);
    await tester.pumpAndSettle();
    expect(toggle, findsNWidgets(2));
    expect(find.text('new tool'), findsNothing);
    expect(find.text('first tool'), findsOneWidget);
    expect(find.text('continued'), findsOneWidget);
    await tester.tap(toggle.first);
    await tester.pumpAndSettle();
    expect(find.text('new tool'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Agent 每轮收起中途说明，保留最终回复、用时和各时间线开关', (tester) async {
    await pump(tester, size: const Size(1280, 1000));
    await tester.tap(find.byKey(const ValueKey('agent-toggle')));
    await tester.pumpAndSettle();
    final entries = Get.find<AgentController>().entries;
    final first = AgentEntry(
      AgentEntryKind.user,
      '检查会话',
      requestState: AgentRequestState.running,
      turnElapsedMs: const Duration(
        days: 1,
        hours: 2,
        minutes: 3,
        seconds: 4,
      ).inMilliseconds,
    );
    final answer = AgentEntry(
      AgentEntryKind.assistant,
      '检查结果',
      requestState: AgentRequestState.running,
    );
    final next = AgentEntry(
      AgentEntryKind.user,
      '检查磁盘',
      requestState: AgentRequestState.queued,
      turnElapsedMs: 65000,
    );
    entries.addAll([
      first,
      AgentEntry(AgentEntryKind.reasoning, '先确认目标会话'),
      AgentEntry(AgentEntryKind.tool, '第一步'),
      AgentEntry(AgentEntryKind.assistant, '已确认目标'),
      AgentEntry(AgentEntryKind.tool, '第二步'),
      answer,
      next,
    ]);
    await tester.pumpAndSettle();
    final toggle = find.byKey(const ValueKey('agent-activity-timeline-toggle'));
    final process = find.byKey(const ValueKey('agent-process-toggle'));
    final thought = find.text('先确认目标会话', findRichText: true);
    final body = find.byType(AgentMessageBody).last;
    final streamingState = tester.state(body);
    final progress = find.text('已确认目标');
    expect(progress, findsOneWidget);
    expect(process, findsOneWidget);
    expect(find.text('用时 1 天 2 小时 3 分 4 秒'), findsOneWidget);
    expect(find.text('思考中'), findsNothing);
    expect(toggle, findsNWidgets(2));
    expect(thought, findsNothing);
    expect(find.text('第一步'), findsNothing);
    expect(find.text('第二步'), findsNothing);
    await tester.tap(toggle.first);
    await tester.pumpAndSettle();
    expect(thought, findsOneWidget);
    expect(find.text('第一步'), findsOneWidget);
    expect(find.text('第二步'), findsNothing);
    expect(tester.widget<AgentMessageBody>(body).streaming, isTrue);
    await tester.tap(process);
    await tester.pumpAndSettle();
    expect(toggle, findsNothing);
    expect(thought, findsNothing);
    expect(progress, findsNothing);
    expect(find.byType(AgentMessageBody), findsOneWidget);
    expect(tester.state(body), same(streamingState));
    await tester.tap(process);
    await tester.pumpAndSettle();
    expect(toggle, findsNWidgets(2));
    expect(thought, findsOneWidget);
    expect(progress, findsOneWidget);

    // 最后一段文字已在列表中，完成时不会再追加消息，也可能直接开始下一轮。
    answer.requestState.value = AgentRequestState.completed;
    first.requestState.value = AgentRequestState.completed;
    next.requestState.value = AgentRequestState.running;
    await tester.pumpAndSettle();
    expect(process, findsOneWidget);
    expect(find.text('用时 1 天 2 小时 3 分 4 秒'), findsOneWidget);
    expect(find.text('思考中'), findsNothing);
    expect(toggle, findsNothing);
    expect(thought, findsNothing);
    expect(find.text('第一步'), findsNothing);
    expect(find.text('第二步'), findsNothing);
    expect(progress, findsNothing);
    expect(find.text('检查结果'), findsOneWidget);
    expect(tester.state(body), same(streamingState));
    await tester.tap(process);
    await tester.pumpAndSettle();
    expect(toggle, findsNWidgets(2));
    expect(thought, findsOneWidget);
    expect(find.text('第一步'), findsOneWidget);
    expect(find.text('第二步'), findsNothing);
    expect(progress, findsOneWidget);
    expect(
      tester.getTopLeft(progress).dy,
      greaterThan(tester.getBottomLeft(toggle.first).dy),
    );
    expect(
      tester.getBottomLeft(progress).dy,
      lessThan(tester.getTopLeft(toggle.last).dy),
    );
    await tester.tap(toggle.last);
    await tester.pumpAndSettle();
    expect(find.text('第二步'), findsOneWidget);

    entries.addAll([
      AgentEntry(AgentEntryKind.tool, '磁盘用量'),
      AgentEntry(AgentEntryKind.assistant, '空间充足'),
    ]);
    await tester.pumpAndSettle();
    expect(process, findsNWidgets(2));
    expect(find.text('用时 1 分 5 秒'), findsOneWidget);
    expect(find.text('思考中'), findsNothing);
    expect(find.text('用时 1 天 2 小时 3 分 4 秒'), findsOneWidget);
    expect(toggle, findsNWidgets(3));
    await tester.tap(toggle.last);
    await tester.pumpAndSettle();
    expect(find.text('磁盘用量'), findsOneWidget);
    next.requestState.value = AgentRequestState.completed;
    await tester.pumpAndSettle();
    expect(find.text('用时 1 分 5 秒'), findsOneWidget);
    expect(find.text('思考中'), findsNothing);
    expect(toggle, findsNWidgets(2));
    expect(find.text('磁盘用量'), findsNothing);
    expect(find.text('空间充足'), findsOneWidget);
    expect(thought, findsOneWidget);
    expect(progress, findsOneWidget);
    await tester.tap(process.first);
    await tester.pumpAndSettle();
    expect(thought, findsNothing);
    expect(progress, findsNothing);
    expect(find.text('检查结果'), findsOneWidget);
    expect(find.text('空间充足'), findsOneWidget);
    expect(toggle, findsNothing);
    await tester.tap(process.last);
    await tester.pumpAndSettle();
    expect(find.text('磁盘用量'), findsOneWidget);
    expect(thought, findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Agent 无边框过程标题适配窄窗时长、旧记录及中英文', (tester) async {
    final capture = await pump(tester, size: const Size(800, 600));
    await tester.tap(find.byKey(const ValueKey('agent-toggle')));
    await tester.pumpAndSettle();
    final entries = Get.find<AgentController>().entries;
    for (final (ms, expected) in [
      (null, '执行过程'),
      (0, '用时不足 1 秒'),
      (999, '用时不足 1 秒'),
      (1000, '用时 1 秒'),
      (59999, '用时 59 秒'),
      (60000, '用时 1 分 0 秒'),
      (3600000, '用时 1 小时 0 分 0 秒'),
      (86400000, '用时 1 天 0 小时 0 分 0 秒'),
      (93784000, '用时 1 天 2 小时 3 分 4 秒'),
    ]) {
      entries.assignAll([
        AgentEntry(
          AgentEntryKind.user,
          '检查内核版本',
          requestState: AgentRequestState.completed,
          turnElapsedMs: ms,
        ),
        AgentEntry(AgentEntryKind.tool, '巡检记录'),
        AgentEntry(AgentEntryKind.assistant, '检查完成'),
      ]);
      await tester.pumpAndSettle();
      expect(find.text(expected), findsOneWidget, reason: 'ms=$ms');
      expect(find.text('巡检记录'), findsNothing);
      expect(find.text('检查完成'), findsOneWidget);
    }
    await captureWidget(tester, capture, 'agent-duration-days');
    unawaited(Get.updateLocale(const Locale('en', 'US')));
    await tester.pumpAndSettle();
    expect(find.text('Elapsed 1 d 2 h 3 m 4 s'), findsOneWidget);
    unawaited(Get.updateLocale(const Locale('zh', 'TW')));
    await tester.pumpAndSettle();
    expect(find.text('用時 1 天 2 小時 3 分 4 秒'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('大模型目录按需展示，搜索末项后切换并保留缓存', (tester) async {
    await pump(tester, size: const Size(800, 600));
    await configure(tester);
    final settings = Get.find<AiSettingsController>();
    final models = [for (var i = 0; i < 512; i++) 'cached-model-$i'];
    await settings.updateCachedModels(
      settings.state.value.apiConfig!.id,
      models,
    );
    await tester.tap(find.byKey(const ValueKey('agent-toggle')).first);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('agent-model-select')));
    await pumpModelOptions(tester);
    final search = find.byKey(const ValueKey('agent-model-search'));
    final last = find.byKey(
      const ValueKey('agent-model-option-cached-model-511'),
    );
    expect(last, findsNothing);
    await tester.enterText(search, 'unavailable');
    await pumpModelOptions(tester);
    expect(find.text('没有匹配的模型'), findsOneWidget);
    await tester.enterText(search, '  MODEL-511  ');
    await pumpModelOptions(tester);
    await tester.tap(last.hitTestable());
    await tester.pumpAndSettle();
    expect(settings.state.value.apiConfig!.model, models.last);
    expect(settings.state.value.apiConfig!.cachedModels, models);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('系统退出请求会停止当前请求并完成对话保存', (tester) async {
    final response = Completer<Response<dynamic>>();
    await pump(tester, connect: FakeAiConnect((_) => response.future));
    await configure(tester);
    await tester.tap(find.byKey(const ValueKey('agent-toggle')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('agent-input')),
      'Save before exit',
    );
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('agent-send')));
    await tester.pump();
    final agent = Get.find<AgentController>();
    expect(agent.busy.value, isTrue);
    final exit = tester.binding.handleRequestAppExit();
    await tester.pumpAndSettle();
    expect(await exit, ui.AppExitResponse.exit);
    expect(agent.busy.value, isFalse);
    expect(agent.conversations.single.title, 'Save before exit');
    expect(agent.conversations.single.messageCount, 1);
    response.complete(openAiReply('Late exit response'));
    await tester.pumpAndSettle();
    expect(agent.entries, hasLength(1));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final english in [false, true]) {
    testWidgets('会话 Popover ${english ? '英文' : '中文'}支持末项滚动定位、RDP 和快速重新打开', (
      tester,
    ) async {
      final capture = await pump(tester, size: const Size(800, 600));
      await configure(tester);
      if (english) {
        unawaited(Get.updateLocale(const Locale('en')));
        await tester.pumpAndSettle();
      }
      final sessions = Get.find<SessionController>();
      sessions.sessions.addAll([
        for (var i = 0; i < 9; i++)
          Session(
            id: 'ssh-$i',
            host: Host(id: 'ssh-$i', name: 'Server $i', hostname: '$i.test'),
            phase: SessionPhase.ready,
            engineSession: _SshSession(),
            terminal: Terminal(onOutput: (_) {}),
          ),
        const Session(
          id: 'rdp',
          kind: SessionKind.remoteDesktop,
          phase: SessionPhase.ready,
          host: Host(
            id: 'rdp',
            name: 'Windows desktop',
            hostname: 'desktop.test',
            serviceType: ServiceType.rdp,
            port: 3389,
          ),
        ),
      ]);
      sessions.activeSessionId.value = 'ssh-0';
      await tester.tap(find.byKey(const ValueKey('agent-toggle')).first);
      // 候选专用 RDP 快照未挂真实桌面，后台占位动画持续调度帧。
      await pumpModelOptions(tester);
      final input = find.byKey(const ValueKey('agent-input'));
      final popover = find.byKey(const ValueKey('agent-mention-popover'));
      final last = find.byKey(const ValueKey('agent-mention-rdp'));
      await tester.enterText(input, '@');
      await pumpModelOptions(tester);
      expect(last.hitTestable(), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await pumpModelOptions(tester);
      expect(last.hitTestable(), findsOneWidget);
      expect(tester.widget<shadcn.SelectedButton>(last).value, isTrue);
      expect(
        find
            .text('Windows desktop · ${english ? 'Remote desktop' : '远程桌面'}')
            .hitTestable(),
        findsOneWidget,
      );
      await captureWidget(
        tester,
        capture,
        'agent-mention-scroll-${english ? 'en' : 'zh'}',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await pumpModelOptions(tester);
      expect(
        find.byKey(const ValueKey('agent-mention-ssh-0')).hitTestable(),
        findsOneWidget,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await pumpModelOptions(tester);
      expect(popover, findsNothing);
      await tester.pump();
      expect(popover, findsNothing);
      await tester.enterText(input, '@Windows');
      await pumpModelOptions(tester);
      expect(popover, findsNothing);
      await tester.enterText(input, '');
      await tester.enterText(input, '@Windows');
      await pumpModelOptions(tester);
      expect(popover, findsOneWidget);
      expect(last.hitTestable(), findsOneWidget);
      // 关闭动画尚未结束时再打开，也不复用旧弹层的 GlobalKey。
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      await tester.enterText(input, '@Windows @desktop.test');
      await pumpModelOptions(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await pumpModelOptions(tester);
      final agent = Get.find<AgentController>();
      expect(agent.selectedSessions.single.id, 'rdp');
      expect(agent.entries, isEmpty);
      // 曾经按 Escape 关闭过相同查询，完成选择后再次输入 @ 仍可打开。
      await tester.enterText(input, '@');
      await pumpModelOptions(tester);
      expect(popover, findsOneWidget);
      expect(tester.getSize(popover).width, 300);
      await captureWidget(
        tester,
        capture,
        'agent-mention-group-${english ? 'en' : 'zh'}',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await pumpModelOptions(tester);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final platform in [
    TargetPlatform.macOS,
    TargetPlatform.windows,
    TargetPlatform.linux,
  ]) {
    testWidgets('$platform Agent 独立于主区域，滑动收放且窗口按钮位置不变', (tester) async {
      final key = await pump(tester, platform: platform);
      final viewport = find.byKey(const ValueKey('agent-sidebar-viewport'));
      final workspace = find.byType(Workspace);
      final panel = find.byKey(const ValueKey('agent-panel'));
      final closedBounds = tester.getRect(workspace);
      final windowButtons = platform == TargetPlatform.macOS
          ? null
          : tester.getRect(find.byType(WindowButtons));
      final agentButtonBounds = tester.getRect(
        find.byKey(const ValueKey('agent-toggle')),
      );
      final settingsButtonBounds = tester.getRect(
        find.byKey(const ValueKey('app-settings-button')),
      );
      expect(tester.getSize(viewport).width, 0);
      final projectsButtonBounds = tester.getRect(
        find.byKey(const ValueKey('open-code-projects')),
      );
      final transferButtonBounds = tester.getRect(
        find.byKey(const ValueKey('open-file-transfer')),
      );
      expect(agentButtonBounds.right, projectsButtonBounds.left);
      expect(projectsButtonBounds.right, transferButtonBounds.left);
      expect(transferButtonBounds.right, settingsButtonBounds.left);
      expect(
        settingsButtonBounds.right,
        windowButtons?.left ??
            tester.view.physicalSize.width -
                AppTheme.macWindowToolbarRightInset,
      );

      await tester.tap(findAppIconButton('AI Agent'));
      await tester.pump();
      await tester.pump(AppTheme.sidebarTransitionDuration ~/ 2);
      final openingWidth = tester.getSize(viewport).width;
      final panelWidth = tester.getSize(panel).width;
      expect(openingWidth, greaterThan(0));
      expect(openingWidth, lessThan(panelWidth));
      expect(tester.getSize(panel).width, panelWidth);
      expect(tester.getRect(workspace).right, lessThan(closedBounds.right));
      await captureWidget(tester, key, 'agent-slide-opening-${platform.name}');
      await tester.pumpAndSettle();

      final openedBounds = tester.getRect(workspace);
      final openedWidth = tester.getSize(viewport).width;
      expect(openedBounds.left, closedBounds.left);
      expect(openedBounds.top, closedBounds.top);
      expect(openedBounds.bottom, closedBounds.bottom);
      expect(openedBounds.right, tester.getRect(viewport).left);
      expect(tester.getRect(panel).top, AppTheme.windowHeaderHeight);
      final collapse = find.byKey(const ValueKey('agent-toggle'));
      expect(tester.getRect(collapse), agentButtonBounds);
      expect(
        tester.getRect(find.byKey(const ValueKey('open-file-transfer'))),
        transferButtonBounds,
      );
      expect(
        find.descendant(of: collapse, matching: findAppIcon(AppIcons.bot)),
        findsOneWidget,
      );
      expect(
        find.ancestor(of: panel, matching: find.byType(Workspace)),
        findsNothing,
      );
      expect(
        find.ancestor(of: panel, matching: find.byType(shadcn.TabPane<String>)),
        findsNothing,
      );
      if (windowButtons != null) {
        expect(tester.getRect(find.byType(WindowButtons)), windowButtons);
      }
      await captureWidget(tester, key, 'agent-independent-${platform.name}');

      await tester.tap(findAppIconButton('收起 Agent'));
      await tester.pump();
      await tester.pump(AppTheme.sidebarTransitionDuration ~/ 2);
      expect(tester.getSize(viewport).width, greaterThan(0));
      expect(tester.getSize(viewport).width, lessThan(openedWidth));
      expect(tester.getSize(panel).width, panelWidth);
      expect(tester.getRect(workspace).right, greaterThan(openedBounds.right));
      if (windowButtons != null) {
        expect(tester.getRect(find.byType(WindowButtons)), windowButtons);
      }
      await tester.pumpAndSettle();
      expect(tester.getSize(viewport).width, 0);
      expect(tester.getRect(workspace), closedBounds);
      expect(findAppIconButton('AI Agent').hitTestable(), findsOneWidget);
      expect(panel.hitTestable(), findsNothing);
      await tester.tap(find.byKey(const ValueKey('sidebar-toggle')));
      await tester.pumpAndSettle();
      expect(
        tester.getRect(find.byKey(const ValueKey('sidebar-toggle'))).left,
        platform == TargetPlatform.macOS ? AppTheme.macWindowControlsWidth : 0,
      );
      await captureWidget(
        tester,
        key,
        'header-both-collapsed-${platform.name}',
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('$platform 800x600 Agent 展开及设置长表单按钮可见，中英文无溢出', (tester) async {
      final key = await pump(
        tester,
        size: const Size(800, 600),
        platform: platform,
        connect: FakeAiConnect(
          (_) => openAiReply('OK'),
          getHandler: (_) => const Response<dynamic>(
            statusCode: 200,
            body: {
              'data': [
                {'id': 'model-alpha'},
                {'id': 'model-beta'},
              ],
            },
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('agent-toggle')).first);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('agent-panel')).hitTestable(),
        findsOneWidget,
      );
      final workspace = tester.getRect(find.byType(Workspace));
      final rightBar = tester.getRect(
        find.byKey(const ValueKey('agent-sidebar-viewport')),
      );
      expect(workspace.right, rightBar.left);
      expect(
        workspace.width,
        greaterThanOrEqualTo(AppTheme.agentMinWorkspaceWidth),
      );
      expect(
        tester.getSize(find.byKey(const ValueKey('sidebar-viewport'))).width,
        0,
      );
      expect(Get.find<SettingsController>().sidebarState.value.visible, isTrue);
      await captureWidget(tester, key, 'agent-small-${platform.name}');
      await tester.tap(agentSettingsButton());
      await tester.pumpAndSettle();
      await captureWidget(tester, key, 'agent-settings-${platform.name}');
      await tester.ensureVisible(find.byKey(const ValueKey('ai-model-save')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('ai-model-save')).hitTestable(),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('ai-model-test')).hitTestable(),
        findsOneWidget,
      );
      await captureWidget(tester, key, 'agent-model-form-${platform.name}');
      await tapSettingsNav(tester, SettingsTab.general);
      await tester.tap(find.byType(shadcn.Select<Locale>));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.runAsync(() async {
        await tester.tap(find.text('English').last);
        await Future<void>.delayed(const Duration(milliseconds: 20));
      });
      await tester.pumpAndSettle();
      expect(find.text('General'), findsWidgets);
      expect(
        find.descendant(
          of: findSettingsNav(SettingsTab.ai),
          matching: find.text('AI'),
        ),
        findsOneWidget,
      );
      await tapSettingsNav(tester, SettingsTab.ai);
      await tester.enterText(
        find.byKey(const ValueKey('ai-model-url')),
        'https://api.test/v1',
      );
      await tester.ensureVisible(find.byKey(const ValueKey('ai-model-key')));
      await tester.enterText(
        find.byKey(const ValueKey('ai-model-key')),
        'test-key',
      );
      await tester.ensureVisible(find.byKey(const ValueKey('ai-model-id')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('ai-model-refresh')));
      await pumpModelOptions(tester);
      expect(find.text('model-alpha').hitTestable(), findsOneWidget);
      await captureWidget(
        tester,
        key,
        'ai-model-dropdown-small-en-${platform.name}',
      );
      await tester.tap(find.text('model-alpha').hitTestable());
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('ai-model-id')),
        'vendor/gpt-5.4',
      );
      await tester.ensureVisible(find.byKey(const ValueKey('ai-model-save')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('ai-model-save')).hitTestable(),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('ai-model-test')));
      await tester.pumpAndSettle();
      expect(
        find.text('AI model connected successfully').hitTestable(),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('ai-model-test')).hitTestable(),
        findsOneWidget,
      );
      await captureWidget(
        tester,
        key,
        'ai-model-test-small-en-${platform.name}',
      );
      await tester.tap(find.byKey(const ValueKey('ai-model-save')));
      await tester.pumpAndSettle();
      expect(
        Get.find<AiSettingsController>().state.value.selectedModel!.model,
        'vendor/gpt-5.4',
      );
      await closeSettingsTab(tester);
      expect(find.text('Operations and development'), findsOneWidget);
      expect(find.text('Remote code development'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('agent-reasoning-select')));
      await pumpModelOptions(tester);
      await tester.tap(find.text('Extra high').hitTestable());
      await tester.pumpAndSettle();
      expect(find.text('Extra high').hitTestable(), findsOneWidget);
      await captureWidget(
        tester,
        key,
        'agent-reasoning-small-en-${platform.name}',
      );
      await tester.tap(find.byKey(const ValueKey('agent-toggle')));
      await tester.pumpAndSettle();
      expect(
        tester.getSize(find.byKey(const ValueKey('sidebar-viewport'))).width,
        AppTheme.sidebarWidth,
      );
      expect(Get.find<SettingsController>().sidebarState.value.visible, isTrue);
      await tester.tap(find.byKey(const ValueKey('agent-toggle')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('sidebar-toggle')).hitTestable(),
      );
      await tester.pumpAndSettle();
      expect(
        tester
            .getSize(find.byKey(const ValueKey('agent-sidebar-viewport')))
            .width,
        0,
      );
      expect(
        tester.getSize(find.byKey(const ValueKey('sidebar-viewport'))).width,
        AppTheme.sidebarWidth,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('三栏的 Resizable 隐藏手柄和高亮，分别保存宽度且只挤占中间区域', (tester) async {
    await pump(tester, size: const Size(1400, 840));
    final settings = Get.find<SettingsController>();
    final ai = Get.find<AiSettingsController>();
    final left = find.byKey(const ValueKey('sidebar-viewport'));
    final center = find.byType(Workspace);
    final right = find.byKey(const ValueKey('agent-sidebar-viewport'));
    shadcn.ResizablePanel split(String key) =>
        tester.widget<shadcn.ResizablePanel>(find.byKey(ValueKey(key)));
    final toggle = find.byKey(const ValueKey('agent-toggle'));
    final sidebarToggle = find.byKey(const ValueKey('sidebar-toggle'));
    double width(Finder pane) => tester.getSize(pane).width;
    void checkLayout() {
      expect(tester.getRect(left).right, tester.getRect(center).left);
      expect(tester.getRect(center).right, tester.getRect(right).left);
      expect(
        width(center),
        greaterThanOrEqualTo(AppTheme.agentMinWorkspaceWidth),
      );
    }

    expect(split('agent-resizable').draggerThickness, 0);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    for (final panel in [
      split('sidebar-resizable'),
      split('agent-resizable'),
    ]) {
      expect(panel.dividerBuilder, isNull);
      expect(panel.draggerBuilder, isNull);
      expect(panel.draggerThickness, AppTheme.sidebarResizeWidth);
    }
    checkLayout();
    final initialRight = width(right);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(
      location: tester.getCenter(find.byKey(const ValueKey('open-workbench'))),
    );
    addTearDown(mouse.removePointer);
    await tester.pumpAndSettle();
    Future<void> resize(Offset edge, double delta) async {
      final origin = edge + const Offset(4, 95);
      await mouse.moveTo(origin);
      await tester.pumpAndSettle();
      expect(find.byType(shadcn.HorizontalResizableDragger), findsNothing);
      await mouse.down(origin);
      await mouse.moveBy(Offset(delta, 0));
      await tester.pump();
      expect(find.byType(shadcn.HorizontalResizableDragger), findsNothing);
      checkLayout();
      await mouse.up();
      await mouse.moveTo(const Offset(12, 800));
      await tester.pumpAndSettle();
      checkLayout();
    }

    await resize(tester.getRect(center).centerLeft, 300);
    expect(width(left), AppTheme.sidebarMaxWidth);
    expect(width(right), initialRight);
    expect(settings.sidebarState.value.width, width(left));
    await resize(tester.getRect(center).centerRight, -300);
    expect(width(center), AppTheme.agentMinWorkspaceWidth);
    expect(width(left), AppTheme.sidebarMaxWidth);
    expect(width(right), ai.state.value.panelWidth + AppTheme.agentResizeWidth);
    final savedRight = width(right);
    await resize(tester.getRect(center).centerLeft, -350);
    expect(width(left), AppTheme.sidebarMinWidth);
    expect(width(right), savedRight);
    await resize(tester.getRect(center).centerRight, 300);
    expect(width(right), AppTheme.agentMinWidth + AppTheme.agentResizeWidth);
    expect(width(left), AppTheme.sidebarMinWidth);

    await tester.tap(sidebarToggle);
    await tester.pumpAndSettle();
    expect(split('sidebar-resizable').draggerThickness, 0);
    expect(width(left), 0);
    expect(
      split('agent-resizable').draggerThickness,
      AppTheme.sidebarResizeWidth,
    );
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(split('agent-resizable').draggerThickness, 0);
    expect(width(center), 1400);
    await tester.tap(sidebarToggle);
    await tester.pumpAndSettle();
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    checkLayout();
    expect(width(left), AppTheme.sidebarMinWidth);
    expect(width(right), AppTheme.agentMinWidth + AppTheme.agentResizeWidth);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Agent 收起后主区域恢复全部宽度，窗口切换保留终端及聊天草稿', (tester) async {
    await pump(tester);
    final terminal = Terminal()..writeText('preserved terminal output');
    final sessions = Get.find<SessionController>();
    sessions.sessions.add(
      Session(
        id: 'preserve',
        host: const Host(id: 'preserve', name: 'Server', hostname: 'test'),
        phase: SessionPhase.ready,
        terminal: terminal,
      ),
    );
    sessions.activeSessionId.value = 'preserve';
    await tester.pumpAndSettle();
    final state = tester.state<TerminalViewState>(find.byType(TerminalView));
    expect(
      tester.getRect(find.byType(Workspace)).right,
      tester.getRect(find.byType(AgentWorkspace)).right,
    );
    expect(
      tester.getRect(find.byType(Workspace)).left,
      tester.getSize(find.byKey(const ValueKey('sidebar-viewport'))).width,
    );
    await tester.tap(find.byKey(const ValueKey('agent-toggle')).first);
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('agent-input')),
      'keep draft',
    );
    for (final size in [const Size(800, 600), const Size(1280, 800)]) {
      tester.view.physicalSize = size;
      await tester.pumpAndSettle();
      expect(
        tester.state<TerminalViewState>(find.byType(TerminalView)),
        same(state),
      );
      expect(
        tester.widget<TerminalView>(find.byType(TerminalView)).terminal,
        same(terminal),
      );
      expect(
        tester
            .widget<AppTextFormField>(find.byKey(const ValueKey('agent-input')))
            .controller
            .text,
        'keep draft',
      );
      await tester.tap(findAppIconButton('收起 Agent'));
      await tester.pumpAndSettle();
      expect(
        tester.getRect(find.byType(Workspace)).right,
        tester.getRect(find.byType(AgentWorkspace)).right,
      );
      expect(
        tester.getRect(find.byType(Workspace)).left,
        tester.getSize(find.byKey(const ValueKey('sidebar-viewport'))).width,
      );
      final pane = tester.widget<shadcn.TabPane<String>>(
        find.byType(shadcn.TabPane<String>),
      );
      expect(
        tester.getRect(find.byType(TerminalSidePanel)),
        tester.getRect(find.byWidget(pane.child)),
      );
      expect(
        tester.state<TerminalViewState>(find.byType(TerminalView)),
        same(state),
      );
      await tester.tap(find.byKey(const ValueKey('agent-toggle')));
      await tester.pumpAndSettle();
      expect(
        tester
            .widget<AppTextFormField>(find.byKey(const ValueKey('agent-input')))
            .controller
            .text,
        'keep draft',
      );
      expect(tester.takeException(), isNull);
    }
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('@ 大量同名会话和加号项目分组支持跨屏键盘导航，筛选后保留原序号和新连接', (tester) async {
    InMemoryBinding().dependencies();
    final agent = Get.find<AgentController>();
    final sessions = Get.find<SessionController>().sessions;
    final input = AgentInputController();
    final focus = FocusNode();
    addTearDown(input.dispose);
    addTearDown(focus.dispose);
    Session connection(int i) => Session(
      id: 's$i',
      host: Host(id: 'host$i', name: 'Server', hostname: 'node$i.test'),
      phase: SessionPhase.ready,
      engineSession: _SshSession(),
      terminal: Terminal(),
    );
    sessions.assignAll([
      for (var i = 0; i < 200; i++) connection(i),
      const Session(
        id: 'desktop',
        host: Host(
          id: 'd',
          name: 'Server',
          hostname: 'desktop.test',
          serviceType: ServiceType.rdp,
        ),
        kind: SessionKind.remoteDesktop,
        phase: SessionPhase.ready,
      ),
    ]);
    await tester.pumpWidget(
      ShadcnTestApp(
        home: Align(
          alignment: Alignment.bottomCenter,
          child: SizedBox(
            width: 320,
            child: AgentSessionInput(
              agent: agent,
              controller: input,
              focusNode: focus,
              modeControls: const SizedBox.shrink(),
              sendButton: const SizedBox.shrink(),
              onSend: () => fail('选择候选时不应发送'),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final field = find.byKey(const ValueKey('agent-input'));
    Future<void> type(String text) async {
      await tester.enterText(field, text);
      await pumpModelOptions(tester);
    }

    Future<void> navigate(LogicalKeyboardKey key, String id) async {
      await tester.sendKeyEvent(key);
      await pumpModelOptions(tester);
      final row = find.byKey(ValueKey('agent-mention-$id')).hitTestable();
      expect(tester.widget<shadcn.SelectedButton>(row).value, isTrue);
    }

    final workspace = Get.find<CodeProjectsController>();
    await workspace.ready;
    final targets = List.generate(
      60,
      (i) => CodeProject(
        id: CodeProject.randomId(),
        name: 'Project $i',
        hostId: 'host$i',
        address: 'node$i.test',
        selector:
            '/srv/very-long-project-directory/next/subdirectory/project-$i',
      ),
    );
    workspace.projects.assignAll(targets);
    await tester.tap(find.byKey(const ValueKey('agent-add-context')));
    await pumpModelOptions(tester);
    expect(find.text(targets.first.selector).hitTestable(), findsOneWidget);
    expect(find.text(targets.last.selector), findsNothing);
    await navigate(LogicalKeyboardKey.arrowUp, 'project-${targets.last.id}');
    await navigate(LogicalKeyboardKey.arrowDown, 's0');
    workspace.projects.removeLast();
    await pumpModelOptions(tester);
    await navigate(LogicalKeyboardKey.arrowUp, 'project-${targets[58].id}');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('agent-add-context')));
    await pumpModelOptions(tester);
    expect(find.text(targets.first.selector).hitTestable(), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await type('@');
    expect(
      find.byKey(const ValueKey('agent-mention-group-projects')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('agent-mention-s199')), findsNothing);
    await navigate(LogicalKeyboardKey.arrowUp, 'project-${targets[58].id}');
    await navigate(LogicalKeyboardKey.arrowDown, 's0');
    await type('@Server');
    expect(
      find.byKey(const ValueKey('agent-mention-group-projects')),
      findsNothing,
    );
    await navigate(LogicalKeyboardKey.arrowUp, 'desktop');
    await navigate(LogicalKeyboardKey.arrowDown, 's0');
    for (var i = 1; i <= 12; i++) {
      await navigate(LogicalKeyboardKey.arrowDown, 's$i');
    }
    await type('@node199.test');
    expect(find.text('Server · 终端 · 200').hitTestable(), findsOneWidget);
    final stale = sessions[199];
    final updated = stale.copyWith(
      engineSession: _SshSession(),
      terminal: Terminal(),
    );
    sessions[199] = updated;
    await pumpModelOptions(tester);
    expect(agent.canReferenceSession(stale), isFalse);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(input.sessions.single, same(updated));
    expect(input.text, '@Server · 终端 · 200 ');
    await type('${input.text}@desktop');
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    expect(input.referenceLabels['desktop'], '@Server · 远程桌面');
    expect(focus.hasFocus, isTrue);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('@ 无已连接终端时按项目 ID 搜索，开关和项目变更即时生效', (tester) async {
    await pump(tester, size: const Size(800, 600));
    final settings = Get.find<SettingsController>();
    final workspace = Get.find<CodeProjectsController>();
    final target = CodeProject(
      id: CodeProject.randomId(),
      name: '仓库一',
      hostId: 'service',
      address: 'host.example',
      selector: 'inventory-service',
    );
    await workspace.save(target);
    await tester.tap(find.byKey(const ValueKey('agent-toggle')).first);
    await tester.pumpAndSettle();
    final field = find.byKey(const ValueKey('agent-input'));
    final row = find.byKey(ValueKey('agent-mention-project-${target.id}'));
    final sessions = find.byKey(const ValueKey('agent-mention-group-sessions'));
    final projects = find.byKey(const ValueKey('agent-mention-group-projects'));
    await tester.enterText(field, '@不存在');
    await pumpModelOptions(tester);
    expect(sessions, findsNothing);
    expect(projects, findsNothing);
    expect(find.text('没有匹配的会话或项目'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('agent-add-context')));
    await pumpModelOptions(tester);
    expect(row.hitTestable(), findsOneWidget);
    await tester.enterText(field, '@inventory-SERVICE');
    await pumpModelOptions(tester);
    expect(sessions, findsNothing);
    expect(row.hitTestable(), findsOneWidget);
    await settings.setExperimentalRemoteCode(false);
    await pumpModelOptions(tester);
    expect(projects, findsNothing);
    expect(row, findsNothing);
    expect(find.text('没有匹配的会话'), findsOneWidget);
    await settings.setExperimentalRemoteCode(true);
    await pumpModelOptions(tester);
    expect(row.hitTestable(), findsOneWidget);
    workspace.projects.clear();
    await pumpModelOptions(tester);
    expect(row, findsNothing);
    expect(
      tester.widget<AppTextFormField>(field).controller.text,
      '@inventory-SERVICE',
    );
    expect(Get.find<AgentController>().project, isNull);
    workspace.projects.add(target);
    await pumpModelOptions(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    await tester.tap(find.text('在 Agent 中引用').hitTestable());
    await tester.pumpAndSettle();
    expect(Get.find<AgentController>().project?.target, same(target));
    expect(tester.widget<AppTextFormField>(field).controller.text, isEmpty);
    expect(find.byKey(const ValueKey('agent-mention-popover')), findsNothing);
  });

  testWidgets('Agent 加号分组显示会话和项目目录，保留草稿和已有引用', (tester) async {
    final capture = await pump(tester, size: const Size(800, 600));
    final settings = Get.find<SettingsController>();
    final sessions = Get.find<SessionController>();
    Session terminal(String id, {bool mosh = false}) => Session(
      id: id,
      host: Host(id: id, name: id, hostname: '$id.test', moshEnabled: mosh),
      phase: SessionPhase.ready,
      engineSession: _SshSession(),
      terminal: Terminal(onOutput: (_) {}),
    );
    final mobile = terminal('Mobile', mosh: true);
    final ssh = terminal('Project');
    sessions.sessions.add(mobile);
    sessions.activeSessionId.value = mobile.id;
    await tester.tap(find.byKey(const ValueKey('agent-toggle')).first);
    await tester.pumpAndSettle();
    final agent = Get.find<AgentController>();
    final header = find.byKey(const ValueKey('agent-remote-code'));
    final picker = find.byKey(const ValueKey('agent-add-context'));
    final input = find.byKey(const ValueKey('agent-input'));
    final prompt = find.text('梳理项目结构和测试入口');
    final project = find.byKey(const ValueKey('agent-mention-Project'));
    final other = find.byKey(const ValueKey('agent-mention-Mobile'));
    expect(header, findsNothing);
    expect(find.byKey(const ValueKey('agent-pick-ssh')), findsNothing);
    expect(find.byKey(const ValueKey('agent-pick-project')), findsNothing);
    expect(
      find.descendant(of: input, matching: findAppIcon(AppIcons.code)),
      findsNothing,
    );
    expect(picker.hitTestable(), findsOneWidget);
    await settings.setExperimentalRemoteCode(false);
    await tester.pumpAndSettle();
    expect(find.text('你的运维助手'), findsOneWidget);
    expect(header, findsNothing);
    expect(prompt, findsNothing);
    expect(find.text('远端代码开发'), findsNothing);
    await settings.setExperimentalRemoteCode(true);
    await tester.pumpAndSettle();
    expect(header, findsNothing);
    expect(prompt, findsOneWidget);
    expect(find.text('远端代码开发'), findsOneWidget);
    expect(find.text('请先连接 SSH'), findsNothing);
    final workspace = Get.find<CodeProjectsController>();
    final target = CodeProject(
      id: CodeProject.randomId(),
      name: 'PagaShell',
      hostId: ssh.host.id,
      address: ssh.host.address,
      selector: '/srv/code/PagaShell',
    );
    await workspace.save(target);
    sessions.sessions.add(ssh);
    await tester.pumpAndSettle();
    expect(picker.hitTestable(), findsOneWidget);
    await captureWidget(tester, capture, 'agent-remote-code-welcome');
    await tester.tap(picker);
    await pumpModelOptions(tester);
    expect(
      find.byKey(const ValueKey('agent-mention-group-sessions')),
      findsOneWidget,
    );
    expect(find.text('远端项目'), findsOneWidget);
    expect(find.text('管理项目').hitTestable(), findsOneWidget);
    expect(find.text(target.selector).hitTestable(), findsOneWidget);
    expect(project.hitTestable(), findsOneWidget);
    expect(other.hitTestable(), findsOneWidget);
    await captureWidget(
      tester,
      capture,
      'agent-context-projects',
      pixelRatio: 2,
    );
    await tester.tap(project);
    await tester.pumpAndSettle();
    expect(agent.selectedSessions.single, same(ssh));
    expect(find.text('已引用 1 个 SSH 终端'), findsNothing);
    await tester.ensureVisible(prompt);
    await tester.pumpAndSettle();
    await tester.tap(prompt);
    await tester.pumpAndSettle();
    final controller = tester.widget<AppTextFormField>(input).controller;
    expect(controller.text, '@Project 梳理项目结构和测试入口');
    await tester.tap(prompt);
    await tester.pumpAndSettle();
    expect(controller.text, '@Project 梳理项目结构和测试入口');
    expect(agent.selectedSessions.single, same(ssh));
    expect(agent.entries, isEmpty);
    await captureWidget(tester, capture, 'agent-remote-code-selected');

    await tester.tap(picker);
    await pumpModelOptions(tester);
    expect(other.hitTestable(), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text('引用远端项目'), findsOneWidget);
    await tester.tap(find.text('取消').hitTestable());
    await tester.pumpAndSettle();
    expect(agent.project, isNull);
    expect(agent.selectedSessions.single, same(ssh));
    expect(controller.text, '@Project 梳理项目结构和测试入口');
    agent.entries.add(AgentEntry(AgentEntryKind.assistant, '已读取项目结构'));
    await tester.pumpAndSettle();
    expect(prompt, findsNothing);
    expect(header, findsNothing);
    await settings.setExperimentalRemoteCode(false);
    await tester.pumpAndSettle();
    expect(header, findsNothing);
    expect(agent.selectedSessions.single, same(ssh));
    expect(controller.text, '@Project 梳理项目结构和测试入口');
    await settings.setExperimentalRemoteCode(true);
    await tester.pumpAndSettle();
    sessions.sessions.remove(ssh);
    await tester.pumpAndSettle();
    expect(find.text('请先连接 SSH'), findsNothing);
    expect(agent.selectedSessions, isEmpty);
    sessions.sessions.add(ssh);
    await tester.enterText(input, '请运行 @Project');
    await pumpModelOptions(tester);
    expect(project, findsOneWidget);
    // 项目所在主机同样匹配，排在会话之后。
    expect(find.text(target.selector).hitTestable(), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(controller.text, '请运行 @Project ');
    expect(agent.selectedSessions.single, same(ssh));
    expect(controller.selection.extentOffset, controller.text.length);
    await tester.enterText(input, '请检查 @');
    await pumpModelOptions(tester);
    expect(project.hitTestable(), findsOneWidget);
    expect(find.text(target.selector).hitTestable(), findsOneWidget);
    await captureWidget(tester, capture, 'agent-at-projects', pixelRatio: 2);
    await tester.enterText(input, '请检查@/srv PaGa');
    await pumpModelOptions(tester);
    expect(project, findsNothing);
    expect(find.text(target.selector).hitTestable(), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    expect(find.textContaining('保留已输入的文字'), findsOneWidget);
    await tester.tap(find.text('取消').hitTestable());
    await tester.pumpAndSettle();
    expect(controller.text, '请检查@/srv PaGa');
    expect(agent.project, isNull);
    await tester.enterText(input, '请检查@PagaShell');
    await pumpModelOptions(tester);
    await tester.tap(find.text(target.selector).hitTestable());
    await tester.pumpAndSettle();
    await tester.tap(find.text('在 Agent 中引用').hitTestable());
    await tester.pumpAndSettle();
    expect(agent.project?.target, same(target));
    expect(agent.selectedSessions, isEmpty);
    expect(controller.text, '请检查');
    expect(controller.selection.extentOffset, controller.text.length);
    expect(find.byKey(const ValueKey('agent-mention-popover')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('AI 设置显示 远端代码开发时保留模型配置草稿', (tester) async {
    final capture = await pump(tester);
    final settings = Get.find<SettingsController>();
    await settings.setExperimentalRemoteCode(false);
    await openModelEditor(tester);
    final url = find.byKey(const ValueKey('ai-model-url'));
    await tester.enterText(url, 'https://api.test/v1');
    await settings.setExperimentalRemoteCode(true);
    await tester.pumpAndSettle();
    final manage = find.byKey(const ValueKey('ai-remote-code-manage'));
    await tester.ensureVisible(manage);
    await tester.pumpAndSettle();
    await captureWidget(tester, capture, 'agent-remote-code-settings');
    await tester.tap(manage);
    await tester.pumpAndSettle();
    await tapSettingsNav(tester, SettingsTab.ai);
    expect(
      tester.widget<AppTextFormField>(url).controller.text,
      'https://api.test/v1',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('英文窄栏的加号菜单在关闭远端开发后只保留会话分组', (tester) async {
    final capture = await pump(tester, size: const Size(800, 600));
    final settings = Get.find<SettingsController>();
    unawaited(Get.updateLocale(const Locale('en', 'US')));
    await tester.pumpAndSettle();
    await tester.tap(findAppIconButton('Settings'));
    await tester.pumpAndSettle();
    await tapSettingsNav(tester, SettingsTab.ai);
    await captureWidget(tester, capture, 'agent-remote-code-settings-en');
    await closeSettingsTab(tester);
    final sessions = Get.find<SessionController>();
    sessions.sessions.add(
      Session(
        id: 'ssh',
        host: const Host(id: 'ssh', name: 'Project', hostname: 'project.test'),
        phase: SessionPhase.ready,
        engineSession: _SshSession(),
        terminal: Terminal(onOutput: (_) {}),
      ),
    );
    sessions.activeSessionId.value = 'ssh';
    await tester.tap(find.byKey(const ValueKey('agent-toggle')).first);
    await tester.pumpAndSettle();
    await captureWidget(tester, capture, 'agent-remote-code-en');
    expect(find.text('Select SSH terminal'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('agent-add-context')));
    await pumpModelOptions(tester);
    expect(find.text('Remote projects'), findsOneWidget);
    expect(find.text('Manage projects').hitTestable(), findsOneWidget);
    final session = find.byKey(const ValueKey('agent-mention-ssh'));
    expect(session.hitTestable(), findsOneWidget);
    await settings.setExperimentalRemoteCode(false);
    await pumpModelOptions(tester);
    expect(find.text('Remote projects'), findsNothing);
    expect(find.text('Manage projects'), findsNothing);
    expect(session.hitTestable(), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('agent-mention-popover')), findsNothing);
    expect(find.byKey(const ValueKey('agent-remote-code')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('@ 分组 Popover 使用会话页签命名和独立宽度，选择目标沿用审核模式', (tester) async {
    final capture = await pump(tester, size: const Size(800, 600));
    await configure(tester);
    final sessions = Get.find<SessionController>();
    final first = Session(
      id: 'first',
      host: const Host(
        id: 'first',
        name: 'Server alpha',
        hostname: 'alpha.test',
      ),
      phase: SessionPhase.ready,
      engineSession: _SshSession(),
      terminal: Terminal(onOutput: (_) {}),
    );
    final second = Session(
      id: 'second',
      host: const Host(
        id: 'second',
        name: 'Server beta',
        hostname: 'beta.test',
      ),
      phase: SessionPhase.ready,
      engineSession: _SshSession(),
      terminal: Terminal(onOutput: (_) {}),
    );
    sessions.sessions.addAll([
      first,
      second,
      const Session(
        id: 'connecting',
        phase: SessionPhase.failed,
        host: Host(
          id: 'connecting',
          name: 'Connecting',
          hostname: 'connecting.test',
        ),
      ),
    ]);
    sessions.activeSessionId.value = second.id;
    await tester.tap(find.byKey(const ValueKey('agent-toggle')).first);
    await tester.pumpAndSettle();
    final input = find.byKey(const ValueKey('agent-input'));
    expect(find.byKey(const ValueKey('agent-share-context')), findsNothing);
    expect(Get.find<AgentController>().selectedSessions, isEmpty);
    final addContext = find.byKey(const ValueKey('agent-add-context'));
    final controller =
        tester.widget<AppTextFormField>(input).controller
            as AgentInputController;
    expect(
      tester.getRect(input).contains(tester.getCenter(addContext)),
      isTrue,
    );
    await tester.tap(addContext);
    await pumpModelOptions(tester);
    expect(find.text('Server alpha · 终端').hitTestable(), findsOneWidget);
    expect(find.text('Server beta · 终端').hitTestable(), findsOneWidget);
    expect(controller.text, isEmpty);
    await captureWidget(tester, capture, 'agent-context-plus-small');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('agent-mention-popover')), findsNothing);
    await tester.enterText(input, 'Keep this draft');
    controller.selection = const TextSelection(baseOffset: 5, extentOffset: 9);
    await tester.pump();
    await tester.tap(addContext);
    await pumpModelOptions(tester);
    await tester.tap(find.text('Server alpha · 终端').hitTestable());
    await tester.pumpAndSettle();
    expect(Get.find<AgentController>().selectedSessions.single.id, first.id);
    expect(controller.text, 'Keep @Server alpha  draft');
    expect(controller.selection.extentOffset, 'Keep @Server alpha '.length);
    expect(
      controller.mentions.single.range.textInside(controller.text),
      '@Server alpha',
    );
    await tester.enterText(input, 'Check @alpha');
    await pumpModelOptions(tester);
    final popover = find.byKey(const ValueKey('agent-mention-popover'));
    expect(
      find.byKey(const ValueKey('agent-mention-group-sessions')),
      findsOneWidget,
    );
    expect(tester.getSize(popover).width, 300);
    expect(tester.getSize(popover).width, isNot(tester.getSize(input).width));
    expect(find.text('Server alpha · 终端').hitTestable(), findsOneWidget);
    expect(find.text('Server beta · 终端').hitTestable(), findsNothing);
    expect(
      find.byKey(const ValueKey('agent-mention-connecting')),
      findsNothing,
    );
    await captureWidget(tester, capture, 'agent-session-mentions-small');
    sessions.sessions.remove(first);
    await pumpModelOptions(tester);
    expect(find.text('Server alpha · 终端').hitTestable(), findsNothing);
    sessions.sessions.add(first);
    await pumpModelOptions(tester);
    expect(find.text('Server alpha · 终端').hitTestable(), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    final agent = Get.find<AgentController>();
    expect(agent.selectedSessions.single.id, first.id);
    expect(agent.entries, isEmpty);
    expect(controller.text, 'Check @Server alpha ');
    expect(find.byKey(const ValueKey('agent-selected-session')), findsNothing);
    final reasoning = find.byKey(const ValueKey('agent-reasoning-select'));
    final access = find.byKey(const ValueKey('agent-access-select'));
    final field = find.descendant(
      of: input,
      matching: find.byType(shadcn.TextField),
    );
    expect(tester.getRect(field).contains(tester.getCenter(reasoning)), isTrue);
    expect(tester.getRect(field).contains(tester.getCenter(access)), isTrue);
    await tester.tap(access);
    await pumpModelOptions(tester);
    await tester.tap(find.text('完全访问').hitTestable());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('agent-confirm-full-access')));
    await tester.pumpAndSettle();
    expect(agent.accessMode.value, AgentAccessMode.fullAccess);
    await captureWidget(tester, capture, 'agent-session-access-small');
    await tester.enterText(input, '${controller.text}@beta');
    await pumpModelOptions(tester);
    await tester.tap(find.text('Server beta · 终端').hitTestable());
    await tester.pumpAndSettle();
    expect(agent.selectedSessions.map((s) => s.id), [first.id, second.id]);
    expect(controller.text, 'Check @Server alpha @Server beta ');
    expect(controller.mentions, hasLength(2));
    expect(agent.accessMode.value, AgentAccessMode.fullAccess);
    // 删除第一个引用中的任意字符，只解除这个引用；第二个范围随文本移动。
    final firstMention = controller.mentions.first.range;
    controller.selection = TextSelection.collapsed(offset: firstMention.end);
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await pumpModelOptions(tester);
    expect(agent.selectedSessions.single.id, second.id);
    expect(
      controller.mentions.single.range.textInside(controller.text),
      '@Server beta',
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await captureWidget(
      tester,
      capture,
      'agent-inline-multiple-mentions-small',
    );
    await tester.enterText(input, 'Keep @beta');
    await pumpModelOptions(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    expect(agent.selectedSessions.single.id, second.id);
    expect(controller.text, 'Keep @Server beta ');
    await tester.enterText(input, 'line-one');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.pumpAndSettle();
    expect(agent.entries, isEmpty);
    expect(
      tester.widget<AppTextFormField>(input).controller.text,
      'line-one\n',
    );
    await tester.enterText(input, 'line-one\nline-two');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(agent.entries.first.text, 'line-one\nline-two');
    expect(tester.widget<AppTextFormField>(input).controller.text, isEmpty);
    await tester.tap(find.byKey(const ValueKey('agent-new-chat')));
    await tester.pumpAndSettle();
    expect(agent.accessMode.value, AgentAccessMode.fullAccess);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('@ 候选随连续输入和退格实时过滤，支持空格与中文组词且保留焦点', (tester) async {
    await pump(tester, size: const Size(800, 600));
    await configure(tester);
    Get.find<SessionController>().sessions.addAll([
      for (final (id, name) in [
        ('alpha', 'Web 服务 Alpha'),
        ('beta', 'Web 服务 Beta'),
        ('db', 'Database'),
      ])
        Session(
          id: id,
          host: Host(id: id, name: name, hostname: '$id.example'),
          phase: SessionPhase.ready,
          engineSession: _SshSession(),
          terminal: Terminal(),
        ),
    ]);
    await tester.tap(find.byKey(const ValueKey('agent-toggle')).first);
    await tester.pumpAndSettle();
    final input = find.byKey(const ValueKey('agent-input'));
    final controller =
        tester.widget<AppTextFormField>(input).controller
            as AgentInputController;
    final focus = tester
        .widget<EditableText>(
          find.descendant(of: input, matching: find.byType(EditableText)),
        )
        .focusNode;
    final popover = find.byKey(const ValueKey('agent-mention-popover'));
    final alpha = find.byKey(const ValueKey('agent-mention-alpha'));
    final beta = find.byKey(const ValueKey('agent-mention-beta'));
    final db = find.byKey(const ValueKey('agent-mention-db'));
    await tester.showKeyboard(input);
    Future<void> type(
      String text, {
      TextRange composing = TextRange.empty,
    }) async {
      // 只在开始时请求焦点，后续输入通过同一个平台输入连接连续更新。
      tester.testTextInput.updateEditingValue(
        TextEditingValue(
          text: text,
          selection: TextSelection.collapsed(offset: text.length),
          composing: composing,
        ),
      );
      await pumpModelOptions(tester);
      expect(focus.hasFocus, isTrue);
    }

    await type('连接 user@alpha.example');
    expect(popover, findsNothing);
    await type('请查看@alpha');
    expect(alpha, findsOneWidget);
    expect(beta, findsNothing);
    await type('@');
    expect(alpha, findsOneWidget);
    expect(beta, findsOneWidget);
    expect(db, findsOneWidget);
    for (final text in ['@W', '@We', '@Web']) {
      await type(text);
      expect(alpha, findsOneWidget);
      expect(beta, findsOneWidget);
      expect(db, findsNothing);
    }
    await type('@Web 服', composing: const TextRange(start: 5, end: 6));
    expect(popover, findsOneWidget);
    expect(alpha, findsOneWidget);
    expect(beta, findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(controller.sessions, isEmpty);
    expect(Get.find<AgentController>().entries, isEmpty);
    await type('@Web 服务 Alph');
    expect(alpha, findsOneWidget);
    expect(beta, findsNothing);
    for (var index = 0; index < 4; index++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
      await pumpModelOptions(tester);
    }
    expect(controller.text, '@Web 服务 ');
    expect(alpha, findsOneWidget);
    expect(beta, findsOneWidget);
    await type('@不存在');
    expect(popover, findsOneWidget);
    expect(find.text('没有匹配的会话'), findsOneWidget);
    await type('@BETA.EXAMPLE');
    expect(beta, findsOneWidget);
    expect(alpha, findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(controller.sessions.single.id, 'beta');
    expect(controller.text, '@Web 服务 Beta ');
    await type('${controller.text}继续描述');
    expect(popover, findsNothing);
    await type('${controller.text} @alpha');
    expect(alpha, findsOneWidget);
    expect(beta, findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(controller.sessions.map((s) => s.id), ['beta', 'alpha']);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('输入框多个高亮引用发送各会话上下文，删改后不再关联该会话', (tester) async {
    final connect = FakeAiConnect((_) => openAiReply('已读取引用的会话。'));
    final capture = await pump(
      tester,
      size: const Size(800, 600),
      connect: connect,
    );
    await configure(tester);
    final sessions = Get.find<SessionController>();
    Session session(String id, String name) => Session(
      id: id,
      host: Host(id: id, name: name, hostname: '$id.test'),
      phase: SessionPhase.ready,
      engineSession: _SshSession(),
      terminal: Terminal()..writeText('$id-terminal-output\r\n'),
    );
    final alpha = session('alpha', '服务甲');
    final beta = session('beta', '服务乙');
    sessions.sessions.addAll([alpha, beta, session('private', '未引用服务')]);
    sessions.activeSessionId.value = 'private';
    await tester.tap(find.byKey(const ValueKey('agent-toggle')).first);
    await tester.pumpAndSettle();
    final input = find.byKey(const ValueKey('agent-input'));
    final controller =
        tester.widget<AppTextFormField>(input).controller
            as AgentInputController;
    await tester.enterText(input, '比较 @甲');
    await pumpModelOptions(tester);
    await tester.tap(find.text('服务甲 · 终端').hitTestable());
    await tester.pumpAndSettle();
    await tester.enterText(input, '${controller.text}@乙');
    await pumpModelOptions(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(controller.text, '比较 @服务甲 @服务乙 ');
    expect(controller.sessions.map((s) => s.id), ['alpha', 'beta']);
    expect(find.byKey(const ValueKey('agent-selected-session')), findsNothing);
    await Get.find<SettingsController>().setThemeMode(AppThemeMode.dark);
    await tester.pumpAndSettle();
    await captureWidget(tester, capture, 'agent-inline-mentions-dark');
    await Get.find<SettingsController>().setThemeMode(AppThemeMode.light);
    await tester.pumpAndSettle();
    await captureWidget(tester, capture, 'agent-inline-mentions-light');
    expect(controller.sessions.map((s) => s.id), ['alpha', 'beta']);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    final payload = jsonEncode(connect.requests.single.body);
    expect(payload, contains('alpha-terminal-output'));
    expect(payload, contains('beta-terminal-output'));
    expect(payload, isNot(contains('private-terminal-output')));
    expect(controller.text, isEmpty);
    expect(controller.sessions, isEmpty);
    expect(Get.find<AgentController>().selectedSessions, isEmpty);

    await tester.tap(find.byKey(const ValueKey('agent-new-chat')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('agent-add-context')));
    await pumpModelOptions(tester);
    await tester.tap(find.text('服务甲 · 终端').hitTestable());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('agent-add-context')));
    await pumpModelOptions(tester);
    await tester.tap(find.text('服务乙 · 终端').hitTestable());
    await tester.pumpAndSettle();
    final range = controller.mentions.first.range;
    controller.selection = TextSelection.collapsed(offset: range.start + 2);
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await pumpModelOptions(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(controller.text, '@服甲 @服务乙 ');
    expect(controller.sessions.single.id, 'beta');
    await tester.tap(find.byKey(const ValueKey('agent-send')));
    await tester.pumpAndSettle();
    final afterEdit = jsonEncode(connect.requests.last.body);
    expect(afterEdit, isNot(contains('alpha-terminal-output')));
    expect(afterEdit, contains('beta-terminal-output'));
    expect(afterEdit, isNot(contains('private-terminal-output')));

    await tester.enterText(input, '保持 @甲');
    await pumpModelOptions(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    await tester.enterText(input, '${controller.text}@乙');
    await pumpModelOptions(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    final draft = controller.value;
    // 同 ID 重连不能继承旧句柄；只解除该处高亮，关闭另一会话也保留原文。
    sessions.sessions[0] = session('alpha', '服务甲');
    await tester.pumpAndSettle();
    expect(controller.sessions.single.id, 'beta');
    expect(controller.value, draft);
    sessions.sessions.removeWhere((session) => session.id == 'beta');
    await tester.pumpAndSettle();
    expect(controller.mentions, isEmpty);
    expect(controller.value, draft);
    sessions.sessions.add(beta);
    await tester.pumpAndSettle();
    expect(controller.mentions, isEmpty);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('拖入同名会话优先引用同一对象，找不到时使用首个同 ID 会话或原标题', () {
    Session session(String id) => Session(
      id: id,
      host: Host(id: id, name: '同名服务', hostname: 'same.test'),
      phase: SessionPhase.ready,
    );
    final first = session('same');
    final second = session('same');
    final selectable = [first, session('middle'), second];
    String label(Session target) =>
        AgentSessionInput.referenceForSession(target, selectable);
    expect(label(second), endsWith(' · 3'));
    expect(label(session('same')), endsWith(' · 1'));
    expect(label(session('missing')), '同名服务');
  });

  testWidgets('同名会话引用的类型和序号随消息传给模型，逆序选择仍准确对应', (tester) async {
    final connect = FakeAiConnect((_) => openAiReply('已读取。'));
    await pump(tester, connect: connect);
    await configure(tester);
    Get.find<SessionController>().sessions.addAll([
      for (final id in ['first', 'second'])
        Session(
          id: id,
          host: Host(id: id, name: '同名服务', hostname: 'same.test'),
          phase: SessionPhase.ready,
          engineSession: _SshSession(),
          terminal: Terminal(),
        ),
    ]);
    await tester.tap(find.byKey(const ValueKey('agent-toggle')).first);
    await tester.pumpAndSettle();
    for (final ordinal in [2, 1]) {
      await tester.tap(find.byKey(const ValueKey('agent-add-context')));
      await pumpModelOptions(tester);
      await tester.tap(find.text('同名服务 · 终端 · $ordinal').hitTestable());
      await tester.pumpAndSettle();
    }
    final controller =
        tester
                .widget<AppTextFormField>(
                  find.byKey(const ValueKey('agent-input')),
                )
                .controller
            as AgentInputController;
    expect(controller.referenceLabels, {
      'second': '@同名服务 · 终端 · 2',
      'first': '@同名服务 · 终端 · 1',
    });
    await tester.tap(find.byKey(const ValueKey('agent-send')));
    await tester.pumpAndSettle();
    final messages = connect.requests.single.body['messages'] as List<dynamic>;
    final system = (messages.first as Map)['content'] as String;
    final line = system
        .split('\n')
        .singleWhere((s) => s.startsWith('CURRENT_CONTEXT: '));
    final context =
        jsonDecode(line.substring('CURRENT_CONTEXT: '.length)) as Map;
    final references = context['sessions'] as List<dynamic>;
    expect(
      {
        for (final dynamic item in references)
          (item as Map)['session_id']: item['reference'],
      },
      {'second': '@同名服务 · 终端 · 2', 'first': '@同名服务 · 终端 · 1'},
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final platform in [
    TargetPlatform.macOS,
    TargetPlatform.windows,
    TargetPlatform.linux,
  ]) {
    testWidgets('$platform Enter 发送、Shift+Enter 换行、中文组词 Enter 不误发送', (
      tester,
    ) async {
      await pump(tester, platform: platform);
      await configure(tester);
      await tester.tap(find.byKey(const ValueKey('agent-toggle')));
      await tester.pumpAndSettle();
      final input = find.byKey(const ValueKey('agent-input'));
      final controller = tester.widget<AppTextFormField>(input).controller;
      await tester.enterText(input, 'one');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      expect(controller.text, 'one\n');
      final agent = Get.find<AgentController>();
      expect(agent.entries, isEmpty);
      await tester.enterText(input, 'one\ntwo');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(agent.entries.first.text, 'one\ntwo');
      expect(controller.text, isEmpty);
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: '中文',
          selection: TextSelection.collapsed(offset: 2),
          composing: TextRange(start: 0, end: 2),
        ),
      );
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(
        agent.entries.where((entry) => entry.kind == AgentEntryKind.user),
        hasLength(1),
      );
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: '中文',
          selection: TextSelection.collapsed(offset: 2),
        ),
      );
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.numpadEnter);
      await tester.pumpAndSettle();
      expect(
        agent.entries
            .where((entry) => entry.kind == AgentEntryKind.user)
            .last
            .text,
        '中文',
      );
      expect(controller.text, isEmpty);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('Agent 忙碌时支持 Enter 和按钮连续发送，引用与模式用于对应排队消息', (tester) async {
    final first = Completer<Response<dynamic>>();
    var count = 0;
    final connect = FakeAiConnect(
      (_) => ++count == 1 ? first.future : openAiReply('reply-$count'),
    );
    final capture = await pump(
      tester,
      size: const Size(800, 600),
      connect: connect,
    );
    await configure(tester);
    Get.find<SessionController>().sessions.add(
      Session(
        id: 'server',
        host: const Host(id: 'server', name: 'Server', hostname: 'server.test'),
        phase: SessionPhase.ready,
        engineSession: _SshSession(),
        terminal: Terminal(),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('agent-toggle')).first);
    await tester.pumpAndSettle();
    final input = find.byKey(const ValueKey('agent-input'));
    final controller = tester.widget<AppTextFormField>(input).controller;
    final agent = Get.find<AgentController>();
    await tester.enterText(input, 'first');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await pumpModelOptions(tester);
    expect(controller.text, isEmpty);
    expect(agent.busy.value, isTrue);
    expect(find.byKey(const ValueKey('agent-send')), findsOneWidget);
    expect(find.byKey(const ValueKey('agent-stop')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('agent-add-context')));
    await pumpModelOptions(tester);
    await tester.tap(find.text('Server · 终端').hitTestable());
    await pumpModelOptions(tester);
    await tester.tap(find.byKey(const ValueKey('agent-access-select')));
    await pumpModelOptions(tester);
    await tester.tap(find.text('完全访问').hitTestable());
    await pumpModelOptions(tester);
    await tester.tap(find.byKey(const ValueKey('agent-confirm-full-access')));
    await pumpModelOptions(tester);
    await tester.tap(find.byKey(const ValueKey('agent-reasoning-select')));
    await pumpModelOptions(tester);
    await tester.tap(find.text('高').hitTestable());
    await pumpModelOptions(tester);
    await tester.enterText(input, '${controller.text}second');
    await tester.tap(find.byKey(const ValueKey('agent-send')));
    await pumpModelOptions(tester);
    expect(controller.text, isEmpty);
    await tester.enterText(input, 'third');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await pumpModelOptions(tester);
    expect(controller.text, isEmpty);
    expect(count, 1);
    expect(agent.queuedCount, 2);
    expect(find.byKey(const ValueKey('agent-queue-dock')), findsOneWidget);
    expect(find.text('排队消息 (2)'), findsOneWidget);
    expect(find.text('@Server second'), findsOneWidget);
    expect(find.text('third'), findsOneWidget);
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('agent-activity'))).data,
      '思考中',
    );
    expect(tester.takeException(), isNull);
    await captureWidget(tester, capture, 'agent-message-queue');
    first.complete(openAiReply('first-reply'));
    await tester.pumpAndSettle();
    expect(count, 3);
    expect(agent.entries.map((entry) => entry.text), [
      'first',
      'first-reply',
      '@Server second',
      'reply-2',
      'third',
      'reply-3',
    ]);
    expect(jsonEncode(connect.requests[1].body), contains('server.test'));
    expect(
      jsonEncode(connect.requests[1].body),
      contains('ACCESS_MODE: fullAccess'),
    );
    expect(connect.requests[1].body['reasoning_effort'], 'high');
    final thirdSystem = (connect.requests[2].body['messages'] as List).first;
    expect(
      jsonEncode(thirdSystem),
      contains('No session was selected with @.'),
    );
    expect(find.byKey(const ValueKey('agent-stop')), findsNothing);
    expect(agent.queuedCount, 0);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Agent 停止按钮取消整队，输入框可以继续发送且忽略迟到回复', (tester) async {
    final first = Completer<Response<dynamic>>();
    var count = 0;
    final connect = FakeAiConnect(
      (_) => ++count == 1 ? first.future : openAiReply('new-reply'),
    );
    await pump(tester, connect: connect);
    await configure(tester);
    await tester.tap(find.byKey(const ValueKey('agent-toggle')).first);
    await tester.pumpAndSettle();
    final input = find.byKey(const ValueKey('agent-input'));
    for (final text in ['first', 'queued']) {
      await tester.enterText(input, text);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await pumpModelOptions(tester);
    }
    final agent = Get.find<AgentController>();
    expect(agent.queuedCount, 1);
    await tester.tap(find.byKey(const ValueKey('agent-stop')));
    await tester.pumpAndSettle();
    expect(agent.queuedCount, 0);
    expect(find.text('已取消'), findsNWidgets(2));
    await tester.enterText(input, 'new-message');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    first.complete(openAiReply('late-reply'));
    await tester.pumpAndSettle();
    expect(count, 2);
    expect(find.text('new-reply'), findsOneWidget);
    expect(agent.entries.any((entry) => entry.text == 'late-reply'), isFalse);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Agent 完全访问不弹批准框，发送后自动读取输出并继续', (tester) async {
    var count = 0;
    final connect = FakeAiConnect(
      (_) => ++count == 1
          ? openAiReply(
              '我会先检查端口占用。',
              calls: [
                {
                  'id': 'input',
                  'type': 'function',
                  'function': {
                    'name': 'propose_ssh_command',
                    'arguments':
                        '{"command":"ss -lntp","purpose":"Check port 80"}',
                  },
                },
                {
                  'id': 'context',
                  'type': 'function',
                  'function': {
                    'name': 'get_workspace_context',
                    'arguments': '{}',
                  },
                },
              ],
            )
          : openAiReply('nginx owns port 80.'),
    );
    final capture = await pump(tester, connect: connect);
    await configure(tester);
    await Get.find<SettingsController>().setThemeMode(AppThemeMode.dark);
    await tester.pumpAndSettle();
    final written = <String>[];
    final terminal = Terminal();
    terminal.onOutput = (input) {
      written.add(input);
      terminal.writeText('nginx LISTEN :80\r\n');
    };
    Get.find<SessionController>().sessions.add(
      Session(
        id: 'ssh',
        host: const Host(id: 'ssh', name: 'Server', hostname: 'server.test'),
        phase: SessionPhase.ready,
        engineSession: _SshSession(),
        terminal: terminal,
      ),
    );
    await tester.tap(find.byKey(const ValueKey('agent-toggle')).first);
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('agent-input')), '@');
    await pumpModelOptions(tester);
    await tester.tap(find.text('Server · 终端').hitTestable());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('agent-access-select')));
    await pumpModelOptions(tester);
    await tester.tap(find.text('完全访问').hitTestable());
    await tester.pumpAndSettle();
    expect(
      Get.find<AgentController>().accessMode.value,
      AgentAccessMode.requestApproval,
    );
    await tester.tap(find.text('取消').hitTestable());
    await tester.pumpAndSettle();
    expect(
      Get.find<AgentController>().accessMode.value,
      AgentAccessMode.requestApproval,
    );
    await tester.tap(find.byKey(const ValueKey('agent-access-select')));
    await pumpModelOptions(tester);
    await tester.tap(find.text('完全访问').hitTestable());
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('agent-confirm-full-access')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('agent-input')),
      '@Server Check port 80',
    );
    await tester.tap(find.byKey(const ValueKey('agent-send')));
    await tester.pump();
    await tester.pump();
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('agent-process-toggle')),
        matching: find.textContaining('用时'),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('agent-process-toggle')),
        matching: find.text('执行命令中'),
      ),
      findsNothing,
    );
    expect(
      tester.widget<Text>(find.byKey(const ValueKey('agent-activity'))).data,
      '执行命令中',
    );
    final progress = find.text('我会先检查端口占用。');
    expect(progress, findsOneWidget);
    await captureWidget(tester, capture, 'agent-command-running-dark');
    await tester.pumpAndSettle();
    expect(written, ['ss -lntp\r']);
    expect(find.byKey(const ValueKey('agent-confirm-command')), findsNothing);
    expect(find.text('nginx owns port 80.'), findsOneWidget);
    expect(progress, findsNothing);
    expect(
      jsonEncode(connect.requests.last.body),
      contains('nginx LISTEN :80'),
    );
    final process = find.byKey(const ValueKey('agent-process-toggle'));
    final toggle = find.byKey(const ValueKey('agent-activity-timeline-toggle'));
    expect(process, findsOneWidget);
    expect(toggle, findsNothing);
    expect(find.textContaining('用时'), findsOneWidget);
    expect(find.textContaining('条命令'), findsNothing);
    expect(find.byType(AgentCommandCard), findsNothing);
    expect(find.text('提交 SSH 命令建议'), findsNothing);
    expect(find.text('读取所选会话信息'), findsNothing);
    await captureWidget(tester, capture, 'agent-activity-collapsed');
    await tester.tap(process);
    await tester.pumpAndSettle();
    expect(toggle, findsNWidgets(2));
    expect(progress, findsOneWidget);
    expect(
      tester.getTopLeft(progress).dy,
      greaterThan(tester.getBottomLeft(process).dy),
    );
    expect(
      tester.getBottomLeft(progress).dy,
      lessThan(tester.getTopLeft(toggle.first).dy),
    );
    expect(find.text('提交 SSH 命令建议'), findsNothing);
    expect(find.text('读取所选会话信息'), findsNothing);
    final commandCard = find.byType(AgentCommandCard);
    expect(commandCard, findsOneWidget);
    expect(
      tester.getBottomLeft(toggle.first).dy,
      lessThan(tester.getTopLeft(commandCard).dy),
    );
    expect(
      tester.getTopLeft(toggle.last).dy,
      greaterThan(tester.getBottomLeft(commandCard).dy),
    );
    await captureWidget(tester, capture, 'agent-activity-expanded');
    await tester.tap(toggle.first);
    await tester.pumpAndSettle();
    expect(find.text('提交 SSH 命令建议'), findsOneWidget);
    expect(find.byType(AgentCommandCard), findsOneWidget);
    expect(find.text('读取所选会话信息'), findsNothing);
    await tester.tap(toggle.last);
    await tester.pumpAndSettle();
    expect(find.text('读取所选会话信息'), findsOneWidget);
    await captureWidget(tester, capture, 'agent-activity-details');
    expect(
      tester.widget<AgentCodeBlock>(find.byType(AgentCodeBlock)).code,
      'ss -lntp',
    );

    final agent = Get.find<AgentController>();
    final id = agent.currentConversationId.value!;
    final elapsed = agent.entries.first.turnElapsedMs;
    expect(elapsed, isNotNull);
    await agent.historySaved;
    await tester.tap(find.byKey(const ValueKey('agent-new-chat')));
    await tester.pumpAndSettle();
    expect(await agent.openConversation(id), isTrue);
    await tester.pumpAndSettle();
    expect(find.text('nginx owns port 80.'), findsOneWidget);
    expect(progress, findsNothing);
    expect(agent.entries.first.turnElapsedMs, elapsed);
    expect(find.textContaining('用时'), findsOneWidget);
    expect(find.byType(ArchivedCommandCard), findsNothing);
    await tester.tap(process);
    await tester.pumpAndSettle();
    expect(find.byType(ArchivedCommandCard), findsOneWidget);
    expect(progress, findsOneWidget);
    expect(toggle, findsNWidgets(2));
    expect(find.text('提交 SSH 命令建议'), findsNothing);
    await tester.tap(toggle.first);
    await tester.pumpAndSettle();
    expect(find.text('提交 SSH 命令建议'), findsOneWidget);
    expect(find.byKey(const ValueKey('agent-command-send')), findsNothing);
    expect(written, ['ss -lntp\r']);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final english in [false, true]) {
    testWidgets('Agent 后台输出与 Diff 回滚，800×600 ${english ? '英文' : '中文'}', (
      tester,
    ) async {
      const path = '/etc/nginx/example.conf';
      final next = Completer<Response<dynamic>>();
      final review = Completer<Response<dynamic>>();
      var calls = 0;
      Map<String, Object> tool(String name, Map<String, Object> arguments) => {
        'id': name,
        'type': 'function',
        'function': {'name': name, 'arguments': jsonEncode(arguments)},
      };
      final connect = FakeAiConnect(
        (_) => switch (++calls) {
          1 => openAiReply(
            '',
            calls: [
              tool('exec_ssh_command', {
                'command': 'du -sh /srv/* 2>/dev/null | head -n 5',
                'purpose': 'Inspect disk usage',
              }),
            ],
          ),
          2 => review.future,
          3 => next.future,
          _ => openAiReply('Verified'),
        },
      );
      final capture = await pump(
        tester,
        connect: connect,
        size: const Size(800, 600),
      );
      await configure(tester);
      await Get.find<AiSettingsController>().setUseSshTerminal(false);
      if (english) {
        unawaited(Get.updateLocale(const Locale('en', 'US')));
        await tester.pumpAndSettle();
      }
      final ssh = AgentSshFixture()..files[path] = 'workers=2\n';
      final writes = <String>[];
      final session = Session(
        id: 'ssh',
        host: const Host(id: 'ssh', name: 'Server', hostname: 'server.test'),
        phase: SessionPhase.ready,
        engineSession: ssh,
        terminal: Terminal(onOutput: writes.add),
      );
      Get.find<SessionController>().sessions.add(session);
      await tester.tap(find.byKey(const ValueKey('agent-toggle')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('agent-access-select')));
      await pumpModelOptions(tester);
      await tester.tap(
        find.text(english ? 'Auto read-only' : '只读自动').hitTestable(),
      );
      await tester.pumpAndSettle();
      final agent = Get.find<AgentController>();
      expect(agent.accessMode.value, AgentAccessMode.approveWrites);
      final run = agent.send(
        'Check disk and review configuration',
        referencedSessions: [session],
      );
      await tester.pump();
      await tester.pump();
      expect(ssh.execs, isEmpty);
      expect(agent.waitingForApproval.value, isFalse);
      expect(
        tester
            .widget<Text>(find.byKey(const ValueKey('agent-activity-detail')))
            .data,
        english ? 'Checking whether the command is read-only' : '正在复核命令是否只读',
      );
      final process = find.byKey(const ValueKey('agent-process-toggle'));
      final timeline = find.byKey(
        const ValueKey('agent-activity-timeline-toggle'),
      );
      expect(
        find.descendant(
          of: process,
          matching: find.textContaining(english ? 'Elapsed' : '用时'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: process,
          matching: find.text(english ? 'Thinking' : '思考中'),
        ),
        findsNothing,
      );
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('agent-activity'))).data,
        english ? 'Thinking' : '思考中',
      );
      expect(timeline, findsOneWidget);
      await tester.tap(process);
      await tester.pump();
      expect(timeline, findsNothing);
      review.complete(openAiReply('READ_ONLY'));
      await tester.pump();
      await tester.pump();
      expect(ssh.execs, hasLength(1));
      // 新命令开始时显示取消入口，即使之前手动收起了过程记录。
      expect(timeline, findsOneWidget);
      expect(
        find.descendant(
          of: process,
          matching: find.textContaining(english ? 'Elapsed' : '用时'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: process,
          matching: find.text(english ? 'Running command' : '执行命令中'),
        ),
        findsNothing,
      );
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('agent-activity'))).data,
        english ? 'Running command' : '执行命令中',
      );
      await tester.ensureVisible(process);
      await tester.pump();
      await captureWidget(
        tester,
        capture,
        'agent-running-command-${english ? 'en' : 'zh'}',
      );
      await tester.tap(process);
      await tester.pump();
      expect(
        find.descendant(
          of: process,
          matching: find.textContaining(english ? 'Elapsed' : '用时'),
        ),
        findsOneWidget,
      );
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('agent-activity'))).data,
        english ? 'Running command' : '执行命令中',
      );
      expect(find.byType(AgentCommandCard), findsNothing);
      await tester.tap(process);
      await tester.pump();
      expect(
        find.text(english ? 'Read-only · Model reviewed' : '模型复核只读'),
        findsOneWidget,
      );
      final exec = ssh.execs.single;
      exec.emit(
        const SshExecEvent(
          SshExecEventKind.stdout,
          data: 'checks in progress\n',
        ),
      );
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pump();
      expect(
        find.byKey(const ValueKey('agent-command-cancel')),
        findsOneWidget,
      );
      expect(find.text(english ? 'Live output' : '实时输出'), findsOneWidget);
      exec.emit(
        const SshExecEvent(SshExecEventKind.stderr, data: 'disk warning\n'),
      );
      exec.finish(code: 0);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 180));
      expect(
        agent.entries
            .firstWhere((entry) => entry.command != null)
            .command!
            .exitCode
            .value,
        0,
      );
      expect(find.byType(AgentCommandCard), findsNothing);
      expect(
        find.descendant(
          of: process,
          matching: find.text(english ? 'Running command' : '执行命令中'),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: process,
          matching: find.text(english ? 'Thinking' : '思考中'),
        ),
        findsNothing,
      );
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('agent-activity'))).data,
        english ? 'Thinking' : '思考中',
      );
      await tester.tap(process);
      await tester.pump();
      expect(
        find.textContaining(english ? 'Exit code 0' : '退出码 0'),
        findsOneWidget,
      );
      final stdout = find.text(english ? 'Standard output' : '标准输出');
      final output = find.textContaining(
        'checks in progress',
        findRichText: true,
      );
      final warning = find.textContaining('disk warning', findRichText: true);
      expect(output, findsNothing);
      await tester.ensureVisible(stdout);
      await tester.pump();
      await tester.tap(stdout);
      await tester.pump();
      expect(output, findsOneWidget);
      expect(warning, findsNothing);
      await tester.ensureVisible(process);
      await tester.pump();
      await tester.tap(process);
      await tester.pump();
      await tester.pump();
      expect(output, findsNothing);
      await tester.tap(process);
      await tester.pump();
      expect(output, findsOneWidget);
      expect(warning, findsNothing);
      await tester.tap(find.byKey(const ValueKey('agent-scroll-bottom')));
      await tester.pump();
      expect(writes, isEmpty);
      next.complete(
        openAiReply(
          '',
          calls: [
            tool('edit_remote_file', {
              'path': path,
              'purpose': 'Review workers',
              'content': 'workers=4\n',
            }),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('agent-activity'))).data,
        english ? 'Awaiting confirmation' : '等待确认',
      );
      final apply = find.byKey(const ValueKey('agent-file-apply'));
      await tester.ensureVisible(apply);
      await tester.pump();
      expect(find.byKey(const ValueKey('agent-diff-added-4')), findsOneWidget);
      expect(
        find.byKey(const ValueKey('agent-diff-removed-3')),
        findsOneWidget,
      );
      expect(ssh.files[path], 'workers=2\n');
      await captureWidget(
        tester,
        capture,
        'agent-file-diff-${english ? 'en' : 'zh'}',
      );
      await tester.tap(apply);
      await tester.pumpAndSettle();
      await run;
      expect(ssh.files[path], 'workers=4\n');
      expect(find.byType(AgentCommandCard), findsNothing);
      expect(find.text('Verified'), findsOneWidget);
      final rollback = find.byKey(const ValueKey('agent-file-rollback'));
      await tester.ensureVisible(rollback);
      await tester.pump();
      await tester.tap(rollback);
      await tester.pumpAndSettle();
      expect(ssh.restores, isEmpty);
      await tester.tap(
        find.byKey(const ValueKey('agent-file-confirm-rollback')),
      );
      await tester.pumpAndSettle();
      expect(ssh.restores, [path]);
      expect(ssh.files[path], 'workers=2\n');
      expect(
        find.descendant(
          of: find.byType(AgentFileChangeCard),
          matching: find.text(english ? 'Rolled back' : '已回滚'),
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('Agent 到达工具上限后可在窄窗点击继续执行', (tester) async {
    var calls = 0;
    final connect = FakeAiConnect((_) {
      if (++calls > AgentController.maxToolSteps) {
        return openAiReply('Finished');
      }
      return openAiReply(
        calls == 1 ? '我先读取会话信息。' : '',
        calls: [
          {
            'id': 'context-$calls',
            'type': 'function',
            'function': {'name': 'get_workspace_context', 'arguments': '{}'},
          },
        ],
      );
    });
    await pump(tester, connect: connect, size: const Size(800, 600));
    await configure(tester);
    await tester.tap(find.byKey(const ValueKey('agent-toggle')));
    await tester.pumpAndSettle();
    final agent = Get.find<AgentController>();
    final first = agent.send('Finish staged inspection');
    await tester.pumpAndSettle();
    await first;
    final resume = find.byKey(const ValueKey('agent-continue'));
    expect(resume.hitTestable(), findsOneWidget);
    expect(calls, 24);
    final steps = find.text('读取所选会话信息');
    final process = find.byKey(const ValueKey('agent-process-toggle'));
    final toggle = find.byKey(const ValueKey('agent-activity-timeline-toggle'));
    expect(process, findsOneWidget);
    expect(find.text('等待继续'), findsOneWidget);
    final progress = find.text('我先读取会话信息。');
    expect(progress, findsOneWidget);
    await tester.tap(process);
    await tester.pumpAndSettle();
    expect(progress, findsNothing);
    expect(resume.hitTestable(), findsOneWidget);
    await tester.tap(process);
    await tester.pumpAndSettle();
    expect(toggle, findsOneWidget);
    expect(steps, findsNothing);
    await tester.tap(resume);
    await tester.pumpAndSettle();
    expect(calls, 25);
    expect(find.text('Finished'), findsOneWidget);
    expect(progress, findsNothing);
    expect(find.text('等待继续'), findsNothing);
    expect(find.textContaining('用时'), findsOneWidget);
    expect(resume, findsNothing);
    expect(steps, findsNothing);
    expect(toggle, findsNothing);
    await tester.tap(process);
    await tester.pumpAndSettle();
    expect(toggle, findsOneWidget);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(steps, findsWidgets);
    expect(toggle.hitTestable(), findsOneWidget);
    expect(find.byKey(const ValueKey('agent-scroll-bottom')), findsOneWidget);
    await tester.tap(process);
    await tester.pumpAndSettle();
    expect(steps, findsNothing);
    expect(find.byKey(const ValueKey('agent-scroll-bottom')), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final (label, initial, edits, confirm) in [
    ('普通单行修改后一键批准', 'df -h', [('df -i', '只读检查')], false),
    (
      '编辑巡检命令时实时更新风险标签',
      'df -h',
      [
        ('systemctl --failed --no-legend', '只读检查'),
        ('journalctl -p err -b -n 20 --no-pager', '只读检查'),
        ('ps -o pid,ppid,rss,etime,comm -p 1244293,3463660,3886887', '只读检查'),
        ('docker system prune', '变更操作'),
        ('docker system df && docker system prune', '变更操作'),
        ('docker system df > /tmp/result', '变更操作'),
        ('custom-inspect --status', '未确认只读'),
        ('systemctl stop sshd', '高风险命令'),
        ('docker system df', '只读检查'),
      ],
      false,
    ),
    ('高风险命令需要二次确认', 'sudo -n rm -r -f /tmp/test', <(String, String)>[], true),
    ('改为多行需要二次确认', 'df -h', [('df -h\nls', '多行命令')], true),
  ]) {
    testWidgets('Agent：$label，发送到固定 SSH 终端', (tester) async {
      var count = 0;
      final connect = FakeAiConnect(
        (_) => ++count == 1
            ? openAiReply(
                '',
                calls: [
                  {
                    'id': 'proposal',
                    'type': 'function',
                    'function': {
                      'name': 'propose_ssh_command',
                      'arguments': jsonEncode({
                        'command': initial,
                        'purpose': 'Check disk',
                      }),
                    },
                  },
                ],
              )
            : openAiReply('Review the command below.'),
      );
      await pump(tester, connect: connect);
      await configure(tester);
      final written = <String>[];
      final sessions = Get.find<SessionController>();
      final terminal = Terminal();
      terminal.onOutput = (input) {
        written.add(input);
        terminal.writeText('\r\ndisk-observed-output\r\n');
      };
      sessions.sessions.add(
        Session(
          id: 'ssh',
          host: const Host(id: 'ssh', name: 'Server', hostname: 'server.test'),
          phase: SessionPhase.ready,
          engineSession: _SshSession(),
          terminal: terminal,
        ),
      );
      sessions.activeSessionId.value = 'ssh';
      await tester.tap(find.byKey(const ValueKey('agent-toggle')).first);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('agent-input')),
        '@Serv',
      );
      await pumpModelOptions(tester);
      await tester.tap(find.text('Server · 终端').hitTestable());
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('agent-input')),
        '@Server Check disk',
      );
      await tester.tap(find.byKey(const ValueKey('agent-send')));
      await tester.pumpAndSettle();
      expect(written, isEmpty);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('agent-process-toggle')),
          matching: find.textContaining('用时'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('agent-process-toggle')),
          matching: find.text('等待确认'),
        ),
        findsNothing,
      );
      expect(
        tester.widget<Text>(find.byKey(const ValueKey('agent-activity'))).data,
        '等待确认',
      );
      if (edits.isNotEmpty) {
        final edit = find.byKey(const ValueKey('agent-command-edit'));
        await tester.ensureVisible(edit);
        await tester.tap(edit);
        await tester.pumpAndSettle();
        final input = find.byKey(const ValueKey('agent-command-input'));
        final editable = tester.widget<EditableText>(
          find.descendant(of: input, matching: find.byType(EditableText)),
        );
        expect(editable.smartDashesType, SmartDashesType.disabled);
        expect(editable.smartQuotesType, SmartQuotesType.disabled);
        expect(editable.style.fontFamily, 'Cascadia Mono');
        for (final (script, badge) in edits) {
          await tester.enterText(input, script);
          await tester.pumpAndSettle();
          expect(
            find.descendant(
              of: find.byKey(const ValueKey('agent-command-risk-badge')),
              matching: find.text(badge),
            ),
            findsOneWidget,
            reason: script,
          );
          expect(written, isEmpty);
        }
      }
      final send = find.byKey(const ValueKey('agent-command-send'));
      final confirmButton = find.byKey(const ValueKey('agent-confirm-command'));
      await tester.ensureVisible(send);
      await tester.tap(send);
      await tester.pumpAndSettle();
      if (confirm) {
        expect(written, isEmpty);
        expect(confirmButton, findsOneWidget);
        expect(find.textContaining('Server · root@server.test'), findsWidgets);
        await tester.tap(find.text('取消').hitTestable());
        await tester.pumpAndSettle();
        expect(written, isEmpty);
        await tester.tap(send);
        await tester.pumpAndSettle();
        await tester.tap(confirmButton);
        await tester.pumpAndSettle();
      } else {
        expect(confirmButton, findsNothing);
      }
      final actualCommand = edits.lastOrNull?.$1 ?? initial;
      expect(written, ['${actualCommand.replaceAll('\n', '\r')}\r']);
      expect(
        jsonEncode(connect.requests.last.body),
        contains('disk-observed-output'),
      );
      expect(
        Get.find<AgentController>().entries
            .firstWhere((e) => e.command != null)
            .command!
            .state
            .value,
        AgentCommandState.sent,
      );
      expect(
        Get.find<AgentController>().entries
            .firstWhere((e) => e.command != null)
            .toMessage()
            .command!
            .command,
        actualCommand,
      );
      expect(tester.takeException(), isNull);
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('Agent 面板默认收起时不提前挂载也不实例化 lazyPut 控制器，展开后才挂载', (tester) async {
    await pump(tester);
    expect(
      find.byKey(const ValueKey('agent-panel'), skipOffstage: false),
      findsNothing,
    );
    expect(Get.isPrepared<AgentController>(), isTrue);

    await tester.tap(findAppIconButton('AI Agent'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('agent-panel')), findsOneWidget);
    expect(Get.isPrepared<AgentController>(), isFalse);
    expect(Get.isRegistered<AgentController>(), isTrue);

    await tester.tap(findAppIconButton('收起 Agent'));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('agent-panel'), skipOffstage: false),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('agent-panel')), findsNothing);
    expect(
      find.byKey(const ValueKey('agent-panel')).hitTestable(),
      findsNothing,
    );
    final ticker = tester.widget<TickerMode>(
      find
          .ancestor(
            of: find.byKey(const ValueKey('agent-panel'), skipOffstage: false),
            matching: find.byType(TickerMode, skipOffstage: false),
          )
          .first,
    );
    expect(ticker.enabled, isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('队列停靠栏支持撤回编辑（保留草稿和引用）、删除与直接发送加入当前思考，800×600 无溢出', (tester) async {
    final responses = List.generate(3, (_) => Completer<Response<dynamic>>());
    var count = 0;
    final connect = FakeAiConnect((_) => responses[count++].future);
    await pump(tester, size: const Size(800, 600), connect: connect);
    await configure(tester);
    Get.find<SessionController>().sessions.add(
      Session(
        id: 'server',
        host: const Host(id: 'server', name: 'Server', hostname: 'server.test'),
        phase: SessionPhase.ready,
        engineSession: _SshSession(),
        terminal: Terminal(),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('agent-toggle')).first);
    await tester.pumpAndSettle();
    final input = find.byKey(const ValueKey('agent-input'));
    final controller =
        tester.widget<AppTextFormField>(input).controller
            as AgentInputController;
    final agent = Get.find<AgentController>();

    await tester.enterText(input, 'initial');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await pumpModelOptions(tester);

    // 排队第 1 条：带 @Server 引用
    await tester.tap(find.byKey(const ValueKey('agent-add-context')));
    await pumpModelOptions(tester);
    await tester.tap(find.text('Server · 终端').hitTestable());
    await pumpModelOptions(tester);
    await tester.enterText(input, '${controller.text}check logs');
    await tester.tap(find.byKey(const ValueKey('agent-send')));
    await pumpModelOptions(tester);

    // 排队第 2 条：用于删除
    await tester.enterText(input, 'remove me');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('agent-send')));
    await pumpModelOptions(tester);

    // 排队第 3 条：用于直接发送加入当前思考
    await tester.enterText(input, 'steer now');
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('agent-send')));
    await pumpModelOptions(tester);

    expect(find.byKey(const ValueKey('agent-queue-dock')), findsOneWidget);
    expect(agent.queuedItems.map((i) => i.text).toList(), [
      '@Server check logs',
      'remove me',
      'steer now',
    ]);
    expect(find.text('排队消息 (3)'), findsOneWidget);

    final [editItem, deleteItem, steerItem] = agent.queuedItems;

    // 删除第 2 条
    await tester.tap(
      find.byKey(ValueKey('agent-queue-delete-${deleteItem.id}')),
    );
    await pumpModelOptions(tester);
    expect(find.text('排队消息 (2)'), findsOneWidget);
    expect(find.text('remove me'), findsNothing);

    // 输入草稿后再撤回第 1 条，应保留已有草稿并还原 @Server 高亮引用
    await tester.enterText(input, 'draft');
    await tester.pump();
    await tester.tap(find.byKey(ValueKey('agent-queue-edit-${editItem.id}')));
    await pumpModelOptions(tester);
    expect(find.text('排队消息 (1)'), findsOneWidget);
    expect(controller.text, 'draft\n@Server check logs');
    expect(controller.sessions.single.id, 'server');
    expect(
      controller.mentions.single.range.textInside(controller.text),
      '@Server',
    );

    // 直接发送第 3 条，中断当前模型请求并立即加入当前思考
    await tester.tap(
      find.byKey(ValueKey('agent-queue-send-now-${steerItem.id}')),
    );
    await pumpModelOptions(tester);
    expect(find.byKey(const ValueKey('agent-queue-dock')), findsNothing);
    expect(count, 2);
    expect(jsonEncode(connect.requests[1].body), contains('initial'));
    expect(jsonEncode(connect.requests[1].body), contains('steer now'));
    expect(jsonEncode(connect.requests[1].body), isNot(contains('remove me')));
    responses[0].complete(openAiReply('cancelled'));
    responses[1].complete(openAiReply('steered reply'));
    await tester.pumpAndSettle();
    expect(find.text('steered reply'), findsOneWidget);
    expect(agent.busy.value, isFalse);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('拖入另一服务、复用连接或重置草稿后，旧连接结果不能覆盖当前引用', (tester) async {
    final engine = _DragSshEngine();
    await pump(tester, sshEngine: engine);
    await configure(tester);
    final hosts = Get.find<HostController>();
    final services = [
      for (final id in ['alpha', 'beta', 'gamma'])
        Host(id: id, name: id, hostname: '$id.test', username: 'ops'),
    ];
    for (final host in services) {
      await hosts.save(host);
      await hosts.savePassword(host.id, 'fixture');
      engine.delays[host.id] = Completer<void>();
    }
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('agent-toggle')));
    await tester.pumpAndSettle();
    final panel = tester.state<AgentPanelState>(find.byType(AgentPanel));
    final input =
        tester
                .widget<AppTextFormField>(
                  find.byKey(const ValueKey('agent-input')),
                )
                .controller
            as AgentInputController;
    final first = panel.openAndAttachHost(services.first);
    await tester.pump();
    expect(panel.attachingHost('alpha'), isTrue);
    final second = panel.openAndAttachHost(services[1]);
    await tester.pump();
    engine.delays['alpha']!.complete();
    await tester.pump();
    await first;
    expect(panel.attachingHost('beta'), isTrue);
    expect(panel.canRestoreConversation, isFalse);
    expect(input.mentions, isEmpty);

    // 再次拖入正在打开的服务，改由会话监听接管，原 Future 不应重复关联。
    await panel.openAndAttachHost(services[1]);
    expect(panel.attachingHost('beta'), isFalse);
    expect(panel.canRestoreConversation, isFalse);
    engine.delays['beta']!.complete();
    await tester.pump();
    await second;
    await tester.pumpAndSettle();
    expect(input.sessions.single.host.id, 'beta');
    expect(input.text, '@beta ');

    final third = panel.openAndAttachHost(services.last);
    await tester.pump();
    panel.resetDraft();
    engine.delays['gamma']!.complete();
    await tester.pump();
    await third;
    await tester.pumpAndSettle();
    expect(input.mentions, isEmpty);
    expect(panel.canRestoreConversation, isTrue);
    expect(find.byKey(const ValueKey('agent-opening-host')), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('从侧栏拖拽已配置服务到 AI 对话框或折叠按钮自动打开会话并关联引用', (tester) async {
    final connect = FakeAiConnect((_) => openAiReply('已检查服务。'));
    await pump(
      tester,
      size: const Size(1280, 800),
      connect: connect,
      sshEngine: _DragSshEngine(),
    );
    await configure(tester);
    final hosts = Get.find<HostController>();
    final sessions = Get.find<SessionController>();
    const sshHost = Host(
      id: 'drag-ssh',
      name: 'DragSSH',
      hostname: 'drag.test',
      username: 'ops',
    );
    await hosts.save(sshHost);
    await hosts.savePassword(sshHost.id, 'drag-secret');
    await tester.pumpAndSettle();

    // 先在展开的 Agent 面板中准备一段草稿，再从侧栏拖入服务。
    await tester.tap(find.byKey(const ValueKey('agent-toggle')));
    await tester.pumpAndSettle();
    final input = find.byKey(const ValueKey('agent-input'));
    await tester.enterText(input, '检查磁盘');
    await tester.pump();
    final controller =
        tester.widget<AppTextFormField>(input).controller
            as AgentInputController;

    final hostRow = find.descendant(
      of: find.byKey(const ValueKey('sidebar-viewport')),
      matching: find.text('DragSSH'),
    );
    final dropZone = find.byKey(const ValueKey('agent-service-drop'));
    expect(hostRow, findsOneWidget);
    expect(dropZone, findsOneWidget);

    final gesture = await tester.startGesture(tester.getCenter(hostRow));
    await gesture.moveTo(tester.getCenter(dropZone));
    await tester.pump();
    expect(
      find.byKey(const ValueKey('agent-service-drop-overlay')),
      findsOneWidget,
    );
    await gesture.up();
    await tester.pumpAndSettle();

    expect(
      sessions.sessions.where((s) => s.host.id == 'drag-ssh'),
      hasLength(1),
    );
    expect(sessions.activeSession?.host.id, 'drag-ssh');
    expect(controller.text, '@DragSSH 检查磁盘');
    expect(controller.sessions.single.host.id, 'drag-ssh');
    expect(
      controller.mentions.single.range.textInside(controller.text),
      '@DragSSH',
    );

    // 再次拖入已打开的服务不会重复开标签，也不会重复插入相同引用。
    final gesture2 = await tester.startGesture(tester.getCenter(hostRow));
    await gesture2.moveTo(tester.getCenter(dropZone));
    await tester.pump();
    await gesture2.up();
    await tester.pumpAndSettle();
    expect(
      sessions.sessions.where((s) => s.host.id == 'drag-ssh'),
      hasLength(1),
    );
    expect(controller.mentions, hasLength(1));

    // 发送后请求包含该会话上下文。
    await tester.tap(find.byKey(const ValueKey('agent-send')));
    await tester.pumpAndSettle();
    expect(jsonEncode(connect.requests.single.body), contains('drag.test'));

    // 收起 Agent 后，拖到顶部 Agent 按钮自动展开并重新关联已有会话。
    await tester.tap(find.byKey(const ValueKey('agent-toggle')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('agent-panel')).hitTestable(),
      findsNothing,
    );
    final toggleDrop = find.byKey(const ValueKey('agent-toggle-service-drop'));
    final gesture3 = await tester.startGesture(tester.getCenter(hostRow));
    await gesture3.moveTo(tester.getCenter(toggleDrop));
    await tester.pump();
    await gesture3.up();
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('agent-panel')).hitTestable(),
      findsOneWidget,
    );
    expect(
      sessions.sessions.where((s) => s.host.id == 'drag-ssh'),
      hasLength(1),
    );
    expect(controller.text, '@DragSSH ');
    expect(controller.sessions.single.host.id, 'drag-ssh');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Agent 思考过程头部实时显示用时（秒/分/时/天），结束后固定且不再显示状态机', (tester) async {
    final timers = <_FakeStopwatch>[];
    final longReply = Completer<Response<dynamic>>();
    final shortReply = Completer<Response<dynamic>>();
    var call = 0;
    final connect = FakeAiConnect((_) {
      return switch (++call) {
        1 => openAiReply(
          '',
          calls: const [
            {
              'id': 'ctx-1',
              'type': 'function',
              'function': {'name': 'get_workspace_context', 'arguments': '{}'},
            },
          ],
        ),
        2 => longReply.future,
        3 => openAiReply(
          '',
          calls: const [
            {
              'id': 'ctx-2',
              'type': 'function',
              'function': {'name': 'get_workspace_context', 'arguments': '{}'},
            },
          ],
        ),
        _ => shortReply.future,
      };
    });
    await pump(
      tester,
      size: const Size(1280, 800),
      connect: connect,
      createTurnTimer: () {
        final watch = _FakeStopwatch(tester.binding.clock.now);
        timers.add(watch);
        return watch;
      },
    );
    await configure(tester);
    await tester.tap(find.byKey(const ValueKey('agent-toggle')));
    await tester.pumpAndSettle();

    final agent = Get.find<AgentController>();
    final process = find.byKey(const ValueKey('agent-process-toggle'));
    final firstRun = agent.send('检查当前状态');
    await tester.pump();
    await tester.pump();

    expect(
      tester.widget<Text>(find.byKey(const ValueKey('agent-activity'))).data,
      '思考中',
    );
    expect(
      find.descendant(of: process, matching: find.text('思考中')),
      findsNothing,
    );
    expect(
      find.descendant(of: process, matching: find.text('用时 0 秒')),
      findsOneWidget,
    );

    await tester.pump(const Duration(seconds: 1));
    expect(
      find.descendant(of: process, matching: find.text('用时 1 秒')),
      findsOneWidget,
    );
    await tester.pump(const Duration(seconds: 19));
    expect(
      find.descendant(of: process, matching: find.text('用时 20 秒')),
      findsOneWidget,
    );
    await tester.pump(const Duration(seconds: 45));
    expect(
      find.descendant(of: process, matching: find.text('用时 1 分 5 秒')),
      findsOneWidget,
    );

    timers.last.advance(const Duration(hours: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(
      find.descendant(of: process, matching: find.text('用时 1 小时 1 分 6 秒')),
      findsOneWidget,
    );

    timers.last.advance(const Duration(days: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(
      find.descendant(of: process, matching: find.text('用时 1 天 1 小时 1 分 7 秒')),
      findsOneWidget,
    );

    longReply.complete(openAiReply('长耗时检查完成。'));
    await firstRun;
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: process, matching: find.text('用时 1 天 1 小时 1 分 7 秒')),
      findsOneWidget,
    );
    await tester.pump(const Duration(seconds: 15));
    expect(
      find.descendant(of: process, matching: find.text('用时 1 天 1 小时 1 分 7 秒')),
      findsOneWidget,
    );

    final secondRun = agent.send('快速确认');
    await tester.pump();
    await tester.pump();
    expect(
      find.descendant(of: process.last, matching: find.text('用时 0 秒')),
      findsOneWidget,
    );
    await tester.pump(const Duration(milliseconds: 300));
    shortReply.complete(openAiReply('已完成。'));
    await secondRun;
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: process.last, matching: find.text('用时不足 1 秒')),
      findsOneWidget,
    );
    await tester.pump(const Duration(seconds: 5));
    expect(
      find.descendant(of: process.last, matching: find.text('用时不足 1 秒')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
