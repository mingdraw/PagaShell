import 'dart:async';
import 'dart:ui';

import 'package:drift/native.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/session/session_layout.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/domain/terminal/quick_command.dart';
import 'package:pagashell/infrastructure/db/app_database.dart';
import 'package:pagashell/infrastructure/db/drift_settings_repository.dart';
import 'package:pagashell/presentation/localization/app_translations.dart';
import 'package:pagashell/presentation/settings/settings_page.dart';
import 'package:pagashell/presentation/terminal/app_terminal_view.dart';
import 'package:pagashell/presentation/terminal/quick_commands_panel.dart';
import 'package:pagashell/presentation/theme/app_theme.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'support/fake_sftp_session.dart';
import 'support/fixture_terminal.dart';
import 'support/in_memory_binding.dart';
import 'support/in_memory_settings_repository.dart';
import 'support/settings_page_driver.dart';
import 'support/shadcn_test_app.dart';

class _DelayedQuickCommandsRepository extends InMemorySettingsRepository {
  final saving = Completer<void>();
  final release = Completer<void>();
  int writes = 0;

  @override
  Future<void> saveCustomQuickCommandGroups(
    List<QuickCommandCategory> groups,
  ) async {
    if (++writes == 1) {
      saving.complete();
      await release.future;
      throw StateError('write failed');
    }
    await super.saveCustomQuickCommandGroups(groups);
  }
}

class _RecordingSession extends FakeSftpSession {
  final writes = <String>[];

  @override
  void write(String data) => writes.add(data);
}

class _RecordingSshEngine implements SshEngine {
  final sessions = <_RecordingSession>[];

  @override
  Future<SshEngineSession> connect(
    Host host,
    SshCredentials credentials, {
    SshGateway? gateway,
    Future<bool> Function(SshHostKey key)? verifyHostKey,
    Future<void>? cancelled,
  }) async {
    final session = _RecordingSession();
    sessions.add(session);
    return session;
  }
}

const _host = Host(
  id: 'ops-1',
  name: '生产主机',
  hostname: 'ops.example.test',
  username: 'root',
);
const _credentials = SshCredentials.password('secret');

