import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/settings/app_shortcuts.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/domain/entities/glass_style.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/domain/terminal/quick_command.dart';
import 'package:pagashell/domain/terminal/terminal_history.dart';
import 'package:pagashell/presentation/navigation/app_notice.dart';
import 'package:pagashell/presentation/settings/settings_page.dart';
import 'package:pagashell/presentation/terminal/terminal_history_panel.dart';
import 'package:pagashell/presentation/theme/app_theme.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'support/fake_sftp_session.dart';
import 'support/fixture_terminal.dart';
import 'support/glass_tooltip.dart';
import 'support/in_memory_binding.dart';
import 'support/in_memory_settings_repository.dart';
import 'support/settings_page_driver.dart';
import 'support/shadcn_test_app.dart';

class _StubHistorySource implements TerminalHistorySource {
  _StubHistorySource(this.handler);

  Future<TerminalHistorySnapshot> Function() handler;

  @override
  Future<TerminalHistorySnapshot> readTerminalHistory() => handler();
}

class _HistorySshSession extends FakeSftpSession
    implements TerminalHistorySource {
  final output = StreamController<String>();
  final written = <String>[];
  TerminalHistorySnapshot snapshot = const TerminalHistorySnapshot(
    shell: 'zsh',
    entries: [
      TerminalHistoryEntry(command: 'git status', count: 3),
      TerminalHistoryEntry(command: 'docker ps', count: 1),
    ],
  );

  @override
  Future<TerminalHistorySnapshot> readTerminalHistory() async => snapshot;

  @override
  Future<void> acknowledgeTerminalFrame(int frameId) async {}

  @override
  Stream<TerminalFrame> startTerminalShell({
    required int cols,
    required int rows,
    int scrollback = 10000,
  }) => TerminalFrameFixture(
    columns: cols,
    rows: rows,
    scrollback: scrollback,
  ).decode(output.stream);

  @override
  void write(String data) => written.add(data);

  @override
  void resizeTerminal(int cols, int rows) {}

  @override
  Future<void> close() async {
    if (!output.isClosed) unawaited(output.close());
  }
}

class _HistorySshEngine implements SshEngine {
  final sessions = <_HistorySshSession>[];

  @override
  Future<SshEngineSession> connect(
    Host host,
    SshCredentials credentials, {
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
  }) async {
    final session = _HistorySshSession();
    sessions.add(session);
    return session;
  }
}

const _host = Host(
  id: 'history-host',
  name: 'Prod Web',
  hostname: '10.0.0.8',
  username: 'ops',
);
const _creds = SshCredentials.password('secret');

Future<void> _press(
  WidgetTester tester,
  LogicalKeyboardKey key, [
  List<LogicalKeyboardKey> modifiers = const [],
]) async {
  for (final modifier in modifiers) {
    await tester.sendKeyDownEvent(modifier);
  }
  await tester.sendKeyEvent(key);
  for (final modifier in modifiers.reversed) {
    await tester.sendKeyUpEvent(modifier);
  }
  await tester.pumpAndSettle();
}

