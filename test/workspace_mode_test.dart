import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/ai/agent_controller.dart';
import 'package:pagashell/application/ai/ai_settings_controller.dart';
import 'package:pagashell/application/gateways/gateway_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/session/recording_library.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/settings/app_shortcuts.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/domain/ai/agent_usage.dart';
import 'package:pagashell/domain/ai/ai_model.dart';
import 'package:pagashell/domain/entities/app_theme_mode.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/settings_tab.dart';
import 'package:pagashell/domain/entities/shortcut_chord.dart';
import 'package:pagashell/domain/entities/sidebar_state.dart';
import 'package:pagashell/domain/entities/workspace_preferences.dart';
import 'package:pagashell/domain/repositories/known_host_repository.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/server_status.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/presentation/components/app_text_form_field.dart';
import 'package:pagashell/presentation/forward/port_forward_center_panel.dart';
import 'package:pagashell/presentation/forward/x11_forward_center_panel.dart';
import 'package:pagashell/presentation/identities/public_key_deploy_center_panel.dart';
import 'package:pagashell/presentation/localization/app_translations.dart';
import 'package:pagashell/presentation/projects/project_center.dart';
import 'package:pagashell/presentation/proxy/dynamic_proxy_center_panel.dart';
import 'package:pagashell/presentation/settings/settings_page.dart';
import 'package:pagashell/presentation/shell/session_presentation.dart';
import 'package:pagashell/presentation/shell/widgets/session_tab_pane.dart';
import 'package:pagashell/presentation/shell/widgets/sidebar.dart';
import 'package:pagashell/presentation/shell/widgets/sidebar_search_field.dart';
import 'package:pagashell/presentation/shell/widgets/window_controls.dart';
import 'package:pagashell/presentation/shell/widgets/workspace.dart';
import 'package:pagashell/presentation/ssh/host_key_confirmation.dart';
import 'package:pagashell/presentation/terminal/server_status_panel.dart';
import 'package:pagashell/presentation/terminal/terminal_recording.dart';
import 'package:pagashell/presentation/theme/app_theme.dart';
import 'package:pagashell/presentation/workbench/workbench_controls.dart';
import 'package:pagashell/presentation/workbench/workbench_page.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'support/fake_ai_connect.dart';
import 'support/fake_sftp_session.dart';
import 'support/fake_terminal_tools.dart';
import 'support/in_memory_agent_conversation_repository.dart';
import 'support/in_memory_binding.dart';
import 'support/in_memory_settings_repository.dart';
import 'support/server_status_fixture.dart';
import 'support/shadcn_test_app.dart';
import 'support/widget_capture.dart';

class _Connection extends FakeSftpSession implements ServerStatusSource {
  int reads = 0;
  final writes = <String>[];
  @override
  void write(String data) => writes.add(data);
  @override
  Future<ServerStatusSample> readServerStatus({
    ServerStatusSample? previous,
  }) async {
    reads++;
    return statusSample();
  }
}

class _Engine implements SshEngine {
  _Engine({this.verify = false});
  final bool verify;
  final connections = <_Connection>[];
  @override
  Future<SshEngineSession> connect(
    Host host,
    SshCredentials credentials, {
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
  }) async {
    if (verify) {
      final trusted = await verifyHostKey!(
        SshHostKey(
          hostname: host.hostname,
          port: host.port,
          keyType: 'ssh-ed25519',
          fingerprint: 'test-fingerprint',
        ),
      );
      if (!trusted) throw const SshEngineException('Untrusted test host');
    }
    final connection = _Connection();
    connections.add(connection);
    return connection;
  }
}

class _KnownHosts extends Fake implements KnownHostRepository {
  @override
  Future<SshHostKey?> find(
    String hostname,
    int port, {
    ServerIdentityProtocol protocol = ServerIdentityProtocol.ssh,
  }) async => null;

  @override
  Future<bool> trustIfAbsent(SshHostKey key) async => true;

  @override
  Future<List<SshHostKey>> listAll() async => [];
}

class _Binding extends InMemoryBinding {
  _Binding({
    required super.settingsRepository,
    required super.sshEngine,
    super.localTerminalEngine,
    super.recordingsLibrary,
    super.agentHistory,
    required this.ai,
  }) : super(knownHosts: _KnownHosts());
  final FakeAiConnect ai;
  @override
  void dependencies() {
    super.dependencies();
    Get.replace<GetConnect>(ai, tag: 'ai');
  }
}

class _FailingSettings extends InMemorySettingsRepository {
  bool fail = true;

  @override
  Future<void> saveWorkspacePreferences(
    WorkspacePreferences preferences,
  ) async {
    if (fail) throw StateError('Storage unavailable');
    await super.saveWorkspacePreferences(preferences);
  }
}