void main() {
  tearDown(() {
    Get.reset();
    Get.locale = null;
    Get.fallbackLocale = null;
    Get.clearTranslations();
  });

  test('内置常用指令库数据完整且中英文翻译齐全', () {
    Get.addTranslations(AppTranslations().keys);
    Get.locale = AppTranslations.englishLocale;

    final seenIds = <String>{};
    const properNouns = {'Docker', 'Kubernetes', 'Git'};
    expect(QuickCommandCatalog.categories.length, greaterThanOrEqualTo(10));
    var totalCommands = 0;
    for (final category in QuickCommandCatalog.categories) {
      expect(category.commands, isNotEmpty);
      if (!properNouns.contains(category.title)) {
        expect(category.title.tr, isNot(category.title));
      }
      for (final command in category.commands) {
        totalCommands++;
        expect(seenIds.add(command.id), isTrue);
        expect(command.displayCommand, isNotEmpty);
        expect(command.command.contains('\r'), isFalse);
        expect(command.command.contains('\n'), isFalse);
        expect(command.summary.tr, isNot(command.summary));
      }
    }
    expect(totalCommands, greaterThanOrEqualTo(140));

    final chineseSearch = QuickCommandCatalog.search(
      '磁盘',
      translate: (key) => key.tr,
    );
    expect(chineseSearch.any((match) => match.command.id == 'sys-df'), isTrue);
    final englishSearch = QuickCommandCatalog.search(
      'certificate',
      translate: (key) => key.tr,
    );
    expect(
      englishSearch.any((match) => match.command.id == 'web-ssl-dates'),
      isTrue,
    );
  });

  test('常用指令保存串行执行，失败不替换分组，成功只通知一次且跳过无变化的编辑', () async {
    final repo = _DelayedQuickCommandsRepository();
    final settings = SettingsController(repository: repo);
    addTearDown(settings.onClose);
    await settings.ready;
    final notifications = <List<String>>[];
    final worker = ever(settings.customQuickCommandGroups, (groups) {
      notifications.add([for (final group in groups) group.title]);
    });
    addTearDown(worker.dispose);
    final failed = expectLater(
      settings.addQuickCommandGroup('失败项'),
      throwsA(isA<QuickCommandsException>()),
    );
    await repo.saving.future;
    final queued = settings.addQuickCommandGroup('保留项');
    expect(repo.writes, 1);
    expect(notifications, isEmpty);
    repo.release.complete();
    await failed;
    final first = await queued;
    final second = await settings.addQuickCommandGroup('目标组');
    final command = await settings.addQuickCommand(
      first.id,
      command: 'echo ok ',
    );
    await settings.updateQuickCommand(
      first.id,
      command.id,
      command: ' echo ok ',
      summary: '  ',
    );
    await settings.moveQuickCommand(
      first.id,
      command.id,
      first.id,
      targetCommandId: 'missing',
    );
    await settings.reorderQuickCommandGroup(first.id, second.id, after: false);
    expect(repo.writes, 4);
    await settings.moveQuickCommand(
      first.id,
      command.id,
      second.id,
      targetCommandId: 'missing',
    );
    await settings.reorderQuickCommandGroup(first.id, second.id, after: true);
    await Future<void>.delayed(Duration.zero);
    expect(repo.writes, 6);
    expect(notifications, hasLength(5));
    expect(notifications.first, ['保留项']);
    expect(notifications.last, ['目标组', '保留项']);
    expect(notifications.every((items) => items.isNotEmpty), isTrue);
    expect(
      repo.customQuickCommandGroups.first.commands.single.command,
      'echo ok ',
    );
    expect(repo.customQuickCommandGroups.last.commands, isEmpty);
  });

  testWidgets('终端只创建附近的常用指令和分类，搜索及清空后仍能选中屏外项并保留末尾空格', (tester) async {
    final groups = [
      for (var g = 0; g < 80; g++)
        QuickCommandCategory(
          id: 'g$g',
          title: 'Group $g',
          commands: [
            for (var i = 0; i < (g == 0 ? 512 : 1); i++)
              QuickCommand(
                id: 'g$g-$i',
                command: 'echo $g-$i ',
                summary: '第 $g 组第 $i 条',
                isBuiltIn: false,
              ),
          ],
        ),
    ];
    final settings = Get.put(
      SettingsController(
        repository: InMemorySettingsRepository(
          customQuickCommandGroups: groups,
        ),
      ),
    );
    await settings.ready;
    QuickCommand? selected;
    await tester.pumpWidget(
      ShadcnTestApp(
        home: shadcn.Scaffold(
          child: SizedBox(
            height: 232,
            width: 700,
            child: QuickCommandsPanel(
              onClose: () {},
              onSelectCommand: (command) => selected = command,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final first = find.byKey(const ValueKey('quick-command-g0-0'));
    final last = find.byKey(const ValueKey('quick-command-g0-511'));
    final group = find.byKey(const ValueKey('quick-commands-tab-g79'));
    final field = find.byKey(const ValueKey('quick-commands-search'));
    expect(first.hitTestable(), findsOneWidget);
    expect(last, findsNothing);
    expect(group, findsNothing);
    await tester.enterText(field, '  GROUP 0 ');
    await tester.pumpAndSettle();
    expect(first.hitTestable(), findsOneWidget);
    expect(last, findsNothing);
    final scroll = Scrollable.of(tester.element(first)).position;
    scroll.jumpTo(scroll.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(last.hitTestable(), findsOneWidget);
    await tester.tap(last);
    await tester.pumpAndSettle();
    expect(selected?.command, 'echo 0-511 ');
    await tester.enterText(field, '第 0 组第 1 条');
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('quick-command-g0-1')).hitTestable(),
      findsOneWidget,
    );
    await tester.scrollUntilVisible(
      group,
      300,
      scrollable: find.descendant(
        of: find.byKey(const ValueKey('quick-commands-tabs')),
        matching: find.byType(Scrollable),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(group);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('quick-command-g79-0')));
    await tester.pumpAndSettle();
    expect(selected?.id, 'g79-0');
    expect(
      find.byKey(const ValueKey('quick-commands-search-clear')),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('从底部展开常用指令，左右 Tab 切换、Badge 悬停提示、点击自动输入并支持拖拽调高', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final engine = _RecordingSshEngine();
    await tester.pumpWidget(
      PagaShellApp(binding: InMemoryBinding(sshEngine: engine)),
    );
    await tester.pumpAndSettle();

    final controller = Get.find<SessionController>();
    await controller.open(_host, _credentials);
    await tester.pumpAndSettle();

    final terminal = controller.activeSession!.terminal!;
    terminal.writeText(List.generate(120, (i) => 'line $i\r\n').join());
    await tester.pumpAndSettle();
    final terminalViewState = tester.state<TerminalViewState>(
      find.byType(TerminalView),
    );
    final scroll = terminalViewState.widget.scrollController!;
    scroll.jumpTo(scroll.position.maxScrollExtent - 180);
    await tester.pumpAndSettle();
    final initialScrollOffset = scroll.offset;

    final toggle = find.byKey(
      const ValueKey('terminal-toolbar-quick-commands'),
    );
    final dragger = find.byKey(const ValueKey('terminal-bottom-panel-dragger'));
    final panel = find.byKey(const ValueKey('quick-commands-panel'));
    expect(toggle, findsOneWidget);
    expect(dragger, findsNothing);
    expect(panel, findsNothing);

    await tester.tap(toggle);
    await tester.pumpAndSettle();

    expect(panel, findsOneWidget);
    expect(dragger, findsOneWidget);
    expect(
      find.byKey(const ValueKey('terminal-bottom-panel-resizable')),
      findsOneWidget,
    );

    // 底部面板位于终端下方，且内部 Tab 栏与命令区域呈左右布局。
    final terminalRect = tester.getRect(find.byType(AppTerminalView));
    final panelRect = tester.getRect(panel);
    expect(panelRect.top, greaterThanOrEqualTo(terminalRect.bottom));
    final tabsRect = tester.getRect(
      find.byKey(const ValueKey('quick-commands-tabs')),
    );
    final listRect = tester.getRect(
      find.byKey(const ValueKey('quick-commands-list')),
    );
    expect(tabsRect.right, lessThanOrEqualTo(listRect.left + 1));
    final headerRect = tester.getRect(
      find.byKey(const ValueKey('quick-commands-header')),
    );
    final searchFieldRect = tester.getRect(
      find.descendant(
        of: find.byKey(const ValueKey('quick-commands-search')),
        matching: find.byType(shadcn.TextField),
      ),
    );
    expect(searchFieldRect.center.dy, closeTo(headerRect.center.dy, 1.5));

    // 默认显示“系统”分类下的 Badge，悬停后展示功能介绍 Tips。
    final dfBadge = find.byKey(const ValueKey('quick-command-sys-df'));
    expect(dfBadge, findsOneWidget);
    expect(tester.widget<shadcn.OutlineBadge>(dfBadge), isNotNull);

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(tester.getCenter(dfBadge));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(find.byType(shadcn.TooltipContainer), findsOneWidget);
    expect(find.text('查看各磁盘分区容量与挂载点使用率'), findsOneWidget);

    // 点击 Badge 自动输入到聚焦终端（不附带回车），并回到底部且保持终端焦点。
    await tester.tap(dfBadge);
    await tester.pumpAndSettle();
    expect(engine.sessions.single.writes, ['df -h']);
    expect(
      tester.state<TerminalViewState>(find.byType(TerminalView)),
      same(terminalViewState),
    );
    expect(scroll.offset, greaterThan(initialScrollOffset));
    final terminalFocus = tester
        .widget<AppTerminalView>(find.byType(AppTerminalView))
        .focusNode;
    expect(terminalFocus.hasFocus, isTrue);

    // 切换到左侧 Docker 与数据库 Tab。
    await tester.tap(find.byKey(const ValueKey('quick-commands-tab-docker')));
    await tester.pumpAndSettle();
    final dockerLogsBadge = find.byKey(
      const ValueKey('quick-command-docker-logs'),
    );
    expect(dockerLogsBadge, findsOneWidget);
    await tester.tap(dockerLogsBadge);
    await tester.pumpAndSettle();
    expect(engine.sessions.single.writes.last, 'docker logs -f --tail 100 ');
    expect(terminalFocus.hasFocus, isTrue);

    final databaseTab = find.byKey(
      const ValueKey('quick-commands-tab-database'),
    );
    await tester.scrollUntilVisible(
      databaseTab,
      80,
      scrollable: find.descendant(
        of: find.byKey(const ValueKey('quick-commands-tabs')),
        matching: find.byType(Scrollable),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(databaseTab);
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('quick-command-db-mysql-login')),
      findsOneWidget,
    );

    // 拖拽底部分隔手柄调整高度，并在收起后重新展开保留高度。
    final initialHeight = tester.getSize(panel).height;
    await tester.dragFrom(tester.getCenter(dragger), const Offset(0, -100));
    await tester.pumpAndSettle();
    final tallerHeight = tester.getSize(panel).height;
    expect(tallerHeight, greaterThan(initialHeight + 60));

    await tester.dragFrom(tester.getCenter(dragger), const Offset(0, 260));
    await tester.pumpAndSettle();
    expect(
      tester.getSize(panel).height,
      closeTo(AppTheme.terminalQuickCommandsMinHeight, 2),
    );

    await tester.dragFrom(tester.getCenter(dragger), const Offset(0, -140));
    await tester.pumpAndSettle();
    final preferredHeight = tester.getSize(panel).height;

    // 窗口高度不足时自动隐藏，恢复高度后还原用户高度。
    tester.view.physicalSize = const Size(1280, 220);
    await tester.pumpAndSettle();
    expect(dragger, findsNothing);
    tester.view.physicalSize = const Size(1280, 800);
    await tester.pumpAndSettle();
    expect(tester.getSize(panel).height, closeTo(preferredHeight, 2));

    // 收起后再展开保留首选高度，且不销毁终端实例。
    await tester.tap(find.byKey(const ValueKey('quick-commands-close')));
    await tester.pumpAndSettle();
    expect(dragger, findsNothing);
    expect(terminalFocus.hasFocus, isTrue);

    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(tester.getSize(panel).height, closeTo(preferredHeight, 2));
    expect(
      tester.state<TerminalViewState>(find.byType(TerminalView)),
      same(terminalViewState),
    );
    expect(tester.takeException(), isNull);

    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
  });

  testWidgets('分屏时点击常用指令只填入当前聚焦窗格，支持跨分类搜索与断开提示', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final engine = _RecordingSshEngine();
    await tester.pumpWidget(
      PagaShellApp(binding: InMemoryBinding(sshEngine: engine)),
    );
    await tester.pumpAndSettle();

    final controller = Get.find<SessionController>();
    final firstId = await controller.open(_host, _credentials);
    await tester.pumpAndSettle();
    await controller.splitTerminal(firstId, SessionSplitAxis.horizontal);
    await tester.pumpAndSettle();
    expect(engine.sessions.length, 2);

    // 展开底部常用指令面板（当前聚焦为第二个分屏窗格）。
    await tester.tap(
      find.byKey(const ValueKey('terminal-toolbar-quick-commands')),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('quick-commands-target')), findsOneWidget);

    // 跨分类搜索 Redis，无需切换 Tab 即可找到并点击输入到第二个窗格。
    await tester.enterText(
      find.byKey(const ValueKey('quick-commands-search')),
      'redis',
    );
    await tester.pumpAndSettle();
    final redisPing = find.byKey(const ValueKey('quick-command-db-redis-ping'));
    expect(redisPing, findsOneWidget);
    await tester.tap(redisPing);
    await tester.pumpAndSettle();
    expect(engine.sessions[0].writes, isEmpty);
    expect(engine.sessions[1].writes, ['redis-cli ping']);

    // 搜不到时展示空状态；点击左侧分类 Tab 自动清空搜索并切换分类。
    await tester.enterText(
      find.byKey(const ValueKey('quick-commands-search')),
      'nonexistent-cmd-xyz',
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('quick-commands-empty')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('quick-commands-tab-network')));
    await tester.pumpAndSettle();
    final ssBadge = find.byKey(const ValueKey('quick-command-net-ss'));
    expect(ssBadge, findsOneWidget);

    // 切换焦点到第一个分屏窗格后，点击指令输入到第一个窗格。
    controller.activate(firstId);
    await tester.pumpAndSettle();
    await tester.tap(ssBadge);
    await tester.pumpAndSettle();
    expect(engine.sessions[0].writes, ['ss -tulpn']);
    expect(engine.sessions[1].writes, ['redis-cli ping']);

    // 断开当前聚焦终端后点击指令给出友好提示而不抛异常。
    await engine.sessions[0].endShell();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();
    expect(controller.activeSession!.phase, SessionPhase.closed);
    await tester.tap(ssBadge);
    await tester.pumpAndSettle();
    expect(find.text('当前终端未就绪，无法填入指令'), findsOneWidget);
    expect(engine.sessions[0].writes, ['ss -tulpn']);
    expect(tester.takeException(), isNull);

    await tester.pump(const Duration(seconds: 6));
    await tester.runAsync(controller.closeAll);
    await tester.pumpAndSettle();
  });

  test('Drift 持久化自定义常用指令分组与指令，并校验输入与损坏数据', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final repo = DriftSettingsRepository(db);
    final settings = SettingsController(repository: repo);
    addTearDown(settings.onClose);

    await settings.ready;
    expect(settings.customQuickCommandGroups, isEmpty);

    final group = await settings.addQuickCommandGroup('Kubernetes');
    final cmd = await settings.addQuickCommand(
      group.id,
      command: 'kubectl logs -f ',
      summary: '实时查看 Pod 日志',
    );
    expect(cmd.command, 'kubectl logs -f ');
    expect(cmd.displayCommand, 'kubectl logs -f');
    expect(cmd.isBuiltIn, isFalse);

    await expectLater(
      settings.addQuickCommandGroup('kubernetes'),
      throwsA(isA<QuickCommandsException>()),
    );
    await expectLater(
      settings.addQuickCommand(group.id, command: 'echo 1\necho 2'),
      throwsA(isA<QuickCommandsException>()),
    );

    final persisted = await repo.readCustomQuickCommandGroups();
    expect(persisted.length, 1);
    expect(persisted.single.title, 'Kubernetes');
    expect(persisted.single.commands.single.command, 'kubectl logs -f ');
    expect(persisted.single.commands.single.summary, '实时查看 Pod 日志');

    await settings.renameQuickCommandGroup(group.id, 'K8s 集群');
    await settings.updateQuickCommand(
      group.id,
      cmd.id,
      command: 'kubectl get pods -A',
      summary: '查看全部命名空间 Pod',
    );
    final updated = await repo.readCustomQuickCommandGroups();
    expect(updated.single.title, 'K8s 集群');
    expect(updated.single.commands.single.command, 'kubectl get pods -A');

    await settings.deleteQuickCommand(group.id, cmd.id);
    expect(
      (await repo.readCustomQuickCommandGroups()).single.commands,
      isEmpty,
    );

    await settings.deleteQuickCommandGroup(group.id);
    expect(await repo.readCustomQuickCommandGroups(), isEmpty);

    await db
        .into(db.appSettings)
        .insertOnConflictUpdate(
          AppSettingsCompanion.insert(
            key: 'custom_quick_commands',
            value: '{"invalid":true}',
          ),
        );
    final brokenController = SettingsController(repository: repo);
    addTearDown(brokenController.onClose);
    await brokenController.ready;
    expect(brokenController.quickCommandsLoadFailed.value, isTrue);
    await expectLater(
      brokenController.addQuickCommandGroup('新分组'),
      throwsA(isA<QuickCommandsException>()),
    );
    await expectLater(
      settings.reloadCustomQuickCommandGroups(),
      throwsA(isA<QuickCommandsException>()),
    );
    expect(settings.quickCommandsLoadFailed.value, isTrue);
    await expectLater(
      settings.addQuickCommandGroup('禁止覆盖'),
      throwsA(isA<QuickCommandsException>()),
    );
    await expectLater(
      repo.readCustomQuickCommandGroups(),
      throwsA(isA<FormatException>()),
    );
    await repo.saveCustomQuickCommandGroups(persisted);
    await settings.reloadCustomQuickCommandGroups();
    expect(settings.quickCommandsLoadFailed.value, isFalse);
    expect(settings.quickCommandsLoadError.value, isNull);
    expect(
      settings.customQuickCommandGroups.single.commands.single.command,
      'kubectl logs -f ',
    );
    await settings.addQuickCommandGroup('恢复');
    expect((await repo.readCustomQuickCommandGroups()).last.title, '恢复');
  });

  testWidgets('设置常用指令 Tab 支持新增/重命名/删除分组与指令，并实时同步到终端底部面板', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final engine = _RecordingSshEngine();
    await tester.pumpWidget(
      PagaShellApp(binding: InMemoryBinding(sshEngine: engine)),
    );
    await tester.pumpAndSettle();

    final sessions = Get.find<SessionController>();
    final settings = Get.find<SettingsController>();
    final terminalId = await sessions.open(_host, _credentials);
    await tester.pumpAndSettle();

    // 从终端底部面板快捷管理按钮直接打开设置「常用指令」Tab。
    await tester.tap(
      find.byKey(const ValueKey('terminal-toolbar-quick-commands')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('quick-commands-manage')));
    await tester.pumpAndSettle();

    expect(find.byType(SettingsPage), findsOneWidget);
    expect(
      find.byKey(const ValueKey('settings-quick-commands-section')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('settings-quick-commands-empty')),
      findsOneWidget,
    );

    // 新建自定义分组。
    await tester.tap(
      find.byKey(const ValueKey('settings-quick-commands-add-group')),
    );
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('settings-quick-group-name-input')),
      '项目发布',
    );
    await tester.tap(find.byKey(const ValueKey('settings-quick-group-save')));
    await tester.pumpAndSettle();

    expect(settings.customQuickCommandGroups.length, 1);
    final groupId = settings.customQuickCommandGroups.single.id;
    expect(find.text('项目发布'), findsWidgets);

    // 尝试创建重复分组名触发校验。
    await tester.tap(
      find.byKey(const ValueKey('settings-quick-commands-add-group')),
    );
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('settings-quick-group-name-input')),
      '项目发布',
    );
    await tester.tap(find.byKey(const ValueKey('settings-quick-group-save')));
    await tester.pumpAndSettle();
    expect(find.text('分组名称已存在'), findsOneWidget);
    await tester.tap(find.widgetWithText(shadcn.OutlineButton, '取消').last);
    await tester.pumpAndSettle();

    // 在分组中添加自定义指令。
    await tester.tap(
      find.byKey(ValueKey('settings-quick-group-add-cmd-$groupId')),
    );
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('settings-quick-cmd-input')),
      'kubectl get pods -n ',
    );
    await tester.enterText(
      find.byKey(const ValueKey('settings-quick-cmd-summary-input')),
      '查看指定命名空间的 Pod',
    );
    await tester.tap(find.byKey(const ValueKey('settings-quick-cmd-save')));
    await tester.pumpAndSettle();

    final commandId =
        settings.customQuickCommandGroups.single.commands.single.id;
    expect(find.text('kubectl get pods -n'), findsWidgets);
    expect(find.text('查看指定命名空间的 Pod'), findsOneWidget);

    // 重命名分组并编辑指令。
    await tester.tap(
      find.byKey(ValueKey('settings-quick-group-rename-$groupId')),
    );
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('settings-quick-group-name-input')),
      'K8s 运维',
    );
    await tester.tap(find.byKey(const ValueKey('settings-quick-group-save')));
    await tester.pumpAndSettle();
    expect(settings.customQuickCommandGroups.single.title, 'K8s 运维');

    await tester.tap(
      find.byKey(ValueKey('settings-quick-cmd-edit-$commandId')),
    );
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('settings-quick-cmd-input')),
      'kubectl get pods -A',
    );
    await tester.tap(find.byKey(const ValueKey('settings-quick-cmd-save')));
    await tester.pumpAndSettle();

    // 切回终端后，底部面板立即显示自定义分组与指令。
    sessions.activate(terminalId);
    await tester.pumpAndSettle();
    expect(find.byType(SettingsPage), findsNothing);
    expect(sessions.tabById(SessionController.settingsSessionId), isNotNull);

    final customTab = find.byKey(ValueKey('quick-commands-tab-$groupId'));
    expect(customTab, findsOneWidget);
    await tester.tap(customTab);
    await tester.pumpAndSettle();

    final customBadge = find.byKey(ValueKey('quick-command-$commandId'));
    expect(customBadge, findsOneWidget);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(tester.getCenter(customBadge));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();
    expect(find.text('查看指定命名空间的 Pod'), findsOneWidget);

    await tester.tap(customBadge);
    await tester.pumpAndSettle();
    expect(engine.sessions.single.writes, ['kubectl get pods -A']);

    // 切回同一个设置标签，已展开的分组仍保留。
    await tester.tap(find.byKey(const ValueKey('quick-commands-manage')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(ValueKey('settings-quick-cmd-delete-$commandId')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('settings-quick-cmd-confirm-delete')),
    );
    await tester.pumpAndSettle();
    expect(settings.customQuickCommandGroups.single.commands, isEmpty);

    await tester.tap(
      find.byKey(ValueKey('settings-quick-group-delete-$groupId')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('settings-quick-group-confirm-delete')),
    );
    await tester.pumpAndSettle();
    expect(settings.customQuickCommandGroups, isEmpty);
    expect(
      find.byKey(const ValueKey('settings-quick-commands-empty')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);

    await closeSettingsTab(tester);
    await tester.runAsync(sessions.closeAll);
    await tester.pumpAndSettle();
  });

  testWidgets('设置常用指令支持拖拽排序分组、组内排序指令与跨分组拖入，并实时同步底部面板顺序', (tester) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final engine = _RecordingSshEngine();
    await tester.pumpWidget(
      PagaShellApp(binding: InMemoryBinding(sshEngine: engine)),
    );
    await tester.pumpAndSettle();

    final sessions = Get.find<SessionController>();
    final settings = Get.find<SettingsController>();
    final terminalId = await sessions.open(_host, _credentials);
    await tester.pumpAndSettle();

    final groupA = await settings.addQuickCommandGroup('分组 A');
    final groupB = await settings.addQuickCommandGroup('分组 B');
    final groupEmpty = await settings.addQuickCommandGroup('空分组 C');
    final cmd1 = await settings.addQuickCommand(
      groupA.id,
      command: 'echo first',
      summary: '第一条',
    );
    final cmd2 = await settings.addQuickCommand(
      groupA.id,
      command: 'echo second',
      summary: '第二条',
    );
    final cmd3 = await settings.addQuickCommand(
      groupB.id,
      command: 'echo third',
      summary: '第三条',
    );
    await tester.pumpAndSettle();

    // 展开底部常用指令面板并打开设置管理。
    await tester.tap(
      find.byKey(const ValueKey('terminal-toolbar-quick-commands')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('quick-commands-manage')));
    await tester.pumpAndSettle();

    expect(
      find.byKey(const ValueKey('settings-quick-commands-tree')),
      findsOneWidget,
    );

    // 验证 Tree 分组默认折叠，点击展开后再点击折叠。
    final groupATreeItem = find.byKey(
      ValueKey('settings-quick-group-${groupA.id}'),
    );
    final cmd1TreeItem = find.byKey(ValueKey('settings-quick-cmd-${cmd1.id}'));
    expect(find.text('全部展开'), findsOneWidget);
    expect(cmd1TreeItem, findsNothing);
    await tester.tap(
      find.descendant(of: groupATreeItem, matching: find.text('分组 A')),
    );
    await tester.pumpAndSettle();
    expect(tester.getSize(cmd1TreeItem).height, greaterThan(0));
    await tester.tap(
      find.descendant(of: groupATreeItem, matching: find.text('分组 A')),
    );
    await tester.pumpAndSettle();
    expect(cmd1TreeItem, findsNothing);

    // 验证全部展开 / 全部折叠按钮，并保持展开以便后续测试拖拽。
    final toggleAll = find.byKey(
      const ValueKey('settings-quick-commands-toggle-all'),
    );
    await tester.tap(toggleAll);
    await tester.pumpAndSettle();
    expect(find.text('全部折叠'), findsOneWidget);
    expect(tester.getSize(cmd1TreeItem).height, greaterThan(0));
    await tester.tap(toggleAll);
    await tester.pumpAndSettle();
    expect(find.text('全部展开'), findsOneWidget);
    expect(cmd1TreeItem, findsNothing);
    await tester.tap(toggleAll);
    await tester.pumpAndSettle();
    expect(tester.getSize(cmd1TreeItem).height, greaterThan(0));

    Future<void> dragBetween(Offset from, Offset to) async {
      final gesture = await tester.startGesture(from);
      await tester.pump(const Duration(milliseconds: 50));
      await gesture.moveTo(Offset.lerp(from, to, 0.5)!);
      await tester.pump(const Duration(milliseconds: 50));
      await gesture.moveTo(to);
      await tester.pump(const Duration(milliseconds: 50));
      await gesture.up();
      await tester.pumpAndSettle();
    }

    // 1) 组内拖拽排序指令：将 cmd1 拖到 cmd2 下半区，交换顺序。
    final cmd1Handle = find.byKey(
      ValueKey('settings-quick-cmd-drag-${cmd1.id}'),
    );
    final cmd2Slot = find.byKey(ValueKey('settings-quick-cmd-slot-${cmd2.id}'));
    final cmd2Rect = tester.getRect(cmd2Slot);
    await dragBetween(
      tester.getCenter(cmd1Handle),
      Offset(cmd2Rect.center.dx, cmd2Rect.bottom - 4),
    );
    expect(
      settings.customQuickCommandGroups
          .firstWhere((g) => g.id == groupA.id)
          .commands
          .map((c) => c.id)
          .toList(),
      [cmd2.id, cmd1.id],
    );

    // 2) 跨分组拖拽指令到空分组：将 cmd3 拖到 groupEmpty 的空投放区。
    final cmd3Handle = find.byKey(
      ValueKey('settings-quick-cmd-drag-${cmd3.id}'),
    );
    final emptyDrop = find.byKey(
      ValueKey('settings-quick-group-empty-drop-${groupEmpty.id}'),
    );
    await dragBetween(
      tester.getCenter(cmd3Handle),
      tester.getCenter(emptyDrop),
    );
    expect(
      settings.customQuickCommandGroups
          .firstWhere((g) => g.id == groupB.id)
          .commands,
      isEmpty,
    );
    expect(
      settings.customQuickCommandGroups
          .firstWhere((g) => g.id == groupEmpty.id)
          .commands
          .map((c) => c.id)
          .toList(),
      [cmd3.id],
    );

    // 3) 拖拽排序分组：将 groupEmpty 拖到 groupA 上半区，置顶显示。
    final emptyHandle = find.byKey(
      ValueKey('settings-quick-group-drag-${groupEmpty.id}'),
    );
    final groupASlot = find.byKey(
      ValueKey('settings-quick-group-slot-${groupA.id}'),
    );
    final groupARect = tester.getRect(groupASlot);
    await dragBetween(
      tester.getCenter(emptyHandle),
      Offset(groupARect.center.dx, groupARect.top + 8),
    );
    expect(settings.customQuickCommandGroups.map((g) => g.id).toList(), [
      groupEmpty.id,
      groupA.id,
      groupB.id,
    ]);

    // 切回终端后，底部面板的左侧 Tab 与右侧指令顺序同步更新。
    sessions.activate(terminalId);
    await tester.pumpAndSettle();

    final tabEmptyRect = tester.getRect(
      find.byKey(ValueKey('quick-commands-tab-${groupEmpty.id}')),
    );
    final tabARect = tester.getRect(
      find.byKey(ValueKey('quick-commands-tab-${groupA.id}')),
    );
    expect(tabEmptyRect.top, lessThan(tabARect.top));

    await tester.tap(find.byKey(ValueKey('quick-commands-tab-${groupA.id}')));
    await tester.pumpAndSettle();
    final badge2Rect = tester.getRect(
      find.byKey(ValueKey('quick-command-${cmd2.id}')),
    );
    final badge1Rect = tester.getRect(
      find.byKey(ValueKey('quick-command-${cmd1.id}')),
    );
    expect(badge2Rect.left, lessThan(badge1Rect.left));
    expect(tester.takeException(), isNull);

    await tester.runAsync(sessions.closeAll);
    await tester.pumpAndSettle();
  });
}