void main() {
  tearDown(Get.reset);

  testWidgets('切回原连接复用在途历史读取，过期结果只进入自己的缓存，同频按原顺序', (tester) async {
    final focus = FocusNode();
    addTearDown(focus.dispose);
    final first = Completer<TerminalHistorySnapshot>();
    final second = Completer<TerminalHistorySnapshot>();
    var reads = 0;
    final a = _StubHistorySource(() {
      reads++;
      return first.future;
    });
    final b = _StubHistorySource(() => second.future);
    final source = ValueNotifier((a, true));
    addTearDown(source.dispose);
    await tester.pumpWidget(
      ShadcnTestApp(
        home: shadcn.Scaffold(
          child: ValueListenableBuilder(
            valueListenable: source,
            builder: (_, value, _) => TerminalHistoryPanel(
              source: value.$1,
              active: value.$2,
              inputSyncEnabled: false,
              searchFocusNode: focus,
              onSelectCommand: (_) {},
            ),
          ),
        ),
      ),
    );
    source.value = (b, true);
    await tester.pump();
    source.value = (a, true);
    await tester.pump();
    expect(reads, 1);
    first.complete(
      const TerminalHistorySnapshot(
        entries: [
          TerminalHistoryEntry(command: 'first', count: 2),
          TerminalHistoryEntry(command: 'middle', count: 4),
          TerminalHistoryEntry(command: 'last', count: 2),
        ],
      ),
    );
    await tester.pumpAndSettle();
    second.complete(
      const TerminalHistorySnapshot(
        entries: [TerminalHistoryEntry(command: 'other source')],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('other source'), findsNothing);
    await tester.tap(
      find.byKey(const ValueKey('terminal-history-sort-frequent')),
    );
    await tester.pumpAndSettle();
    double top(String text) => tester.getTopLeft(find.text(text)).dy;
    expect(top('middle'), lessThan(top('first')));
    expect(top('first'), lessThan(top('last')));
    source.value = (b, false);
    await tester.pumpAndSettle();
    expect(find.text('other source'), findsOneWidget);
    expect(find.text('first'), findsNothing);
  });

  testWidgets('多词搜索高亮、清除按钮与双 Esc 交互', (tester) async {
    final searchFocus = FocusNode(debugLabel: 'history-search');
    addTearDown(searchFocus.dispose);
    var terminalFocused = 0;
    final selected = <String>[];
    final source = _StubHistorySource(
      () async => const TerminalHistorySnapshot(
        shell: 'zsh',
        entries: [
          TerminalHistoryEntry(command: 'git status --short'),
          TerminalHistoryEntry(command: 'docker compose logs -f'),
          TerminalHistoryEntry(command: 'git log --oneline'),
        ],
      ),
    );

    await tester.pumpWidget(
      ShadcnTestApp(
        home: shadcn.Scaffold(
          child: SizedBox(
            width: 320,
            height: 520,
            child: TerminalHistoryPanel(
              source: source,
              active: true,
              inputSyncEnabled: false,
              searchFocusNode: searchFocus,
              onSelectCommand: selected.add,
              onFocusTerminal: () => terminalFocused++,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('zsh'), findsOneWidget);
    expect(find.text('共 3 条'), findsOneWidget);

    searchFocus.requestFocus();
    await tester.pumpAndSettle();
    final input = find.descendant(
      of: find.byKey(const ValueKey('terminal-history-search')),
      matching: find.byType(EditableText),
    );
    await tester.enterText(input, 'git oneline');
    await tester.pumpAndSettle();
    expect(find.text('1 / 3 条'), findsOneWidget);
    expect(find.text('git status --short'), findsNothing);
    expect(find.text('git log --oneline'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('terminal-history-search-clear')),
      findsOneWidget,
    );

    // 第一次按 Esc 清空搜索词并保持焦点；第二次按 Esc 将焦点交回终端。
    await _press(tester, LogicalKeyboardKey.escape);
    expect(find.text('共 3 条'), findsOneWidget);
    expect(tester.widget<EditableText>(input).focusNode.hasFocus, isTrue);
    expect(terminalFocused, 0);

    await _press(tester, LogicalKeyboardKey.escape);
    expect(terminalFocused, 1);

    await tester.enterText(input, 'docker');
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('terminal-history-search-clear')),
    );
    await tester.pumpAndSettle();
    expect(find.text('共 3 条'), findsOneWidget);
    expect(selected, isEmpty);
  });

  testWidgets('键盘上下选择、Home/End、Enter 填入与 Shift+Enter 安全执行', (tester) async {
    final searchFocus = FocusNode(debugLabel: 'history-search');
    addTearDown(searchFocus.dispose);
    final inserted = <String>[];
    final executed = <String>[];
    var syncEnabled = false;
    final source = _StubHistorySource(
      () async => const TerminalHistorySnapshot(
        shell: 'bash',
        entries: [
          TerminalHistoryEntry(command: 'pwd'),
          TerminalHistoryEntry(command: 'echo "one"\necho "two"'),
          TerminalHistoryEntry(command: 'whoami'),
        ],
      ),
    );

    late StateSetter rebuildHost;
    await tester.pumpWidget(
      ShadcnTestApp(
        home: StatefulBuilder(
          builder: (context, setState) {
            rebuildHost = setState;
            return shadcn.Scaffold(
              child: AppNotice.surfaceTheme(
                context,
                SizedBox(
                  width: 320,
                  height: 520,
                  child: TerminalHistoryPanel(
                    source: source,
                    active: true,
                    inputSyncEnabled: syncEnabled,
                    searchFocusNode: searchFocus,
                    onSelectCommand: inserted.add,
                    onExecuteCommand: executed.add,
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    searchFocus.requestFocus();
    await tester.pumpAndSettle();

    // 初始无焦点框/选中框；直接按 Enter 填入首项 ('pwd')。
    expect(
      find.byKey(const ValueKey('terminal-history-actions-0')),
      findsNothing,
    );
    await _press(tester, LogicalKeyboardKey.enter);
    expect(inserted, ['pwd']);

    // 按两次 ↓ 依次选中第 0 项和第 1 项（多行命令）。
    await _press(tester, LogicalKeyboardKey.arrowDown);
    expect(
      find.byKey(const ValueKey('terminal-history-actions-0')),
      findsOneWidget,
    );
    await _press(tester, LogicalKeyboardKey.arrowDown);
    await _press(tester, LogicalKeyboardKey.enter);
    expect(inserted, ['pwd', 'echo "one"\necho "two"']);
    expect(executed, isEmpty);

    // 多行命令按 Shift+Enter 阻止直接执行。
    await _press(tester, LogicalKeyboardKey.enter, [
      LogicalKeyboardKey.shiftLeft,
    ]);
    expect(executed, isEmpty);
    expect(find.text('多行命令仅支持填入，请检查后按回车执行'), findsOneWidget);

    // 按 End 跳转到最后一项 ('whoami') 并用 Shift+Enter 执行。
    await _press(tester, LogicalKeyboardKey.end);
    await _press(tester, LogicalKeyboardKey.enter, [
      LogicalKeyboardKey.shiftLeft,
    ]);
    expect(executed, ['whoami']);

    // 按 Home 回到第 0 项 ('pwd')；开启同步输入后 Shift+Enter 同样被阻止。
    rebuildHost(() => syncEnabled = true);
    await tester.pumpAndSettle();
    await _press(tester, LogicalKeyboardKey.home);
    await _press(tester, LogicalKeyboardKey.enter, [
      LogicalKeyboardKey.shiftLeft,
    ]);
    expect(executed, ['whoami']);
    expect(find.text('同步输入开启时仅支持填入，请检查后按回车执行'), findsOneWidget);
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
  });

  testWidgets('支持最近/常用排序切换、元数据展示与长命令展开收起', (tester) async {
    final searchFocus = FocusNode(debugLabel: 'history-search');
    addTearDown(searchFocus.dispose);
    final now = DateTime.now().toUtc();
    final twoHoursAgo = now.subtract(const Duration(hours: 2));
    final source = _StubHistorySource(
      () async => TerminalHistorySnapshot(
        shell: 'fish',
        entries: [
          TerminalHistoryEntry(
            command: 'ls -la',
            executedAt: now.subtract(const Duration(minutes: 5)),
            count: 1,
          ),
          TerminalHistoryEntry(
            command: 'kubectl get pods -A',
            executedAt: twoHoursAgo,
            count: 7,
          ),
          const TerminalHistoryEntry(
            command: 'for i in 1 2; do\n  echo "\$i"\ndone',
            count: 3,
          ),
        ],
      ),
    );

    await tester.pumpWidget(
      ShadcnTestApp(
        home: shadcn.Scaffold(
          child: SizedBox(
            width: 320,
            height: 520,
            child: TerminalHistoryPanel(
              source: source,
              active: true,
              inputSyncEnabled: false,
              searchFocusNode: searchFocus,
              onSelectCommand: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('5 分钟前'), findsOneWidget);
    // 凌晨执行时，两小时前的命令按本地时间显示为「昨天 HH:mm」。
    final local = twoHoursAgo.toLocal();
    final hour = local.hour.toString().padLeft(2, '0');
    final minute = local.minute.toString().padLeft(2, '0');
    final expectedTime = local.day == now.toLocal().day
        ? '2 小时前'
        : '昨天 $hour:$minute';
    expect(find.text(expectedTime), findsOneWidget);
    expect(find.text('×7'), findsOneWidget);
    expect(find.text('3 行'), findsOneWidget);

    double yOf(String text) => tester.getTopLeft(find.text(text)).dy;
    expect(yOf('ls -la'), lessThan(yOf('kubectl get pods -A')));
    expect(
      yOf('kubectl get pods -A'),
      lessThan(yOf('for i in 1 2; do\n  echo "\$i"\ndone')),
    );

    // 切换到「常用」排序：×7 排第一，×3 排第二，×1 排第三。
    await tester.tap(
      find.byKey(const ValueKey('terminal-history-sort-frequent')),
    );
    await tester.pumpAndSettle();
    expect(
      yOf('kubectl get pods -A'),
      lessThan(yOf('for i in 1 2; do\n  echo "\$i"\ndone')),
    );
    expect(
      yOf('for i in 1 2; do\n  echo "\$i"\ndone'),
      lessThan(yOf('ls -la')),
    );

    // 初始不显示行内操作栏；鼠标悬停第 1 项显示无边框操作栏并可展开多行命令。
    expect(
      find.byKey(const ValueKey('terminal-history-actions-1')),
      findsNothing,
    );
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(
      tester.getCenter(find.byKey(const ValueKey('terminal-history-item-1'))),
    );
    await tester.pump();
    final expandBtn = find.byKey(const ValueKey('terminal-history-expand-1'));
    expect(expandBtn, findsOneWidget);
    expect(
      tester
          .widget<Text>(find.text('for i in 1 2; do\n  echo "\$i"\ndone'))
          .maxLines,
      2,
    );
    await tester.tap(expandBtn);
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<Text>(find.text('for i in 1 2; do\n  echo "\$i"\ndone'))
          .maxLines,
      isNull,
    );
  });

  testWidgets('行内执行、复制、右键菜单与保存到常用指令完整流程', (tester) async {
    final repo = InMemorySettingsRepository();
    final settings = Get.put(SettingsController(repository: repo));
    await tester.runAsync<void>(() => settings.ready);

    final copied = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied.add((call.arguments as Map)['text'] as String);
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );

    final searchFocus = FocusNode(debugLabel: 'history-search');
    addTearDown(searchFocus.dispose);
    final executed = <String>[];
    final inserted = <String>[];
    final source = _StubHistorySource(
      () async => const TerminalHistorySnapshot(
        shell: 'bash',
        entries: [
          TerminalHistoryEntry(command: 'systemctl status nginx'),
          TerminalHistoryEntry(command: 'ss -tulpn'),
        ],
      ),
    );

    await tester.pumpWidget(
      ShadcnTestApp(
        home: shadcn.Scaffold(
          child: SizedBox(
            width: 320,
            height: 520,
            child: TerminalHistoryPanel(
              source: source,
              active: true,
              inputSyncEnabled: false,
              searchFocusNode: searchFocus,
              onSelectCommand: inserted.add,
              onExecuteCommand: executed.add,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // 初始状态无聚焦框和悬浮按钮；悬停后显示无边框的行内操作按钮。
    expect(
      find.byKey(const ValueKey('terminal-history-actions-0')),
      findsNothing,
    );
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(
      tester.getCenter(find.byKey(const ValueKey('terminal-history-item-0'))),
    );
    await tester.pumpAndSettle();

    final actionsBox = tester.widget<DecoratedBox>(
      find.byKey(const ValueKey('terminal-history-actions-0')),
    );
    expect((actionsBox.decoration as BoxDecoration).border, isNull);

    await tester.tap(find.byKey(const ValueKey('terminal-history-run-0')));
    await tester.pumpAndSettle();
    expect(executed, ['systemctl status nginx']);

    await tester.tap(find.byKey(const ValueKey('terminal-history-copy-0')));
    await tester.pumpAndSettle();
    expect(copied, ['systemctl status nginx']);

    // 保存到常用指令（首次无自定义分组时自动新建分组）。
    await tester.tap(find.byKey(const ValueKey('terminal-history-save-0')));
    await tester.pumpAndSettle();
    expect(find.text('添加到常用指令'), findsOneWidget);
    final summary = find.byKey(const ValueKey('history-save-summary-input'));
    final editor = find.descendant(
      of: summary,
      matching: find.byType(EditableText),
    );
    expect(tester.widget<EditableText>(editor).focusNode.hasFocus, isTrue);
    await tester.enterText(summary, '查看 Nginx 状态');
    await tester.tap(find.byKey(const ValueKey('history-save-confirm')));
    await tester.pumpAndSettle();
    expect(settings.customQuickCommandGroups, hasLength(1));
    expect(settings.customQuickCommandGroups.single.title, '常用历史');
    expect(
      settings.customQuickCommandGroups.single.commands.single.command,
      'systemctl status nginx',
    );
    expect(
      settings.customQuickCommandGroups.single.commands.single.summary,
      '查看 Nginx 状态',
    );

    // 已有自定义分组时，通过右键菜单将第二条命令加入现有分组。
    await tester.tapAt(
      tester.getCenter(find.text('ss -tulpn')),
      buttons: kSecondaryMouseButton,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('添加到常用指令…'));
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('history-save-group-select')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('history-save-confirm')));
    await tester.pumpAndSettle();
    expect(
      settings.customQuickCommandGroups.single.commands
          .map((c) => c.command)
          .toList(),
      ['systemctl status nginx', 'ss -tulpn'],
    );
    expect(
      QuickCommand.validateCommand(
        settings.customQuickCommandGroups.single.commands.last.command,
      ),
      isNull,
    );
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
  });

  testWidgets('支持初始失败重试、非破坏性刷新失败横幅、空态与不支持的 Shell', (tester) async {
    final searchFocus = FocusNode(debugLabel: 'history-search');
    addTearDown(searchFocus.dispose);
    var mode = 'fail';
    final source = _StubHistorySource(() async {
      return switch (mode) {
        'fail' => throw StateError('read failed'),
        'ok' => const TerminalHistorySnapshot(
          shell: 'zsh',
          entries: [TerminalHistoryEntry(command: 'uptime')],
        ),
        'unsupported' => const TerminalHistorySnapshot(
          entries: [],
          shell: 'nushell',
          supported: false,
        ),
        _ => const TerminalHistorySnapshot(entries: [], shell: 'zsh'),
      };
    });

    await tester.pumpWidget(
      ShadcnTestApp(
        home: shadcn.Scaffold(
          child: SizedBox(
            width: 320,
            height: 520,
            child: TerminalHistoryPanel(
              source: source,
              active: true,
              inputSyncEnabled: false,
              searchFocusNode: searchFocus,
              onSelectCommand: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('命令历史读取失败'), findsOneWidget);

    mode = 'ok';
    await tester.tap(find.byKey(const ValueKey('terminal-history-retry')));
    await tester.pumpAndSettle();
    expect(find.text('uptime'), findsOneWidget);

    // 刷新失败时保留现有命令并显示非破坏性错误横幅。
    mode = 'fail';
    await tester.tap(find.byKey(const ValueKey('terminal-history-refresh')));
    await tester.pumpAndSettle();
    expect(find.text('uptime'), findsOneWidget);
    expect(find.text('更新失败，显示上次数据'), findsOneWidget);

    // 不支持的 Shell。
    mode = 'unsupported';
    await tester.tap(find.byKey(const ValueKey('terminal-history-refresh')));
    await tester.pumpAndSettle();
    expect(find.text('暂不支持当前 Shell 的历史记录'), findsOneWidget);

    // 空历史。
    mode = 'empty';
    await tester.tap(find.byKey(const ValueKey('terminal-history-refresh')));
    await tester.pumpAndSettle();
    expect(find.text('暂无已保存的命令'), findsOneWidget);
  });

  testWidgets('220px 最窄侧栏宽度不溢出', (tester) async {
    final searchFocus = FocusNode(debugLabel: 'history-search');
    addTearDown(searchFocus.dispose);
    final source = _StubHistorySource(
      () async => TerminalHistorySnapshot(
        shell: 'powershell',
        entries: [
          TerminalHistoryEntry(
            command: 'Get-ChildItem -Recurse -Filter *.log',
            executedAt: DateTime.now().toUtc(),
            count: 12,
          ),
        ],
      ),
    );

    await tester.pumpWidget(
      ShadcnTestApp(
        home: shadcn.Scaffold(
          child: SizedBox(
            width: 220,
            height: 460,
            child: TerminalHistoryPanel(
              source: source,
              active: true,
              inputSyncEnabled: true,
              targetLabel: 'Production Gateway · 窗格 1/2',
              searchFocusNode: searchFocus,
              onSelectCommand: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('pwsh'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('历史行无边框与聚焦框，长命令悬浮提示使用高对比前景色', (tester) async {
    const longCommand =
        'echo "== failed units ==" && systemctl --failed --no-pager && journalctl -p err -n 20';
    final searchFocus = FocusNode(debugLabel: 'history-search');
    addTearDown(searchFocus.dispose);
    final selected = <String>[];
    final source = _StubHistorySource(
      () async => const TerminalHistorySnapshot(
        shell: 'bash',
        entries: [TerminalHistoryEntry(command: longCommand)],
      ),
    );

    final panel = shadcn.Scaffold(
      child: Builder(
        builder: (context) => shadcn.Theme(
          data: AppTheme.terminalTheme(context),
          child: SizedBox(
            width: 300,
            height: 400,
            child: TerminalHistoryPanel(
              source: source,
              active: true,
              inputSyncEnabled: false,
              searchFocusNode: searchFocus,
              onSelectCommand: selected.add,
            ),
          ),
        ),
      ),
    );
    await tester.pumpWidget(ShadcnTestApp(home: panel));
    await tester.pumpAndSettle();

    // 静止与点击填入后均无边框或聚焦框。
    final rowDecorated = find.descendant(
      of: find.byKey(const ValueKey('terminal-history-item-0')),
      matching: find.byType(DecoratedBox),
    );
    expect(
      (tester.widget<DecoratedBox>(rowDecorated).decoration as BoxDecoration)
          .border,
      isNull,
    );

    // 悬停触发过长指令 Tooltip，验证文字颜色为对比前景色（非白色 terminalForeground）。
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    Future<void> hoverCommand() async {
      await mouse.moveTo(
        tester.getCenter(find.byKey(const ValueKey('terminal-history-item-0'))),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
    }

    await hoverCommand();
    final tooltip = find.byType(shadcn.TooltipContainer);
    expect(tooltip, findsOneWidget);
    final tooltipText = tester.widget<Text>(
      find.descendant(of: tooltip, matching: find.text(longCommand)),
    );
    expect(tooltipText.style?.color, AppTheme.terminalColors.primaryForeground);
    expect(tooltipText.style?.color, isNot(AppTheme.terminalForeground));

    final actionsBox = tester.widget<DecoratedBox>(
      find.byKey(const ValueKey('terminal-history-actions-0')),
    );
    expect((actionsBox.decoration as BoxDecoration).border, isNull);

    // 点击填入后不保留选中边框。
    await mouse.moveTo(const Offset(500, 500));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('terminal-history-item-0')));
    await tester.pumpAndSettle();
    expect(selected, [longCommand]);
    expect(
      find.byKey(const ValueKey('terminal-history-actions-0')),
      findsNothing,
    );
    expect(
      (tester.widget<DecoratedBox>(rowDecorated).decoration as BoxDecoration)
          .border,
      isNull,
    );

    // 玻璃主题下终端仍使用不透明面板，长命令应继承深色提示框的浅色文字。
    await tester.pumpWidget(
      ShadcnTestApp(
        theme: AppTheme.withGlass(AppTheme.shadcnDark, const GlassStyle()),
        home: panel,
      ),
    );
    await tester.pumpAndSettle();
    await hoverCommand();
    expectGlassTooltip(tester, [find.text(longCommand)], blurred: false);
    await mouse.moveTo(Offset.zero);
    await tester.pumpAndSettle();
  });

  testWidgets(
    '快捷键切换命令历史面板并支持在设置中展示',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 760);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final platform = defaultTargetPlatform;
      final mac = platform == TargetPlatform.macOS;
      final modifiers = [
        mac ? LogicalKeyboardKey.metaLeft : LogicalKeyboardKey.controlLeft,
        LogicalKeyboardKey.shiftLeft,
      ];
      final engine = _HistorySshEngine();

      await tester.pumpWidget(
        PagaShellApp(
          binding: InMemoryBinding(sshEngine: engine),
          platform: platform,
        ),
      );
      await tester.pumpAndSettle();

      final controller = Get.find<SessionController>();
      await controller.open(_host, _creds);
      await tester.pumpAndSettle();

      final terminal = find.byType(TerminalView);
      tester.widget<TerminalView>(terminal).focusNode!.requestFocus();
      await tester.pumpAndSettle();

      final panel = find.byKey(const ValueKey('terminal-history-panel'));
      if (mac) {
        await _press(tester, LogicalKeyboardKey.keyR, [
          LogicalKeyboardKey.metaLeft,
        ]);
        expect(panel, findsNothing);
      }

      // 按 ⇧⌘R / Ctrl+Shift+R 展开命令历史并聚焦搜索框。
      await _press(tester, LogicalKeyboardKey.keyR, modifiers);
      expect(panel, findsOneWidget);
      final search = find.descendant(
        of: find.byKey(const ValueKey('terminal-history-search')),
        matching: find.byType(EditableText),
      );
      expect(
        tester.widget<EditableText>(search).focusNode.hasPrimaryFocus,
        isTrue,
      );

      // 再次按快捷键收起面板并把焦点交回终端。
      await _press(tester, LogicalKeyboardKey.keyR, modifiers);
      expect(panel, findsNothing);
      expect(
        tester.widget<TerminalView>(terminal).focusNode!.hasPrimaryFocus,
        isTrue,
      );

      // 在设置 → 快捷键中展示对应条目。
      openSettingsPage(tab: SettingsTab.shortcuts);
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byKey(
            ValueKey('shortcut-edit-${AppShortcut.terminalHistory.id}'),
          ),
          matching: find.text(mac ? '⇧⌘R' : 'Ctrl + Shift + R'),
        ),
        findsOneWidget,
      );
      await closeSettingsTab(tester);
      await tester.runAsync(controller.closeAll);
      await tester.pumpAndSettle();
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.windows,
      TargetPlatform.linux,
    }),
  );
}