void main() {
  setUpAll(
    () => loadCaptureFonts(
      fonts: [
        geistSans,
        geistMono,
        lucideIcons,
        jetBrainsMono,
        cascadiaMono,
        // macOS 上导出 Windows 英文预览时，使用内置的后备字体。
        ('Segoe UI Variable Text', geistSans.$2),
      ],
    ),
  );
  setUp(() => Get.locale = AppTranslations.defaultLocale);
  tearDown(() {
    Get.reset();
    Get.locale = null;
    Get.fallbackLocale = null;
    Get.clearTranslations();
  });

  const boundary = ValueKey('mode-capture');
  Finder byKey(String key) => find.byKey(ValueKey(key));
  Finder managementFrame() => byKey('ai-management-pane');
  double frameStroke(WidgetTester tester) =>
      shadcn.Theme.of(tester.element(managementFrame())).scaling;
  Future<void> tap(WidgetTester tester, String key) async {
    await tester.tap(byKey(key));
    await tester.pumpAndSettle();
  }

  Future<void> menuAction(
    WidgetTester tester,
    String menuKey,
    String label,
  ) async {
    await tester.tap(byKey(menuKey));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.text(label).last);
    await tester.pumpAndSettle();
  }

  Future<InMemorySettingsRepository> pump(
    WidgetTester tester, {
    WorkspaceMode mode = WorkspaceMode.ai,
    Size size = const Size(1440, 900),
    TargetPlatform platform = TargetPlatform.macOS,
    SidebarState? sidebar,
    _Engine? engine,
    FakeAiConnect? ai,
    InMemoryAgentConversationRepository? history,
    WorkspacePreferences? preferences,
    String? languageCode,
  }) async {
    final repository = InMemorySettingsRepository(
      workspacePreferences: preferences ?? WorkspacePreferences(mode: mode),
      sidebarState: sidebar,
      languageCode: languageCode,
    );
    await tester.binding.setSurfaceSize(size);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final tools = FakeTerminalTools();
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: PagaShellApp(
          binding: _Binding(
            settingsRepository: repository,
            agentHistory: history,
            sshEngine: engine ?? _Engine(),
            localTerminalEngine: tools,
            recordingsLibrary: RecordingLibrary(
              tools,
              tools,
              () async => '/recordings',
            ),
            ai: ai ?? FakeAiConnect((_) => openAiReply('检查已完成')),
          ),
          platform: platform,
        ),
      ),
    );
    await tester.pumpAndSettle();
    return repository;
  }

  test('缺失或未知的模式回退至标准模式，AI 偏好独立且忽略无效宽度', () {
    for (final value in [
      null,
      0,
      <String, dynamic>{},
      {'mode': 'other'},
    ]) {
      expect(WorkspacePreferences.fromJson(value).mode, WorkspaceMode.standard);
    }
    final restored = WorkspacePreferences.fromJson({
      'mode': 'ai',
      'aiSidebarWidth': 800,
      'aiWorkspaceWidth': -1,
      'lastConversationId': 'invalid',
    });
    expect(restored.mode, WorkspaceMode.ai);
    expect(restored.aiSidebarWidth, SidebarState.maxWidth);
    expect(restored.aiSidebarVisible, isTrue);
    expect(restored.aiWorkspaceWidth, isNull);
    expect(restored.lastConversationId, isNull);
    final saved = restored
        .copyWith(
          aiSidebarVisible: false,
          aiWorkspaceWidth: 650,
          lastConversationId: 'a' * 32,
        )
        .toJson();
    expect(WorkspacePreferences.fromJson(saved).toJson(), saved);
  });

  Future<void> configure(
    WidgetTester tester, {
    String model = 'test-model',
  }) async {
    await Get.find<AiSettingsController>().saveApi(
      format: AiApiFormat.openai,
      baseUrl: 'https://api.test/v1',
      defaultModel: model,
      apiKey: 'test-key',
    );
    await tester.pumpAndSettle();
  }

  const host = Host(id: 'db', name: 'Database', hostname: 'db.example.test');
  const credentials = SshCredentials.password('test-only');

  for (final verify in [false, true]) {
    testWidgets('拖入服务只在需要指纹确认时展开工作区（验证指纹 $verify）', (tester) async {
      final engine = _Engine(verify: verify);
      await pump(tester, engine: engine);
      final hosts = Get.find<HostController>();
      final sessions = Get.find<SessionController>();
      final agent = Get.find<AgentController>();
      const server = Host(
        id: 'drag',
        name: 'DragHost',
        hostname: 'drag.test',
        username: 'ops',
      );
      await hosts.save(server);
      await hosts.savePassword(server.id, 'test-only');
      await tap(tester, 'ai-resources');
      final drag = await tester.startGesture(
        tester.getCenter(find.text('DragHost')),
      );
      await drag.moveTo(tester.getCenter(byKey('agent-service-drop')));
      await tester.pump();
      await drag.up();
      await tester.pumpAndSettle();
      if (verify) {
        expect(find.byType(HostKeyConfirmation), findsOneWidget);
        expect(agent.selectedSessions, isEmpty);
        sessions.confirmHostKey(sessions.activeSessionId.value!, trust: true);
        await tester.pumpAndSettle();
      } else {
        expect(find.byType(Workspace), findsNothing);
      }
      expect(agent.selectedSessions.single.host.id, server.id);
      expect(engine.connections, hasLength(1));
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(sessions.closeAll);
    });
  }

  testWidgets('英文窄栏和工作区操作不溢出，AI 模式保持独立', (tester) async {
    await tester.runAsync(AppTranslations.load);
    await pump(
      tester,
      size: const Size(1100, 620),
      languageCode: 'en',
      platform: TargetPlatform.windows,
    );
    await configure(tester);
    expect(findAppIconButton('Open workspace'), findsOneWidget);
    expect(find.text('Open workspace'), findsNothing);
    await tap(tester, 'ai-workspace-toggle');
    expect(findAppIconButton('Hide workspace'), findsOneWidget);
    expect(find.text('Resources'), findsOneWidget);
    await tap(tester, 'ai-resources');
    await tester.binding.setSurfaceSize(const Size(800, 540));
    await tester.pumpAndSettle();
    expect(findAppIconButton('Back to chat'), findsOneWidget);
    await tap(tester, 'ai-workspace-toggle');
    expect(byKey('ai-conversation'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('对话、资源共用侧栏搜索位置，主题切换保留草稿和工作台的输入反馈', (tester) async {
    await pump(tester, size: const Size(1200, 760));
    await configure(tester, model: 'deepseek-v4.1-flash');
    final settings = Get.find<SettingsController>();
    final agent = Get.find<AgentController>();
    final composer = byKey('ai-composer-surface');
    final prompts = byKey('ai-prompt-actions');
    final input = byKey('agent-input');
    final welcome = byKey('ai-welcome');
    final search = byKey('agent-history-search');
    final send = byKey('agent-send');
    final position = tester.getRect(search);
    expect(find.byType(WorkbenchSectionTab), findsNWidgets(2));
    expect(find.byType(SidebarSearchField), findsOneWidget);
    expect(tester.widget<shadcn.PrimaryButton>(send).onPressed, isNull);
    await tap(tester, 'ai-resources');
    expect(tester.getRect(byKey('sidebar-search')).topLeft, position.topLeft);
    await tap(tester, 'ai-conversations');
    expect(tester.getRect(search), position);
    final draft = tester.widget<AppTextFormField>(input).controller;
    await tester.enterText(input, '请优先看生产环境');
    await tester.pumpAndSettle();
    await tester.tap(find.text('日志分析'));
    await tester.pumpAndSettle();
    final combined = draft.text;
    expect(combined, '请优先看生产环境 分析最近的错误日志，归纳异常原因和排查建议');
    await tester.tap(find.text('日志分析'));
    await tester.pumpAndSettle();
    expect(draft.text, combined);
    expect(agent.entries, isEmpty);
    expect(tester.widget<shadcn.PrimaryButton>(send).onPressed, isNotNull);
    for (final mode in [
      AppThemeMode.light,
      AppThemeMode.dark,
      AppThemeMode.glass,
    ]) {
      settings.themeMode.value = mode;
      await tester.pumpAndSettle();
      final context = tester.element(composer);
      final command =
          tester.widget<DecoratedBox>(composer).decoration as BoxDecoration;
      expect(
        command.border,
        Border.all(color: AppTheme.workbenchAccent(context)),
      );
      expect(
        command.borderRadius,
        BorderRadius.circular(AppTheme.workbenchPanelRadius),
      );
      expect(command.gradient != null, mode == AppThemeMode.glass);
      expect(tester.getRect(welcome).left, tester.getRect(composer).left);
      expect(
        tester.getRect(welcome).bottom,
        lessThan(tester.getRect(composer).top),
      );
      expect(
        tester.getRect(prompts).top,
        greaterThan(tester.getRect(composer).bottom),
      );
      expect(tester.getRect(prompts).width, tester.getRect(composer).width);
      expect(draft.text, combined);
      await captureWidget(tester, boundary, 'ai-compose-${mode.name}');
    }
    await tester.tap(search);
    await tester.pumpAndSettle();
    final resting =
        tester.widget<DecoratedBox>(composer).decoration as BoxDecoration;
    expect(
      resting.border,
      Border.all(color: AppTheme.workbenchBorder(tester.element(composer))),
    );
    await tap(tester, 'ai-workspace-toggle');
    final quick =
        tester.widget<DecoratedBox>(byKey('welcome-command-bar')).decoration
            as BoxDecoration;
    expect(quick.borderRadius, resting.borderRadius);
    expect(quick.gradient, resting.gradient);
    expect(draft.text, combined);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('会话列表与标准侧栏等高，非当前会话操作不切换正文', (tester) async {
    const titles = ['排查应用日志异常', '数据库连接池分析', '云主机进程巡检'];
    var titleIndex = 0;
    final ai = FakeAiConnect(
      (request) => request.body.containsKey('tools')
          ? openAiReply('检查结果正常，暂无需要处理的异常。')
          : openAiReply(titles[titleIndex++]),
    );
    await pump(tester, size: const Size(1200, 760), ai: ai);
    await configure(tester, model: 'deepseek-v4.1-flash');
    final agent = Get.find<AgentController>();
    final settings = Get.find<SettingsController>();
    settings.themeMode.value = AppThemeMode.glass;
    for (final title in titles) {
      await agent.send(title);
      await tester.pumpAndSettle();
      await tap(tester, 'agent-history-new-chat');
    }
    final newest = agent.conversations.first;
    final oldest = agent.conversations.last;
    WorkbenchBackground background() =>
        tester
                .widget<CustomPaint>(
                  find.descendant(
                    of: byKey('ai-conversation'),
                    matching: find.byWidgetPredicate(
                      (widget) =>
                          widget is CustomPaint &&
                          widget.painter is WorkbenchBackground,
                    ),
                  ),
                )
                .painter!
            as WorkbenchBackground;
    expect(background().showLines, isTrue);
    expect(find.text('今天'), findsOneWidget);
    expect(agent.conversations.map((item) => item.title), titles.reversed);
    expect(
      tester.getSize(byKey('agent-history-open-${newest.id}')).height,
      AppTheme.sidebarItemHeight,
    );
    await captureWidget(tester, boundary, 'ai-home-glass', pixelRatio: 2);
    await tap(tester, 'agent-history-open-${newest.id}');
    await menuAction(tester, 'agent-history-menu-${oldest.id}', '重命名');
    expect(agent.currentConversationId.value, newest.id);
    await tester.tap(find.text('取消').last);
    await tester.pumpAndSettle();
    expect(agent.entries.first.text, titles.last);
    expect(background().showLines, isFalse);
    expect(byKey('ai-prompt-actions'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('左右开关同尺寸、镜像，AI 主对话移除重复标题栏', (tester) async {
    await pump(tester);
    final left = byKey('sidebar-toggle');
    final right = byKey('ai-workspace-toggle');
    expect(tester.getSize(left), tester.getSize(right));
    expect(tester.getCenter(left).dy, tester.getCenter(right).dy);
    expect(
      tester.getRect(right).right,
      1440 - AppTheme.macWindowToolbarRightInset,
    );
    final icons = tester.widgetList<SidebarToggleIcon>(
      find.byType(SidebarToggleIcon),
    );
    expect(icons.map((icon) => (icon.right, icon.visible)), [
      (false, true),
      (true, false),
    ]);
    expect(byKey('agent-history'), findsNothing);
    expect(byKey('agent-new-chat'), findsNothing);
    expect(byKey('agent-history-new-chat'), findsOneWidget);
    expect(findAppIconButton('AI 设置'), findsNothing);
    expect(find.text('新对话'), findsOneWidget);
    expect(find.text('展开工作区'), findsNothing);
    final rightRect = tester.getRect(right);
    final settingsRect = tester.getRect(byKey('app-settings-button'));
    await tap(tester, 'ai-workspace-toggle');
    expect(tester.getRect(right), rightRect);
    expect(tester.getRect(byKey('app-settings-button')), settingsRect);
    expect(
      tester.widget<AnimatedOpacity>(byKey('workspace-toggle-fill')).opacity,
      0,
    );
    await tap(tester, 'sidebar-toggle');
    expect(
      tester.widget<AnimatedOpacity>(byKey('sidebar-toggle-fill')).opacity,
      1,
    );
    expect(tester.getRect(right), rightRect);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('左右栏收放保留内容宽度，连续点击从当前进度反向', (tester) async {
    final repo = await pump(tester);
    await configure(tester);
    final left = byKey('sidebar-viewport');
    final right = byKey('agent-sidebar-viewport');
    final chat = byKey('ai-conversation');
    final history = byKey('agent-history-search');
    final original = tester.getRect(chat);
    final searchWidth = tester.getSize(history).width;
    final half = AppTheme.sidebarTransitionDuration ~/ 2;

    await tester.tap(byKey('sidebar-toggle'));
    await tester.pump();
    await tester.pump(half);
    final partialLeft = tester.getSize(left).width;
    expect(partialLeft, greaterThan(0));
    expect(partialLeft, lessThan(original.left));
    expect(tester.getSize(history).width, searchWidth);
    expect(tester.getRect(managementFrame()).left, partialLeft);
    expect(tester.getRect(chat).left, partialLeft + frameStroke(tester));
    await tester.tap(byKey('sidebar-toggle'));
    await tester.pump();
    expect(tester.getSize(left).width, closeTo(partialLeft, 0.01));
    await tester.pumpAndSettle();
    expect(tester.getRect(chat), original);
    expect(repo.workspacePreferences.aiSidebarVisible, isTrue);

    await tester.tap(byKey('ai-workspace-toggle'));
    await tester.pump();
    await tester.pump(half);
    final partialRight = tester.getSize(right).width;
    final start = byKey('ai-connection-start');
    final fullWidth = tester.getSize(start).width;
    expect(partialRight, greaterThan(0));
    expect(partialRight, lessThan(fullWidth));
    expect(
      tester.getRect(chat).right,
      closeTo(original.right - partialRight, 0.01),
    );
    await captureWidget(tester, boundary, 'ai-workspace-opening');
    await tester.pumpAndSettle();
    expect(tester.getSize(right).width, fullWidth);
    final title = tester.getRect(byKey('welcome-command-bar'));
    await tester.tap(byKey('sidebar-toggle'));
    await tester.pump();
    await tester.pump(half);
    expect(tester.getRect(byKey('welcome-command-bar')), title);
    await tester.pumpAndSettle();
    expect(tester.getSize(right).width, fullWidth);
    expect(tester.getRect(byKey('welcome-command-bar')), title);
    await tap(tester, 'sidebar-toggle');
    await tester.tap(byKey('welcome-search-input'));
    await tester.pumpAndSettle();
    expect(byKey('welcome-search-popover'), findsOneWidget);
    await tester.tap(byKey('ai-workspace-toggle'));
    await tester.pump();
    const frame = Duration(milliseconds: 16);
    await tester.pump(frame);
    expect(
      tester
          .widget<shadcn.TextField>(byKey('welcome-search-input'))
          .focusNode!
          .hasFocus,
      isFalse,
    );
    await tester.pump(half - frame);
    final closing = tester.getSize(right).width;
    expect(closing, greaterThan(0));
    expect(closing, lessThan(fullWidth));
    expect(tester.getSize(start).width, fullWidth);
    expect(byKey('welcome-search-popover'), findsNothing);
    final composer = find.descendant(
      of: byKey('agent-input'),
      matching: find.byType(EditableText),
    );
    expect(tester.widget<EditableText>(composer).focusNode.hasFocus, isTrue);
    await tester.tap(byKey('ai-workspace-toggle'));
    await tester.pump();
    expect(tester.getSize(right).width, closeTo(closing, 0.01));
    await tester.pumpAndSettle();
    expect(tester.getSize(right).width, fullWidth);
    await tap(tester, 'ai-workspace-toggle');
    expect(find.byType(Workspace), findsNothing);
    expect(tester.getRect(chat), original);
    expect(repo.workspacePreferences.aiWorkspaceWidth, isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('空间不足时两侧协同收放，紧凑窗口从右侧滑入和退出', (tester) async {
    final repo = await pump(tester, size: const Size(1100, 650));
    final half = AppTheme.sidebarTransitionDuration ~/ 2;
    final left = byKey('sidebar-viewport');
    final original = tester.getSize(left).width;
    await tester.tap(byKey('ai-workspace-toggle'));
    await tester.pump();
    await tester.pump(half);
    expect(tester.getSize(left).width, lessThan(original));
    expect(tester.getSize(left).width, greaterThan(AppTheme.sidebarMinWidth));
    await tester.pumpAndSettle();
    expect(tester.getSize(left).width, AppTheme.sidebarMinWidth);
    await tap(tester, 'ai-workspace-toggle');
    expect(tester.getSize(left).width, original);
    await tester.binding.setSurfaceSize(const Size(800, 580));
    await tester.pumpAndSettle();
    for (final opening in [true, false]) {
      await tester.tap(byKey('ai-workspace-toggle'));
      await tester.pump();
      await tester.pump(half);
      final rect = tester.getRect(byKey('ai-connection-start'));
      expect(rect.width, closeTo(800 - 2 * frameStroke(tester), 0.01));
      expect(rect.left, greaterThan(0));
      expect(rect.left, lessThan(800));
      expect(byKey('ai-conversation'), findsOneWidget);
      if (opening) await captureWidget(tester, boundary, 'ai-compact-opening');
      await tester.pumpAndSettle();
      expect(byKey('ai-conversation'), opening ? findsNothing : findsOneWidget);
      expect(find.byType(Workspace), opening ? findsOneWidget : findsNothing);
    }
    expect(repo.workspacePreferences.aiSidebarVisible, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('系统减少动态效果时不等待分栏动画', (tester) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await pump(tester);
    await tester.tap(byKey('sidebar-toggle'));
    await tester.pump();
    expect(byKey('agent-history-search'), findsNothing);
    expect(tester.getRect(managementFrame()).left, 0);
    expect(tester.getRect(byKey('ai-conversation')).left, frameStroke(tester));
    await tester.tap(byKey('ai-workspace-toggle'));
    await tester.pump();
    expect(
      tester.getSize(byKey('agent-sidebar-viewport')).width,
      tester.getSize(byKey('ai-connection-start')).width,
    );
    await tester.tap(byKey('welcome-search-input'));
    await tester.pumpAndSettle();
    expect(byKey('welcome-search-popover'), findsOneWidget);
    await tester.tap(byKey('ai-workspace-toggle'));
    await tester.pump();
    expect(find.byType(Workspace), findsNothing);
    await tester.pumpAndSettle();
    expect(byKey('welcome-search-popover'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('Windows 英文窄窗口切换转发中心、设置、右栏和对话，布局无溢出', (tester) async {
    await tester.runAsync(AppTranslations.load);
    await pump(
      tester,
      size: const Size(800, 540),
      languageCode: 'en',
      platform: TargetPlatform.windows,
    );
    await tap(tester, 'global-forward-header-button');
    expect(
      tester.getSize(find.byType(Workspace)).width,
      greaterThanOrEqualTo(AppTheme.agentMinWorkspaceWidth),
    );
    expect(find.byType(Sidebar), findsOneWidget);
    final sidebar = tester.state(find.byType(Sidebar));
    final pane = tester.getRect(managementFrame());
    await tap(tester, 'global-proxy-header-button');
    expect(tester.state(find.byType(Sidebar)), same(sidebar));
    await captureWidget(tester, boundary, 'ai-compact-proxy');
    await tap(tester, 'app-settings-button');
    expect(tester.getRect(managementFrame()), pane);
    expect(
      tester.getSize(find.byType(Workspace)).width,
      pane.width - 2 * frameStroke(tester),
    );
    expect(tester.state(find.byType(Sidebar)), same(sidebar));
    await tap(tester, 'ai-conversations');
    expect(byKey('agent-history-search').hitTestable(), findsOneWidget);
    expect(find.byType(SettingsPage), findsOneWidget);
    await captureWidget(tester, boundary, 'ai-compact-settings');
    await tap(tester, 'ai-chat-tab');
    expect(find.byType(Workspace), findsNothing);
    await tap(tester, 'ai-workspace-toggle');
    expect(byKey('ai-connection-start'), findsOneWidget);
    await tap(tester, 'app-settings-button');
    expect(byKey('ai-chat-tab'), findsOneWidget);
    await tap(
      tester,
      'session-tab-close-${SessionController.settingsSessionId}',
    );
    expect(find.byType(DynamicProxyCenterPanel), findsOneWidget);
    await tap(
      tester,
      'session-tab-close-${SessionController.globalDynamicProxySessionId}',
    );
    expect(find.byType(PortForwardCenterPanel), findsOneWidget);
    await tap(
      tester,
      'session-tab-close-${SessionController.globalPortForwardSessionId}',
    );
    expect(byKey('ai-connection-start'), findsOneWidget);
    await tap(tester, 'ai-workspace-toggle');
    expect(byKey('ai-conversation'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('打开管理页后显示单图标对话入口，关闭最后一页后隐藏并保留草稿', (tester) async {
    await pump(tester, size: const Size(1200, 760));
    await configure(tester);
    final sessions = Get.find<SessionController>();
    final input = byKey('agent-input');
    final chat = byKey('ai-chat-tab');
    final left = tester.getRect(
      byKey('global-public-key-deploy-header-button'),
    );
    final right = tester.getRect(byKey('open-code-projects'));
    expect(chat, findsNothing);
    expect(byKey('ai-page-list'), findsNothing);
    expect(byKey('ai-window-title'), findsNothing);
    await tester.enterText(input, '保留草稿');
    await tap(tester, 'app-settings-button');
    final position = tester.getRect(chat);
    expect(left.right, lessThan(position.left));
    expect(position.right, lessThan(right.left));
    expect(position.width, AppTheme.workbenchTabWidth);
    expect(position.top, AppTheme.sessionPaneTopMargin);
    expect(position.bottom, AppTheme.windowHeaderHeight);
    expect(
      find.descendant(of: chat, matching: find.byType(Text)),
      findsNothing,
    );
    expect(
      find.descendant(of: chat, matching: find.byType(AppIcon)),
      findsOneWidget,
    );
    final settings = sessions.activeSessionId.value!;
    final settingsTab = 'ai-page-tab-$settings';
    await tap(tester, 'global-forward-header-button');
    final forward = sessions.activeSessionId.value!;
    expect(tester.getRect(chat).left, tester.getRect(managementFrame()).left);
    expect(tester.getRect(byKey('open-code-projects')), right);
    expect(byKey(settingsTab).hitTestable(), findsOneWidget);
    await tap(tester, settingsTab);
    expect(find.byType(SettingsPage), findsOneWidget);
    await tap(tester, 'app-settings-button');
    expect(sessions.tabs, hasLength(2));
    await tap(tester, 'session-tab-close-$forward');
    expect(sessions.activeSessionId.value, settings);
    expect(byKey('sidebar-search'), findsOneWidget);
    expect(byKey('ai-page-tab-$forward'), findsNothing);
    await tap(tester, 'ai-chat-tab');
    expect(
      tester.getRect(chat).left,
      tester.getRect(byKey('ai-conversation')).left - frameStroke(tester),
    );
    expect(byKey('ai-floating-title'), findsNothing);
    expect(tester.widget<AppTextFormField>(input).controller.text, '保留草稿');
    expect(byKey(settingsTab).hitTestable(), findsOneWidget);
    await tap(tester, settingsTab);
    await tap(tester, 'session-tab-close-$settings');
    expect(sessions.tabs, isEmpty);
    expect(chat, findsNothing);
    expect(byKey('ai-page-list'), findsNothing);
    expect(tester.widget<AppTextFormField>(input).controller.text, '保留草稿');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('工作台样式的对话图标跟随实际左栏宽度，收起后避开窗口操作', (tester) async {
    await pump(tester, size: const Size(1200, 760));
    await tap(tester, 'app-settings-button');
    await tap(tester, 'ai-chat-tab');
    final chat = byKey('ai-conversation');
    final home = byKey('ai-chat-tab');
    final surface = byKey('ai-chat-tab-surface');
    final tools = byKey('global-public-key-deploy-header-button');
    WorkspaceTabPainter painter() =>
        tester.widget<CustomPaint>(surface).painter! as WorkspaceTabPainter;
    void expectAligned() {
      expect(
        tester.getRect(home).left,
        closeTo(tester.getRect(chat).left - frameStroke(tester), .01),
      );
      expect(painter().radius.bottomLeft, Radius.zero);
    }

    expectAligned();
    final resize = await tester.startGesture(tester.getRect(chat).centerLeft);
    await resize.moveBy(const Offset(96, 0));
    await tester.pump();
    expect(tester.getRect(home).left, greaterThan(SidebarState.defaultWidth));
    expectAligned();
    await resize.up();
    await tester.pumpAndSettle();
    expectAligned();
    final expanded = tester.getRect(home).left;
    await tester.tap(byKey('sidebar-toggle'));
    await tester.pump();
    await tester.pump(AppTheme.sidebarTransitionDuration ~/ 3);
    expect(tester.getRect(chat).left, lessThan(expanded));
    expectAligned();
    await tester.pumpAndSettle();
    expect(tester.getRect(home).left, greaterThan(tester.getRect(tools).right));
    expect(painter().radius.bottomLeft.x, greaterThan(0));
    expect(home.hitTestable(), findsOneWidget);
    await tap(tester, 'sidebar-toggle');
    expectAligned();
    expect(tester.getRect(home).left, expanded);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('窄屏从溢出菜单切换管理页，固定对话标签始终可用', (tester) async {
    await tester.runAsync(AppTranslations.load);
    await pump(
      tester,
      size: const Size(800, 600),
      languageCode: 'en',
      platform: TargetPlatform.windows,
    );
    final sessions = Get.find<SessionController>();
    await tap(tester, 'app-settings-button');
    await tap(tester, 'global-proxy-header-button');
    await tap(tester, 'open-playback');
    expect(byKey('ai-chat-tab').hitTestable(), findsOneWidget);
    expect(
      byKey('ai-page-tab-${SessionController.recordingsSessionId}')
          .hitTestable(),
      findsOneWidget,
    );
    await menuAction(tester, 'ai-page-list', '设置'.tr);
    expect(sessions.activeSession?.kind, SessionKind.settings);
    expect(
      byKey('ai-page-tab-${SessionController.settingsSessionId}').hitTestable(),
      findsOneWidget,
    );
    await tap(tester, 'ai-chat-tab');
    expect(byKey('ai-conversation'), findsOneWidget);
    expect(find.byType(Workspace), findsNothing);
    await Get.find<SettingsController>().setWorkspacePreferences(
      aiSidebarWidth: AppTheme.sidebarMaxWidth,
    );
    await tester.pumpAndSettle();
    final home = byKey('ai-chat-tab');
    expect(tester.getRect(home).left, AppTheme.sidebarMaxWidth);
    expect(
      tester.getRect(home).left,
      tester.getRect(byKey('ai-conversation')).left - frameStroke(tester),
    );
    expect(home.hitTestable(), findsOneWidget);
    expect(byKey('ai-page-list').hitTestable(), findsOneWidget);
    expect(
      tester.getRect(byKey('ai-page-list')).right,
      lessThanOrEqualTo(tester.getRect(byKey('open-code-projects')).left),
    );
    await captureWidget(tester, boundary, 'ai-menu-only');
    await menuAction(tester, 'ai-page-list', '设置'.tr);
    expect(sessions.activeSession?.kind, SessionKind.settings);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  const tools = {
    'global-forward-header-button': (
      SessionKind.portForward,
      PortForwardCenterPanel,
    ),
    'global-x11-header-button': (SessionKind.x11Forward, X11ForwardCenterPanel),
    'global-proxy-header-button': (
      SessionKind.dynamicProxy,
      DynamicProxyCenterPanel,
    ),
    'global-public-key-deploy-header-button': (
      SessionKind.publicKeyDeploy,
      PublicKeyDeployCenterPanel,
    ),
    'open-code-projects': (SessionKind.remoteCode, ProjectCenter),
    'open-playback': (SessionKind.recordings, RecordingPage),
    'app-settings-button': (SessionKind.settings, SettingsPage),
  };

  testWidgets('窄窗口依次打开七个工具，左栏保持对齐，临时限宽不覆盖偏好', (tester) async {
    await tester.runAsync(AppTranslations.load);
    final repository = await pump(
      tester,
      size: const Size(800, 540),
      languageCode: 'en',
      platform: TargetPlatform.windows,
      preferences: const WorkspacePreferences(
        mode: WorkspaceMode.ai,
        aiSidebarWidth: AppTheme.sidebarMaxWidth,
      ),
    );
    tester.platformDispatcher.textScaleFactorTestValue = 1.25;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpAndSettle();
    final left = tester.element(byKey('ai-sidebar-content'));
    Rect? initial;
    for (final entry in tools.entries) {
      await tap(tester, entry.key);
      expect(tester.takeException(), isNull, reason: entry.key);
      final sidebar = tester.getRect(byKey('sidebar-viewport'));
      initial ??= sidebar;
      expect(sidebar, initial);
      expect(tester.element(byKey('ai-sidebar-content')), same(left));
      expect(tester.getRect(managementFrame()).left, sidebar.right);
      expect(find.byType(entry.value.$2), findsOneWidget);
      final dropGroup = switch (entry.value.$1) {
        SessionKind.portForward => 'forward',
        SessionKind.x11Forward => 'x11',
        SessionKind.dynamicProxy => 'proxy',
        _ => null,
      };
      if (dropGroup != null) {
        final zone = byKey('global-$dropGroup-sidebar-drop-zone');
        expect(zone.hitTestable(), findsOneWidget, reason: entry.key);
      }
      if (entry.value.$1 == SessionKind.dynamicProxy) {
        expect(
          tester.getRect(byKey('global-proxy-tun-help')).right,
          lessThan(tester.getRect(managementFrame()).right),
        );
        await captureWidget(tester, boundary, 'ai-scaled-proxy');
      }
      expect(byKey('ai-resources').hitTestable(), findsOneWidget);
      expect(byKey('ai-conversations').hitTestable(), findsOneWidget);
      expect(byKey('ai-chat-tab').hitTestable(), findsOneWidget);
    }
    expect(
      repository.workspacePreferences.aiSidebarWidth,
      AppTheme.sidebarMaxWidth,
    );
    await tester.binding.setSurfaceSize(const Size(1280, 760));
    await tester.pumpAndSettle();
    expect(tester.getRect(managementFrame()).left, AppTheme.sidebarMaxWidth);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('英文大字号管理标签可滚动，左右箭头不遮挡标题、关闭按钮和窗口工具', (tester) async {
    await tester.runAsync(AppTranslations.load);
    await pump(tester, size: const Size(1040, 760), languageCode: 'en');
    final settings = Get.find<SettingsController>();
    final sessions = Get.find<SessionController>();
    settings.themeMode.value = AppThemeMode.dark;
    for (final entry in tools.keys) {
      await tap(tester, entry);
    }
    tester.platformDispatcher.textScaleFactorTestValue = 1.35;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpAndSettle();
    final left = byKey('ai-page-scroll-left');
    final right = byKey('ai-page-scroll-right');
    final current = byKey('ai-page-tab-${sessions.activeSessionId.value}');
    final close = byKey('session-tab-close-${sessions.activeTabId}');
    expect(left.hitTestable(), findsOneWidget);
    expect(
      tester.getRect(right).right,
      lessThan(tester.getRect(byKey('open-code-projects')).left),
    );
    expect(tester.getRect(close).right, lessThan(tester.getRect(left).left));
    expect(close.hitTestable(), findsOneWidget);
    final position = Scrollable.of(
      tester.element(current),
      axis: Axis.horizontal,
    ).position;
    final end = position.pixels;
    expect(end, greaterThan(0));
    await captureWidget(tester, boundary, 'ai-tool-english');
    await tap(tester, 'ai-page-scroll-left');
    expect(position.pixels, lessThan(end));
    expect(right.hitTestable(), findsOneWidget);
    await tap(tester, 'ai-page-scroll-right');
    expect(position.pixels, closeTo(end, 1));
    expect(current.hitTestable(), findsOneWidget);
    await tap(tester, 'ai-chat-tab');
    expect(byKey('ai-conversation'), findsOneWidget);
    expect(byKey('ai-page-list').hitTestable(), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final mode in WorkspaceMode.values) {
    testWidgets('${mode.name} 顶栏各工具的页面、标签和标题对应', (tester) async {
      await pump(tester, mode: mode, size: const Size(1200, 760));
      final settings = Get.find<SettingsController>();
      settings.themeMode.value = AppThemeMode.glass;
      final sessions = Get.find<SessionController>();
      await tester.pumpAndSettle();
      if (mode == WorkspaceMode.ai) {
        await configure(tester, model: 'deepseek-v4.1-flash');
      }
      for (final entry in tools.entries) {
        final (kind, pageType) = entry.value;
        await tap(tester, entry.key);
        final active = sessions.activeSession!;
        expect(active.kind, kind);
        expect(find.byType(pageType), findsOneWidget);
        final tab = find.byWidgetPredicate(
          (w) => w is SessionTabLabel && w.active && w.session.id == active.id,
        );
        expect(tab, findsOneWidget, reason: '${kind.name} 当前标签');
        expect(
          tab.hitTestable(),
          findsOneWidget,
          reason: '${kind.name} ${tester.getRect(tab)}',
        );
        expect(
          find.descendant(of: tab, matching: find.text(active.kindLabel)),
          findsOneWidget,
        );
        final frame = find.byType(shadcn.TabPane<String>);
        expect(frame, findsOneWidget);
        final pane = tester.widget<shadcn.TabPane<String>>(frame);
        expect(pane.items[pane.focused].data, sessions.activeTabId);
        final context = tester.element(frame);
        expect(pane.backgroundColor, AppTheme.shellBackground(context));
        expect(pane.borderRadius, AppTheme.sessionPaneRadius(context));
        expect(tester.getRect(tab).bottom, AppTheme.windowHeaderHeight);
        final heading = find.descendant(
          of: find.byType(pageType),
          matching: kind == SessionKind.settings
              ? byKey('settings-page-title')
              : find.text(active.kindLabel),
        );
        expect(tester.widget<Text>(heading.first).style, switch (kind) {
          SessionKind.settings => AppTheme.workbenchTitleStyle,
          SessionKind.remoteCode => AppTheme.workbenchPageTitleStyle,
          _ => AppTheme.workbenchPanelTitleStyle,
        });
        expect(
          byKey('session-tab-close-${sessions.activeTabId}').hitTestable(),
          findsOneWidget,
        );
        expect(
          tester.getRect(find.byType(pageType)).top,
          AppTheme.windowHeaderHeight + pane.border!.width,
        );
        await captureWidget(tester, boundary, '${mode.name}-tool-${kind.name}');
        if (mode == WorkspaceMode.ai && kind == SessionKind.dynamicProxy) {
          await tap(tester, 'ai-conversations');
        }
      }
      await tap(
        tester,
        mode == WorkspaceMode.ai ? 'ai-chat-tab' : 'open-workbench',
      );
      await captureWidget(tester, boundary, '${mode.name}-tool-home');
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('顶栏管理页共用左栏，仅三个拖放工具切到资源，返回时保留终端和草稿', (tester) async {
    await pump(tester);
    await configure(tester);
    final sessions = Get.find<SessionController>();
    final input = byKey('agent-input');
    await tester.enterText(input, '排查延迟');
    final id = await sessions.open(host, credentials);
    final connection = sessions.sessionById(id)!.engineSession;
    await tester.pumpAndSettle();
    final workspace = find.byType(Workspace);
    final initialSize = tester.getSize(workspace);
    final initial = tester.state(workspace);
    final left = tester.element(byKey('ai-sidebar-content'));
    final search = byKey('agent-history-search');
    final historySearch = tester.widget<shadcn.TextField>(search).controller!;
    await tester.enterText(search, '保留历史筛选');
    expect(initialSize.width, lessThan(1440));
    expect(byKey('open-workbench'), findsNothing);
    for (final entry in tools.entries) {
      await tap(tester, entry.key);
      expect(sessions.activeSession?.kind, entry.value.$1);
      final needsResources = {
        SessionKind.portForward,
        SessionKind.x11Forward,
        SessionKind.dynamicProxy,
      }.contains(entry.value.$1);
      expect(
        find.byType(Sidebar),
        needsResources ? findsOneWidget : findsNothing,
      );
      expect(
        tester.getSize(managementFrame()).width,
        1440 - SidebarState.defaultWidth,
      );
      expect(
        tester.getSize(workspace).width,
        tester.getSize(managementFrame()).width - 2 * frameStroke(tester),
      );
      expect(tester.element(byKey('ai-sidebar-content')), same(left));
      expect(byKey('ai-conversations').hitTestable(), findsOneWidget);
      expect(byKey('ai-resources').hitTestable(), findsOneWidget);
      expect(byKey('sidebar-toggle').hitTestable(), findsOneWidget);
      expect(byKey('ai-connected').hitTestable(), findsOneWidget);
      expect(tester.state(workspace), same(initial));
      expect(byKey('ai-conversation'), findsNothing);
      expect(byKey('open-workbench'), findsNothing);
      expect(byKey('ai-chat-tab'), findsOneWidget);
      expect(find.byType(shadcn.TabPane<String>), findsOneWidget);
      expect(
        find.descendant(
          of: workspace,
          matching: find.byType(shadcn.TabPane<String>),
        ),
        findsNothing,
      );
      if (entry.value.$1 == SessionKind.portForward) {
        await captureWidget(tester, boundary, 'ai-forward');
      }
      if (needsResources) await tap(tester, 'ai-conversations');
      expect(sessions.activeSession?.kind, entry.value.$1);
      expect(
        tester.widget<shadcn.TextField>(search).controller,
        same(historySearch),
      );
      expect(historySearch.text, '保留历史筛选');
    }
    expect(sessions.connectionTabs, hasLength(1));
    await captureWidget(tester, boundary, 'ai-settings');
    await tap(tester, 'ai-chat-tab');
    expect(sessions.activeSessionId.value, id);
    expect(tester.getSize(workspace), initialSize);
    expect(tester.state(workspace), same(initial));
    expect(sessions.activeSession!.engineSession, same(connection));
    expect(tester.widget<AppTextFormField>(input).controller.text, '排查延迟');
    expect(
      tester
          .widget<SessionTabPane>(
            find.descendant(
              of: workspace,
              matching: find.byType(SessionTabPane),
            ),
          )
          .tabs
          .single
          .selectedSessionId,
      id,
    );
    expect(byKey('open-workbench'), findsNothing);
    await tap(tester, 'ai-resources');
    await tap(tester, 'ai-workspace-maximize');
    await tap(tester, 'app-settings-button');
    await tap(
      tester,
      'session-tab-close-${SessionController.settingsSessionId}',
    );
    expect(find.byType(RecordingPage), findsOneWidget);
    await tester.tap(
      byKey('ai-page-tab-${SessionController.recordingsSessionId}'),
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('关闭全部标签'));
    await tester.pumpAndSettle();
    expect(sessions.managementTabs, isEmpty);
    expect(byKey('ai-conversation'), findsNothing);
    expect(sessions.activeSessionId.value, id);
    await tap(tester, 'ai-workspace-maximize');
    expect(byKey('sidebar-search'), findsOneWidget);
    expect(tester.getSize(workspace), initialSize);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(sessions.closeAll);
  });

  testWidgets('点击或再次点击顶部对话标签都切回对话列表，普通工具保留当前左栏', (tester) async {
    await pump(tester);
    final history = byKey('agent-history-search');
    final resources = byKey('sidebar-search');
    await tester.enterText(history, '保留筛选');
    await tap(tester, 'global-forward-header-button');
    expect(resources, findsOneWidget);
    await tap(tester, 'app-settings-button');
    expect(resources, findsOneWidget);
    await tap(tester, 'ai-chat-tab');
    expect(history.hitTestable(), findsOneWidget);
    expect(find.text('保留筛选'), findsOneWidget);
    await tap(tester, 'ai-resources');
    expect(resources, findsOneWidget);
    await tap(tester, 'ai-chat-tab');
    expect(history.hitTestable(), findsOneWidget);
    await tap(tester, 'open-playback');
    expect(history, findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('关闭最后一个顶部工具才切回对话列表，保留筛选和右侧分栏', (tester) async {
    await pump(tester);
    final history = byKey('agent-history-search');
    final resources = byKey('sidebar-search');
    await tester.enterText(history, '保留筛选');
    await tap(tester, 'global-forward-header-button');
    expect(resources, findsOneWidget);
    await tap(
      tester,
      'session-tab-close-${SessionController.globalPortForwardSessionId}',
    );
    expect(byKey('ai-chat-tab'), findsNothing);
    expect(history.hitTestable(), findsOneWidget);
    expect(find.text('保留筛选'), findsOneWidget);

    await tap(tester, 'ai-workspace-toggle');
    await tap(tester, 'app-settings-button');
    await tap(tester, 'global-proxy-header-button');
    expect(resources, findsOneWidget);
    await tap(
      tester,
      'session-tab-close-${SessionController.globalDynamicProxySessionId}',
    );
    expect(byKey('ai-chat-tab'), findsOneWidget);
    expect(find.byType(SettingsPage), findsOneWidget);
    expect(resources, findsOneWidget);
    expect(byKey('ai-conversation'), findsNothing);
    await tap(
      tester,
      'session-tab-close-${SessionController.settingsSessionId}',
    );
    expect(byKey('ai-chat-tab'), findsNothing);
    expect(byKey('ai-conversation'), findsOneWidget);
    expect(byKey('ai-connection-start'), findsOneWidget);
    expect(history.hitTestable(), findsOneWidget);
    expect(find.text('保留筛选'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('收起左栏后普通工具保持收起，拖放工具临时展开且不改写偏好', (tester) async {
    final repository = await pump(tester);
    final historySearch = byKey('agent-history-search');
    await tester.enterText(historySearch, '上一次搜索');
    await tester.pumpAndSettle();
    await tap(tester, 'sidebar-toggle');
    await tap(tester, 'app-settings-button');
    expect(tester.getSize(managementFrame()).width, 1440);
    expect(byKey('ai-sidebar-content'), findsNothing);
    await tap(tester, 'sidebar-toggle');
    expect(find.byType(SettingsPage), findsOneWidget);
    expect(historySearch, findsOneWidget);
    await tap(tester, 'sidebar-toggle');
    expect(repository.workspacePreferences.aiSidebarVisible, isFalse);
    await tap(tester, 'global-x11-header-button');
    expect(byKey('sidebar-search').hitTestable(), findsOneWidget);
    expect(repository.workspacePreferences.aiSidebarVisible, isFalse);
    await tap(tester, 'open-playback');
    expect(byKey('sidebar-search').hitTestable(), findsOneWidget);
    await tap(tester, 'sidebar-toggle');
    expect(byKey('ai-sidebar-content'), findsNothing);
    expect(find.byType(RecordingPage), findsOneWidget);
    await tap(tester, 'ai-page-tab-${SessionController.globalX11SessionId}');
    expect(byKey('sidebar-search').hitTestable(), findsOneWidget);
    await tap(tester, 'ai-chat-tab');
    expect(byKey('ai-sidebar-content'), findsNothing);
    expect(repository.workspacePreferences.aiSidebarVisible, isFalse);
    expect(find.byType(Workspace), findsNothing);
    await tap(tester, 'sidebar-toggle');
    expect(historySearch, findsOneWidget);
    expect(find.text('上一次搜索'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('工具页调整左栏宽度同步到对话，从左栏打开当前、新建和历史对话', (tester) async {
    final repository = await pump(tester, size: const Size(1200, 760));
    await configure(tester);
    final agent = Get.find<AgentController>();
    final input = byKey('agent-input');
    await agent.send('排查应用延迟');
    await agent.historySaved;
    await tester.pumpAndSettle();
    final id = agent.currentConversationId.value!;
    final conversation = byKey('agent-history-open-$id');
    await tester.enterText(input, '继续排查');
    await tap(tester, 'app-settings-button');
    await tester.dragFrom(
      tester.getRect(managementFrame()).centerLeft,
      const Offset(52, 0),
    );
    await tester.pumpAndSettle();
    final width = repository.workspacePreferences.aiSidebarWidth;
    expect(width, greaterThan(SidebarState.defaultWidth));
    expect(repository.sidebarState.width, SidebarState.defaultWidth);
    await tap(tester, 'open-playback');
    expect(tester.getRect(managementFrame()).left, width);
    await tester.tap(conversation);
    await tester.pumpAndSettle();
    expect(byKey('ai-conversation'), findsOneWidget);
    expect(tester.getRect(managementFrame()).left, width);
    expect(tester.widget<AppTextFormField>(input).controller.text, '继续排查');
    await tap(tester, 'global-forward-header-button');
    expect(tester.getRect(managementFrame()).left, width);
    await tap(tester, 'ai-conversations');
    await tap(tester, 'agent-history-new-chat');
    expect(byKey('ai-welcome'), findsOneWidget);
    expect(agent.currentConversationId.value, isNull);
    expect(tester.widget<AppTextFormField>(input).controller.text, isEmpty);
    await tap(tester, 'app-settings-button');
    await tester.tap(conversation);
    await tester.pumpAndSettle();
    expect(agent.entries.first.text, '排查应用延迟');
    expect(byKey('ai-conversation'), findsOneWidget);
    expect(Get.find<SessionController>().managementTabs, hasLength(3));
    await tester.enterText(input, '当前草稿');
    await tap(tester, 'app-settings-button');
    await menuAction(tester, 'agent-history-menu-$id', '删除对话');
    await tap(tester, 'agent-history-confirm-delete');
    expect(agent.currentConversationId.value, isNull);
    expect(find.byType(SettingsPage), findsOneWidget);
    await tap(tester, 'ai-chat-tab');
    expect(tester.widget<AppTextFormField>(input).controller.text, isEmpty);
    expect(byKey('ai-welcome'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('AI 资源树拖放按类型加入端口转发、X11 和动态代理，切换工具复用资源树', (tester) async {
    final engine = _Engine();
    final repository = await pump(
      tester,
      engine: engine,
      size: const Size(1200, 760),
    );
    Get.find<SettingsController>().themeMode.value = AppThemeMode.glass;
    const gateway = Host(
      id: 'gw',
      name: '研发网关',
      hostname: 'gw.example.test',
      gatewayType: GatewayType.page,
      pageClientId: 'dev',
    );
    final hosts = Get.find<HostController>();
    await hosts.save(host);
    await hosts.save(
      const Host(
        id: 'rdp',
        name: 'Windows',
        hostname: 'win.example.test',
        serviceType: ServiceType.rdp,
        port: 3389,
      ),
    );
    await Get.find<GatewayController>().save(gateway);
    await tester.pumpAndSettle();

    Future<void> drop(String id, String tool) async {
      final source = byKey('sidebar-host-row-$id');
      final zone = byKey('global-$tool-sidebar-drop-zone');
      expect(source.hitTestable(), findsOneWidget);
      final drag = await tester.startGesture(tester.getCenter(source));
      await tester.pump();
      await drag.moveTo(tester.getCenter(zone));
      await tester.pump();
      await drag.up();
      await tester.pumpAndSettle();
    }

    await tap(tester, 'global-forward-header-button');
    final sidebar = tester.state(find.byType(Sidebar));
    await drop(gateway.id, 'forward');
    await drop('rdp', 'forward');
    expect(repository.globalPortForwardConfig?.services ?? [], isEmpty);
    await drop(host.id, 'forward');
    expect(repository.globalPortForwardConfig?.services.single.hostId, host.id);
    await captureWidget(tester, boundary, 'ai-drag-forward');

    await tap(tester, 'ai-conversations');
    await tap(tester, 'global-x11-header-button');
    expect(tester.state(find.byType(Sidebar)), same(sidebar));
    await drop('rdp', 'x11');
    await drop(gateway.id, 'x11');
    expect(repository.x11ServiceIds, isEmpty);
    await drop(host.id, 'x11');
    expect(repository.x11ServiceIds, [host.id]);
    await captureWidget(tester, boundary, 'ai-x11');

    await tap(tester, 'ai-conversations');
    await tap(tester, 'global-proxy-header-button');
    expect(tester.state(find.byType(Sidebar)), same(sidebar));
    await drop(host.id, 'proxy');
    expect(repository.globalDynamicProxyConfig?.gateways ?? [], isEmpty);
    await drop(gateway.id, 'proxy');
    expect(
      repository.globalDynamicProxyConfig?.gateways.single.gatewayId,
      gateway.id,
    );
    expect(engine.connections, isEmpty);
    await captureWidget(tester, boundary, 'ai-drag-proxy');
    final search = byKey('sidebar-search');
    await tester.enterText(search, 'Database');
    await tester.pumpAndSettle();
    await tap(tester, 'app-settings-button');
    expect(tester.state(find.byType(Sidebar)), same(sidebar));
    expect(
      tester.widget<shadcn.TextField>(search).controller!.text,
      'Database',
    );
    await tap(tester, 'ai-conversations');
    await tap(
      tester,
      'ai-page-tab-${SessionController.globalPortForwardSessionId}',
    );
    expect(tester.state(find.byType(Sidebar)), same(sidebar));
    expect(
      tester.widget<shadcn.TextField>(search).controller!.text,
      'Database',
    );
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('快速连接复用已保存服务和最近连接，按协议筛选并打开原服务', (tester) async {
    final engine = _Engine();
    await pump(tester, engine: engine);
    await configure(tester);
    final hosts = Get.find<HostController>();
    final sessions = Get.find<SessionController>();
    final settings = Get.find<SettingsController>();
    await tap(tester, 'ai-workspace-toggle');
    expect(find.text('尚未添加服务'), findsOneWidget);
    await tester.tap(find.text('从客户端导入'));
    await tester.pumpAndSettle();
    expect(sessions.settingsTab.value, SettingsTab.dataMigration);
    expect(find.byType(SettingsPage), findsOneWidget);
    await tap(tester, 'ai-chat-tab');
    const servers = [
      Host(
        id: 'app',
        name: '应用服务器',
        hostname: 'app.example.test',
        username: 'ops',
        colorValue: 0xff0d9488,
      ),
      Host(
        id: 'win',
        name: 'Windows 开发机',
        hostname: 'win.example.test',
        username: 'dev',
        port: 3389,
        serviceType: ServiceType.rdp,
        colorValue: 0xff397bcc,
      ),
      Host(
        id: 'db',
        name: '测试数据库',
        hostname: 'db.example.test',
        username: 'admin',
      ),
      Host(
        id: 'lab',
        name: '实验室工作站',
        hostname: 'desktop.example.test',
        port: 5900,
        serviceType: ServiceType.vnc,
        colorValue: 0xff8960c1,
      ),
      Host(
        id: 'backup',
        name: '备份节点',
        hostname: 'backup.example.test',
        username: 'ops',
        port: 2222,
      ),
    ];
    for (final server in servers) {
      await hosts.save(server);
    }
    await hosts.savePassword('app', 'test-only');
    await tester.pumpAndSettle();
    expect(byKey('ai-saved-hosts'), findsOneWidget);
    expect(byKey('workbench-host-app'), findsOneWidget);
    expect(sessions.recentHostIds, isEmpty);
    await settings.recordRecentHost('backup');
    await settings.recordRecentHost('lab');
    await settings.recordRecentHost('app');
    sessions.recentHostIds.assignAll(['app', 'deleted', 'win', 'db']);
    await tester.pumpAndSettle();
    expect(byKey('ai-saved-hosts'), findsNothing);
    expect(byKey('welcome-host-app'), findsOneWidget);
    expect(byKey('welcome-host-backup'), findsOneWidget);
    expect(byKey('welcome-host-deleted'), findsNothing);
    expect(tester.widget<Text>(byKey('ai-connection-count')).data, '5');
    expect(
      tester.getTopLeft(byKey('welcome-host-app')).dy,
      lessThan(tester.getTopLeft(byKey('welcome-host-lab')).dy),
    );
    await captureWidget(tester, boundary, 'ai-recent');
    await tap(tester, 'welcome-filter-ssh');
    expect(tester.widget<Text>(byKey('ai-connection-count')).data, '3');
    expect(byKey('welcome-host-win'), findsNothing);
    expect(byKey('welcome-host-app'), findsOneWidget);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer();
    await mouse.moveTo(tester.getCenter(byKey('welcome-host-app')));
    await tester.pumpAndSettle();
    expect(byKey('welcome-host-sftp-app'), findsOneWidget);
    await mouse.removePointer();
    await tap(tester, 'welcome-host-app');
    expect(sessions.activeSession?.host.id, 'app');
    expect(engine.connections, hasLength(1));
    expect(byKey('ai-conversation'), findsOneWidget);
    expect(byKey('workbench-main'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(sessions.closeAll);
  });

  testWidgets('英文长服务名在窄栏和大字号下仍可按协议筛选，关闭后回到对话', (tester) async {
    await tester.runAsync(AppTranslations.load);
    await pump(tester, size: const Size(1100, 620), languageCode: 'en');
    await configure(tester);
    final hosts = Get.find<HostController>();
    final settings = Get.find<SettingsController>();
    const long = 'long-host-name-with-a-long-domain-and-many-characters';
    hosts.hosts.assignAll([
      const Host(
        id: 'ssh',
        name: long,
        hostname: '$long.example.test',
        username: 'deploy',
      ),
      const Host(
        id: 'rdp',
        name: 'Desktop',
        hostname: 'desktop.example.test',
        serviceType: ServiceType.rdp,
        port: 3389,
      ),
    ]);
    settings.themeMode.value = AppThemeMode.dark;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    tester.platformDispatcher.textScaleFactorTestValue = 1.35;
    await tester.pumpAndSettle();
    await tap(tester, 'ai-workspace-toggle');
    expect(byKey('workbench-host-ssh').hitTestable(), findsOneWidget);
    expect(byKey('ai-file-transfer').hitTestable(), findsOneWidget);
    final send = find.ancestor(
      of: byKey('agent-send'),
      matching: find.byType(WorkbenchPrimaryButton),
    );
    expect(tester.widget<WorkbenchPrimaryButton>(send).iconOnly, isTrue);
    expect(byKey('agent-reasoning-select').hitTestable(), findsOneWidget);
    expect(find.text('Ask approval'), findsOneWidget);
    expect(find.text('Resources'), findsOneWidget);
    expect(find.text('Search chats'), findsOneWidget);
    await captureWidget(tester, boundary, 'ai-english-scaled');
    await tester.tap(byKey('welcome-filter-menu'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.tap(find.text('SSH').last);
    await tester.pumpAndSettle();
    expect(byKey('workbench-host-ssh').hitTestable(), findsOneWidget);
    expect(byKey('workbench-host-rdp'), findsNothing);
    await tester.binding.setSurfaceSize(const Size(800, 540));
    await tester.pumpAndSettle();
    expect(byKey('workbench-host-ssh').hitTestable(), findsOneWidget);
    expect(byKey('workbench-host-rdp'), findsNothing);
    await tap(tester, 'ai-workspace-toggle');
    expect(byKey('ai-connection-start'), findsNothing);
    expect(byKey('ai-conversation'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('关闭当前工具先选右邻再向左回退，跳过连接并在最后恢复原连接', (tester) async {
    await pump(tester);
    final sessions = Get.find<SessionController>();
    final first = sessions.openFileTransferWorkspace();
    final settings = sessions.openSettings();
    final second = sessions.openFileTransferWorkspace();
    final recordings = sessions.openRecordings();
    final third = sessions.openFileTransferWorkspace();
    final forward = sessions.openGlobalPortForward();
    sessions.openX11Center();
    sessions.activate(first);
    await tester.pumpAndSettle();
    await tap(tester, 'ai-page-tab-$recordings');
    await tap(tester, 'ai-conversations');

    await tap(tester, 'session-tab-close-$recordings');
    expect(sessions.activeSessionId.value, forward);
    expect(tester.widget<SessionTabPane>(managementFrame()).activeId, forward);
    expect(find.byType(PortForwardCenterPanel), findsOneWidget);
    expect(byKey('sidebar-search').hitTestable(), findsOneWidget);
    expect(byKey('ai-conversation'), findsNothing);

    await tester.tap(
      byKey('ai-page-tab-$settings'),
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('关闭右侧标签'));
    await tester.pumpAndSettle();
    expect(sessions.managementTabs.single.selectedSessionId, settings);
    expect(sessions.activeSessionId.value, settings);
    expect(tester.widget<SessionTabPane>(managementFrame()).activeId, settings);
    expect(find.byType(SettingsPage), findsOneWidget);
    expect(byKey('sidebar-search').hitTestable(), findsOneWidget);
    expect(byKey('ai-conversation'), findsNothing);

    await tap(tester, 'session-tab-close-$settings');
    expect(sessions.tabs.map((tab) => tab.selectedSessionId), [
      first,
      second,
      third,
    ]);
    expect(sessions.activeSessionId.value, first);
    expect(byKey('ai-chat-tab'), findsNothing);
    expect(byKey('ai-conversation'), findsOneWidget);
    expect(byKey('agent-history-search').hitTestable(), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(sessions.closeAll);
  });

  testWidgets('连接栏只切换连接，关闭时跳过相邻管理页，最后回到快速连接', (tester) async {
    await pump(tester);
    final sessions = Get.find<SessionController>();
    await tap(tester, 'ai-workspace-toggle');
    await tap(tester, 'ai-file-transfer');
    final first = sessions.activeSessionId.value!;
    expect(sessions.activeSession!.isFileWorkspace, isTrue);
    expect(byKey('ai-conversation'), findsOneWidget);
    await tap(tester, 'app-settings-button');
    await tap(tester, 'open-file-transfer');
    final second = sessions.activeSessionId.value!;
    expect(second, isNot(first));
    expect(sessions.connectionTabs, hasLength(2));
    expect(byKey('ai-conversation'), findsOneWidget);
    expect(byKey('ai-chat-tab'), findsOneWidget);
    await captureWidget(tester, boundary, 'ai-transfer');
    Future<void> press(
      LogicalKeyboardKey modifier,
      LogicalKeyboardKey key,
    ) async {
      await tester.sendKeyDownEvent(modifier);
      await tester.sendKeyEvent(key);
      await tester.sendKeyUpEvent(modifier);
      await tester.pumpAndSettle();
    }

    await press(LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.tab);
    expect(sessions.activeSessionId.value, first);
    await press(LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.digit2);
    expect(sessions.activeSessionId.value, second);
    await press(LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.digit1);
    expect(sessions.activeSessionId.value, first);
    await press(LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.keyW);
    expect(sessions.activeSessionId.value, second);
    expect(find.byType(SettingsPage), findsNothing);
    await press(LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.keyW);
    expect(sessions.activeSessionId.value, isNull);
    expect(
      sessions.sessionById(SessionController.settingsSessionId),
      isNotNull,
    );
    expect(byKey('ai-connection-start'), findsOneWidget);
    expect(byKey('open-workbench'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(sessions.closeAll);
  });

  testWidgets('顶栏拖动和批量关闭只影响管理标签，保留右栏连接和输入草稿', (tester) async {
    await pump(tester);
    final sessions = Get.find<SessionController>();
    final first = sessions.openFileTransferWorkspace();
    sessions.openSettings();
    final second = sessions.openFileTransferWorkspace();
    sessions.openRecordings();
    await tester.pumpAndSettle();
    const settings = SessionController.settingsSessionId;
    const recordings = SessionController.recordingsSessionId;
    final from = tester.getRect(byKey('ai-page-tab-$recordings'));
    final to = tester.getRect(byKey('ai-page-tab-$settings'));
    final drag = await tester.startGesture(
      from.centerLeft + const Offset(32, 0),
      kind: PointerDeviceKind.mouse,
    );
    await drag.moveBy(const Offset(-24, 0));
    await tester.pump();
    await drag.moveTo(to.centerLeft + Offset(to.width * .25, 0));
    await tester.pump(const Duration(milliseconds: 100));
    await drag.up();
    await tester.pumpAndSettle();
    expect(sessions.tabs.map((tab) => tab.selectedSessionId), [
      first,
      recordings,
      second,
      settings,
    ]);
    expect(sessions.activeSessionId.value, recordings);
    await tap(tester, 'ai-chat-tab');
    final input = byKey('agent-input');
    await tester.enterText(input, '保留检查清单');
    await tester.tap(
      byKey('ai-page-tab-$settings'),
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('关闭全部标签'));
    await tester.pumpAndSettle();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();
    expect(sessions.tabs.map((tab) => tab.selectedSessionId), [first, second]);
    expect(sessions.activeSessionId.value, second);
    expect(byKey('ai-chat-tab'), findsNothing);
    expect(tester.widget<AppTextFormField>(input).controller.text, '保留检查清单');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(sessions.closeAll);
  });

  testWidgets('在右栏拖动并关闭全部连接时保留隐藏管理页和它们的顺序', (tester) async {
    await pump(tester);
    final sessions = Get.find<SessionController>();
    final first = sessions.openFileTransferWorkspace();
    sessions.openSettings();
    final second = sessions.openFileTransferWorkspace();
    sessions.openRecordings();
    await tester.pumpAndSettle();
    await tap(tester, 'ai-chat-tab');
    Finder tab(String id) => find.byWidgetPredicate(
      (widget) => widget is shadcn.KeyedTabItem<String> && widget.tabKey == id,
    );
    final from = tester.getRect(tab(second));
    final to = tester.getRect(tab(first));
    final drag = await tester.startGesture(
      from.centerLeft + const Offset(32, 0),
      kind: PointerDeviceKind.mouse,
    );
    await drag.moveBy(const Offset(-24, 0));
    await tester.pump();
    await drag.moveTo(to.centerLeft + Offset(to.width * 0.25, 0));
    await tester.pump(const Duration(milliseconds: 100));
    await drag.up();
    await tester.pumpAndSettle();
    expect(sessions.tabs.map((tab) => tab.selectedSessionId), [
      second,
      SessionController.settingsSessionId,
      first,
      SessionController.recordingsSessionId,
    ]);
    await tester.tap(tab(second), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('关闭全部标签'));
    await tester.pumpAndSettle();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();
    expect(sessions.tabs.map((tab) => tab.selectedSessionId), [
      SessionController.settingsSessionId,
      SessionController.recordingsSessionId,
    ]);
    expect(byKey('ai-connection-start'), findsOneWidget);
    expect(byKey('ai-chat-tab'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(sessions.closeAll);
  });

  testWidgets('AI 会话只按用户引用打开原连接、文件和监控，工作区收起后暂停采样', (tester) async {
    final engine = _Engine();
    await pump(tester, engine: engine);
    await configure(tester);
    await captureWidget(tester, boundary, 'ai-start');
    final sessions = Get.find<SessionController>();
    final agent = Get.find<AgentController>();
    final id = await sessions.open(host, credentials);
    await tester.pumpAndSettle();
    expect(find.byType(Workspace), findsOneWidget);
    expect(agent.selectedSessions, isEmpty);
    await tap(tester, 'ai-reference-session');
    expect(agent.selectedSessions.single.id, id);
    await tap(tester, 'ai-workspace-toggle');
    await tester.tap(find.text('服务器巡检'));
    await tester.pumpAndSettle();
    expect(agent.selectedSessions.single.id, id);
    await tap(tester, 'agent-send');
    expect(agent.selectedSessions, isEmpty);
    expect(find.text('查看终端'), findsOneWidget);
    expect(find.text('查看文件'), findsOneWidget);
    expect(find.text('查看监控'), findsOneWidget);
    expect(find.byType(Workspace), findsNothing);
    expect(engine.connections, hasLength(1));
    await captureWidget(tester, boundary, 'ai-reply');
    await tester.tap(find.text('查看文件'));
    await tester.pumpAndSettle();
    expect(sessions.activeSession?.kind, SessionKind.fileTransfer);
    await tester.tap(find.text('查看终端'));
    await tester.pumpAndSettle();
    expect(sessions.activeSessionId.value, id);
    await tester.tap(find.text('查看监控'));
    await tester.pumpAndSettle();
    expect(find.byType(ServerStatusPanel), findsOneWidget);
    expect(byKey('ai-conversation'), findsOneWidget);
    await captureWidget(tester, boundary, 'ai-monitor');
    final monitor = engine.connections.last;
    expect(monitor.reads, greaterThan(0));
    await tap(tester, 'ai-workspace-toggle');
    expect(find.byType(Workspace), findsNothing);
    final reads = monitor.reads;
    await tester.pump(const Duration(seconds: 10));
    expect(monitor.reads, reads);
    await tester.runAsync(() => sessions.reconnect(id));
    await tester.pumpAndSettle();
    expect(sessions.sessionById(id)?.phase, SessionPhase.ready);
    expect(find.text('查看终端'), findsNothing);
    expect(find.text('重新引用会话'), findsOneWidget);
    await tester.tap(find.text('重新引用会话'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(byKey('agent-mention-popover'), findsOneWidget);
    expect(agent.selectedSessions, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(sessions.closeAll);
  });

  testWidgets('历史显示模型短标题，可手动改名并搜索，切换标签和后续对话保留名称', (tester) async {
    final ai = FakeAiConnect(
      (request) => request.body.containsKey('tools')
          ? openAiReply('可以先按内存占用排序，重点查看应用服务、数据库和后台任务。')
          : openAiReply('云主机进程排查'),
    );
    final history = InMemoryAgentConversationRepository();
    await pump(tester, ai: ai, history: history, size: const Size(1200, 760));
    await configure(tester);
    Get.find<SettingsController>().themeMode.value = AppThemeMode.glass;
    await tester.pumpAndSettle();
    final agent = Get.find<AgentController>();
    final input = byKey('agent-input');
    await tester.enterText(input, '帮我看看云主机上有哪些进程，哪些最占内存？');
    await tester.pump();
    await tap(tester, 'agent-send');
    final id = agent.currentConversationId.value!;
    expect(find.text('云主机进程排查'), findsNWidgets(2));
    expect(byKey('ai-chat-tab'), findsNothing);
    expect(byKey('ai-floating-title'), findsNothing);
    expect(
      find.descendant(
        of: byKey('ai-window-title'),
        matching: find.text('云主机进程排查'),
      ),
      findsOneWidget,
    );
    await captureWidget(tester, boundary, 'ai-window-title');
    expect(ai.requests.where((r) => r.method == 'POST'), hasLength(2));
    await tap(tester, 'global-forward-header-button');
    await tap(tester, 'ai-conversations');
    await tap(tester, 'open-playback');
    await tap(tester, 'app-settings-button');
    await captureWidget(tester, boundary, 'ai-title-settings');
    expect(byKey('ai-floating-title'), findsNothing);
    expect(byKey('ai-window-title'), findsNothing);
    await tap(tester, 'ai-chat-tab');
    expect(byKey('ai-window-title'), findsNothing);
    expect(
      find.descendant(
        of: byKey('ai-floating-title'),
        matching: find.text('云主机进程排查'),
      ),
      findsOneWidget,
    );
    await captureWidget(tester, boundary, 'ai-title-tabs');
    await tester.tap(
      byKey('agent-history-open-$id'),
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('重命名').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消').last);
    await tester.pumpAndSettle();
    expect(agent.conversations.single.title, '云主机进程排查');
    await menuAction(tester, 'agent-history-menu-$id', '重命名');
    final title = byKey('agent-history-title');
    expect(tester.widget<AppTextFormField>(title).controller.text, '云主机进程排查');
    await captureWidget(tester, boundary, 'ai-title-rename');
    await tester.enterText(title, '   ');
    await tap(tester, 'agent-history-save-title');
    expect(find.text('请输入对话标题'), findsOneWidget);
    await tester.enterText(title, '主机内存占用分析');
    await tester.pumpAndSettle();
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();
    expect(title, findsNothing);
    expect(find.text('主机内存占用分析'), findsNWidgets(2));
    await tester.enterText(input, '那接下来呢？');
    await tester.pump();
    await tap(tester, 'agent-send');
    await agent.historySaved;
    expect(ai.requests.where((r) => r.method == 'POST'), hasLength(3));
    expect(history.items[id]?.title, '主机内存占用分析');
    await tester.enterText(byKey('agent-history-search'), '云主机进程');
    await tester.pumpAndSettle();
    expect(find.text('无匹配对话'), findsOneWidget);
    await tester.enterText(byKey('agent-history-search'), '内存占用');
    await tester.pumpAndSettle();
    expect(byKey('agent-history-open-$id'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('标题在窗口和悬浮层之间切换，侧栏收起后仍可改名和新建', (tester) async {
    await pump(tester, size: const Size(1200, 760));
    await configure(tester);
    final agent = Get.find<AgentController>();
    await agent.send('分析磁盘空间');
    await tester.pumpAndSettle();
    final window = byKey('ai-window-title');
    final floating = byKey('ai-floating-title');
    final home = byKey('ai-chat-tab');
    final input = byKey('agent-input');
    final chat = byKey('ai-conversation');
    expect(
      tester.getRect(window).left,
      tester.getRect(chat).left + AppTheme.aiTitleLeft,
    );
    expect(
      tester.getRect(window).bottom,
      lessThanOrEqualTo(AppTheme.windowHeaderHeight),
    );
    await tester.enterText(input, '尚未发送');
    await tap(tester, 'open-file-transfer');
    expect(window, findsOneWidget);
    expect(floating, findsNothing);
    expect(home, findsNothing);
    await tap(tester, 'ai-workspace-toggle');
    await tap(tester, 'app-settings-button');
    await tap(tester, 'ai-chat-tab');
    expect(window, findsNothing);
    expect(floating, findsOneWidget);
    expect(
      tester.getRect(floating).top,
      greaterThan(AppTheme.windowHeaderHeight),
    );
    await tap(tester, 'sidebar-toggle');
    await menuAction(tester, 'ai-title-menu', '重命名');
    final longTitle = '服务器磁盘占用趋势' * 6;
    await tester.enterText(byKey('agent-history-title'), longTitle);
    await tap(tester, 'agent-history-save-title');
    expect(find.text(longTitle), findsOneWidget);
    await tester.binding.setSurfaceSize(const Size(800, 600));
    await tester.pumpAndSettle();
    expect(byKey('ai-title-menu').hitTestable(), findsOneWidget);
    await tap(
      tester,
      'session-tab-close-${SessionController.settingsSessionId}',
    );
    expect(home, findsNothing);
    expect(floating, findsNothing);
    expect(byKey('ai-title-fade'), findsOneWidget);
    expect(
      find.descendant(of: window, matching: find.text(longTitle)),
      findsOneWidget,
    );
    expect(
      tester.getRect(window).right,
      lessThan(tester.getRect(byKey('open-code-projects')).left),
    );
    expect(tester.widget<AppTextFormField>(input).controller.text, '尚未发送');
    await menuAction(tester, 'ai-title-menu', '新对话');
    expect(agent.currentConversationId.value, isNull);
    expect(byKey('ai-welcome'), findsOneWidget);
    expect(byKey('ai-title-fade'), findsNothing);
    expect(window, findsNothing);
    expect(home, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(Get.find<SessionController>().closeAll);
  });

  testWidgets('悬浮标题背景向下渐隐，不遮首条消息，滚轮可穿过渐变区', (tester) async {
    const summary = '''
主机已连续运行 18 天，当前负载平稳，内存和磁盘均有余量。

## 资源概览

| 检查项 | 当前值 | 状态 |
| --- | --- | --- |
| CPU 使用率 | 12% | 正常 |
| 可用内存 | 5.8 GiB / 8 GiB | 正常 |
| 系统盘使用率 | 42% | 正常 |
| 近 15 分钟平均负载 | 0.34 | 正常 |

## 服务状态

应用和数据库都在运行，过去一小时没有服务重启记录。

## 采样记录
''';
    final ai = FakeAiConnect(
      (request) => request.body.containsKey('tools')
          ? openAiReply(
              [
                summary,
                ...List.generate(
                  18,
                  (i) => '10:${27 - i}　CPU 使用率 ${12 + i % 5}%　可用内存 5.8 GiB',
                ),
              ].join('\n\n'),
            )
          : openAiReply('服务器巡检报告'),
    );
    await pump(tester, ai: ai, size: const Size(1200, 760));
    await configure(tester);
    Get.find<SettingsController>().themeMode.value = AppThemeMode.glass;
    final agent = Get.find<AgentController>();
    await agent.send('检查一下主机的运行情况');
    await tester.pumpAndSettle();
    final messages = byKey('agent-messages');
    final info = byKey('agent-context-info');
    final panel = byKey('agent-panel');
    final header = byKey('ai-conversation-header');
    final fade = byKey('ai-title-fade');
    final headerRect = tester.getRect(header);
    expect(tester.getRect(fade), headerRect);
    expect(byKey('ai-floating-title'), findsNothing);
    expect(byKey('ai-window-title'), findsOneWidget);
    final originalBody = tester.getRect(messages);
    agent.inputUsage.value = AgentInputUsage.fromJson({
      'input': 1000,
      'measured': 1000,
      'cached': 952,
    });
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(info).data, '缓存命中 95.2%');
    expect(find.descendant(of: header, matching: info), findsOneWidget);
    expect(tester.getRect(messages), originalBody);
    final cacheOffset = tester.getCenter(info) - tester.getTopRight(panel);
    expect(cacheOffset.dy, closeTo(AppTheme.aiTitleHeight / 2, 0.5));
    expect(cacheOffset.dx, greaterThan(-150));
    await captureWidget(tester, boundary, 'ai-cache-window');
    await tap(tester, 'app-settings-button');
    await tap(tester, 'ai-chat-tab');
    final list = byKey('agent-messages');
    final position = tester.widget<ListView>(list).controller!.position;
    expect(tester.getRect(fade), headerRect);
    expect(
      find.descendant(of: header, matching: byKey('ai-floating-title')),
      findsOneWidget,
    );
    final decoration =
        tester.widget<DecoratedBox>(fade).decoration as BoxDecoration;
    final gradient = decoration.gradient! as LinearGradient;
    expect(gradient.begin, Alignment.topCenter);
    expect(gradient.end, Alignment.bottomCenter);
    expect(gradient.colors.first.a, 1);
    expect(gradient.colors.last.a, 0);
    final title = tester.getRect(byKey('ai-floating-title'));
    expect(tester.getCenter(info) - tester.getTopRight(panel), cacheOffset);
    expect(title.right, lessThan(tester.getRect(info).left));
    expect(title.center.dy, closeTo(tester.getCenter(info).dy, 1));
    expect(position.pixels, position.maxScrollExtent);
    position.jumpTo(0);
    await tester.pumpAndSettle();
    await captureWidget(tester, boundary, 'ai-cache-tabs');
    expect(
      tester.getRect(find.text('检查一下主机的运行情况', findRichText: true).first).top,
      greaterThan(title.bottom),
    );
    await tester.sendEventToBinding(
      PointerScrollEvent(
        kind: PointerDeviceKind.mouse,
        position: tester.getCenter(fade),
        scrollDelta: const Offset(0, 212),
      ),
    );
    await tester.pumpAndSettle();
    expect(position.pixels, greaterThan(0));
    expect(tester.getRect(byKey('ai-floating-title')), title);
    expect(tester.getCenter(info) - tester.getTopRight(panel), cacheOffset);
    expect(byKey('agent-scroll-bottom'), findsOneWidget);
    await captureWidget(tester, boundary, 'ai-title-scrolled');
    final section = find.text('服务状态', findRichText: true).first;
    final sectionTop = tester.getTopLeft(section);
    final readingPosition = position.pixels;
    await tap(
      tester,
      'session-tab-close-${SessionController.settingsSessionId}',
    );
    expect(position.pixels, readingPosition);
    expect(byKey('ai-window-title'), findsOneWidget);
    expect(byKey('ai-floating-title'), findsNothing);
    expect(tester.getRect(fade), headerRect);
    expect(tester.getCenter(info) - tester.getTopRight(panel), cacheOffset);
    expect(tester.widget<ListView>(list).controller!.position, same(position));
    expect(tester.getTopLeft(section), sectionTop);
    await captureWidget(tester, boundary, 'ai-cache-window-scrolled');
    position.jumpTo(0);
    await tester.pumpAndSettle();
    expect(
      tester.getRect(find.text('检查一下主机的运行情况', findRichText: true).first).top,
      greaterThan(tester.getRect(info).bottom),
    );
    await captureWidget(tester, boundary, 'ai-cache-no-tabs');
    position.jumpTo(readingPosition);
    await tester.pumpAndSettle();
    await tap(tester, 'app-settings-button');
    await tap(tester, 'ai-chat-tab');
    expect(tester.widget<ListView>(list).controller!.position, same(position));
    expect(position.pixels, readingPosition);
    expect(tester.getTopLeft(section), sectionTop);
    await tap(tester, 'agent-scroll-bottom');
    expect(position.pixels, position.maxScrollExtent);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('标准模式首次展开助手才恢复上次查看的对话，收起不覆盖新对话或草稿', (tester) async {
    final history = InMemoryAgentConversationRepository();
    final repository = await pump(
      tester,
      mode: WorkspaceMode.standard,
      history: history,
    );
    await tap(tester, 'agent-toggle');
    await configure(tester);
    final agent = Get.find<AgentController>();
    expect(agent.currentConversationId.value, isNull);
    await agent.send('上次查看的对话');
    await tester.pumpAndSettle();
    final first = agent.currentConversationId.value!;
    await tap(tester, 'agent-new-chat');
    await agent.send('最后创建的对话');
    await tester.pumpAndSettle();
    final second = agent.currentConversationId.value!;
    await agent.historySaved;
    await tap(tester, 'agent-history');
    await tap(tester, 'agent-history-open-$first');
    expect(repository.workspacePreferences.lastConversationId, first);
    expect(agent.conversations.first.id, second);

    Future<AgentController> restart(WorkspacePreferences prefs) async {
      await tester.pumpWidget(const SizedBox.shrink());
      Get.reset();
      Get.locale = AppTranslations.defaultLocale;
      final ai = FakeAiConnect((_) => throw StateError('Unexpected request'));
      await pump(tester, ai: ai, history: history, preferences: prefs);
      final restored = Get.find<AgentController>();
      expect(restored.currentConversationId.value, isNull);
      await tap(tester, 'agent-toggle');
      expect(ai.requests, isEmpty);
      return restored;
    }

    final restored = await restart(repository.workspacePreferences);
    expect(restored.currentConversationId.value, first);
    expect(restored.entries.first.text, '上次查看的对话');
    await tap(tester, 'agent-new-chat');
    await tester.enterText(byKey('agent-input'), '草稿');
    await tap(tester, 'agent-toggle');
    await tap(tester, 'agent-toggle');
    expect(restored.currentConversationId.value, isNull);
    expect(
      tester.widget<AppTextFormField>(byKey('agent-input')).controller.text,
      '草稿',
    );
    final fallback = await restart(const WorkspacePreferences());
    expect(fallback.currentConversationId.value, second);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('重新打开 AI 模式恢复上次查看的对话，侧栏收起时也能恢复且不请求模型', (tester) async {
    final ai = FakeAiConnect(
      (request) =>
          openAiReply(request.body.containsKey('tools') ? '已答复' : '对话标题'),
    );
    final history = InMemoryAgentConversationRepository();
    final repository = await pump(tester, ai: ai, history: history);
    await configure(tester);
    final agent = Get.find<AgentController>();
    await agent.send('上次查看的对话');
    await tester.pumpAndSettle();
    final first = agent.currentConversationId.value!;
    await tap(tester, 'agent-history-new-chat');
    await agent.send('最近创建的对话');
    await tester.pumpAndSettle();
    final second = agent.currentConversationId.value!;
    await tap(tester, 'agent-history-open-$first');
    await tap(tester, 'sidebar-toggle');
    await agent.historySaved;
    expect(repository.workspacePreferences.lastConversationId, first);
    expect(agent.conversations.first.id, second);
    final prefs = WorkspacePreferences.fromJson(
      repository.workspacePreferences.toJson(),
    );
    await tester.pumpWidget(const SizedBox.shrink());
    Get.reset();
    Get.locale = AppTranslations.defaultLocale;
    final restarted = FakeAiConnect(
      (_) => throw StateError('Unexpected request'),
    );
    await pump(tester, ai: restarted, history: history, preferences: prefs);
    final restored = Get.find<AgentController>();
    expect(restored.currentConversationId.value, first);
    expect(restored.entries.first.text, '上次查看的对话');
    expect(byKey('agent-history-search'), findsNothing);
    expect(byKey('ai-welcome'), findsNothing);
    expect(restarted.requests, isEmpty);
    await tap(tester, 'sidebar-toggle');
    await tap(tester, 'agent-history-new-chat');
    await tap(tester, 'app-settings-button');
    await tap(tester, 'ai-chat-tab');
    expect(restored.currentConversationId.value, isNull);
    expect(byKey('ai-welcome'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('新建、搜索和恢复历史不重绑连接，切换模式保留正在使用的终端', (tester) async {
    await pump(tester);
    await configure(tester);
    final sessions = Get.find<SessionController>();
    final settings = Get.find<SettingsController>();
    final agent = Get.find<AgentController>();
    final id = await sessions.open(host, credentials);
    await tester.pumpAndSettle();
    final connection = sessions.sessionById(id)!.engineSession;
    final terminal = sessions.sessionById(id)!.terminal;
    await tap(tester, 'ai-reference-session');
    await tester.tap(find.text('日志分析'));
    await tester.pumpAndSettle();
    await tap(tester, 'agent-send');
    await agent.historySaved;
    final saved = agent.currentConversationId.value!;
    await settings.setWorkspacePreferences(mode: WorkspaceMode.standard);
    await tester.pumpAndSettle();
    expect(byKey('agent-panel'), findsNothing);
    expect(find.byType(Workspace), findsOneWidget);
    await settings.setWorkspacePreferences(mode: WorkspaceMode.ai);
    await tester.pumpAndSettle();
    expect(find.byType(Workspace), findsNothing);
    expect(find.text('查看终端'), findsOneWidget);
    expect(sessions.sessionById(id)!.engineSession, same(connection));
    expect(sessions.sessionById(id)!.terminal, same(terminal));
    await tap(tester, 'agent-history-new-chat');
    expect(byKey('ai-welcome'), findsOneWidget);
    await tester.enterText(byKey('agent-history-search'), 'no-match');
    await tester.pumpAndSettle();
    expect(find.text('无匹配对话'), findsOneWidget);
    await tap(tester, 'agent-history-search-clear');
    await tap(tester, 'agent-history-open-$saved');
    expect(agent.currentConversationId.value, saved);
    expect(agent.selectedSessions, isEmpty);
    expect(find.text('查看终端'), findsNothing);
    expect(find.text('重新引用会话'), findsOneWidget);
    await menuAction(tester, 'agent-history-menu-$saved', '删除对话');
    await tap(tester, 'agent-history-confirm-delete');
    expect(agent.currentConversationId.value, isNull);
    expect(byKey('ai-welcome'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(sessions.closeAll);
  });

  testWidgets('通用设置即时切换，AI 默认双栏，切回标准模式保留原来的面板、草稿和标签', (tester) async {
    final repository = await pump(tester, mode: WorkspaceMode.standard);
    final workspace = tester.state(find.byType(Workspace));
    expect(byKey('ai-conversation'), findsNothing);
    await tap(tester, 'agent-toggle');
    expect(byKey('agent-history'), findsOneWidget);
    expect(byKey('agent-new-chat'), findsOneWidget);
    expect(
      find.descendant(
        of: byKey('agent-panel'),
        matching: findAppIconButton('AI 设置'),
      ),
      findsOneWidget,
    );
    final input = byKey('agent-input');
    await tester.enterText(input, 'draft');
    await tester.tap(findAppIconButton('设置'));
    await tester.pumpAndSettle();
    final sessions = Get.find<SessionController>();
    final tab = sessions.activeSessionId.value;
    expect(tab, isNotNull);
    expect(byKey('workspace-mode'), findsOneWidget);
    await captureWidget(tester, boundary, 'settings-mode');
    await tester.tap(
      find.widgetWithText(shadcn.RadioCard<WorkspaceMode>, 'AI 模式'),
    );
    await tester.pumpAndSettle();
    expect(repository.workspacePreferences.mode, WorkspaceMode.ai);
    expect(byKey('agent-history'), findsNothing);
    expect(byKey('agent-new-chat'), findsNothing);
    expect(findAppIconButton('AI 设置'), findsNothing);
    expect(byKey('agent-history-search'), findsOneWidget);
    expect(byKey('ai-conversation'), findsOneWidget);
    expect(find.byType(Workspace), findsNothing);
    expect(tester.widget<AppTextFormField>(input).controller.text, 'draft');
    expect(sessions.activeSessionId.value, tab);
    await tap(tester, 'ai-workspace-toggle');
    expect(byKey('ai-connection-start'), findsOneWidget);
    expect(find.byType(SettingsPage), findsNothing);
    await tap(tester, 'ai-workspace-toggle');
    await tester.tap(findAppIconButton('设置'));
    await tester.pumpAndSettle();
    expect(find.byType(SettingsPage), findsOneWidget);
    expect(tester.state(find.byType(Workspace)), same(workspace));
    expect(sessions.activeSessionId.value, tab);
    await tester.tap(
      find.widgetWithText(shadcn.RadioCard<WorkspaceMode>, '标准模式'),
    );
    await tester.pumpAndSettle();
    expect(repository.workspacePreferences.mode, WorkspaceMode.standard);
    expect(byKey('ai-conversation'), findsNothing);
    expect(tester.state(find.byType(Workspace)), same(workspace));
    expect(sessions.activeSessionId.value, tab);
    expect(tester.widget<AppTextFormField>(input).controller.text, 'draft');
    expect(Get.find<AiSettingsController>().state.value.panelVisible, isTrue);
    expect(byKey('agent-history'), findsOneWidget);
    expect(byKey('agent-new-chat'), findsOneWidget);
    expect(byKey('open-workbench'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('冷启动 AI 模式并按需显示资源、工作区和最大化，独立保存宽度和侧栏偏好', (tester) async {
    final repository = await pump(
      tester,
      sidebar: SidebarState(visible: false, width: 300),
    );
    expect(byKey('agent-history-new-chat'), findsOneWidget);
    expect(byKey('ai-welcome'), findsOneWidget);
    expect(find.byType(Workspace), findsNothing);
    expect(find.byType(Sidebar), findsNothing);
    await captureWidget(tester, boundary, 'ai-welcome');
    await tap(tester, 'ai-resources');
    expect(find.byType(Sidebar), findsOneWidget);
    await tap(tester, 'ai-conversations');
    await tap(tester, 'ai-workspace-toggle');
    expect(find.byType(Workspace), findsOneWidget);
    expect(byKey('open-workbench'), findsNothing);
    expect(byKey('workbench-main'), findsNothing);
    expect(byKey('ai-connection-start'), findsOneWidget);
    expect(byKey('welcome-command-bar'), findsOneWidget);
    expect(byKey('ai-conversation'), findsOneWidget);
    expect(byKey('agent-history-search'), findsOneWidget);
    final workspace = tester.state(find.byType(Workspace));
    await captureWidget(tester, boundary, 'ai-workspace');
    await tester.dragFrom(
      tester.getRect(find.byType(Workspace)).centerLeft,
      const Offset(-80, 0),
    );
    await tester.pumpAndSettle();
    expect(repository.workspacePreferences.aiWorkspaceWidth, isNotNull);
    await tap(tester, 'ai-workspace-maximize');
    expect(byKey('ai-conversation'), findsNothing);
    expect(tester.state(find.byType(Workspace)), same(workspace));
    await tap(tester, 'ai-workspace-maximize');
    expect(byKey('ai-conversation'), findsOneWidget);
    await tap(tester, 'ai-workspace-toggle');
    expect(find.byType(Workspace), findsNothing);
    await tap(tester, 'sidebar-toggle');
    expect(repository.workspacePreferences.aiSidebarVisible, isFalse);
    expect(byKey('agent-history-search'), findsNothing);
    await tap(tester, 'sidebar-toggle');
    expect(byKey('agent-history-search'), findsOneWidget);
    expect(repository.sidebarState.visible, isFalse);
    expect(repository.sidebarState.width, 300);
    expect(Get.find<AiSettingsController>().state.value.panelVisible, isFalse);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('窄窗口打开工作区自动避让，窗口变宽恢复对话和侧栏', (tester) async {
    final repository = await pump(
      tester,
      size: const Size(800, 600),
      platform: TargetPlatform.windows,
    );
    await tap(tester, 'agent-configure-model');
    expect(find.byType(SettingsPage), findsOneWidget);
    expect(byKey('ai-chat-tab').hitTestable(), findsOneWidget);
    expect(byKey('ai-conversation'), findsNothing);
    await tap(tester, 'ai-chat-tab');
    expect(find.byType(Workspace), findsNothing);
    await tap(tester, 'ai-workspace-toggle');
    expect(byKey('ai-conversation'), findsNothing);
    await tester.binding.setSurfaceSize(const Size(1000, 680));
    await tester.pumpAndSettle();
    expect(byKey('ai-conversation'), findsOneWidget);
    expect(byKey('agent-history-search'), findsNothing);
    await tester.binding.setSurfaceSize(const Size(1280, 720));
    await tester.pumpAndSettle();
    expect(byKey('agent-history-search'), findsOneWidget);
    expect(repository.workspacePreferences.aiSidebarVisible, isTrue);
    await tap(tester, 'ai-workspace-toggle');
    expect(find.byType(Workspace), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('审批和队列跟随模式切换，新建或打开其他对话须确认停止，取消时保留草稿', (tester) async {
    var calls = 0;
    final ai = FakeAiConnect(
      (request) => !request.body.containsKey('tools')
          ? openAiReply('第一次对话')
          : ++calls == 2
          ? openAiReply(
              '',
              calls: [
                {
                  'id': 'proposal',
                  'type': 'function',
                  'function': {
                    'name': 'propose_ssh_command',
                    'arguments': '{"command":"df -h","purpose":"Check disk"}',
                  },
                },
              ],
            )
          : openAiReply('OK'),
    );
    final engine = _Engine();
    await pump(tester, engine: engine, ai: ai);
    await configure(tester);
    final agent = Get.find<AgentController>();
    final sessions = Get.find<SessionController>();
    final settings = Get.find<SettingsController>();
    final input = byKey('agent-input');
    await tester.enterText(input, 'First chat');
    await tester.pump();
    await tap(tester, 'agent-send');
    final first = agent.currentConversationId.value!;
    expect(agent.conversations.single.title, '第一次对话');
    await tap(tester, 'agent-history-new-chat');
    await sessions.open(host, credentials);
    await tester.pumpAndSettle();
    await tap(tester, 'ai-reference-session');
    await tap(tester, 'ai-workspace-toggle');
    await tester.tap(find.text('服务器巡检'));
    await tester.pumpAndSettle();
    await tap(tester, 'agent-send');
    expect(
      agent.effectiveActivityPhase,
      AgentActivityPhase.waitingForConfirmation,
    );
    expect(byKey('agent-command-send'), findsOneWidget);
    final current = agent.currentConversationId.value!;
    await tester.enterText(input, 'Queued message');
    await tester.pump();
    await tap(tester, 'agent-send');
    expect(agent.queuedCount, 1);
    await tester.enterText(input, 'draft');
    await settings.setWorkspacePreferences(mode: WorkspaceMode.standard);
    await tester.pumpAndSettle();
    expect(agent.currentConversationId.value, current);
    expect(agent.queuedCount, 1);
    await settings.setWorkspacePreferences(mode: WorkspaceMode.ai);
    await tester.pumpAndSettle();
    expect(byKey('agent-command-send'), findsOneWidget);
    expect(
      agent.effectiveActivityPhase,
      AgentActivityPhase.waitingForConfirmation,
    );
    expect(agent.currentConversationId.value, current);
    expect(tester.widget<AppTextFormField>(input).controller.text, 'draft');
    await tap(tester, 'agent-history-open-$current');
    expect(byKey('agent-confirm-switch'), findsNothing);
    expect(engine.connections.single.writes, isEmpty);
    await tester.ensureVisible(byKey('agent-command-insert'));
    await tester.pumpAndSettle();
    await tap(tester, 'agent-command-insert');
    expect(find.byType(Workspace), findsOneWidget);
    expect(sessions.activeSession?.host.id, host.id);
    expect(engine.connections.single.writes, ['df -h']);
    expect(
      agent.effectiveActivityPhase,
      AgentActivityPhase.waitingForConfirmation,
    );
    await tap(tester, 'ai-workspace-toggle');
    await tap(tester, 'agent-history-new-chat');
    expect(byKey('agent-confirm-switch'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(agent.busy.value, isTrue);
    expect(agent.queuedCount, 1);
    expect(tester.widget<AppTextFormField>(input).controller.text, 'draft');
    await tap(tester, 'agent-history-open-$first');
    await tap(tester, 'agent-confirm-switch');
    expect(agent.currentConversationId.value, first);
    expect(agent.busy.value, isFalse);
    expect(agent.queuedCount, 0);
    expect(engine.connections.single.writes, ['df -h']);
    expect(tester.widget<AppTextFormField>(input).controller.text, isEmpty);
    // 等待「已填入终端」提示自动关闭。
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(sessions.closeAll);
  });

  testWidgets('两侧分隔线拖到边界时，对话和工作区均保留最小宽度', (tester) async {
    final repository = await pump(tester, size: const Size(1280, 760));
    await tap(tester, 'ai-workspace-toggle');
    final chat = byKey('ai-conversation');
    final workspace = find.byType(Workspace);
    await tester.dragFrom(tester.getRect(chat).centerLeft, const Offset(36, 0));
    await tester.pumpAndSettle();
    expect(
      repository.workspacePreferences.aiSidebarWidth,
      greaterThan(SidebarState.defaultWidth),
    );
    await tester.dragFrom(
      tester.getRect(workspace).centerLeft,
      const Offset(-300, 0),
    );
    await tester.pumpAndSettle();
    final divider = await tester.startGesture(tester.getRect(chat).centerLeft);
    await divider.moveBy(const Offset(110, 0));
    await tester.pump();
    expect(
      tester.getSize(chat).width,
      greaterThanOrEqualTo(AppTheme.aiChatMinWidth),
    );
    expect(
      tester.getSize(workspace).width,
      greaterThanOrEqualTo(AppTheme.agentMinWorkspaceWidth),
    );
    await divider.up();
    await tester.pumpAndSettle();
    expect(repository.sidebarState.width, SidebarState.defaultWidth);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  Future<void> pressCommand(
    WidgetTester tester,
    LogicalKeyboardKey key, {
    bool shift = false,
    bool repeat = false,
  }) async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyDownEvent(key);
    if (repeat) {
      await tester.pumpAndSettle();
      await tester.sendKeyRepeatEvent(key);
    }
    await tester.sendKeyUpEvent(key);
    if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pumpAndSettle();
  }

  testWidgets('AI 模式 ⌘W 关闭当前顶部工具，依次选右邻、左邻，最后恢复对话和连接', (tester) async {
    await pump(tester);
    final sessions = Get.find<SessionController>();
    for (final key in tools.keys) {
      await tap(tester, key);
      if (key == 'open-code-projects') sessions.openFileTransferWorkspace();
    }
    final connection = sessions.connectionTabs.single.selectedSessionId;
    await tap(tester, 'ai-chat-tab');
    await tap(tester, 'ai-workspace-toggle');
    expect(find.byType(Workspace), findsNothing);
    await pressCommand(tester, LogicalKeyboardKey.keyW);
    expect(sessions.activeSessionId.value, connection);
    expect(sessions.managementTabs, hasLength(tools.length));
    await tap(tester, 'ai-workspace-toggle');

    await tap(tester, 'open-code-projects');
    await tap(tester, 'ai-conversations');
    for (final kind in [
      SessionKind.remoteCode,
      SessionKind.recordings,
      SessionKind.settings,
      SessionKind.publicKeyDeploy,
      SessionKind.dynamicProxy,
      SessionKind.x11Forward,
      SessionKind.portForward,
    ]) {
      expect(sessions.activeSession?.kind, kind);
      final active = sessions.activeSessionId.value!;
      expect(tester.widget<SessionTabPane>(managementFrame()).activeId, active);
      expect(byKey('ai-conversation'), findsNothing);
      if (kind == SessionKind.dynamicProxy) {
        expect(byKey('sidebar-search').hitTestable(), findsOneWidget);
      }
      await pressCommand(
        tester,
        LogicalKeyboardKey.keyW,
        repeat: kind == SessionKind.remoteCode,
      );
      expect(sessions.sessionById(active), isNull);
    }
    expect(sessions.activeSessionId.value, connection);
    expect(sessions.managementTabs, isEmpty);
    expect(byKey('ai-conversation'), findsOneWidget);
    expect(byKey('agent-history-search').hitTestable(), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(sessions.closeAll);
  });

  testWidgets('AI 工具和右栏遵守自定义关闭快捷键，弹窗中按 ⌘W 不关闭底层工具', (tester) async {
    await pump(tester);
    await tap(tester, 'open-playback');
    await pressCommand(tester, LogicalKeyboardKey.keyK);
    expect(Get.isDialogOpen, isTrue);
    await pressCommand(tester, LogicalKeyboardKey.keyW);
    expect(
      Get.find<SessionController>().activeSession?.kind,
      SessionKind.recordings,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(Get.isDialogOpen, isFalse);

    await Get.find<SettingsController>().updateShortcut(
      AppShortcut.closePaneOrTab,
      ShortcutChord(
        LogicalKeyboardKey.keyW.keyId,
        ShortcutChord.meta | ShortcutChord.shift,
      ),
    );
    await pressCommand(tester, LogicalKeyboardKey.keyW);
    expect(find.byType(RecordingPage), findsOneWidget);
    await pressCommand(tester, LogicalKeyboardKey.keyW, shift: true);
    expect(find.byType(RecordingPage), findsNothing);
    expect(byKey('ai-chat-tab'), findsNothing);
    expect(byKey('ai-conversation'), findsOneWidget);
    final sessions = Get.find<SessionController>();
    final transfer = sessions.openFileTransferWorkspace();
    await tester.pumpAndSettle();
    await pressCommand(tester, LogicalKeyboardKey.keyW);
    expect(sessions.activeSessionId.value, transfer);
    await pressCommand(tester, LogicalKeyboardKey.keyW, shift: true);
    expect(sessions.connectionTabs, isEmpty);
    expect(byKey('ai-connection-start'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  }, variant: const TargetPlatformVariant({TargetPlatform.macOS}));

  testWidgets('标准模式 ⌘W 关闭当前工具和设置标签，最后回到工作台', (tester) async {
    await pump(tester, mode: WorkspaceMode.standard);
    await tap(tester, 'global-forward-header-button');
    await tap(tester, 'app-settings-button');
    expect(find.byType(SettingsPage), findsOneWidget);
    await pressCommand(tester, LogicalKeyboardKey.keyW);
    expect(find.byType(PortForwardCenterPanel), findsOneWidget);
    expect(find.byType(SettingsPage), findsNothing);
    await pressCommand(tester, LogicalKeyboardKey.keyW);
    expect(find.byType(PortForwardCenterPanel), findsNothing);
    expect(find.byType(WorkbenchPage), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final mode in WorkspaceMode.values) {
    testWidgets('${mode.name} ⌘W 只关闭选中的 SSH 窗格，最后一个窗格关闭后切回相邻标签', (
      tester,
    ) async {
      final engine = _Engine();
      await pump(tester, mode: mode, engine: engine);
      final sessions = Get.find<SessionController>();
      final transfer = sessions.openFileTransferWorkspace();
      if (mode == WorkspaceMode.ai) sessions.openSettings();
      final first = await sessions.open(host, credentials);
      final second = (await sessions.splitTerminal(first, .horizontal))!;
      final third = (await sessions.splitTerminal(second, .vertical))!;
      await tester.pumpAndSettle();
      await tap(tester, 'terminal-pane-$first');
      expect(sessions.activeSessionId.value, first);
      final tab = sessions.activeTabId!;
      expect(sessions.tabById(tab)!.sessionIds, [first, second, third]);

      // 首窗格与标签同名，按住快捷键也只关闭这一个窗格。
      await pressCommand(tester, LogicalKeyboardKey.keyW, repeat: true);
      expect(sessions.tabById(tab)!.sessionIds, [second, third]);
      expect(sessions.activeSessionId.value, second);
      expect(engine.connections.map((c) => c.closes), [1, 0, 0]);

      await tap(tester, 'terminal-pane-zoom-$third');
      expect(sessions.activeSessionId.value, third);
      expect(byKey('terminal-pane-$second'), findsNothing);
      await pressCommand(tester, LogicalKeyboardKey.keyW);
      expect(sessions.tabById(tab)!.sessionIds, [second]);
      expect(sessions.activeSessionId.value, second);
      expect(engine.connections.map((c) => c.closes), [1, 0, 1]);

      await pressCommand(tester, LogicalKeyboardKey.keyW);
      expect(sessions.tabById(tab), isNull);
      expect(sessions.activeSessionId.value, transfer);
      expect(engine.connections.map((c) => c.closes), [1, 1, 1]);
      expect(engine.connections.every((c) => c.writes.isEmpty), isTrue);
      if (mode == WorkspaceMode.ai) {
        expect(sessions.managementTabs, hasLength(1));
        expect(byKey('ai-conversation'), findsOneWidget);
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(sessions.closeAll);
    });
  }

  testWidgets('隐藏的设置标签不响应关闭键，搜索快捷键定位资源并保留标准侧栏偏好', (tester) async {
    final repository = await pump(
      tester,
      sidebar: SidebarState(visible: false),
    );
    final sessions = Get.find<SessionController>();

    await pressCommand(tester, LogicalKeyboardKey.comma);
    expect(find.byType(SettingsPage), findsOneWidget);
    await pressCommand(tester, LogicalKeyboardKey.keyF, shift: true);
    expect(find.byType(SettingsPage), findsOneWidget);
    expect(byKey('sidebar-search').hitTestable(), findsOneWidget);
    await tap(tester, 'ai-chat-tab');
    await pressCommand(tester, LogicalKeyboardKey.keyW);
    expect(
      sessions.sessionById(SessionController.settingsSessionId),
      isNotNull,
    );
    expect(sessions.activeSessionId.value, isNull);
    expect(find.byType(Workspace), findsNothing);
    await tap(tester, 'sidebar-toggle');
    await tap(tester, 'global-forward-header-button');
    await tap(tester, 'ai-conversations');
    await pressCommand(tester, LogicalKeyboardKey.keyF, shift: true);
    expect(find.byType(PortForwardCenterPanel), findsOneWidget);
    expect(byKey('sidebar-search').hitTestable(), findsOneWidget);
    expect(repository.workspacePreferences.aiSidebarVisible, isFalse);
    await tap(tester, 'ai-chat-tab');
    expect(byKey('ai-sidebar-content'), findsNothing);
    await pressCommand(tester, LogicalKeyboardKey.keyF, shift: true);
    expect(find.byType(Sidebar), findsOneWidget);
    final search = tester.widget<EditableText>(
      find.descendant(
        of: byKey('sidebar-search'),
        matching: find.byType(EditableText),
      ),
    );
    expect(search.focusNode.hasFocus, isTrue);
    expect(repository.sidebarState.visible, isFalse);
    await pressCommand(tester, LogicalKeyboardKey.comma);
    expect(find.byType(SettingsPage), findsOneWidget);
    await tap(tester, 'ai-conversations');
    await pressCommand(tester, LogicalKeyboardKey.keyW);
    expect(sessions.sessionById(SessionController.settingsSessionId), isNull);
    expect(find.byType(PortForwardCenterPanel), findsOneWidget);
    expect(byKey('sidebar-search').hitTestable(), findsOneWidget);
    await tester.tap(
      byKey('ai-page-tab-${SessionController.globalPortForwardSessionId}'),
      buttons: kMiddleMouseButton,
    );
    await tester.pumpAndSettle();
    expect(sessions.activeSessionId.value, isNull);
    expect(byKey('ai-conversation'), findsOneWidget);
    expect(byKey('agent-history-search').hitTestable(), findsOneWidget);
    expect(find.byType(Workspace), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('保存失败时保持当前模式，重试不受上次失败影响', () async {
    final repository = _FailingSettings();
    final settings = SettingsController(repository: repository);
    await settings.ready;
    await expectLater(
      settings.setWorkspacePreferences(mode: WorkspaceMode.ai),
      throwsStateError,
    );
    expect(settings.isAiMode, isFalse);
    repository.fail = false;
    await settings.setWorkspacePreferences(mode: WorkspaceMode.ai);
    expect(settings.isAiMode, isTrue);
    expect(repository.workspacePreferences.mode, WorkspaceMode.ai);
  });

  testWidgets('连续调整模式和栏宽时保留各自的变更', (tester) async {
    final repository = await pump(tester);
    final settings = Get.find<SettingsController>();
    await Future.wait([
      settings.setWorkspacePreferences(aiSidebarWidth: 306),
      settings.setWorkspacePreferences(aiWorkspaceWidth: 601),
      settings.setWorkspacePreferences(mode: WorkspaceMode.standard),
    ]);
    await tester.pumpAndSettle();
    expect(repository.workspacePreferences.mode, WorkspaceMode.standard);
    expect(repository.workspacePreferences.aiSidebarWidth, 306);
    expect(repository.workspacePreferences.aiWorkspaceWidth, 601);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
