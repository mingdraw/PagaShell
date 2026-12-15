import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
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
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/presentation/components/app_list_row.dart';
import 'package:pagashell/presentation/dashboard/dashboard_page.dart';
import 'package:pagashell/presentation/hosts/host_edit_dialog.dart';
import 'package:pagashell/presentation/localization/app_translations.dart';
import 'package:pagashell/presentation/shell/widgets/welcome_connections.dart';
import 'package:pagashell/presentation/shell/widgets/welcome_view.dart';
import 'package:pagashell/presentation/shell/widgets/workspace.dart';
import 'package:pagashell/presentation/theme/app_theme.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../support/fake_sftp_session.dart';
import '../support/fake_terminal_tools.dart';
import '../support/in_memory_binding.dart';
import '../support/in_memory_settings_repository.dart';
import '../support/shadcn_test_app.dart' show AppIcons, findAppIcon;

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
  final upper = tester.getRect(_key('dashboard-$first'));
  final lower = tester.getRect(_key('dashboard-$second'));
  expect(upper.height, greaterThanOrEqualTo(32));
  expect(lower.top - upper.bottom, closeTo(AppTheme.dashboardOptionGap, 0.01));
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
  final picker = _key('dashboard-label-picker');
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

  testWidgets('左上角仅有一个常驻仪表盘图标，首页与命令面板都不创建会话标签', (tester) async {
    final engine = _Engine();
    final sessions = await _mount(tester, engine: engine);
    expect(find.byType(WelcomeView), findsOneWidget);
    final state = tester.state(find.byType(DashboardPage));
    final button = _key('open-dashboard');
    expect(button, findsOneWidget);
    final tabSurface = _key('dashboard-tab-surface');
    expect(tester.widget<CustomPaint>(tabSurface).painter, isNotNull);
    final bounds = tester.getRect(button);
    final workspace = tester.getRect(find.byType(Workspace));
    expect(bounds.left, workspace.left);
    expect(bounds.bottom, AppTheme.windowHeaderHeight);
    expect(bounds.width, AppTheme.dashboardTabWidth);
    expect(bounds.width, lessThan(AppTheme.sessionTabMinWidth));
    expect(find.text('仪表盘'), findsNothing);
    expect(find.byType(shadcn.KeyedTabItem<String>), findsNothing);
    expect(sessions.activeSessionId.value, isNull);
    expect(sessions.recentHostIds, isEmpty);
    await _tap(tester, 'dashboard-tab-labels');
    expect(find.text('尚未添加服务'), findsOneWidget);
    await _tap(tester, 'welcome-action-new-service');
    expect(find.byType(HostEditDialog), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await _tap(tester, 'welcome-action-settings');
    expect(sessions.activeSession?.kind, SessionKind.settings);
    expect(tester.widget<CustomPaint>(tabSurface).painter, isNull);
    expect(tester.getRect(button), bounds);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pumpAndSettle();
    await tester.enterText(_key('command-palette-input'), 'dashboard');
    await tester.pumpAndSettle();
    await _tap(tester, 'palette-action-open-dashboard');
    expect(tester.widget<CustomPaint>(tabSurface).painter, isNotNull);
    await _tap(tester, 'open-dashboard');
    expect(tester.getRect(button), bounds);
    expect(sessions.activeSessionId.value, isNull);
    expect(sessions.tabs.single.id, SessionController.settingsSessionId);
    expect(
      tester
          .widget<shadcn.TabPane<String>>(find.byType(shadcn.TabPane<String>))
          .focused,
      -1,
    );
    expect(tester.state(find.byType(DashboardPage)), same(state));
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
    expect(find.byType(WelcomeView), findsOneWidget);
    expect(engine.opened, isEmpty);
  });

  testWidgets('首页不占标签快捷键序号，关闭后台标签不抢焦点', (tester) async {
    final sessions = await _mount(tester);
    sessions.openSettings();
    sessions.openRecordings();
    sessions.openDashboard();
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
      await _tap(tester, 'open-dashboard');
    }
    await sessions.requestTabClose([
      SessionController.settingsSessionId,
    ], confirm: (_) async => true);
    await tester.pumpAndSettle();
    expect(sessions.activeSessionId.value, isNull);
    expect(sessions.tabs.single.id, SessionController.recordingsSessionId);
    expect(find.byType(WelcomeView), findsOneWidget);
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
      ('dashboard-tab-recent', 'dashboard-tab-sessions'),
      ('welcome-filter-all', 'welcome-filter-ssh'),
    ]) {
      await mouse.moveTo(tester.getCenter(_key(hover)));
      await tester.pumpAndSettle();
      final left = tester.getRect(_key(active));
      final right = tester.getRect(_key(hover));
      expect(tester.widget<AppSurfaceAction>(_key(active)).selected, isTrue);
      expect(
        right.left - left.right,
        closeTo(AppTheme.dashboardOptionGap, 0.1),
      );
      expect(right.height, left.height);
      expect(right.top, left.top);
      expect(right.left, greaterThan(left.right));
    }
  });

  testWidgets('会话状态选中和悬停区域保持间隔，窄窗口换行时行间距相同', (tester) async {
    final sessions = await _mount(tester);
    sessions.sessions.add(
      const Session(id: 'ready', host: _ssh, phase: SessionPhase.ready),
    );
    await tester.pumpAndSettle();
    await _tap(tester, 'dashboard-tab-sessions');
    final filter = _key('dashboard-state-ready');
    final count = find.descendant(of: filter, matching: find.text('1'));
    final countBefore = tester.getRect(count);
    await _tap(tester, 'dashboard-state-ready');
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
      await tester.pumpAndSettle();
      await mouse.moveTo(tester.getCenter(_key('dashboard-state-busy')));
      await tester.pumpAndSettle();
      Rect bounds(String name) => tester.getRect(_key('dashboard-state-$name'));
      final ready = bounds('ready');
      final busy = bounds('busy');
      final failed = bounds('failed');
      final closed = bounds('closed');
      const gap = AppTheme.dashboardOptionGap;
      expect(busy.left - ready.right, closeTo(gap, 0.01));
      expect(closed.left - failed.right, closeTo(gap, 0.01));
      expect(busy.width, ready.width);
      if (width == 1280) {
        expect(failed.left - busy.right, closeTo(gap, 0.01));
        expect(closed.top, ready.top);
      } else {
        expect(failed.left, ready.left);
        expect(failed.top - ready.bottom, closeTo(gap, 0.01));
        expect(closed.top - busy.bottom, closeTo(gap, 0.01));
      }
      expect(_key('dashboard-session-ready'), findsOneWidget);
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
        for (final section in [
          'recent',
          'labels',
          'transfers',
          'tools',
          'sessions',
        ])
          _key('dashboard-tab-$section'),
      ];
      final centers = buttons.map(tester.getCenter).toList();
      for (final button in buttons) {
        await tester.tap(button);
        await tester.pumpAndSettle();
        expect(tester.getRect(bar), bounds);
        expect(buttons.map(tester.getCenter), orderedEquals(centers));
      }
    }
    await _tap(tester, 'dashboard-empty-action');
    final field = tester.widget<shadcn.TextField>(_key('welcome-search-input'));
    expect(field.focusNode!.hasFocus, isTrue);
    expect(_key('welcome-search-popover'), findsOneWidget);
    expect(_key('command-palette-input'), findsNothing);
    sessions.openSettings();
    await tester.pumpAndSettle();
    expect(_key('welcome-search-popover'), findsNothing);
    await _tap(tester, 'open-dashboard');
    expect(_key('welcome-search-popover'), findsNothing);
    expect(_key('dashboard-empty-action'), findsOneWidget);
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
    sessions.openDashboard();
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(_key('dashboard-session-count')).data, '2');
    expect(_key('dashboard-session-$first'), findsOneWidget);
    expect(_key('dashboard-session-$second'), findsOneWidget);
    expect(find.textContaining('窗格 1/2'), findsOneWidget);
    await _tap(tester, 'dashboard-session-$first');
    expect(sessions.activeSessionId.value, first);
    expect(sessions.tabForSession(second!)!.selectedSessionId, first);
    await _tap(tester, 'open-dashboard');
    await _tap(tester, 'dashboard-state-failed');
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
    expect(tester.widget<Text>(_key('dashboard-session-count')).data, '3');
    expect(_key('dashboard-session-failure'), findsOneWidget);
    expect(_key('dashboard-session-$second'), findsNothing);
    await _tap(tester, 'dashboard-state-failed');
    expect(_key('dashboard-session-$second'), findsOneWidget);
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
    await _tap(tester, 'dashboard-tab-labels');
    expect(tester.widget<Text>(_key('dashboard-service-count')).data, '2');
    expect(
      tester.getTopLeft(_key('dashboard-host-desktop')).dy,
      lessThan(tester.getTopLeft(_key('dashboard-host-db')).dy),
    );
    expect(_key('dashboard-sftp-desktop'), findsNothing);
    expect(find.text('标签列表'), findsOneWidget);
    expect(tester.widget<Text>(_key('dashboard-label-count')).data, '1');
    expect(_key('dashboard-all-services'), findsNothing);
    expect(find.text('全部服务'), findsNothing);
    expect(find.byType(WelcomeProtocolFilter), findsNothing);
    await tester.enterText(_key('dashboard-search'), 'west DB');
    await tester.pumpAndSettle();
    expect(_key('dashboard-host-db'), findsOneWidget);
    expect(_key('dashboard-host-desktop'), findsNothing);
    expect(hosts.searchQuery.value, isEmpty);
    const credentials = SshCredentials.password('fixture');
    final shell = await sessions.open(_ssh, credentials);
    final files = await sessions.open(
      _ssh,
      credentials,
      kind: SessionKind.fileTransfer,
    );
    await tester.pumpAndSettle();
    await _tap(tester, 'open-dashboard');
    expect(
      tester
          .widget<shadcn.TextField>(_key('dashboard-search'))
          .controller!
          .text,
      'west DB',
    );
    expect(
      tester.widget<AppSurfaceAction>(_key('dashboard-tag-west')).selected,
      isTrue,
    );
    await _tap(tester, 'dashboard-sftp-db');
    expect(sessions.activeSessionId.value, files);
    await _tap(tester, 'open-dashboard');
    await _tap(tester, 'dashboard-host-db');
    expect(sessions.activeSessionId.value, shell);
    expect(engine.opened, hasLength(2));
    await _tap(tester, 'open-dashboard');
    await tester.enterText(_key('dashboard-search'), '');
    await tester.pumpAndSettle();
    expect(_key('dashboard-host-desktop'), findsOneWidget);
    await hosts.save(_ssh.copyWith(name: 'New name'));
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: _key('dashboard-host-db'),
        matching: find.text('New name'),
      ),
      findsOneWidget,
    );
    await hosts.remove(_rdp.id);
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(_key('dashboard-service-count')).data, '1');
    expect(_key('dashboard-host-desktop'), findsNothing);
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
    await _tap(tester, 'dashboard-tab-labels');
    void expectCount(String key, int expected) {
      expect(
        find.descendant(of: _key(key), matching: find.text('$expected')),
        findsOneWidget,
      );
    }

    expect(tester.widget<Text>(_key('dashboard-label-count')).data, '6');
    expect(_key('dashboard-all-services'), findsNothing);
    expectCount('dashboard-tag-Prod', 2);
    expect(_key('dashboard-tag-未使用'), findsNothing);
    expectCount('dashboard-tag-west', 1);
    expectCount('dashboard-color-ffdc2626', 1);
    expectCount('dashboard-color-ff2563eb', 1);
    expect(_key('dashboard-color-ff059669'), findsNothing);
    _expectLabelGap(tester, 'tag-Prod', 'tag-prod');
    _expectLabelGap(tester, 'color-ffdc2626', 'color-ff2563eb');
    expect(
      tester.widget<AppSurfaceAction>(_key('dashboard-tag-Prod')).selected,
      isTrue,
    );
    expect(_key('dashboard-host-db'), findsOneWidget);
    expect(_key('dashboard-host-desktop'), findsOneWidget);
    expect(_key('dashboard-host-other'), findsNothing);
    expect(_key('dashboard-host-plain'), findsNothing);
    await _tap(tester, 'dashboard-tag-west');
    expect(_key('dashboard-host-db'), findsOneWidget);
    expect(_key('dashboard-host-desktop'), findsNothing);
    await _tap(tester, 'dashboard-color-ffdc2626');
    expect(_key('dashboard-host-db'), findsNothing);
    expect(_key('dashboard-host-desktop'), findsOneWidget);
    expect(_key('dashboard-host-plain'), findsNothing);
    expect(_key('dashboard-color-ff102030'), findsNothing);
    expectCount('dashboard-color-ff56789a', 1);
    await _tap(tester, 'dashboard-color-ff56789a');
    expect(_key('dashboard-host-other'), findsOneWidget);
    expect(_key('dashboard-host-db'), findsNothing);
    await _tap(tester, 'dashboard-manage-labels');
    expect(sessions.settingsTab.value, SettingsTab.general);
    expect(sessions.activeSession?.kind, SessionKind.settings);
    await _tap(tester, 'open-dashboard');
    expect(_key('dashboard-host-other'), findsOneWidget);
    expect(_key('dashboard-host-db'), findsNothing);
    expect(sessions.sessions, hasLength(1));
  });

  testWidgets('删除选中分组后选中首个有效分组，最后一组移除后不显示无标记服务', (tester) async {
    final sessions = await _mount(tester);
    final hosts = Get.find<HostController>();
    final settings = Get.find<SettingsController>();
    await hosts.save(_ssh);
    await hosts.save(_rdp);
    await tester.pumpAndSettle();
    await _tap(tester, 'dashboard-tab-labels');
    await _tap(tester, 'dashboard-tag-west');
    expect(_key('dashboard-host-desktop'), findsNothing);
    await hosts.save(_rdp.copyWith(tags: ['west'], colorValue: 0xFFEA580C));
    await tester.pumpAndSettle();
    expect(_key('dashboard-host-desktop'), findsOneWidget);
    expect(tester.widget<Text>(_key('dashboard-service-count')).data, '2');
    await _tap(tester, 'dashboard-color-ffea580c');
    expect(_key('dashboard-host-db'), findsNothing);
    await hosts.save(_rdp);
    await tester.pumpAndSettle();
    expect(_key('dashboard-color-ffea580c'), findsNothing);
    expect(_key('dashboard-host-db'), findsOneWidget);
    expect(_key('dashboard-host-desktop'), findsNothing);
    settings.hostLabelCatalog.value = HostLabelCatalog(
      tags: const [HostTagMeta(name: 'west')],
      customColors: const [0xFF112233],
    );
    await hosts.save(_ssh.copyWith(tags: [' ', '\n']));
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(_key('dashboard-label-count')).data, '0');
    expect(find.text('暂无设置标签或色标的服务'), findsOneWidget);
    expect(_key('dashboard-search'), findsNothing);
    expect(_key('dashboard-host-db'), findsNothing);
    expect(_key('dashboard-host-desktop'), findsNothing);
    await _tap(tester, 'dashboard-empty-action');
    expect(sessions.settingsTab.value, SettingsTab.general);
    await _tap(tester, 'open-dashboard');
    await hosts.save(_rdp.copyWith(colorValue: 0xFF112233));
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(_key('dashboard-label-count')).data, '1');
    expect(_key('dashboard-tag-west'), findsNothing);
    expect(
      tester
          .widget<AppSurfaceAction>(_key('dashboard-color-ff112233'))
          .selected,
      isTrue,
    );
    expect(_key('dashboard-host-db'), findsNothing);
    expect(_key('dashboard-host-desktop'), findsOneWidget);
  });

  testWidgets('窄窗口标签菜单定位已选色标，可用 Esc 关闭并切回文字标签', (tester) async {
    await _mount(tester);
    tester.view.physicalSize = const Size(800, 600);
    Get.find<HostController>().hosts.assignAll([
      _ssh.copyWith(colorValue: 0xFF2563EB, tags: []),
      _rdp.copyWith(tags: [for (var i = 0; i < 20; i++) 'Group $i']),
    ]);
    await tester.pumpAndSettle();
    await _tap(tester, 'dashboard-tab-labels');
    final list = find.byKey(const PageStorageKey('dashboard-label-list'));
    final blue = _key('dashboard-color-ff2563eb');
    expect(find.byType(WelcomeProtocolFilter), findsNothing);
    await _openLabelPicker(tester);
    expect(_key('dashboard-all-services'), findsNothing);
    _expectLabelGap(tester, 'tag-Group 0', 'tag-Group 1');
    expect(blue.hitTestable(), findsNothing);
    await tester.scrollUntilVisible(
      blue,
      130,
      scrollable: find.descendant(of: list, matching: find.byType(Scrollable)),
    );
    await tester.pump();
    await _tap(tester, 'dashboard-color-ff2563eb');
    expect(_key('dashboard-host-db'), findsOneWidget);
    expect(_key('dashboard-host-desktop'), findsNothing);
    await _openLabelPicker(tester);
    expect(blue.hitTestable(), findsOneWidget);
    expect(tester.widget<AppSurfaceAction>(blue).selected, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(list, findsNothing);
    expect(_key('dashboard-host-desktop'), findsNothing);
    await _openLabelPicker(tester);
    await tester.scrollUntilVisible(
      _key('dashboard-tag-Group 0'),
      -130,
      scrollable: find.descendant(of: list, matching: find.byType(Scrollable)),
    );
    await tester.pump();
    await _tap(tester, 'dashboard-tag-Group 0');
    expect(_key('dashboard-host-db'), findsNothing);
    expect(_key('dashboard-host-desktop'), findsOneWidget);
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
    await _tap(tester, 'dashboard-tab-labels');
    expect(tester.widget<Text>(_key('dashboard-service-count')).data, '2');
    expect(_key('dashboard-host-db'), findsOneWidget);
    expect(_key('dashboard-host-both'), findsOneWidget);
    expect(_key('dashboard-host-desktop'), findsNothing);
    expect(_key('dashboard-host-plain'), findsNothing);
    await _tap(tester, 'dashboard-color-ff2563eb');
    expect(tester.widget<Text>(_key('dashboard-service-count')).data, '2');
    expect(_key('dashboard-host-both'), findsOneWidget);
    expect(_key('dashboard-host-desktop'), findsOneWidget);
    expect(_key('dashboard-host-db'), findsNothing);
    expect(_key('dashboard-host-plain'), findsNothing);
    await _tap(tester, 'dashboard-tab-transfers');
    expect(_key('dashboard-empty-action'), findsNothing);
    await _tap(tester, 'dashboard-tab-labels');
    expect(
      tester
          .widget<AppSurfaceAction>(_key('dashboard-color-ff2563eb'))
          .selected,
      isTrue,
    );
    await tester.enterText(_key('dashboard-search'), 'plain');
    await tester.pumpAndSettle();
    expect(find.text('没有匹配的结果'), findsOneWidget);
    expect(_key('dashboard-host-plain'), findsNothing);
    await _tap(tester, 'dashboard-empty-action');
    expect(
      tester
          .widget<AppSurfaceAction>(_key('dashboard-color-ff2563eb'))
          .selected,
      isTrue,
    );
    expect(_key('dashboard-host-both'), findsOneWidget);
    expect(_key('dashboard-host-desktop'), findsOneWidget);
    expect(_key('dashboard-host-db'), findsNothing);
    expect(_key('dashboard-host-plain'), findsNothing);
    expect(
      tester
          .widget<shadcn.TextField>(_key('dashboard-search'))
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
    await _tap(tester, 'dashboard-tab-labels');
    final indicator = find.descendant(
      of: _key('dashboard-host-db'),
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
    await _tap(tester, 'dashboard-tab-labels');
    final first = _key('dashboard-host-item-10');
    final scrolled = _key('dashboard-host-item-18');
    expect(first.hitTestable(), findsOneWidget);
    await tester.drag(first, const Offset(0, -420));
    await tester.pumpAndSettle();
    expect(scrolled.hitTestable(), findsOneWidget);
    final previous = tester.getTopLeft(scrolled);
    sessions.openSettings();
    await tester.pumpAndSettle();
    await _tap(tester, 'open-dashboard');
    expect(tester.getTopLeft(scrolled), previous);
    await tester.enterText(_key('dashboard-search'), 'Server 10');
    await tester.pumpAndSettle();
    expect(first.hitTestable(), findsOneWidget);
    await tester.enterText(_key('dashboard-search'), '');
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(scrolled), previous);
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
    sessions.openDashboard();
    await tester.pumpAndSettle();
    await _tap(tester, 'welcome-action-local-terminal');
    final local = sessions.activeSession!;
    expect(local.kind, SessionKind.localTerminal);
    await _tap(tester, 'open-dashboard');

    Future<void> search(String query, Set<String> expected) async {
      await tester.enterText(_key('dashboard-search'), query);
      await tester.pumpAndSettle();
      for (final id in [shell, files, local.id]) {
        expect(
          _key('dashboard-session-$id'),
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
    expect(_key('dashboard-session-${local.id}'), findsNothing);
    await search('本地 运行中', {local.id});
  });

  testWidgets('传输按 SFTP 会话汇总，状态和速率实时更新，任务完成与取消后移除', (tester) async {
    final sessions = await _mount(tester);
    final files = await sessions.open(
      _ssh,
      const SshCredentials.password('fixture'),
      kind: SessionKind.fileTransfer,
    );
    sessions.openDashboard();
    await tester.pumpAndSettle();
    await _tap(tester, 'dashboard-tab-transfers');
    expect(find.text('暂无待处理的传输任务'), findsOneWidget);
    expect(_key('dashboard-empty-action'), findsNothing);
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
    expect(tester.widget<Text>(_key('dashboard-count-transfers')).data, '3');
    expect(find.textContaining('传输中 1  ·  排队 1  ·  失败 1'), findsOneWidget);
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
    running.transferred.value = 77;
    queued.status.value = TransferStatus.cancelled;
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(_key('dashboard-count-transfers')).data, '2');
    expect(
      tester
          .widget<shadcn.LinearProgressIndicator>(
            find.byType(shadcn.LinearProgressIndicator),
          )
          .value,
      0.77,
    );
    await _tap(tester, 'dashboard-session-$files');
    expect(sessions.activeSessionId.value, files);
    running.status.value = TransferStatus.done;
    failed.status.value = TransferStatus.cancelled;
    await _tap(tester, 'open-dashboard');
    expect(find.text('暂无待处理的传输任务'), findsOneWidget);
    expect(_key('dashboard-empty-action'), findsNothing);
  });

  testWidgets('工具显示全局状态，打开已有中心或设置分类时不自动启停服务', (tester) async {
    final sessions = await _mount(tester);
    final proxy = Get.find<GlobalDynamicProxyController>();
    await _tap(tester, 'open-dashboard');
    proxy.tunPhase.value = GlobalTakeoverPhase.restoreFailed;
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: _key('dashboard-proxy'), matching: find.text('待恢复')),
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
      await _tap(tester, 'dashboard-${entry.key}');
      expect(sessions.activeSession?.kind, entry.value);
      await _tap(tester, 'open-dashboard');
      expect(tester.widget<Text>(_key('dashboard-session-count')).data, '0');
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
      sessions.openDashboard();
      await tester.pumpAndSettle();
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      for (final mode in [AppThemeMode.dark, AppThemeMode.light]) {
        settings.themeMode.value = mode;
        tester.view.physicalSize = const Size(800, 600);
        settings.sidebarWidth.value = SidebarState.maxWidth;
        tester.platformDispatcher.textScaleFactorTestValue = 1.35;
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        await _tap(tester, 'dashboard-tab-labels');
        await _openLabelPicker(tester);
        await _tap(tester, 'dashboard-tag-west');
        expect(
          find.byKey(const PageStorageKey('dashboard-label-list')),
          findsNothing,
        );
        await tester.ensureVisible(_key('dashboard-host-db'));
        await tester.pumpAndSettle();
        expect(_key('dashboard-host-db').hitTestable(), findsOneWidget);
        expect(_key('dashboard-host-desktop'), findsNothing);
        await tester.ensureVisible(_key('dashboard-tab-tools'));
        await tester.pumpAndSettle();
        await _tap(tester, 'dashboard-tab-tools');
        await tester.ensureVisible(_key('dashboard-playback'));
        await tester.pumpAndSettle();
        expect(_key('dashboard-playback').hitTestable(), findsOneWidget);
        tester.view.physicalSize = const Size(1440, 900);
        tester.platformDispatcher.textScaleFactorTestValue = 1;
        await tester.pumpAndSettle();
        await _tap(tester, 'dashboard-tab-labels');
        expect(_key('dashboard-host-db').hitTestable(), findsOneWidget);
        expect(_key('dashboard-host-desktop'), findsNothing);
        expect(tester.takeException(), isNull);
      }
    });
  }
}
