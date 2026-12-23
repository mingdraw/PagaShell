import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/ai/agent_controller.dart';
import 'package:pagashell/application/call_statistics.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/mcp/mcp_server_controller.dart';
import 'package:pagashell/application/proxy/global_dynamic_proxy_controller.dart';
import 'package:pagashell/application/session/recording_library.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/session/session_layout.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/application/transfer/transfer_controller.dart';
import 'package:pagashell/domain/entities/app_theme_mode.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/host_label_catalog.dart';
import 'package:pagashell/domain/entities/settings_tab.dart';
import 'package:pagashell/domain/entities/sidebar_state.dart';
import 'package:pagashell/domain/mcp/mcp_models.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/presentation/components/app_brand_icon.dart';
import 'package:pagashell/presentation/components/app_list_row.dart';
import 'package:pagashell/presentation/hosts/host_edit_dialog.dart';
import 'package:pagashell/presentation/localization/app_translations.dart';
import 'package:pagashell/presentation/shell/widgets/welcome_connections.dart';
import 'package:pagashell/presentation/shell/widgets/workspace.dart';
import 'package:pagashell/presentation/theme/app_theme.dart';
import 'package:pagashell/presentation/workbench/workbench_page.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../support/fake_sftp_session.dart';
import '../support/fake_terminal_tools.dart';
import '../support/in_memory_binding.dart';
import '../support/in_memory_settings_repository.dart';
import '../support/shadcn_test_app.dart' show AppIcon, AppIcons, findAppIcon;

class _Engine implements SshEngine {
  final opened = <FakeSftpSession>[];

  @override
  Future<SshEngineSession> connect(
    Host host,
    SshCredentials credentials, {
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
  }) async {
    final session = FakeSftpSession();
    opened.add(session);
    return session;
  }
}

const _ssh = Host(
  id: 'db',
  name: 'Database',
  hostname: 'db.example.test',
  username: 'db-user',
  tags: ['west'],
);
const _rdp = Host(
  id: 'desktop',
  name: 'Windows',
  hostname: '192.0.2.21',
  serviceType: ServiceType.rdp,
  port: 3389,
);

Finder _key(String name) => find.byKey(ValueKey(name));

void _expectLabelGap(WidgetTester tester, String first, String second) {
  final upper = tester.getRect(_key('workbench-$first'));
  final lower = tester.getRect(_key('workbench-$second'));
  expect(upper.height, greaterThanOrEqualTo(32));
  expect(lower.top - upper.bottom, closeTo(AppTheme.workbenchOptionGap, 0.01));
}

Future<SessionController> _mount(
  WidgetTester tester, {
  _Engine? engine,
  TargetPlatform platform = TargetPlatform.macOS,
  Locale locale = AppTranslations.defaultLocale,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1280, 800);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
  Get.locale = locale;
  final tools = FakeTerminalTools();
  await tester.pumpWidget(
    PagaShellApp(
      platform: platform,
      binding: InMemoryBinding(
        settingsRepository: InMemorySettingsRepository(
          languageCode: AppTranslations.languageCodeForLocale(locale),
          sidebarState: SidebarState(
            recentHostIds: const ['missing', 'desktop'],
          ),
        ),
        localTerminalEngine: tools,
        recordingsLibrary: RecordingLibrary(
          tools,
          tools,
          () async => '/recordings',
        ),
        sshEngine: engine ?? _Engine(),
      ),
    ),
  );
  await tester.pumpAndSettle();
  return Get.find<SessionController>();
}

Future<void> _tap(WidgetTester tester, String key) async {
  await tester.tap(_key(key));
  await tester.pumpAndSettle();
}

