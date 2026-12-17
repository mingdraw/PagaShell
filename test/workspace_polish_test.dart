import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/folders/folder_controller.dart';
import 'package:pagashell/application/gateways/gateway_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/identities/identity_controller.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/session/session_layout.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/sidebar_state.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/presentation/components/app_icon_button.dart';
import 'package:pagashell/presentation/components/app_list_row.dart';
import 'package:pagashell/presentation/components/app_text_form_field.dart';
import 'package:pagashell/presentation/hosts/host_edit_dialog.dart';
import 'package:pagashell/presentation/settings/settings_page.dart';
import 'package:pagashell/presentation/theme/app_theme.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'support/fake_sftp_session.dart';
import 'support/in_memory_binding.dart';
import 'support/in_memory_settings_repository.dart';
import 'support/settings_page_driver.dart';

class _FakeEngine implements SshEngine {
  @override
  Future<SshEngineSession> connect(
    Host host,
    SshCredentials credentials, {
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
  }) async => FakeSftpSession();
}

void main() {
  tearDown(Get.reset);

  testWidgets('侧栏搜索可清空，服务悬停或获得焦点时单行显示标签', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(sshEngine: _FakeEngine()),
        platform: TargetPlatform.macOS,
      ),
    );
    await tester.pumpAndSettle();

    final hosts = Get.find<HostController>();
    await hosts.save(
      const Host(
        id: 'h1',
        name: 'web-prod',
        hostname: '10.0.0.10',
        username: 'deploy',
        tags: ['prod', 'payments-api-blue-green-canary'],
      ),
    );
    await hosts.save(
      const Host(
        id: 'h2',
        name: 'db-prod',
        hostname: '10.0.0.11',
        username: 'postgres',
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('sidebar-search-clear')), findsNothing);
    final sidebarSearch = find.byKey(const ValueKey('sidebar-search'));
    await tester.enterText(sidebarSearch, 'web');
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('sidebar-search-clear')), findsOneWidget);
    expect(find.text('web-prod'), findsOneWidget);
    expect(find.text('db-prod'), findsNothing);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(hosts.searchQuery.value, isEmpty);
    expect(find.byKey(const ValueKey('sidebar-search-clear')), findsNothing);
    expect(find.text('db-prod'), findsOneWidget);

    await tester.enterText(sidebarSearch, 'db');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('sidebar-search-clear')));
    await tester.pumpAndSettle();
    expect(hosts.searchQuery.value, isEmpty);
    expect(find.text('web-prod'), findsOneWidget);

    expect(find.byKey(const ValueKey('host-quick-edit-h1')), findsNothing);
    expect(find.byKey(const ValueKey('host-quick-sftp-h1')), findsNothing);
    final tags = find.byKey(const ValueKey('sidebar-host-tags-h1'));
    expect(tags, findsNothing);

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(tester.getCenter(find.text('web-prod')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('host-quick-edit-h1')), findsOneWidget);
    expect(find.byKey(const ValueKey('host-quick-sftp-h1')), findsOneWidget);
    // 地址只在悬浮提示中显示，服务行本身保持单行。
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('sidebar-host-row-h1')),
        matching: find.text('deploy@10.0.0.10'),
      ),
      findsNothing,
    );
    // 悬停出现快捷操作按钮时，行内标签胶囊保持可见并自适应缩容，不发生溢出。
    expect(tags, findsOneWidget);

    await mouse.moveTo(tester.getCenter(find.text('db-prod')));
    await tester.pumpAndSettle();
    expect(tags, findsNothing);
    expect(find.byKey(const ValueKey('sidebar-host-tags-h2')), findsNothing);

    final detector = tester.widget<FocusableActionDetector>(
      find
          .descendant(
            of: find.byKey(const ValueKey('sidebar-host-row-h1')),
            matching: find.byType(FocusableActionDetector),
          )
          .first,
    );
    detector.focusNode!.requestFocus();
    await tester.pumpAndSettle();
    expect(tags, findsOneWidget);
    expect(
      find.descendant(of: tags, matching: find.text('prod')),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: tags,
        matching: find.text('payments-api-blue-green-canary'),
      ),
      findsOneWidget,
    );
    detector.focusNode!.unfocus();
    await tester.pumpAndSettle();
    expect(tags, findsNothing);

    await mouse.moveTo(tester.getCenter(find.text('web-prod')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('host-quick-edit-h1')));
    await tester.pumpAndSettle();
    expect(find.byType(HostEditDialog), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
  });

  testWidgets('仪表盘点击最近连接后直接打开会话', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final settingsRepo = InMemorySettingsRepository()
      ..sidebarState = SidebarState(recentHostIds: const ['h1']);
    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(
          settingsRepository: settingsRepo,
          sshEngine: _FakeEngine(),
        ),
        platform: TargetPlatform.macOS,
      ),
    );
    await tester.pumpAndSettle();

    final hosts = Get.find<HostController>();
    await hosts.save(
      const Host(
        id: 'h1',
        name: 'recent-app',
        hostname: '10.0.0.20',
        username: 'ubuntu',
      ),
    );
    await hosts.savePassword('h1', 'secret');
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('welcome-recent-hosts')), findsOneWidget);
    final card = find.byKey(const ValueKey('welcome-host-h1'));
    expect(card, findsOneWidget);
    expect(
      find.descendant(of: card, matching: find.text('ubuntu@10.0.0.20')),
      findsOneWidget,
    );

    await tester.tap(card);
    await tester.pumpAndSettle();

    final sessions = Get.find<SessionController>();
    expect(sessions.sessions, hasLength(1));
    expect(sessions.sessions.single.host.id, 'h1');
    expect(sessions.sessions.single.kind, SessionKind.terminal);
  });

  testWidgets('切换标签时刷新后台会话快照，编辑入口跟随服务库而非旧连接', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      PagaShellApp(binding: InMemoryBinding(), platform: TargetPlatform.macOS),
    );
    await tester.pumpAndSettle();
    final sessions = Get.find<SessionController>();
    final hosts = Get.find<HostController>().hosts;
    const a = Host(id: 'a', name: 'first', hostname: 'a.test');
    const b = Host(id: 'b', name: 'second', hostname: 'b.test');
    const other = Host(id: 'other', name: 'other', hostname: 'other.test');
    Session tab(Host host) => Session(
      id: host.id,
      host: host,
      kind: SessionKind.fileTransfer,
      phase: SessionPhase.failed,
      error: 'failure-${host.id}',
    );
    hosts.assignAll([a, other]);
    sessions.sessions.assignAll([tab(a), tab(b)]);
    sessions.activateTab('a');
    await tester.pumpAndSettle();
    final edit = find.byKey(const ValueKey('failed-edit-host'));
    expect(edit.hitTestable(), findsOneWidget);
    expect(find.text('failure-a'), findsOneWidget);
    sessions.sessions[1] = sessions.sessions[1].copyWith(error: 'new failure');
    hosts[0] = b;
    await tester.pumpAndSettle();
    expect(edit, findsNothing);
    final unrelated = find.byKey(const ValueKey('sidebar-host-row-other'));
    final unchanged = tester.widget<AppListRow>(unrelated);
    final current = find.byKey(const ValueKey('sidebar-host-row-b'));
    expect(tester.widget<AppListRow>(current).selected, isFalse);
    sessions.activateTab('b');
    await tester.pumpAndSettle();
    expect(tester.widget<AppListRow>(current).selected, isTrue);
    expect(tester.widget<AppListRow>(unrelated), same(unchanged));
    expect(find.text('new failure'), findsOneWidget);
    expect(edit.hitTestable(), findsOneWidget);
    sessions.reorder(['b', 'a']);
    await tester.pumpAndSettle();
    expect(find.text('new failure'), findsOneWidget);
    sessions.activateTab('a');
    await tester.pumpAndSettle();
    expect(find.text('failure-a'), findsOneWidget);
    expect(edit, findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('侧边栏按类型展示悬停操作，SSH 服务通过右键菜单打开端口转发', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(sshEngine: _FakeEngine()),
        platform: TargetPlatform.macOS,
      ),
    );
    await tester.pumpAndSettle();

    final identity = await Get.find<IdentityController>().saveWithPassword(
      name: 'prod-key',
      username: 'root',
      password: 'secret',
    );
    await Get.find<HostController>().save(
      const Host(id: 'h1', name: 'web-1', hostname: 'web-1.example.test'),
    );
    await Get.find<GatewayController>().save(
      const Host(id: 'gw1', name: 'bastion', hostname: 'bastion.example.test'),
    );
    await tester.pumpAndSettle();

    expect(
      find.byKey(ValueKey('identity-quick-edit-${identity.id}')),
      findsNothing,
    );
    expect(find.byKey(ValueKey('identity-type-${identity.id}')), findsNothing);
    expect(find.byKey(const ValueKey('gateway-type-gw1')), findsNothing);
    expect(find.text('SSH'), findsNothing);
    expect(
      find.byKey(const ValueKey('gateway-quick-forward-gw1')),
      findsNothing,
    );
    expect(find.byKey(const ValueKey('gateway-quick-proxy-gw1')), findsNothing);
    expect(find.byKey(const ValueKey('host-quick-forward-h1')), findsNothing);
    expect(find.byKey(const ValueKey('host-quick-edit-gw1')), findsNothing);

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);

    await mouse.moveTo(tester.getCenter(find.text('prod-key')));
    await tester.pumpAndSettle();
    expect(
      find.byKey(ValueKey('identity-type-${identity.id}')),
      findsOneWidget,
    );
    expect(find.text('SSH'), findsOneWidget);
    final identityEdit = find.byKey(
      ValueKey('identity-quick-edit-${identity.id}'),
    );
    expect(identityEdit, findsOneWidget);
    await tester.tap(identityEdit);
    await tester.pumpAndSettle();
    expect(find.text('编辑凭证'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();

    await mouse.moveTo(tester.getCenter(find.text('bastion')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('gateway-type-gw1')), findsOneWidget);
    expect(find.text('SSH'), findsOneWidget);
    final gwForward = find.byKey(const ValueKey('gateway-quick-forward-gw1'));
    final gwProxy = find.byKey(const ValueKey('gateway-quick-proxy-gw1'));
    final gwEdit = find.byKey(const ValueKey('host-quick-edit-gw1'));
    expect(gwForward, findsNothing);
    expect(gwProxy, findsNothing);
    expect(gwEdit, findsOneWidget);
    final gatewayRow = find.byKey(const ValueKey('sidebar-host-row-gw1'));
    expect(tester.widget<AppListRow>(gatewayRow).subtitle, isNull);

    await tester.tap(gwEdit);
    await tester.pumpAndSettle();
    expect(find.byType(HostEditDialog), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();

    final serviceRow = find.byKey(const ValueKey('sidebar-host-row-h1'));
    await mouse.moveTo(tester.getCenter(serviceRow));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('host-quick-forward-h1')), findsNothing);
    expect(find.byKey(const ValueKey('host-quick-sftp-h1')), findsOneWidget);
    expect(find.byKey(const ValueKey('host-quick-edit-h1')), findsOneWidget);
    await tester.tap(serviceRow, buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(shadcn.MenuButton, '端口转发'));
    await tester.pumpAndSettle();

    final sessions = Get.find<SessionController>();
    expect(sessions.sessions.map((s) => s.kind).toList(), [
      SessionKind.portForward,
    ]);
    expect(tester.widget<AppListRow>(serviceRow).selected, isTrue);
    sessions.openSettings();
    await tester.pumpAndSettle();
    expect(tester.widget<AppListRow>(serviceRow).selected, isFalse);
    sessions.openGlobalPortForward();
    await tester.pumpAndSettle();
    expect(tester.widget<AppListRow>(serviceRow).selected, isTrue);
  });

  testWidgets('命令面板支持行内快捷操作、已打开标签切换与命令搜索，侧边栏显示在线状态点与会话数', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(sshEngine: _FakeEngine()),
        platform: TargetPlatform.macOS,
      ),
    );
    await tester.pumpAndSettle();

    final hosts = Get.find<HostController>();
    const host1 = Host(
      id: 'h1',
      name: 'alpha-srv',
      hostname: '10.0.0.1',
      username: 'root',
    );
    const host2 = Host(
      id: 'h2',
      name: 'beta-srv',
      hostname: '10.0.0.2',
      username: 'admin',
    );
    await hosts.save(host1);
    await hosts.savePassword('h1', 'pw1');
    await hosts.save(host2);
    await hosts.savePassword('h2', 'pw2');
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('host-status-dot-h1')), findsNothing);

    final sessions = Get.find<SessionController>();
    final s1 = await sessions.open(host1, SshCredentials.password('pw1'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('host-status-dot-h1')), findsOneWidget);
    expect(find.byKey(const ValueKey('host-session-count-h1')), findsNothing);

    await sessions.open(host1, SshCredentials.password('pw1'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('host-session-count-h1')), findsOneWidget);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.meta);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.meta);
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('command-palette-shortcuts')),
      findsOneWidget,
    );
    final transfer = find.byKey(const ValueKey('palette-sftp-h2'));
    expect(tester.widget<AppIconButton>(transfer).semanticLabel, '文件传输');
    final originalLocale = Get.locale;
    addTearDown(() => Get.locale = originalLocale);
    await Get.find<SettingsController>().setLanguageCode('en');
    await tester.pumpAndSettle();
    expect(
      tester.widget<AppIconButton>(transfer).semanticLabel,
      'File transfer',
    );
    expect(tester.widget<AppIconButton>(transfer).tooltip, 'File transfer');
    await hosts.save(host2.copyWith(hostname: 'updated.test'));
    await tester.pumpAndSettle();
    await tester.tap(transfer);
    await tester.pumpAndSettle();

    expect(
      sessions.sessions.any(
        (s) =>
            s.host.id == 'h2' &&
            s.host.hostname == 'updated.test' &&
            s.kind == SessionKind.fileTransfer,
      ),
      isTrue,
    );

    final firstTabId = sessions.tabForSession(s1)!.id;
    expect(sessions.activeTabId, isNot(firstTabId));

    await tester.sendKeyDownEvent(LogicalKeyboardKey.meta);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.meta);
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(ValueKey('palette-tab-$firstTabId')));
    await tester.pumpAndSettle();
    expect(sessions.activeTabId, firstTabId);
  });

  testWidgets('Agent 欢迎态展示结构化提示卡片，点击填入输入框，模型标识点击打开 AI 设置', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(sshEngine: _FakeEngine()),
        platform: TargetPlatform.macOS,
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('agent-toggle')));
    await tester.pumpAndSettle();

    final promptCard = find.text('排查 SSH 服务或端口异常');
    expect(promptCard, findsOneWidget);
    await tester.ensureVisible(promptCard);
    await tester.pumpAndSettle();
    await tester.tap(promptCard);
    await tester.pumpAndSettle();

    final input = tester.widget<AppTextFormField>(
      find.byKey(const ValueKey('agent-input')),
    );
    expect(input.controller.text, '排查 SSH 服务或端口异常');

    await tester.tap(find.byKey(const ValueKey('agent-model-select')));
    await tester.pumpAndSettle();
    expect(find.byType(SettingsPage), findsOneWidget);
    await closeSettingsTab(tester);
  });

  testWidgets('命令面板搜索随同 ID 服务编辑、删除和最近使用顺序变化刷新', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      PagaShellApp(binding: InMemoryBinding(), platform: TargetPlatform.macOS),
    );
    await tester.pumpAndSettle();
    final hosts = Get.find<HostController>().hosts;
    hosts.assignAll(const [
      Host(id: 'a', name: 'A', hostname: 'one.test', note: 'First'),
      Host(id: 'b', name: 'B', hostname: 'two.test'),
    ]);
    final recent = Get.find<SessionController>().recentHostIds;
    recent.assignAll(['b', 'a']);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pumpAndSettle();
    final a = find.byKey(const ValueKey('palette-host-a'));
    final b = find.byKey(const ValueKey('palette-host-b'));
    expect(tester.getTopLeft(b).dy, lessThan(tester.getTopLeft(a).dy));
    recent.assignAll(['a', 'b']);
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(a).dy, lessThan(tester.getTopLeft(b).dy));
    final input = find.byKey(const ValueKey('command-palette-input'));
    await tester.enterText(input, 'first ONE.TEST 22');
    await tester.pumpAndSettle();
    expect(a, findsOneWidget);
    hosts[0] = hosts.first.copyWith(
      hostname: 'new.test',
      note: 'Updated',
      port: 8022,
    );
    await tester.pumpAndSettle();
    expect(a, findsNothing);
    await tester.enterText(input, 'updated new.test 8022');
    await tester.pumpAndSettle();
    expect(a, findsOneWidget);
    hosts.removeAt(0);
    await tester.pumpAndSettle();
    expect(a, findsNothing);
  });

  testWidgets('命令面板连续筛选、退格和换词后保留最近与已连接顺序，回车使用最新输入', (tester) async {
    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(sshEngine: _FakeEngine()),
        platform: TargetPlatform.macOS,
      ),
    );
    await tester.pumpAndSettle();
    final hosts = Get.find<HostController>();
    final sessions = Get.find<SessionController>();
    const a = Host(
      id: 'a',
      name: 'Alpha',
      hostname: 'one.test',
      tags: ['Prod'],
    );
    const b = Host(id: 'b', name: 'Beta', hostname: 'Two.TEST', tags: ['Prod']);
    const c = Host(
      id: 'c',
      name: 'Charlie',
      hostname: 'three.test',
      tags: ['Prod'],
    );
    await hosts.save(a);
    await hosts.save(b);
    await hosts.save(c);
    await hosts.savePassword(a.id, 'fixture');
    await sessions.open(c, SshCredentials.password('fixture'), temporary: true);
    sessions.recentHostIds.assignAll(['missing', 'b']);
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pumpAndSettle();
    final input = find.byKey(const ValueKey('command-palette-input'));
    Finder row(String id) => find.byKey(ValueKey('palette-host-$id'));
    Future<void> search(String query, String order) async {
      await tester.enterText(input, query);
      await tester.pumpAndSettle();
      for (final id in ['a', 'b', 'c']) {
        expect(row(id), order.contains(id) ? findsOneWidget : findsNothing);
      }
      if (order.isEmpty) return;
      expect(tester.widget<AppListRow>(row(order[0])).selected, isTrue);
      for (var i = 1; i < order.length; i++) {
        expect(
          tester.getTopLeft(row(order[i])).dy,
          greaterThan(tester.getTopLeft(row(order[i - 1])).dy),
        );
      }
    }

    await search('pr', 'bca');
    await search('Prod  T', 'bca');
    await search('prod tw', 'b');
    await search('  PROD   TWO  ', 'b');
    await search('two prod prod', 'b');
    await search('prod twox', '');
    await search('prod twox y', '');
    await search('prod t', 'bca');
    sessions.recentHostIds.assignAll(['c', 'b']);
    await search('prod t ssh', 'cba');
    await search('PROD TH', 'c');
    await search('', 'cba');
    await search('prod one', 'a');
    await hosts.save(a.copyWith(serviceType: ServiceType.rdp, port: 3389));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('palette-sftp-a')), findsNothing);
    await search('prod one rdp', 'a');
    await hosts.save(a.copyWith(hostname: 'changed.test'));
    await tester.pumpAndSettle();
    expect(row('a'), findsNothing);
    await search('prod changed', 'a');
    expect(find.byKey(const ValueKey('palette-sftp-a')), findsOneWidget);
    await search('prod tw', 'b');
    // 输入法可在列表下一帧构建前提交文本并释放回车。
    await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
    tester.testTextInput.enterText('prod changed');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(input, findsNothing);
    expect(sessions.activeSession?.host.hostname, 'changed.test');
  });

  testWidgets('命令面板在组词及无结果时保持打开，小键盘回车可聚焦匹配的副窗格', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(sshEngine: _FakeEngine()),
        platform: TargetPlatform.macOS,
      ),
    );
    await tester.pumpAndSettle();
    final sessions = Get.find<SessionController>();
    const credentials = SshCredentials.password('fixture');
    final primary = await sessions.open(
      const Host(id: 'root', name: 'Primary', hostname: 'primary.test'),
      credentials,
    );
    final secondary = await sessions.splitToHost(
      primary,
      const Host(id: 'side', name: 'Secondary', hostname: 'secondary.test'),
      credentials,
      edge: SessionSplitEdge.right,
      temporary: true,
    );
    expect(secondary, isNotNull);
    sessions.activate(primary);
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pumpAndSettle();

    final input = find.byKey(const ValueKey('command-palette-input'));
    await tester.enterText(input, 'no results fixture');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(input, findsOneWidget);
    expect(find.text('没有匹配的服务'), findsOneWidget);

    await tester.enterText(input, 'ssh');
    await tester.pumpAndSettle();
    expect(find.text('Primary · 窗格 1/2'), findsOneWidget);
    expect(find.text('Secondary · 窗格 2/2'), findsOneWidget);

    const query = 'secondary ssh';
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: query,
        selection: TextSelection.collapsed(offset: query.length),
        composing: TextRange(start: 0, end: query.length),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('回车聚焦窗格'), findsOneWidget);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(input, findsOneWidget);
    expect(sessions.activeSessionId.value, primary);

    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: query,
        selection: TextSelection.collapsed(offset: query.length),
      ),
    );
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.numpadEnter);
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.numpadEnter);
    await tester.pump();
    expect(input, findsOneWidget);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.numpadEnter);
    await tester.pumpAndSettle();
    expect(input, findsNothing);
    expect(sessions.activeSessionId.value, secondary);
    expect(sessions.activeTabId, sessions.tabForSession(primary)!.id);
  });

  testWidgets('在窄窗中从命令面板恢复被 Agent 临时遮起的侧栏', (tester) async {
    tester.view.physicalSize = const Size(860, 540);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      PagaShellApp(binding: InMemoryBinding(), platform: TargetPlatform.macOS),
    );
    await tester.pumpAndSettle();
    final sidebar = find.byKey(const ValueKey('sidebar-viewport'));
    await tester.tap(find.byKey(const ValueKey('agent-toggle')));
    await tester.pumpAndSettle();
    expect(tester.getSize(sidebar).width, 0);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('command-palette-input')),
      '切换侧边栏',
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(tester.getSize(sidebar).width, greaterThan(0));
    expect(
      find.byKey(const ValueKey('agent-panel')).hitTestable(),
      findsNothing,
    );
  });

  testWidgets('侧栏宽度可保存，目录内新建服务保留归属，页签可中键关闭', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final settingsRepo = InMemorySettingsRepository();
    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(
          settingsRepository: settingsRepo,
          sshEngine: _FakeEngine(),
        ),
        platform: TargetPlatform.macOS,
      ),
    );
    await tester.pumpAndSettle();

    final viewport = find.byKey(const ValueKey('sidebar-viewport'));
    final sidebarToggle = find.byKey(const ValueKey('sidebar-toggle'));
    expect(tester.getSize(viewport).width, AppTheme.sidebarWidth);
    expect(tester.getRect(sidebarToggle).left, AppTheme.macWindowControlsWidth);

    await tester.dragFrom(
      tester.getRect(viewport).centerRight,
      const Offset(48, 0),
    );
    await tester.pumpAndSettle();
    final settings = Get.find<SettingsController>();
    await settings.sidebarSaved;
    final newWidth = tester.getSize(viewport).width;
    expect(newWidth, greaterThan(AppTheme.sidebarWidth));
    expect(settingsRepo.sidebarState.width, newWidth);
    expect(tester.getRect(sidebarToggle).left, AppTheme.macWindowControlsWidth);

    final folder = await Get.find<FolderController>().create(name: '核心集群');
    await tester.pumpAndSettle();

    await tester.tap(find.text('核心集群'), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('在此新建服务'));
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(AppTextFormField, '名称'),
      'clustered-node',
    );
    await tester.enterText(
      find.widgetWithText(AppTextFormField, '服务地址'),
      '10.0.0.99',
    );
    await tester.tap(find.byKey(const ValueKey('host-advanced-toggle')));
    await tester.pumpAndSettle();

    expect(find.text('所属目录'), findsNothing);
    final gateway = find.byKey(const ValueKey('gateway-select-null'));
    final color = find.byKey(const ValueKey('host-color'));
    expect(
      tester.getTopLeft(gateway).dy,
      greaterThan(tester.getBottomLeft(color).dy),
    );
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    final savedHost = Get.find<HostController>().hosts.single;
    expect(savedHost.name, 'clustered-node');
    expect(savedHost.folderId, folder.id);

    final sessions = Get.find<SessionController>();
    final s1 = await sessions.open(
      savedHost,
      SshCredentials.password('secret'),
    );
    final s2 = await sessions.open(
      const Host(id: 'h2', name: 'second-node', hostname: '10.0.0.100'),
      SshCredentials.password('secret'),
    );
    await tester.pumpAndSettle();

    final tab1Close = find.byKey(ValueKey('session-tab-close-$s1'));
    final tab2Close = find.byKey(ValueKey('session-tab-close-$s2'));
    expect(
      tester
          .widget<Opacity>(
            find.ancestor(of: tab1Close, matching: find.byType(Opacity)).first,
          )
          .opacity,
      0.0,
    );
    expect(
      tester
          .widget<Opacity>(
            find.ancestor(of: tab2Close, matching: find.byType(Opacity)).first,
          )
          .opacity,
      1.0,
    );

    final tabLabel = find.descendant(
      of: find.byType(shadcn.TabPane<String>),
      matching: find.text('clustered-node'),
    );
    final mouse = await tester.startGesture(
      tester.getCenter(tabLabel),
      kind: PointerDeviceKind.mouse,
      buttons: kMiddleMouseButton,
    );
    await mouse.moveBy(const Offset(0, 45));
    await mouse.up();
    await tester.pumpAndSettle();
    expect(sessions.tabs.map((t) => t.id), [s1, s2]);

    await tester.tap(tabLabel, buttons: kMiddleMouseButton);
    await tester.pumpAndSettle();
    expect(sessions.tabs.map((t) => t.id), [s2]);
  });

  testWidgets('仪表盘最近连接显示协议、标签与工作区统计，支持悬停文件传输和右键菜单', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final settingsRepo = InMemorySettingsRepository()
      ..sidebarState = SidebarState(recentHostIds: const ['ssh-1', 'rdp-1']);
    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(
          settingsRepository: settingsRepo,
          sshEngine: _FakeEngine(),
        ),
        platform: TargetPlatform.macOS,
      ),
    );
    await tester.pumpAndSettle();

    final hosts = Get.find<HostController>();
    await hosts.save(
      const Host(
        id: 'ssh-1',
        name: 'prod-ssh',
        hostname: '10.0.0.21',
        username: 'ops',
        tags: ['prod', 'core', 'eu'],
        colorValue: 0xFFEA580C,
      ),
    );
    await hosts.savePassword('ssh-1', 'secret');
    await hosts.save(
      const Host(
        id: 'rdp-1',
        name: 'win-bastion',
        hostname: '10.0.0.22',
        port: 3389,
        username: 'administrator',
        serviceType: ServiceType.rdp,
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('2 台服务'), findsOneWidget);

    final sshCard = find.byKey(const ValueKey('welcome-host-ssh-1'));
    final rdpCard = find.byKey(const ValueKey('welcome-host-rdp-1'));
    expect(
      find.descendant(of: sshCard, matching: find.text('SSH')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: sshCard, matching: find.text('prod')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: sshCard, matching: find.text('core')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: sshCard, matching: find.text('+1')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: rdpCard, matching: find.text('RDP')),
      findsOneWidget,
    );
    final addressWidget = tester.widget<Text>(
      find.descendant(of: sshCard, matching: find.text('ops@10.0.0.21')),
    );
    expect(
      addressWidget.style?.fontFamily,
      'packages/shadcn_flutter/GeistMono',
    );

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);

    await mouse.moveTo(tester.getCenter(sshCard));
    await tester.pumpAndSettle();
    final sshSftp = find.byKey(const ValueKey('welcome-host-sftp-ssh-1'));
    expect(sshSftp, findsOneWidget);
    final menu = find.byKey(const ValueKey('welcome-host-menu-ssh-1'));
    expect(
      tester.getTopLeft(menu).dx - tester.getTopRight(sshSftp).dx,
      greaterThanOrEqualTo(8),
    );

    await mouse.moveTo(tester.getCenter(rdpCard));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('welcome-host-sftp-rdp-1')), findsNothing);

    await tester.tap(sshCard, buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    expect(find.widgetWithText(shadcn.MenuButton, '连接'), findsOneWidget);
    expect(find.widgetWithText(shadcn.MenuButton, '新建会话'), findsOneWidget);
    expect(find.widgetWithText(shadcn.MenuButton, '文件传输'), findsOneWidget);
    expect(find.widgetWithText(shadcn.MenuButton, '编辑'), findsOneWidget);
    await tester.tap(find.widgetWithText(shadcn.MenuButton, '编辑'));
    await tester.pumpAndSettle();
    expect(find.byType(HostEditDialog), findsOneWidget);
    expect(find.text('prod-ssh'), findsWidgets);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();

    await mouse.moveTo(tester.getCenter(sshCard));
    await tester.pumpAndSettle();
    await tester.tap(sshSftp);
    await tester.pumpAndSettle();

    final sessions = Get.find<SessionController>();
    expect(sessions.sessions, hasLength(1));
    expect(sessions.sessions.single.host.id, 'ssh-1');
    expect(sessions.sessions.single.kind, SessionKind.fileTransfer);
  });

  testWidgets('仪表盘 RDP 和 VNC 更多菜单保留连接和编辑，隐藏新建会话', (tester) async {
    await tester.pumpWidget(
      PagaShellApp(binding: InMemoryBinding(), platform: TargetPlatform.macOS),
    );
    await tester.pumpAndSettle();
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    for (final type in [ServiceType.rdp, ServiceType.vnc]) {
      await Get.find<HostController>().save(
        Host(
          id: type.name,
          name: type.label,
          hostname: '${type.name}.example.test',
          port: type.defaultPort,
          serviceType: type,
        ),
      );
      Get.find<SessionController>().recentHostIds.assignAll([type.name]);
      await tester.pumpAndSettle();
      final row = find.byKey(ValueKey('welcome-host-${type.name}'));
      await mouse.moveTo(tester.getCenter(row));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(ValueKey('welcome-host-menu-${type.name}')));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.widgetWithText(shadcn.MenuButton, '连接'), findsOneWidget);
      expect(find.widgetWithText(shadcn.MenuButton, '编辑'), findsOneWidget);
      expect(find.widgetWithText(shadcn.MenuButton, '新建会话'), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await mouse.moveTo(Offset.zero);
      await tester.pumpAndSettle();
      expect(find.widgetWithText(shadcn.MenuButton, '连接'), findsNothing);
    }
  });

  testWidgets('仪表盘只展示最近连接，协议筛选和原位搜索互不干扰', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final settings = InMemorySettingsRepository(
      sidebarState: SidebarState(
        recentHostIds: const ['old', 'deleted', 'new'],
      ),
    );
    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(settingsRepository: settings),
        platform: TargetPlatform.macOS,
      ),
    );
    await tester.pumpAndSettle();
    final hosts = Get.find<HostController>();
    hosts.hosts.assignAll([
      const Host(id: 'old', name: 'Bastion', hostname: 'b.example.test'),
      const Host(
        id: 'new',
        name: 'Desktop',
        hostname: 'd.example.test',
        serviceType: ServiceType.rdp,
        port: 3389,
      ),
      const Host(
        id: 'other',
        name: 'Agent',
        hostname: 'a.example.test',
        serviceType: ServiceType.vnc,
        port: 5900,
        username: '',
      ),
      for (var i = 0; i < 80; i++)
        Host(
          id: 'h$i',
          name: 'Node ${i.toString().padLeft(2, '0')}',
          hostname: 'node$i.example.test',
        ),
    ]);
    Get.find<SessionController>().recentHostIds.assignAll(['new', 'old']);
    hosts.searchQuery.value = 'example';
    await tester.pumpAndSettle();

    Finder row(String id) => find.byKey(ValueKey('welcome-host-$id'));
    final heading = find.byKey(const ValueKey('welcome-recent-heading'));
    expect(find.text('全部服务'), findsNothing);
    final rdp = find.byKey(const ValueKey('welcome-filter-rdp'));
    expect(
      find.descendant(of: heading, matching: find.text('2')),
      findsOneWidget,
    );
    expect(row('deleted'), findsNothing);
    expect(row('other'), findsNothing);
    expect(
      tester.getTopLeft(row('new')).dy,
      lessThan(tester.getTopLeft(row('old')).dy),
    );
    final before = tester.getCenter(rdp);
    await tester.tap(rdp);
    await tester.pumpAndSettle();
    expect(row('new'), findsOneWidget);
    expect(row('old'), findsNothing);
    expect(tester.getCenter(rdp), before);

    final input = find.byKey(const ValueKey('welcome-search-input'));
    final popover = find.byKey(const ValueKey('welcome-search-popover'));
    Finder result(String id) => find.byKey(ValueKey('welcome-search-host-$id'));
    await tester.tap(input);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('command-palette-input')), findsNothing);
    expect(find.text('切换侧边栏'), findsNothing);
    expect(popover, findsOneWidget);
    final bar = tester.getRect(
      find.byKey(const ValueKey('welcome-command-bar')),
    );
    expect(tester.getRect(popover).width, closeTo(bar.width, 1));
    expect(
      tester.getRect(popover).top,
      closeTo(bar.bottom + AppTheme.dashboardSuggestionGap, 1),
    );
    expect(
      tester.getTopLeft(result('new')).dy,
      lessThan(tester.getTopLeft(result('old')).dy),
    );
    await tester.enterText(input, 'Node SSH');
    await tester.pumpAndSettle();
    expect(result('old'), findsNothing);
    expect(result('h0').hitTestable(), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pumpAndSettle();
    expect(result('h79').hitTestable(), findsOneWidget);
    expect(tester.widget<AppListRow>(result('h79')).selected, isTrue);
    await tester.enterText(input, 'Agent 5900');
    await tester.pumpAndSettle();
    expect(result('other').hitTestable(), findsOneWidget);
    await tester.enterText(input, '不存在的服务');
    await tester.pumpAndSettle();
    expect(find.text('没有匹配的服务'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('welcome-search-clear')));
    await tester.pumpAndSettle();
    expect(result('new').hitTestable(), findsOneWidget);
    await tester.tap(find.text('仪表盘'));
    await tester.pumpAndSettle();
    expect(popover, findsNothing);
    expect(row('old'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('welcome-filter-all')));
    await tester.pumpAndSettle();
    expect(row('new').hitTestable(), findsOneWidget);
    expect(row('old').hitTestable(), findsOneWidget);
    expect(row('other'), findsNothing);
    expect(hosts.searchQuery.value, 'example');
    expect(tester.takeException(), isNull);
  });

  testWidgets('仪表盘无历史时隐藏列表，有历史时可在窄窗筛选并通过更多操作编辑', (tester) async {
    tester.view.physicalSize = const Size(800, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      PagaShellApp(binding: InMemoryBinding(), platform: TargetPlatform.macOS),
    );
    await tester.pumpAndSettle();
    final hosts = Get.find<HostController>();
    await hosts.save(
      const Host(id: 'a', name: 'alpha', hostname: 'a.example.test'),
    );
    await hosts.save(
      const Host(
        id: 'b',
        name: 'beta',
        hostname: 'b.example.test',
        username: '',
        port: 23,
        serviceType: ServiceType.telnet,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('welcome-recent-hosts')), findsNothing);
    expect(find.text('全部服务'), findsNothing);
    Get.find<SessionController>().recentHostIds.assignAll(['a', 'b']);
    await tester.pumpAndSettle();
    final filter = find.byKey(const ValueKey('welcome-filter-menu'));
    final a = find.byKey(const ValueKey('welcome-host-a'));
    final b = find.byKey(const ValueKey('welcome-host-b'));
    expect(a, findsOneWidget);
    await tester.tap(filter);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.widgetWithText(shadcn.MenuButton, 'Telnet'));
    await tester.pumpAndSettle();
    expect(a, findsNothing);
    expect(b, findsOneWidget);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(tester.getCenter(b));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('welcome-host-sftp-b')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('welcome-host-menu-b')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.widgetWithText(shadcn.MenuButton, '新建会话'), findsOneWidget);
    final edit = find.widgetWithText(shadcn.MenuButton, '编辑');
    await mouse.moveTo(tester.getCenter(edit));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(edit);
    await tester.pumpAndSettle();
    expect(find.byType(HostEditDialog), findsOneWidget);
    // 菜单原位置下方是端口转发。避免关闭弹窗后持续跟踪悬停提示层。
    await mouse.moveTo(Offset.zero);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.byType(HostEditDialog), findsNothing);
    expect(Get.find<SessionController>().sessions, isEmpty);
    await hosts.remove('b');
    await tester.pumpAndSettle();
    expect(a, findsOneWidget);
    expect(filter, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('仪表盘用方向键选择相邻服务，回车只连接该行', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final settings = InMemorySettingsRepository(
      sidebarState: SidebarState(recentHostIds: const ['first', 'second']),
    );
    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(
          settingsRepository: settings,
          sshEngine: _FakeEngine(),
        ),
        platform: TargetPlatform.macOS,
      ),
    );
    await tester.pumpAndSettle();
    final hosts = Get.find<HostController>();
    for (final id in ['first', 'second']) {
      await hosts.save(Host(id: id, name: id, hostname: '$id.example.test'));
      await hosts.savePassword(id, 'secret');
    }
    await tester.pumpAndSettle();
    FocusNode focusOf(String id) => tester
        .widget<FocusableActionDetector>(
          find
              .descendant(
                of: find.byKey(ValueKey('welcome-host-$id')),
                matching: find.byType(FocusableActionDetector),
              )
              .first,
        )
        .focusNode!;
    focusOf('first').requestFocus();
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('welcome-host-sftp-first')),
      findsOneWidget,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    expect(focusOf('second').hasPrimaryFocus, isTrue);
    expect(
      find.byKey(const ValueKey('welcome-host-sftp-second')),
      findsOneWidget,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    final sessions = Get.find<SessionController>().sessions;
    expect(sessions.single.host.id, 'second');
    expect(sessions.single.kind, SessionKind.terminal);
  });

  testWidgets('仪表盘搜索跟随窗口缩放，命令面板快捷键保持独立', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      PagaShellApp(binding: InMemoryBinding(), platform: TargetPlatform.macOS),
    );
    await tester.pumpAndSettle();
    final input = find.byKey(const ValueKey('welcome-search-input'));
    final bar = find.byKey(const ValueKey('welcome-command-bar'));
    final popover = find.byKey(const ValueKey('welcome-search-popover'));
    await tester.enterText(input, 'test');
    await tester.pumpAndSettle();
    final hosts = Get.find<HostController>();
    await hosts.save(
      const Host(id: 'item', name: 'Test', hostname: 'server.test'),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('welcome-search-host-item')),
      findsOneWidget,
    );
    tester.view.physicalSize = const Size(800, 600);
    await tester.pumpAndSettle();
    expect(
      tester.getSize(popover).width,
      closeTo(tester.getSize(bar).width, 1),
    );
    expect(
      tester.getTopLeft(popover).dy,
      closeTo(
        tester.getBottomLeft(bar).dy + AppTheme.dashboardSuggestionGap,
        1,
      ),
    );
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('command-palette-input')), findsOneWidget);
    expect(popover, findsNothing);
    expect(tester.takeException(), isNull);
  });

  for (final method in ['键盘', '点选', '快速连接按钮', '文件传输']) {
    testWidgets('仪表盘用$method连接搜索结果，不打开命令面板', (tester) async {
      await tester.pumpWidget(
        PagaShellApp(
          binding: InMemoryBinding(sshEngine: _FakeEngine()),
          platform: TargetPlatform.macOS,
        ),
      );
      await tester.pumpAndSettle();
      final hosts = Get.find<HostController>();
      final sessions = Get.find<SessionController>();
      for (final id in ['one', 'two']) {
        await hosts.save(Host(id: id, name: 'Lab $id', hostname: '$id.test'));
        await hosts.savePassword(id, 'fixture');
      }
      final input = find.byKey(const ValueKey('welcome-search-input'));
      await tester.enterText(input, 'Lab');
      await tester.pumpAndSettle();
      final popover = find.byKey(const ValueKey('welcome-search-popover'));
      expect(popover, findsOneWidget);
      expect(find.byKey(const ValueKey('command-palette-input')), findsNothing);
      if (method == '点选') {
        await tester.tap(find.byKey(const ValueKey('welcome-search-host-two')));
      } else {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pumpAndSettle();
        if (method == '文件传输') {
          await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
        } else if (method == '键盘') {
          await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
          await tester.sendKeyRepeatEvent(LogicalKeyboardKey.enter);
          await tester.pump();
          expect(sessions.sessions, isEmpty);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
        } else {
          await tester.tap(
            find.byKey(const ValueKey('welcome-search-connect')),
          );
        }
      }
      await tester.pumpAndSettle();
      expect(popover, findsNothing);
      expect(sessions.sessions.single.host.id, 'two');
      expect(
        sessions.sessions.single.kind,
        method == '文件传输' ? SessionKind.fileTransfer : SessionKind.terminal,
      );
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('仪表盘支持临时 SSH，输入法组词不触发连接，地址不会保存到历史', (tester) async {
    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(sshEngine: _FakeEngine()),
        platform: TargetPlatform.macOS,
      ),
    );
    await tester.pumpAndSettle();
    final input = find.byKey(const ValueKey('welcome-search-input'));
    final popover = find.byKey(const ValueKey('welcome-search-popover'));
    await tester.tap(input);
    await tester.pumpAndSettle();
    const address = 'deploy@server.test:2222';
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: address,
        selection: TextSelection.collapsed(offset: address.length),
        composing: TextRange(start: 0, end: address.length),
      ),
    );
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(popover, findsOneWidget);
    expect(find.text('临时连接 $address'), findsOneWidget);
    await tester.enterText(input, address);
    await tester.sendKeyEvent(LogicalKeyboardKey.numpadEnter);
    await tester.pumpAndSettle();
    expect(popover, findsNothing);
    await tester.enterText(find.byType(AppTextFormField).last, 'fixture');
    await tester.tap(find.widgetWithText(shadcn.PrimaryButton, '连接'));
    await tester.pumpAndSettle();
    final sessions = Get.find<SessionController>();
    expect(sessions.sessions.single.host.address, address);
    expect(sessions.recentHostIds, isEmpty);
    expect(Get.find<HostController>().hosts, isEmpty);
    expect(Get.find<SettingsController>().sidebarRecentHostIds, isEmpty);
  });

  testWidgets('仪表盘搜索框按 Tab 进入命令面板键帽和快速连接按钮，点击键帽关闭联想', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    await tester.pumpWidget(
      PagaShellApp(binding: InMemoryBinding(), platform: TargetPlatform.macOS),
    );
    await tester.pumpAndSettle();

    final palette = find.byKey(
      const ValueKey('welcome-action-command-palette'),
    );
    final shortcut = find.text('⌘K');
    expect(find.descendant(of: palette, matching: shortcut), findsOneWidget);
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('welcome-command-bar')),
        matching: palette,
      ),
      findsOneWidget,
    );

    FocusNode actionFocus(String key) => tester
        .widget<FocusableActionDetector>(
          find
              .descendant(
                of: find.byKey(ValueKey(key)),
                matching: find.byType(FocusableActionDetector),
              )
              .first,
        )
        .focusNode!;
    final input = find.byKey(const ValueKey('welcome-search-input'));
    await tester.tap(input);
    await tester.pumpAndSettle();
    expect(find.text('还没有服务，回车直接新建'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('welcome-search-popover')), findsNothing);
    expect(
      actionFocus('welcome-action-command-palette').hasPrimaryFocus,
      isTrue,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    expect(actionFocus('welcome-search-connect').hasPrimaryFocus, isTrue);

    await tester.tap(find.byKey(const ValueKey('welcome-search-connect')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('command-palette-input')), findsNothing);
    expect(
      find.byKey(const ValueKey('welcome-search-popover')),
      findsOneWidget,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('welcome-search-popover')), findsNothing);

    await tester.tap(input);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('welcome-search-popover')),
      findsOneWidget,
    );
    await tester.tap(shortcut);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('command-palette-input')), findsOneWidget);
    expect(find.byKey(const ValueKey('welcome-search-popover')), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('command-palette-input')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('welcome-action-new-service')));
    await tester.pumpAndSettle();
    expect(find.byType(HostEditDialog), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('welcome-action-settings')), findsNothing);
  });
}