Future<void> _openLabelPicker(WidgetTester tester) async {
  final picker = _key('workbench-label-picker');
  await tester.ensureVisible(picker);
  await tester.pumpAndSettle();
  // 下拉层打开期间持续跟踪锚点，只等待展开动画结束。
  await tester.tap(picker);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

void main() {
  tearDown(() {
    Get.reset();
    Get.locale = null;
    Get.fallbackLocale = null;
    Get.clearTranslations();
  });

  testWidgets('左上角仅有一个常驻工作区图标，首页与命令面板都不创建会话标签', (tester) async {
    final engine = _Engine();
    final sessions = await _mount(tester, engine: engine);
    expect(find.byType(WorkbenchPage), findsOneWidget);
    final state = tester.state(find.byType(WorkbenchPage));
    final button = _key('open-workbench');
    expect(button, findsOneWidget);
    final tabSurface = _key('workbench-tab-surface');
    expect(tester.widget<CustomPaint>(tabSurface).painter, isNotNull);
    final bounds = tester.getRect(button);
    final workspace = tester.getRect(find.byType(Workspace));
    expect(bounds.left, workspace.left);
    expect(bounds.bottom, AppTheme.windowHeaderHeight);
    expect(bounds.width, AppTheme.workbenchTabWidth);
    expect(bounds.width, lessThan(AppTheme.sessionTabMinWidth));
    expect(
      find.descendant(of: button, matching: find.byType(Text)),
      findsNothing,
    );
    expect(
      find.descendant(
        of: find.byType(WorkbenchPage),
        matching: find.text('工作区'),
      ),
      findsOneWidget,
    );
    expect(find.byType(shadcn.KeyedTabItem<String>), findsNothing);
    expect(sessions.activeSessionId.value, isNull);
    expect(sessions.recentHostIds, isEmpty);
    await _tap(tester, 'workbench-tab-labels');
    expect(find.text('尚未添加服务'), findsOneWidget);
    await _tap(tester, 'welcome-action-new-service');
    expect(find.byType(HostEditDialog), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await _tap(tester, 'workbench-quick-commands');
    expect(sessions.activeSession?.kind, SessionKind.settings);
    expect(tester.widget<CustomPaint>(tabSurface).painter, isNull);
    expect(tester.getRect(button), bounds);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pumpAndSettle();
    for (final query in ['工作区', 'Workbench']) {
      await tester.enterText(_key('command-palette-input'), query);
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: _key('palette-action-open-workbench'),
          matching: find.text('工作区'),
        ),
        findsOneWidget,
      );
    }
    await _tap(tester, 'palette-action-open-workbench');
    expect(tester.widget<CustomPaint>(tabSurface).painter, isNotNull);
    await _tap(tester, 'open-workbench');
    expect(tester.getRect(button), bounds);
    expect(sessions.activeSessionId.value, isNull);
    expect(sessions.tabs.single.id, SessionController.settingsSessionId);
    expect(
      tester
          .widget<shadcn.TabPane<String>>(find.byType(shadcn.TabPane<String>))
          .focused,
      -1,
    );
    expect(tester.state(find.byType(WorkbenchPage)), same(state));
    await tester.tap(button, buttons: kMiddleMouseButton);
    await tester.tap(button, buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    expect(find.text('关闭当前标签'), findsNothing);
    await sessions.closeActive();
    expect(sessions.tabs, hasLength(1));
    await sessions.closeAll();
    await tester.pumpAndSettle();
    expect(sessions.tabs, isEmpty);
    expect(button.hitTestable(), findsOneWidget);
    expect(find.byType(WorkbenchPage), findsOneWidget);
    expect(engine.opened, isEmpty);
  });

  for (final (locale, title) in const [
    (AppTranslations.englishLocale, 'Workbench'),
    (AppTranslations.traditionalChineseLocale, '工作區'),
  ]) {
    testWidgets('$locale 命令面板和首页使用相同的工作区名称', (tester) async {
      final sessions = await _mount(tester, locale: locale);
      await _tap(tester, 'workbench-quick-commands');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.pumpAndSettle();
      await tester.enterText(_key('command-palette-input'), title);
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: _key('palette-action-open-workbench'),
          matching: find.text(title),
        ),
        findsOneWidget,
      );
      await _tap(tester, 'palette-action-open-workbench');
      expect(sessions.activeSessionId.value, isNull);
      expect(
        find.descendant(
          of: find.byType(WorkbenchPage),
          matching: find.text(title),
        ),
        findsOneWidget,
      );
    });
  }

  testWidgets('工作区按 900 切换双栏与单栏，页头顶对齐，宽屏居中并限制为 1200', (tester) async {
    final sessions = await _mount(tester);
    final page = find.byType(WorkbenchPage);
    final outside = tester.view.physicalSize.width - tester.getSize(page).width;
    final bar = _key('welcome-command-bar');
    final main = _key('workbench-main');
    final rail = _key('workbench-status-rail');
    for (final width in [899.0, 900.0, 1600.0]) {
      tester.view.physicalSize = Size(width + outside, 900);
      await tester.pumpAndSettle();
      expect(tester.getSize(page).width, width);
      final header = tester.getRect(_key('welcome-action-new-service'));
      final topPadding = AppTheme.workbenchTopPadding(width);
      final horizontalPadding = AppTheme.workbenchHorizontalPadding(width);
      expect(
        header.top - tester.getTopLeft(page).dy,
        greaterThanOrEqualTo(topPadding),
      );
      final bounds = tester.getRect(bar);
      expect(bounds.center.dx, tester.getCenter(page).dx);
      expect(
        bounds.width,
        width > AppTheme.workbenchMaxWidth
            ? AppTheme.workbenchMaxWidth
            : width - 2 * horizontalPadding,
      );
      final left = tester.getRect(main);
      final right = tester.getRect(rail);
      expect(left.left, bounds.left);
      expect(right.right, bounds.right);
      if (width < 900) {
        expect(right.left, left.left);
        expect(right.top, greaterThan(left.bottom));
      } else {
        expect(right.width, AppTheme.workbenchRailWidth);
        expect(right.top, left.top);
        expect(right.left, greaterThan(left.right));
      }
      expect(tester.takeException(), isNull);
    }
    expect(_key('workbench-tab-transfers'), findsNothing);
    expect(_key('workbench-tab-tools'), findsNothing);
    for (final section in ['sessions', 'labels', 'recent']) {
      await _tap(tester, 'workbench-tab-$section');
      expect(_key('workbench-forward').hitTestable(), findsOneWidget);
      expect(
        find
            .descendant(
              of: _key('workbench-transfers'),
              matching: find.text('暂无待处理的传输任务'),
            )
            .hitTestable(),
        findsOneWidget,
      );
      expect(tester.widget<Text>(_key('workbench-count-transfers')).data, '0');
      expect(sessions.activeSessionId.value, isNull);
    }
  });

  testWidgets('调用统计不初始化 Agent，独立响应两路数据，悬停只展示时间、耗时和状态', (tester) async {
    final sessions = await _mount(tester);
    final calls = Get.find<CallStatistics>();
    final mcp = Get.find<McpServerController>();
    String? value(String name) =>
        tester.widget<Text>(_key('workbench-$name')).data;
    expect(Get.isPrepared<AgentController>(), isTrue);
    expect(find.text('各取最近 50 次'), findsOneWidget);
    expect(
      find.descendant(
        of: _key('workbench-calls-mcp'),
        matching: find.text('MCP'),
      ),
      findsOneWidget,
    );
    expect(find.text('暂无调用记录'), findsNWidgets(2));
    expect(value('agent-count'), '0');
    expect(value('mcp-count'), '0');
    expect(_key('workbench-agent-chart'), findsNothing);
    final now = DateTime(2026, 12, 22, 10, 15, 13);
    for (final outcome in [CallOutcome.success, CallOutcome.cancelled]) {
      calls.recordAgent((timestamp: now, durationMs: 1250, outcome: outcome));
    }
    mcp.auditLogs.assignAll([
      for (final status in [
        McpAuditStatus.denied,
        McpAuditStatus.success,
        McpAuditStatus.error,
      ])
        McpAuditEntry(
          timestamp: now,
          toolName: 'private-tool',
          target: 'private-host',
          summary: 'private-result',
          status: status,
          durationMs: status == McpAuditStatus.denied ? 0 : 75,
        ),
    ]);
    await tester.pumpAndSettle();
    expect(value('agent-count'), '2');
    expect(value('agent-rate'), '50%');
    expect(value('agent-duration'), '1.25 s');
    expect(value('mcp-count'), '3');
    expect(value('mcp-rate'), '33.3%');
    expect(value('mcp-duration'), '50 ms');
    expect(find.text('峰值 75 ms'), findsOneWidget);
    expect(find.text('已取消 1'), findsOneWidget);
    expect(find.text('已拒绝 1'), findsOneWidget);
    expect(_key('workbench-agent-heat-legend'), findsOneWidget);
    expect(_key('workbench-mcp-heat-legend'), findsOneWidget);
    expect(find.text('快'), findsNWidgets(2));
    expect(find.text('慢'), findsNWidgets(2));
    final chart = _key('workbench-mcp-chart');
    await tester.ensureVisible(chart);
    await tester.pumpAndSettle();
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(tester.getTopRight(chart) + const Offset(-4, 10));
    await tester.pump();
    final hoverCard = _key('workbench-call-hover-card');
    expect(hoverCard, findsOneWidget);
    expect(
      find.descendant(of: hoverCard, matching: find.text('已拒绝')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: hoverCard, matching: find.text('0 ms')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: hoverCard, matching: find.textContaining('10:15:13')),
      findsOneWidget,
    );
    expect(find.textContaining('private-'), findsNothing);
    expect(find.text('成功 1'), findsNWidgets(2));
    expect(find.text('失败 1'), findsOneWidget);
    expect(find.text('已拒绝 1'), findsOneWidget);

    final chartRect = tester.getRect(chart);
    final step = (chartRect.width - 10.0) / CallStatistics.limit;
    await mouse.moveTo(
      Offset(chartRect.right - 5.0 - step * 1.5, chartRect.top + 18),
    );
    await tester.pump();
    expect(hoverCard, findsOneWidget);
    expect(
      find.descendant(of: hoverCard, matching: find.text('成功')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: hoverCard, matching: find.text('75 ms')),
      findsOneWidget,
    );

    await mouse.moveTo(Offset(chartRect.left + 8, chartRect.top + 18));
    await tester.pump();
    expect(hoverCard, findsNothing);

    await mouse.moveTo(tester.getTopRight(chart) + const Offset(-4, 10));
    await tester.pump();
    expect(hoverCard, findsOneWidget);
    expect(find.textContaining('10:15:13'), findsOneWidget);

    mcp.clearAuditLogs();
    await tester.pumpAndSettle();
    expect(value('mcp-count'), '0');
    expect(value('mcp-duration'), '—');
    expect(value('mcp-rate'), '—');
    expect(value('agent-count'), '2');
    expect(hoverCard, findsNothing);
    expect(_key('workbench-mcp-heat-legend'), findsNothing);
    expect(_key('workbench-agent-heat-legend'), findsOneWidget);
    expect(find.textContaining('10:15:13'), findsNothing);
    await mouse.removePointer();
    expect(Get.isPrepared<AgentController>(), isTrue);
    await _tap(tester, 'workbench-call-settings');
    expect(sessions.settingsTab.value, SettingsTab.ai);
    await _tap(tester, 'open-workbench');
    expect(value('agent-count'), '2');
  });

  testWidgets('调用统计仅保留最近 50 次，在窄屏纵排，宽屏并排', (tester) async {
    await _mount(tester, locale: AppTranslations.englishLocale);
    final calls = Get.find<CallStatistics>();
    for (var i = 0; i < 51; i++) {
      calls.recordAgent((
        timestamp: DateTime(2026, 12, 22, 9, i),
        durationMs: i,
        outcome: i == 0 ? CallOutcome.failed : CallOutcome.success,
      ));
    }
    await tester.pumpAndSettle();
    expect(calls.agent, hasLength(50));
    expect(calls.agent.first.durationMs, 50);
    expect(calls.agent.last.durationMs, 1);
    expect(find.text('100%'), findsOneWidget);
    expect(find.text('26 ms'), findsOneWidget);
    expect(find.text('Last 50 per source'), findsOneWidget);
    expect(find.text('Fast'), findsOneWidget);
    expect(find.text('Slow'), findsOneWidget);
    final agent = _key('workbench-calls-agent');
    final mcp = _key('workbench-calls-mcp');
    expect(tester.getTopLeft(agent).dy, tester.getTopLeft(mcp).dy);
    expect(tester.getTopRight(agent).dx, tester.getTopLeft(mcp).dx);
    tester.view.physicalSize = const Size(800, 600);
    Get.find<SettingsController>().sidebarWidth.value = SidebarState.maxWidth;
    await tester.pumpAndSettle();
    expect(tester.getBottomLeft(agent), tester.getTopLeft(mcp));
    expect(find.text('Fast'), findsOneWidget);
    expect(find.text('Slow'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('空工作区可新建或导入，已有服务无历史时可聚焦快速连接', (tester) async {
    final sessions = await _mount(tester);
    expect(
      tester.widget<AppSurfaceAction>(_key('workbench-tab-recent')).selected,
      isTrue,
    );
    expect(_key('welcome-recent-hosts'), findsNothing);
    expect(find.text('尚未添加服务'), findsOneWidget);
    expect(find.text('从客户端导入'), findsOneWidget);
    await _tap(tester, 'workbench-empty-action');
    expect(find.byType(HostEditDialog), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await _tap(tester, 'workbench-import-services');
    expect(sessions.activeSession?.kind, SessionKind.settings);
    expect(sessions.settingsTab.value, SettingsTab.dataMigration);
    await _tap(tester, 'open-workbench');
    await Get.find<HostController>().save(_ssh);
    await tester.pumpAndSettle();
    expect(_key('workbench-import-services'), findsNothing);
    expect(_key('welcome-recent-hosts'), findsNothing);
    expect(find.text('暂无最近连接'), findsOneWidget);
    await _tap(tester, 'workbench-empty-action');
    expect(
      tester
          .widget<shadcn.TextField>(_key('welcome-search-input'))
          .focusNode!
          .hasFocus,
      isTrue,
    );
    expect(_key('welcome-search-host-db'), findsOneWidget);
    expect(sessions.activeSessionId.value, isNull);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
  });

  testWidgets('页头和主操作在宽窄窗口保持紧凑，深浅色聚焦反馈清晰', (tester) async {
    await _mount(tester);
    final page = find.byType(WorkbenchPage);
    final logo = find.descendant(of: page, matching: find.byType(AppBrandIcon));
    final heading = find.descendant(of: page, matching: find.text('工作区'));
    final bar = _key('welcome-command-bar');
    final context = tester.element(page);
    final settings = Get.find<SettingsController>();
    double contrast(Color a, Color b) {
      final first = a.computeLuminance() + 0.05;
      final second = b.computeLuminance() + 0.05;
      return first > second ? first / second : second / first;
    }

    for (final mode in [AppThemeMode.light, AppThemeMode.dark]) {
      settings.themeMode.value = mode;
      for (final width in [1280.0, 800.0]) {
        tester.view.physicalSize = Size(width, 600);
        await tester.pumpAndSettle();
        expect(logo, findsOneWidget);
        expect(tester.getSize(logo).width, lessThanOrEqualTo(48));
        expect(
          tester.getTopRight(logo).dx,
          lessThan(tester.getTopLeft(heading).dx),
        );
        expect(
          tester.getTopLeft(bar).dy - tester.getTopLeft(page).dy,
          lessThan(85),
        );
        expect(
          _key('welcome-action-local-terminal').hitTestable(),
          findsOneWidget,
        );
      }
      final accent = AppTheme.workbenchAccent(context);
      expect(
        contrast(accent, AppTheme.workbenchPrimaryFg(context)),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        contrast(accent, AppTheme.workbenchSurfaceMuted(context)),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        contrast(
          AppTheme.workbenchSecondary(context),
          AppTheme.workbenchIconWell(context),
        ),
        greaterThanOrEqualTo(4.5),
      );
      await _tap(tester, 'welcome-search-input');
      final decoration =
          tester.widget<DecoratedBox>(bar).decoration as BoxDecoration;
      expect((decoration.border! as Border).top.color, accent);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('最近连接和联想使用 16px 中性图标，指定的服务色标原样保留', (tester) async {
    final sessions = await _mount(tester);
    const marker = Color(0xFF2563EB);
    Get.find<HostController>().hosts.assignAll([
      _ssh,
      _rdp.copyWith(colorValue: 0xFF2563EB),
    ]);
    sessions.recentHostIds.assignAll([_ssh.id, _rdp.id]);
    await tester.pumpAndSettle();
    for (final mode in [AppThemeMode.dark, AppThemeMode.light]) {
      Get.find<SettingsController>().themeMode.value = mode;
      await tester.pumpAndSettle();
      final ctx = tester.element(find.byType(WorkbenchPage));
      final theme = shadcn.Theme.of(ctx);
      final bar =
          tester.widget<DecoratedBox>(_key('welcome-command-bar')).decoration
              as BoxDecoration;
      expect(bar.color, AppTheme.workbenchCommandSurface(ctx));
      if (mode == AppThemeMode.dark) {
        expect(bar.color, isNot(theme.colorScheme.background));
        expect(bar.boxShadow, isEmpty);
      } else {
        expect(bar.boxShadow, isNotEmpty);
      }
      await _tap(tester, 'welcome-search-input');
      for (final prefix in ['welcome-host', 'welcome-search-host']) {
        for (final host in [_ssh, _rdp]) {
          final row = _key('$prefix-${host.id}');
          final icon = tester.widget<AppIcon>(
            find.descendant(
              of: row,
              matching: findAppIcon(AppIcons.forServiceType(host.serviceType)),
            ),
          );
          expect(icon.size, 16);
          expect(
            icon.color,
            host.isSsh ? AppTheme.workbenchSecondary(ctx) : marker,
          );
          expect(
            find.descendant(
              of: row,
              matching: findAppIcon(AppIcons.arrowRight),
            ),
            findsNothing,
          );
        }
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
    }
  });

  testWidgets('首页不占标签快捷键序号，关闭后台标签不抢焦点', (tester) async {
    final sessions = await _mount(tester);
    sessions.openSettings();
    sessions.openRecordings();
    sessions.openWorkbench();
    await tester.pumpAndSettle();
    for (final (modifier, key, expected) in [
      (
        LogicalKeyboardKey.metaLeft,
        LogicalKeyboardKey.digit1,
        SessionKind.settings,
      ),
      (
        LogicalKeyboardKey.metaLeft,
        LogicalKeyboardKey.digit2,
        SessionKind.recordings,
      ),
      (
        LogicalKeyboardKey.controlLeft,
        LogicalKeyboardKey.tab,
        SessionKind.settings,
      ),
    ]) {
      await tester.sendKeyDownEvent(modifier);
      await tester.sendKeyEvent(key);
      await tester.sendKeyUpEvent(modifier);
      await tester.pumpAndSettle();
      expect(sessions.activeSession?.kind, expected);
      await _tap(tester, 'open-workbench');
    }
    await sessions.requestTabClose([
      SessionController.settingsSessionId,
    ], confirm: (_) async => true);
    await tester.pumpAndSettle();
    expect(sessions.activeSessionId.value, isNull);
    expect(sessions.tabs.single.id, SessionController.recordingsSessionId);
    expect(find.byType(WorkbenchPage), findsOneWidget);
  });

  testWidgets('首页分区和最近连接协议选项的选中与悬停区域互相留白', (tester) async {
    final previous = FocusManager.instance.highlightStrategy;
    FocusManager.instance.highlightStrategy =
        FocusHighlightStrategy.alwaysTraditional;
    addTearDown(() => FocusManager.instance.highlightStrategy = previous);
    final sessions = await _mount(tester);
    Get.find<HostController>().hosts.assignAll([_ssh, _rdp]);
    sessions.recentHostIds.assignAll([_ssh.id, _rdp.id]);
    await tester.pumpAndSettle();
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer();
    addTearDown(mouse.removePointer);
    for (final (active, hover) in [
      ('workbench-tab-recent', 'workbench-tab-sessions'),
      ('welcome-filter-all', 'welcome-filter-ssh'),
    ]) {
      await mouse.moveTo(tester.getCenter(_key(hover)));
      await tester.pumpAndSettle();
      final left = tester.getRect(_key(active));
      final right = tester.getRect(_key(hover));
      expect(tester.widget<AppSurfaceAction>(_key(active)).selected, isTrue);
      expect(
        right.left - left.right,
        closeTo(AppTheme.workbenchOptionGap, 0.1),
      );
      expect(right.height, left.height);
      expect(right.top, left.top);
      expect(right.left, greaterThan(left.right));
    }
  });

  testWidgets('会话状态单行紧凑排列，窄窗口自然换行，选中与悬停区域保持间隔', (tester) async {
    final sessions = await _mount(tester);
    sessions.sessions.add(
      const Session(id: 'ready', host: _ssh, phase: SessionPhase.ready),
    );
    await tester.pumpAndSettle();
    await _tap(tester, 'workbench-tab-sessions');
    final filter = _key('workbench-state-ready');
    final count = find.descendant(of: filter, matching: find.text('1'));
    final countBefore = tester.getRect(count);
    await _tap(tester, 'workbench-state-ready');
    expect(
      find.descendant(of: filter, matching: findAppIcon(AppIcons.x)),
      findsNothing,
    );
    expect(tester.getRect(count), countBefore);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer();
    addTearDown(mouse.removePointer);
    for (final width in [1280.0, 800.0]) {
      tester.view.physicalSize = Size(width, 800);
      if (width == 800) {
        Get.find<SettingsController>().sidebarWidth.value =
            SidebarState.maxWidth;
        tester.platformDispatcher.textScaleFactorTestValue = 1.35;
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      }
      await tester.pumpAndSettle();
      await mouse.moveTo(tester.getCenter(_key('workbench-state-busy')));
      await tester.pumpAndSettle();
      Rect bounds(String name) => tester.getRect(_key('workbench-state-$name'));
      final ready = bounds('ready');
      final busy = bounds('busy');
      final failed = bounds('failed');
      final closed = bounds('closed');
      const gap = AppTheme.workbenchOptionGap;
      expect(busy.left - ready.right, closeTo(gap, 0.01));
      if (width == 1280) {
        expect(ready.height, lessThan(32));
        expect(failed.left - busy.right, closeTo(gap, 0.01));
        expect(closed.left - failed.right, closeTo(gap, 0.01));
        expect(closed.top, ready.top);
      } else {
        final nextRow = failed.top > ready.top ? failed : closed;
        expect(nextRow.left, ready.left);
        expect(nextRow.top - ready.bottom, closeTo(gap, 0.01));
      }
      expect(_key('workbench-session-ready'), findsOneWidget);
    }
  });

  testWidgets('切换长短列表时保持入口位置，空会话的快速连接聚焦首页搜索框', (tester) async {
    final sessions = await _mount(tester);
    Get.find<HostController>().hosts.assignAll([
      _ssh,
      _rdp,
      for (var i = 0; i < 8; i++)
        Host(id: 'item-$i', name: 'Server $i', hostname: 'server-$i.test'),
    ]);
    sessions.recentHostIds.assignAll([_ssh.id, _rdp.id]);
    for (final size in [const Size(1280, 800), const Size(800, 600)]) {
      tester.view.physicalSize = size;
      await tester.pumpAndSettle();
      final bar = _key('welcome-command-bar');
      final bounds = tester.getRect(bar);
      final buttons = [
        for (final section in ['recent', 'labels', 'sessions'])
          _key('workbench-tab-$section'),
      ];
      final centers = buttons.map(tester.getCenter).toList();
      for (final button in buttons) {
        await tester.tap(button);
        await tester.pumpAndSettle();
        expect(tester.getRect(bar), bounds);
        expect(buttons.map(tester.getCenter), orderedEquals(centers));
      }
    }
    await _tap(tester, 'workbench-empty-action');
    final field = tester.widget<shadcn.TextField>(_key('welcome-search-input'));
    expect(field.focusNode!.hasFocus, isTrue);
    expect(_key('welcome-search-popover'), findsOneWidget);
    expect(_key('command-palette-input'), findsNothing);
    sessions.openSettings();
    await tester.pumpAndSettle();
    expect(_key('welcome-search-popover'), findsNothing);
    await _tap(tester, 'open-workbench');
    expect(_key('welcome-search-popover'), findsNothing);
    expect(_key('workbench-empty-action'), findsOneWidget);
  });

  testWidgets('会话统计按窗格更新，点击聚焦指定分屏，不统计工具页或中心', (tester) async {
    final engine = _Engine();
    final sessions = await _mount(tester, engine: engine);
    final first = await sessions.open(
      _ssh,
      const SshCredentials.password('fixture'),
    );
    final second = await sessions.splitTerminal(
      first,
      SessionSplitAxis.horizontal,
    );
    expect(second, isNotNull);
    sessions.openSettings();
    sessions.openGlobalPortForward();
    sessions.openGlobalDynamicProxy();
    sessions.openRecordings();
    sessions.openGlobalPublicKeyDeploy();
    sessions.openWorkbench();
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(_key('workbench-session-count')).data, '2');
    expect(_key('workbench-session-$first'), findsOneWidget);
    expect(_key('workbench-session-$second'), findsOneWidget);
    expect(find.textContaining('窗格 1/2'), findsOneWidget);
    await _tap(tester, 'workbench-session-$first');
    expect(sessions.activeSessionId.value, first);
    expect(sessions.tabForSession(second!)!.selectedSessionId, first);
    await _tap(tester, 'open-workbench');
    await _tap(tester, 'workbench-state-failed');
    expect(find.text('没有匹配的结果'), findsOneWidget);
    sessions.sessions.add(
      const Session(
        id: 'failure',
        host: _rdp,
        kind: SessionKind.remoteDesktop,
        phase: SessionPhase.failed,
        error: 'fixture',
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(_key('workbench-session-count')).data, '3');
    expect(_key('workbench-session-failure'), findsOneWidget);
    expect(_key('workbench-session-$second'), findsNothing);
    await _tap(tester, 'workbench-state-failed');
    expect(_key('workbench-session-$second'), findsOneWidget);
    expect(engine.opened, hasLength(2));
    await sessions.closeActive();
    expect(sessions.activeSessionId.value, isNull);
    expect(engine.opened.every((connection) => connection.closes == 0), isTrue);
  });

  testWidgets('分组内服务按最近使用排序，搜索独立于侧栏，复用 SSH 与 SFTP 连接', (tester) async {
    final engine = _Engine();
    final sessions = await _mount(tester, engine: engine);
    final hosts = Get.find<HostController>();
    await hosts.save(_ssh);
    await hosts.save(_rdp.copyWith(tags: ['west']));
    await tester.pumpAndSettle();
    await _tap(tester, 'workbench-tab-labels');
    expect(tester.widget<Text>(_key('workbench-service-count')).data, '2');
    expect(
      tester.getTopLeft(_key('workbench-host-desktop')).dy,
      lessThan(tester.getTopLeft(_key('workbench-host-db')).dy),
    );
    expect(_key('workbench-sftp-desktop'), findsNothing);
    expect(find.text('标签列表'), findsOneWidget);
    expect(tester.widget<Text>(_key('workbench-label-count')).data, '1');
    expect(_key('workbench-all-services'), findsNothing);
    expect(find.text('全部服务'), findsNothing);
    expect(find.byType(WelcomeProtocolFilter), findsNothing);
    await tester.enterText(_key('workbench-search'), 'west DB');
    await tester.pumpAndSettle();
    expect(_key('workbench-host-db'), findsOneWidget);
    expect(_key('workbench-host-desktop'), findsNothing);
    expect(hosts.searchQuery.value, isEmpty);
    const credentials = SshCredentials.password('fixture');
    final shell = await sessions.open(_ssh, credentials);
    final files = await sessions.open(
      _ssh,
      credentials,
      kind: SessionKind.fileTransfer,
    );
    await tester.pumpAndSettle();
    await _tap(tester, 'open-workbench');
    expect(
      tester
          .widget<shadcn.TextField>(_key('workbench-search'))
          .controller!
          .text,
      'west DB',
    );
    expect(
      tester.widget<AppSurfaceAction>(_key('workbench-tag-west')).selected,
      isTrue,
    );
    await _tap(tester, 'workbench-sftp-db');
    expect(sessions.activeSessionId.value, files);
    await _tap(tester, 'open-workbench');
    await _tap(tester, 'workbench-host-db');
    expect(sessions.activeSessionId.value, shell);
    expect(engine.opened, hasLength(2));
    await _tap(tester, 'open-workbench');
    await tester.enterText(_key('workbench-search'), '');
    await tester.pumpAndSettle();
    expect(_key('workbench-host-desktop'), findsOneWidget);
    await hosts.save(_ssh.copyWith(name: 'New name'));
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: _key('workbench-host-db'),
        matching: find.text('New name'),
      ),
      findsOneWidget,
    );
    await hosts.remove(_rdp.id);
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(_key('workbench-service-count')).data, '1');
    expect(_key('workbench-host-desktop'), findsNothing);
  });

  testWidgets('标签按配置顺序显示，多标签按服务去重，标签淡色与服务色标独立', (tester) async {
    final sessions = await _mount(tester);
    final hosts = Get.find<HostController>();
    final settings = Get.find<SettingsController>();
    const red = 0xFFDC2626;
    const blue = 0xFF2563EB;
    settings.hostLabelCatalog.value = HostLabelCatalog(
      tags: const [
        HostTagMeta(name: 'Prod', colorValue: red),
        HostTagMeta(name: '未使用'),
      ],
      customColors: const [0xFF102030],
    );
    hosts.hosts.assignAll([
      _ssh.copyWith(tags: [' Prod ', 'Prod', 'west'], colorValue: blue),
      _rdp.copyWith(tags: ['Prod'], colorValue: red),
      const Host(
        id: 'other',
        name: 'Legacy',
        hostname: 'other.test',
        tags: ['prod'],
        colorValue: 0x0056789A,
      ),
      const Host(id: 'plain', name: 'Plain', hostname: 'plain.test'),
    ]);
    await tester.pumpAndSettle();
    await _tap(tester, 'workbench-tab-labels');
    void expectCount(String key, int expected) {
      expect(
        find.descendant(of: _key(key), matching: find.text('$expected')),
        findsOneWidget,
      );
    }

    expect(tester.widget<Text>(_key('workbench-label-count')).data, '6');
    expect(_key('workbench-all-services'), findsNothing);
    expectCount('workbench-tag-Prod', 2);
    expect(_key('workbench-tag-未使用'), findsNothing);
    expectCount('workbench-tag-west', 1);
    expectCount('workbench-color-ffdc2626', 1);
    expectCount('workbench-color-ff2563eb', 1);
    expect(_key('workbench-color-ff059669'), findsNothing);
    _expectLabelGap(tester, 'tag-Prod', 'tag-prod');
    _expectLabelGap(tester, 'color-ffdc2626', 'color-ff2563eb');
    expect(
      tester.widget<AppSurfaceAction>(_key('workbench-tag-Prod')).selected,
      isTrue,
    );
    expect(_key('workbench-host-db'), findsOneWidget);
    expect(_key('workbench-host-desktop'), findsOneWidget);
    expect(_key('workbench-host-other'), findsNothing);
    expect(_key('workbench-host-plain'), findsNothing);
    await _tap(tester, 'workbench-tag-west');
    expect(_key('workbench-host-db'), findsOneWidget);
    expect(_key('workbench-host-desktop'), findsNothing);
    await _tap(tester, 'workbench-color-ffdc2626');
    expect(_key('workbench-host-db'), findsNothing);
    expect(_key('workbench-host-desktop'), findsOneWidget);
    expect(_key('workbench-host-plain'), findsNothing);
    expect(_key('workbench-color-ff102030'), findsNothing);
    expectCount('workbench-color-ff56789a', 1);
    await _tap(tester, 'workbench-color-ff56789a');
    expect(_key('workbench-host-other'), findsOneWidget);
    expect(_key('workbench-host-db'), findsNothing);
    await _tap(tester, 'workbench-manage-labels');
    expect(sessions.settingsTab.value, SettingsTab.general);
    expect(sessions.activeSession?.kind, SessionKind.settings);
    await _tap(tester, 'open-workbench');
    expect(_key('workbench-host-other'), findsOneWidget);
    expect(_key('workbench-host-db'), findsNothing);
    expect(sessions.sessions, hasLength(1));
  });

  testWidgets('删除选中分组后选中首个有效分组，最后一组移除后不显示无标记服务', (tester) async {
    final sessions = await _mount(tester);
    final hosts = Get.find<HostController>();
    final settings = Get.find<SettingsController>();
    await hosts.save(_ssh);
    await hosts.save(_rdp);
    await tester.pumpAndSettle();
    await _tap(tester, 'workbench-tab-labels');
    await _tap(tester, 'workbench-tag-west');
    expect(_key('workbench-host-desktop'), findsNothing);
    await hosts.save(_rdp.copyWith(tags: ['west'], colorValue: 0xFFEA580C));
    await tester.pumpAndSettle();
    expect(_key('workbench-host-desktop'), findsOneWidget);
    expect(tester.widget<Text>(_key('workbench-service-count')).data, '2');
    await _tap(tester, 'workbench-color-ffea580c');
    expect(_key('workbench-host-db'), findsNothing);
    await hosts.save(_rdp);
    await tester.pumpAndSettle();
    expect(_key('workbench-color-ffea580c'), findsNothing);
    expect(_key('workbench-host-db'), findsOneWidget);
    expect(_key('workbench-host-desktop'), findsNothing);
    settings.hostLabelCatalog.value = HostLabelCatalog(
      tags: const [HostTagMeta(name: 'west')],
      customColors: const [0xFF112233],
    );
    await hosts.save(_ssh.copyWith(tags: [' ', '\n']));
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(_key('workbench-label-count')).data, '0');
    expect(find.text('暂无设置标签或色标的服务'), findsOneWidget);
    expect(_key('workbench-search'), findsNothing);
    expect(_key('workbench-host-db'), findsNothing);
    expect(_key('workbench-host-desktop'), findsNothing);
    await _tap(tester, 'workbench-empty-action');
    expect(sessions.settingsTab.value, SettingsTab.general);
    await _tap(tester, 'open-workbench');
    await hosts.save(_rdp.copyWith(colorValue: 0xFF112233));
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(_key('workbench-label-count')).data, '1');
    expect(_key('workbench-tag-west'), findsNothing);
    expect(
      tester
          .widget<AppSurfaceAction>(_key('workbench-color-ff112233'))
          .selected,
      isTrue,
    );
    expect(_key('workbench-host-db'), findsNothing);
    expect(_key('workbench-host-desktop'), findsOneWidget);
  });

  testWidgets('窄窗口标签菜单定位已选色标，可用 Esc 关闭并切回文字标签', (tester) async {
    await _mount(tester);
    tester.view.physicalSize = const Size(800, 600);
    Get.find<HostController>().hosts.assignAll([
      _ssh.copyWith(colorValue: 0xFF2563EB, tags: []),
      _rdp.copyWith(tags: [for (var i = 0; i < 20; i++) 'Group $i']),
    ]);
    await tester.pumpAndSettle();
    await _tap(tester, 'workbench-tab-labels');
    final list = find.byKey(const PageStorageKey('workbench-label-list'));
    final blue = _key('workbench-color-ff2563eb');
    expect(find.byType(WelcomeProtocolFilter), findsNothing);
    await _openLabelPicker(tester);
    expect(_key('workbench-all-services'), findsNothing);
    _expectLabelGap(tester, 'tag-Group 0', 'tag-Group 1');
    expect(blue.hitTestable(), findsNothing);
    await tester.scrollUntilVisible(
      blue,
      130,
      scrollable: find.descendant(of: list, matching: find.byType(Scrollable)),
    );
    await tester.pump();
    await _tap(tester, 'workbench-color-ff2563eb');
    expect(_key('workbench-host-db'), findsOneWidget);
    expect(_key('workbench-host-desktop'), findsNothing);
    await _openLabelPicker(tester);
    expect(blue.hitTestable(), findsOneWidget);
    expect(tester.widget<AppSurfaceAction>(blue).selected, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(list, findsNothing);
    expect(_key('workbench-host-desktop'), findsNothing);
    await _openLabelPicker(tester);
    await tester.scrollUntilVisible(
      _key('workbench-tag-Group 0'),
      -130,
      scrollable: find.descendant(of: list, matching: find.byType(Scrollable)),
    );
    await tester.pump();
    await _tap(tester, 'workbench-tag-Group 0');
    expect(_key('workbench-host-db'), findsNothing);
    expect(_key('workbench-host-desktop'), findsOneWidget);
  });

  testWidgets('标签和色标独立过滤，组内搜索及清除筛选均不展示无标记服务', (tester) async {
    await _mount(tester);
    Get.find<HostController>().hosts.assignAll([
      _ssh,
      _rdp.copyWith(colorValue: 0xFF2563EB),
      const Host(
        id: 'both',
        name: 'Both',
        hostname: 'both.test',
        tags: ['west'],
        colorValue: 0xFF2563EB,
      ),
      const Host(id: 'plain', name: 'Plain', hostname: 'plain.test'),
    ]);
    await tester.pumpAndSettle();
    await _tap(tester, 'workbench-tab-labels');
    expect(tester.widget<Text>(_key('workbench-service-count')).data, '2');
    expect(_key('workbench-host-db'), findsOneWidget);
    expect(_key('workbench-host-both'), findsOneWidget);
    expect(_key('workbench-host-desktop'), findsNothing);
    expect(_key('workbench-host-plain'), findsNothing);
    await _tap(tester, 'workbench-color-ff2563eb');
    expect(tester.widget<Text>(_key('workbench-service-count')).data, '2');
    expect(_key('workbench-host-both'), findsOneWidget);
    expect(_key('workbench-host-desktop'), findsOneWidget);
    expect(_key('workbench-host-db'), findsNothing);
    expect(_key('workbench-host-plain'), findsNothing);
    await _tap(tester, 'workbench-tab-recent');
    expect(find.text('暂无待处理的传输任务'), findsOneWidget);
    await _tap(tester, 'workbench-tab-labels');
    expect(
      tester
          .widget<AppSurfaceAction>(_key('workbench-color-ff2563eb'))
          .selected,
      isTrue,
    );
    await tester.enterText(_key('workbench-search'), 'plain');
    await tester.pumpAndSettle();
    expect(find.text('没有匹配的结果'), findsOneWidget);
    expect(_key('workbench-host-plain'), findsNothing);
    await _tap(tester, 'workbench-empty-action');
    expect(
      tester
          .widget<AppSurfaceAction>(_key('workbench-color-ff2563eb'))
          .selected,
      isTrue,
    );
    expect(_key('workbench-host-both'), findsOneWidget);
    expect(_key('workbench-host-desktop'), findsOneWidget);
    expect(_key('workbench-host-db'), findsNothing);
    expect(_key('workbench-host-plain'), findsNothing);
    expect(
      tester
          .widget<shadcn.TextField>(_key('workbench-search'))
          .controller!
          .text,
      isEmpty,
    );
  });

  testWidgets('服务在线状态跟随主机连接，单独的容器终端不点亮在线标记', (tester) async {
    final sessions = await _mount(tester);
    Get.find<HostController>().hosts.assignAll([_ssh]);
    sessions.sessions.add(
      const Session(
        id: 'container',
        host: _ssh,
        kind: SessionKind.containerTerminal,
        phase: SessionPhase.ready,
      ),
    );
    await tester.pumpAndSettle();
    await _tap(tester, 'workbench-tab-labels');
    final indicator = find.descendant(
      of: _key('workbench-host-db'),
      matching: find.byWidgetPredicate(
        (widget) => widget is Semantics && widget.properties.label == '已连接',
      ),
    );
    expect(indicator, findsNothing);
    sessions.sessions.add(
      const Session(id: 'shell', host: _ssh, phase: SessionPhase.ready),
    );
    await tester.pumpAndSettle();
    expect(indicator, findsOneWidget);
    expect(tester.getSize(indicator), const Size.square(6));
    final name = find.descendant(
      of: _key('workbench-host-db'),
      matching: find.text(_ssh.name),
    );
    expect(tester.getTopLeft(indicator).dx - tester.getTopRight(name).dx, 6);
    expect(
      tester.getCenter(indicator).dy,
      closeTo(tester.getCenter(name).dy, 0.5),
    );
    sessions.sessions.removeLast();
    await tester.pumpAndSettle();
    expect(indicator, findsNothing);
  });

  testWidgets('长服务列表切换工作区标签后保留滚动位置，搜索从匹配项开头展示', (tester) async {
    final sessions = await _mount(tester);
    Get.find<HostController>().hosts.assignAll([
      for (var i = 10; i < 40; i++)
        Host(
          id: 'item-$i',
          name: 'Server $i',
          hostname: 'server-$i.test',
          tags: const ['west'],
        ),
    ]);
    await _tap(tester, 'workbench-tab-labels');
    final first = _key('workbench-host-item-10');
    final scrolled = _key('workbench-host-item-20');
    expect(first.hitTestable(), findsOneWidget);
    await tester.drag(first, const Offset(0, -420));
    await tester.pumpAndSettle();
    expect(scrolled.hitTestable(), findsOneWidget);
    final previous = tester.getTopLeft(scrolled);
    sessions.openSettings();
    await tester.pumpAndSettle();
    await _tap(tester, 'open-workbench');
    expect(tester.getTopLeft(scrolled), previous);
    for (final width in [1100.0, 1280.0]) {
      tester.view.physicalSize = Size(width, 800);
      await tester.pumpAndSettle();
      expect(scrolled.hitTestable(), findsOneWidget);
      expect(tester.getTopLeft(scrolled).dy, previous.dy);
    }
    await tester.enterText(_key('workbench-search'), 'Server 10');
    await tester.pumpAndSettle();
    expect(first.hitTestable(), findsOneWidget);
    final field = _key('workbench-search');
    final editable = find.descendant(
      of: field,
      matching: find.byType(EditableText),
    );
    for (final width in [1100.0, 1280.0]) {
      tester.view.physicalSize = Size(width, 800);
      await tester.pumpAndSettle();
      expect(tester.widget<EditableText>(editable).focusNode.hasFocus, isTrue);
      expect(first.hitTestable(), findsOneWidget);
    }
    await _tap(tester, 'workbench-tab-sessions');
    expect(tester.widget<shadcn.TextField>(field).controller!.text, isEmpty);
    await tester.enterText(field, 'SFTP');
    await tester.pumpAndSettle();
    await _tap(tester, 'workbench-tab-labels');
    expect(
      tester.widget<shadcn.TextField>(field).controller!.text,
      'Server 10',
    );
    expect(first.hitTestable(), findsOneWidget);
    await tester.enterText(_key('workbench-search'), '');
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(scrolled), previous);
    await _tap(tester, 'workbench-tab-sessions');
    expect(tester.widget<shadcn.TextField>(field).controller!.text, 'SFTP');
  });

  testWidgets('快速连接回车复用会话，Shift+Enter 为同一服务另开会话', (tester) async {
    final engine = _Engine();
    final sessions = await _mount(tester, engine: engine);
    final hosts = Get.find<HostController>();
    await hosts.save(_ssh);
    await hosts.savePassword(_ssh.id, 'fixture');
    final original = await sessions.open(
      _ssh,
      const SshCredentials.password('fixture'),
    );
    for (final forceNew in [false, true]) {
      sessions.openWorkbench();
      await tester.pumpAndSettle();
      await tester.enterText(_key('welcome-search-input'), _ssh.name);
      await tester.pumpAndSettle();
      if (forceNew) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      if (forceNew) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      expect(sessions.activeSession?.host.id, _ssh.id);
      expect(
        sessions.activeSessionId.value,
        forceNew ? isNot(original) : equals(original),
      );
      expect(engine.opened, hasLength(forceNew ? 2 : 1));
    }
  });

  testWidgets('会话可按显示的协议和状态搜索，本地终端不匹配 SSH 或默认端口', (tester) async {
    final sessions = await _mount(tester);
    const credentials = SshCredentials.password('fixture');
    final shell = await sessions.open(_ssh, credentials);
    final files = await sessions.open(
      _ssh,
      credentials,
      kind: SessionKind.fileTransfer,
    );
    sessions.openWorkbench();
    await tester.pumpAndSettle();
    await _tap(tester, 'welcome-action-local-terminal');
    final local = sessions.activeSession!;
    expect(local.kind, SessionKind.localTerminal);
    await _tap(tester, 'open-workbench');

    Future<void> search(String query, Set<String> expected) async {
      await tester.enterText(_key('workbench-search'), query);
      await tester.pumpAndSettle();
      for (final id in [shell, files, local.id]) {
        expect(
          _key('workbench-session-$id'),
          expected.contains(id) ? findsOneWidget : findsNothing,
          reason: query,
        );
      }
    }

    await search('sftp west', {files});
    await search('SSH', {shell});
    await search('22', {shell, files});
    // FakeTerminalTools 不启动系统 PTY，先验证失败态，再推送运行态快照。
    await search('本地 失败', {local.id});
    sessions.sessions[sessions.sessions.indexOf(local)] = local.copyWith(
      phase: SessionPhase.ready,
    );
    await tester.pumpAndSettle();
    expect(_key('workbench-session-${local.id}'), findsNothing);
    await search('本地 运行中', {local.id});
  });

  testWidgets('传输按 SFTP 会话汇总，状态和速率实时更新，任务完成与取消后移除', (tester) async {
    final sessions = await _mount(tester);
    final files = await sessions.open(
      _ssh,
      const SshCredentials.password('fixture'),
      kind: SessionKind.fileTransfer,
    );
    sessions.openWorkbench();
    await tester.pumpAndSettle();
    expect(_key('workbench-sessions'), findsOneWidget);
    final card = _key('workbench-transfers');
    expect(card, findsOneWidget);
    expect(find.text('暂无待处理的传输任务'), findsOneWidget);
    expect(_key('workbench-empty-action'), findsNothing);
    expect(find.text('查看 SSH 服务'), findsNothing);
    final transfers = Get.find<TransferController>();
    TransferTask task(TransferStatus status) => TransferTask(
      id: status.name,
      sessionId: files,
      kind: TransferKind.download,
      fileName: 'private-${status.name}',
      remotePath: '/server/${status.name}',
      localPath: '/local/${status.name}',
    )..status.value = status;
    final running = task(TransferStatus.running)
      ..total.value = 100
      ..transferred.value = 45
      ..bytesPerSecond.value = 2048;
    final queued = task(TransferStatus.queued);
    final failed = task(TransferStatus.failed);
    transfers.tasks.assignAll([
      running,
      queued,
      failed,
      task(TransferStatus.done),
      task(TransferStatus.cancelled),
    ]);
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(_key('workbench-count-transfers')).data, '3');
    expect(
      find.descendant(of: card, matching: find.text('2.0 KB/s')),
      findsOneWidget,
    );
    expect(find.textContaining('传输中 1  ·  排队 1  ·  失败 1'), findsOneWidget);
    expect(
      find.descendant(of: card, matching: find.text('45%')),
      findsOneWidget,
    );
    expect(find.textContaining('private-'), findsNothing);
    expect(find.textContaining('/local/'), findsNothing);
    expect(find.textContaining('/server/'), findsNothing);
    expect(find.byType(shadcn.LinearProgressIndicator), findsOneWidget);
    expect(
      tester
          .widget<shadcn.LinearProgressIndicator>(
            find.byType(shadcn.LinearProgressIndicator),
          )
          .value,
      0.45,
    );
    running.total.value = 1000;
    running.transferred.value = 999;
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: card, matching: find.text('99%')),
      findsOneWidget,
    );
    running.transferred.value = 770;
    running.bytesPerSecond.value = 4096;
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: card, matching: find.text('4.0 KB/s')),
      findsOneWidget,
    );
    queued.status.value = TransferStatus.cancelled;
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(_key('workbench-count-transfers')).data, '2');
    expect(
      find.descendant(of: card, matching: find.text('77%')),
      findsOneWidget,
    );
    expect(
      tester
          .widget<shadcn.LinearProgressIndicator>(
            find.byType(shadcn.LinearProgressIndicator),
          )
          .value,
      0.77,
    );
    final transfer = find.descendant(
      of: card,
      matching: _key('workbench-session-$files'),
    );
    expect(transfer.hitTestable(), findsOneWidget);
    await tester.tap(transfer);
    await tester.pumpAndSettle();
    expect(sessions.activeSessionId.value, files);
    running.status.value = TransferStatus.done;
    failed.status.value = TransferStatus.cancelled;
    await _tap(tester, 'open-workbench');
    expect(find.text('暂无待处理的传输任务'), findsOneWidget);
    expect(_key('workbench-empty-action'), findsNothing);
  });

  testWidgets('常驻传输卡按会话分列，不受主栏筛选影响，任务结束后只移除对应行', (tester) async {
    final sessions = await _mount(tester);
    sessions.sessions.assignAll([
      for (final id in ['a', 'b'])
        Session(
          id: id,
          kind: SessionKind.fileTransfer,
          host: _ssh,
          phase: SessionPhase.ready,
        ),
    ]);
    TransferTask task(String id, String sessionId) => TransferTask(
      id: id,
      sessionId: sessionId,
      kind: TransferKind.upload,
      fileName: 'private',
      remotePath: '/remote/private',
      localPath: '/local/private',
    );
    final queued = task('queue', 'a')..status.value = TransferStatus.queued;
    final failed = task('error', 'b')..status.value = TransferStatus.failed;
    final running = task('current', 'b')
      ..status.value = TransferStatus.running
      ..bytesPerSecond.value = 1024;
    Get.find<TransferController>().tasks.assignAll([queued, failed, running]);
    await tester.pumpAndSettle();
    await _tap(tester, 'workbench-state-failed');
    expect(find.text('没有匹配的结果'), findsOneWidget);
    final card = _key('workbench-transfers');
    Finder row(String id) =>
        find.descendant(of: card, matching: _key('workbench-session-$id'));
    expect(tester.widget<Text>(_key('workbench-count-transfers')).data, '3');
    expect(
      find.descendant(of: row('a'), matching: find.text('排队 1')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: row('b'), matching: find.text('1.0 KB/s')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: card, matching: find.textContaining('private')),
      findsNothing,
    );
    // 未知大小时只展示速率，得到总大小后再显示可计算的进度。
    expect(
      find.descendant(of: card, matching: find.textContaining('%')),
      findsNothing,
    );
    expect(
      find.descendant(
        of: card,
        matching: find.byType(shadcn.LinearProgressIndicator),
      ),
      findsNothing,
    );
    await _tap(tester, 'workbench-tab-recent');
    running.total.value = 100;
    running.transferred.value = 30;
    queued.status.value = TransferStatus.done;
    await tester.pumpAndSettle();
    expect(row('a'), findsNothing);
    expect(row('b').hitTestable(), findsOneWidget);
    expect(tester.widget<Text>(_key('workbench-count-transfers')).data, '2');
    expect(
      tester
          .widget<shadcn.LinearProgressIndicator>(
            find.descendant(
              of: row('b'),
              matching: find.byType(shadcn.LinearProgressIndicator),
            ),
          )
          .value,
      0.3,
    );
    await _tap(tester, 'workbench-tab-sessions');
    expect(find.text('没有匹配的结果'), findsOneWidget);
    expect(row('b').hitTestable(), findsOneWidget);
  });

  testWidgets('工具显示全局状态，打开已有中心或设置分类时不自动启停服务', (tester) async {
    final sessions = await _mount(tester);
    final proxy = Get.find<GlobalDynamicProxyController>();
    await _tap(tester, 'open-workbench');
    proxy.tunPhase.value = GlobalTakeoverPhase.restoreFailed;
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: _key('workbench-proxy'), matching: find.text('待恢复')),
      findsOneWidget,
    );
    proxy.tunPhase.value = GlobalTakeoverPhase.off;
    for (final entry in {
      'proxy': SessionKind.dynamicProxy,
      'forward': SessionKind.portForward,
      'public-key-deploy': SessionKind.publicKeyDeploy,
      'quick-commands': SessionKind.settings,
      'playback': SessionKind.recordings,
    }.entries) {
      await _tap(tester, 'workbench-${entry.key}');
      expect(sessions.activeSession?.kind, entry.value);
      await _tap(tester, 'open-workbench');
      expect(tester.widget<Text>(_key('workbench-session-count')).data, '0');
    }
    expect(sessions.settingsTab.value, SettingsTab.quickCommands);
    expect(proxy.phase.value, GlobalProxyPhase.stopped);
  });

  for (final locale in AppTranslations.supportedLocales) {
    testWidgets('$locale 深浅主题与窄窗口下布局可滚动，筛选结果可见', (tester) async {
      final sessions = await _mount(
        tester,
        locale: locale,
        platform: TargetPlatform.windows,
      );
      final settings = Get.find<SettingsController>();
      Get.find<HostController>().hosts.assignAll([
        _rdp,
        _ssh.copyWith(
          name: 'long-host-name-for-desktop-with-many-characters-and-a-long-domain',
        ),
      ]);
      sessions.openWorkbench();
      await tester.pumpAndSettle();
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      for (final mode in [AppThemeMode.dark, AppThemeMode.light]) {
        settings.themeMode.value = mode;
        tester.view.physicalSize = const Size(800, 600);
        settings.sidebarWidth.value = SidebarState.maxWidth;
        tester.platformDispatcher.textScaleFactorTestValue = 1.35;
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        await _tap(tester, 'workbench-tab-labels');
        await _openLabelPicker(tester);
        await _tap(tester, 'workbench-tag-west');
        expect(
          find.byKey(const PageStorageKey('workbench-label-list')),
          findsNothing,
        );
        await tester.ensureVisible(_key('workbench-host-db'));
        await tester.pumpAndSettle();
        expect(_key('workbench-host-db').hitTestable(), findsOneWidget);
        expect(_key('workbench-host-desktop'), findsNothing);
        await tester.ensureVisible(_key('workbench-playback'));
        await tester.pumpAndSettle();
        expect(_key('workbench-playback').hitTestable(), findsOneWidget);
        tester.view.physicalSize = const Size(1440, 900);
        tester.platformDispatcher.textScaleFactorTestValue = 1;
        await tester.pumpAndSettle();
        await _tap(tester, 'workbench-tab-labels');
        expect(_key('workbench-host-db').hitTestable(), findsOneWidget);
        expect(_key('workbench-host-desktop'), findsNothing);
        expect(tester.takeException(), isNull);
      }
    });
  }
}
