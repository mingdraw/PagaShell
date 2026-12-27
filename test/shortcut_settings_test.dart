import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/settings/app_shortcuts.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/shortcut_chord.dart';
import 'package:pagashell/presentation/navigation/app_navigation.dart';
import 'package:pagashell/presentation/settings/settings_page.dart';
import 'package:pagashell/presentation/sftp/file_browser_pane.dart';

import 'support/fixture_terminal.dart';
import 'support/in_memory_binding.dart';
import 'support/in_memory_settings_repository.dart';
import 'support/settings_page_driver.dart';
import 'support/shadcn_test_app.dart';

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

  test('macOS 关闭窗格或标签沿用旧键位设置，并与终端快捷键检查冲突', () {
    const close = AppShortcut.closePaneOrTab;
    final bindings = AppShortcutBindings(TargetPlatform.macOS);
    final defaultKey = bindings.defaults(close).single;
    expect(defaultKey.keyId, LogicalKeyboardKey.keyW.keyId);
    expect(defaultKey.modifiers, ShortcutChord.meta);
    expect(bindings.issueFor(AppShortcut.docker, defaultKey)?.conflict, close);
    final custom = ShortcutChord(
      LogicalKeyboardKey.keyW.keyId,
      ShortcutChord.meta | ShortcutChord.shift,
    );
    final saved = AppShortcutBindings(TargetPlatform.macOS, {
      'close-settings': custom,
    });
    expect(saved.validOverrides()[close.id], custom);
    expect(saved.effective(close), [custom]);
    for (final platform in [TargetPlatform.linux, TargetPlatform.windows]) {
      expect(AppShortcutBindings(platform).effective(close), isEmpty);
    }
  });

  for (final platform in [
    TargetPlatform.macOS,
    TargetPlatform.windows,
    TargetPlatform.linux,
  ]) {
    test('$platform 全部默认键、别名与 SSH 工具互不冲突', () {
      final bindings = AppShortcutBindings(platform);
      final tools = AppShortcut.values.where((c) => c.isTool);
      expect(tools, hasLength(13));
      for (final command in AppShortcut.values) {
        if (!command.availableOn(platform)) continue;
        expect(bindings.issueFor(command, null), isNull, reason: command.name);
        for (final chord in bindings.effective(command)) {
          expect(
            bindings.issueFor(command, chord),
            isNull,
            reason: command.name,
          );
          if (!command.isTool) continue;
          expect(
            chord.has(ShortcutChord.alt) && chord.has(ShortcutChord.control),
            isFalse,
          );
          expect(
            chord.has(ShortcutChord.meta),
            platform == TargetPlatform.macOS,
          );
          if (platform != TargetPlatform.macOS) {
            expect(
              chord.modifiers,
              ShortcutChord.control | ShortcutChord.shift,
            );
          }
        }
      }
      expect(tools.where((c) => bindings.effective(c).isEmpty), [
        AppShortcut.inputSync,
      ]);
      expect(
        bindings
            .issueFor(
              AppShortcut.docker,
              bindings.defaults(AppShortcut.recording).single,
            )
            ?.conflict,
        AppShortcut.recording,
      );
      if (platform == TargetPlatform.macOS) {
        expect(
          bindings
              .issueFor(
                AppShortcut.recording,
                ShortcutChord(
                  LogicalKeyboardKey.keyM.keyId,
                  ShortcutChord.meta,
                ),
              )
              ?.kind,
          ShortcutIssueKind.reserved,
        );
      }
      final reserved = platform == TargetPlatform.macOS
          ? ShortcutChord(
              LogicalKeyboardKey.digit4.keyId,
              ShortcutChord.meta | ShortcutChord.shift,
            )
          : platform == TargetPlatform.linux
          ? ShortcutChord(
              LogicalKeyboardKey.keyU.keyId,
              ShortcutChord.control | ShortcutChord.shift,
            )
          : ShortcutChord(LogicalKeyboardKey.f4.keyId, ShortcutChord.alt);
      expect(
        bindings.issueFor(AppShortcut.docker, reserved)?.kind,
        ShortcutIssueKind.reserved,
      );
      expect(
        bindings
            .issueFor(
              AppShortcut.processes,
              ShortcutChord(
                LogicalKeyboardKey.keyD.keyId,
                ShortcutChord.control,
              ),
            )
            ?.kind,
        ShortcutIssueKind.reserved,
      );
    });
    test('$platform 升级保留原快捷键，显式恢复默认仍检查冲突', () {
      final old = AppShortcutBindings(platform)
          .defaults(AppShortcut.docker)
          .single;
      final loaded = AppShortcutBindings(platform, {
        AppShortcut.palette.id: old,
      }).validOverrides();
      final bindings = AppShortcutBindings(platform, loaded);
      expect(bindings.effective(AppShortcut.palette).single, same(old));
      expect(bindings.effective(AppShortcut.docker), isEmpty);
      expect(
        bindings.issueFor(AppShortcut.docker, null)?.conflict,
        AppShortcut.palette,
      );
      expect(
        bindings.issueFor(AppShortcut.firewall, old)?.conflict,
        AppShortcut.palette,
      );
      expect(
        ShortcutChord.fromJson(loaded[AppShortcut.docker.id]!.toJson())
            ?.isUnbound,
        isTrue,
      );
      expect(ShortcutChord.fromJson({'key': 0, 'modifiers': 0}), isNull);
      expect(bindings.validOverrides(), loaded);
    });
  }

  test('macOS 命令历史改用 ⇧⌘R 时保留已有的自定义快捷键', () {
    const platform = TargetPlatform.macOS;
    final occupied = ShortcutChord(
      LogicalKeyboardKey.keyR.keyId,
      ShortcutChord.meta | ShortcutChord.shift,
    );
    final loaded = AppShortcutBindings(platform, {
      AppShortcut.terminalSearch.id: occupied,
    }).validOverrides();
    final bindings = AppShortcutBindings(platform, loaded);
    expect(
      bindings.effective(AppShortcut.terminalSearch).single,
      same(occupied),
    );
    expect(bindings.effective(AppShortcut.terminalHistory), isEmpty);
    expect(
      bindings.issueFor(AppShortcut.terminalHistory, null)?.conflict,
      AppShortcut.terminalSearch,
    );

    final custom = AppShortcutBindings(platform, {
      AppShortcut.terminalHistory.id: ShortcutChord(
        LogicalKeyboardKey.keyR.keyId,
        ShortcutChord.meta,
      ),
    }).validOverrides();
    expect(
      AppShortcutBindings(platform, custom).label(AppShortcut.terminalHistory),
      '⌘R',
    );
  });

  testWidgets('SSH 工具可搜索、清除、重新绑定及恢复，弹窗不会触发工具', (tester) async {
    tester.view.physicalSize = const Size(1080, 780);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final repo = InMemorySettingsRepository();
    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(settingsRepository: repo),
        platform: TargetPlatform.windows,
      ),
    );
    await tester.pumpAndSettle();
    openSettingsPage(tab: SettingsTab.shortcuts);
    await tester.pumpAndSettle();
    final search = find.byKey(const ValueKey('shortcut-reference-search'));
    await tester.enterText(search, 'SSH 工具');
    await tester.pumpAndSettle();
    for (final command in AppShortcut.values.where((c) => c.isTool)) {
      expect(
        find.byKey(ValueKey('shortcut-edit-${command.id}')),
        findsOneWidget,
      );
    }
    await tester.enterText(search, '定时任务');
    await tester.pumpAndSettle();
    final edit = find.byKey(const ValueKey('shortcut-edit-terminal-crontab'));
    final save = find.byKey(const ValueKey('shortcut-save'));
    await tester.tap(edit);
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altRight);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyQ, character: '@');
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altRight);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(find.text('此组合键已由系统或其他内置操作保留。'), findsOneWidget);
    await _press(tester, LogicalKeyboardKey.keyP, [
      LogicalKeyboardKey.controlLeft,
      LogicalKeyboardKey.shiftLeft,
    ]);
    expect(find.text('此组合键已分配给「进程管理」。'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('shortcut-unbind')));
    await tester.pumpAndSettle();
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(repo.shortcutOverrides['terminal-crontab']?.isUnbound, isTrue);
    expect(
      find.descendant(of: edit, matching: find.text('未绑定')),
      findsOneWidget,
    );
    await tester.tap(edit);
    await tester.pumpAndSettle();
    await _press(tester, LogicalKeyboardKey.f8);
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: edit, matching: find.text('F8')),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const ValueKey('shortcut-reset-terminal-crontab')),
    );
    await tester.pumpAndSettle();
    expect(repo.shortcutOverrides, isEmpty);
    expect(
      find.descendant(of: edit, matching: find.text('Ctrl + Shift + Y')),
      findsOneWidget,
    );
  }, variant: const TargetPlatformVariant({TargetPlatform.windows}));

  testWidgets(
    '快捷键独立设置、录制冲突、立即生效及恢复',
    (tester) async {
      tester.view.physicalSize = const Size(1020, 600);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final platform = defaultTargetPlatform;
      final mac = platform == TargetPlatform.macOS;
      final primary = mac
          ? LogicalKeyboardKey.metaLeft
          : LogicalKeyboardKey.controlLeft;
      final defaults = [primary, if (!mac) LogicalKeyboardKey.shiftLeft];
      final repo = InMemorySettingsRepository();
      await tester.pumpWidget(
        PagaShellApp(
          binding: InMemoryBinding(settingsRepository: repo),
          platform: platform,
        ),
      );
      await tester.pumpAndSettle();

      openSettingsPage();
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('shortcut-reference-search')),
        findsNothing,
      );
      await tapSettingsNav(tester, SettingsTab.shortcuts);

      for (final (command, keys) in [
        (AppShortcut.nextTab, mac ? '⌃⇥' : 'Ctrl + Tab'),
        (AppShortcut.previousTab, mac ? '⌃⇧⇥' : 'Ctrl + Shift + Tab'),
        (AppShortcut.paneZoom, mac ? '⇧⌘↩' : 'Ctrl + Shift + Enter'),
        (AppShortcut.desktopFullscreen, mac ? '⌃⌥↩' : 'Ctrl + Alt + Enter'),
      ]) {
        expect(
          find.descendant(
            of: find.byKey(ValueKey('shortcut-edit-${command.id}')),
            matching: find.text(keys),
          ),
          findsOneWidget,
        );
      }

      final edit = find.byKey(const ValueKey('shortcut-edit-palette'));
      final save = find.byKey(const ValueKey('shortcut-save'));
      await tester.tap(edit);
      await tester.pumpAndSettle();
      await _press(
        tester,
        mac ? LogicalKeyboardKey.keyQ : LogicalKeyboardKey.f4,
        [mac ? LogicalKeyboardKey.metaLeft : LogicalKeyboardKey.altLeft],
      );
      expect(find.text('此组合键已由系统或其他内置操作保留。'), findsOneWidget);
      await _press(tester, LogicalKeyboardKey.keyN, defaults);
      expect(find.text('此组合键已分配给「新建服务」。'), findsOneWidget);
      expect(find.text('修改快捷键'), findsOneWidget);
      expect(repo.shortcutOverrides, isEmpty);
      await _press(tester, LogicalKeyboardKey.escape);
      expect(find.text('修改快捷键'), findsNothing);

      await tester.tap(edit);
      await tester.pumpAndSettle();
      await _press(tester, LogicalKeyboardKey.arrowLeft, [primary]);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('shortcut-capture')),
          matching: find.text(mac ? '⌘←' : 'Ctrl + Arrow Left'),
        ),
        findsOneWidget,
      );
      await _press(tester, LogicalKeyboardKey.f8);
      await tester.tap(save);
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: edit, matching: find.text('F8')),
        findsOneWidget,
      );
      expect(
        repo.shortcutOverrides['palette']?.keyId,
        LogicalKeyboardKey.f8.keyId,
      );

      await closeSettingsTab(tester);
      expect(find.text('F8'), findsOneWidget);
      await _press(tester, LogicalKeyboardKey.keyK, defaults);
      expect(Get.isDialogOpen, isFalse);
      await _press(tester, LogicalKeyboardKey.f8);
      expect(Get.isDialogOpen, isTrue);
      expect(find.text('输入服务名称 / 地址，回车连接…'), findsWidgets);
      AppNavigation.closeDialog<void>();
      await tester.pumpAndSettle();

      openSettingsPage(tab: SettingsTab.shortcuts);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('shortcut-reset-palette')));
      await tester.pumpAndSettle();
      expect(repo.shortcutOverrides, isEmpty);

      await tester.tap(edit);
      await tester.pumpAndSettle();
      await _press(tester, LogicalKeyboardKey.f8);
      await tester.tap(save);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('shortcut-reset-all')));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const ValueKey('shortcut-confirm-reset-all')),
      );
      await tester.pumpAndSettle();
      expect(repo.shortcutOverrides, isEmpty);
      expect(
        find.descendant(
          of: edit,
          matching: find.text(mac ? '⌘K' : 'Ctrl + Shift + K'),
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.windows,
      TargetPlatform.linux,
    }),
  );

  testWidgets(
    '现有终端即时更新查找和粘贴键位，释放旧组合',
    (tester) async {
      final output = <String>[];
      final terminal = Terminal()..onOutput = output.add;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        return call.method == 'Clipboard.getData'
            ? {'text': 'clipboard payload'}
            : null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await tester.pumpWidget(PagaShellApp(binding: InMemoryBinding()));
      await tester.pumpAndSettle();
      final sessions = Get.find<SessionController>();
      sessions.sessions.add(
        Session(
          id: 'shortcut-terminal',
          host: const Host(
            id: 'shortcut-host',
            name: 'Test SSH',
            hostname: 'host.test',
          ),
          phase: SessionPhase.ready,
          terminal: terminal,
        ),
      );
      sessions.activate('shortcut-terminal');
      await tester.pumpAndSettle();

      final settings = Get.find<SettingsController>();
      await settings.updateShortcut(
        AppShortcut.terminalSearch,
        ShortcutChord(LogicalKeyboardKey.f6.keyId, 0),
      );
      await settings.updateShortcut(
        AppShortcut.terminalPaste,
        ShortcutChord(LogicalKeyboardKey.f8.keyId, 0),
      );
      await tester.pumpAndSettle();

      _focusTerminal(tester);
      await tester.pumpAndSettle();
      final modifiers = defaultTargetPlatform == TargetPlatform.macOS
          ? [LogicalKeyboardKey.metaLeft]
          : [LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.shiftLeft];
      final search = find.byKey(const ValueKey('terminal-find-input'));
      await _press(tester, LogicalKeyboardKey.keyF, modifiers);
      expect(search, findsNothing);
      await _press(tester, LogicalKeyboardKey.f6);
      expect(search, findsOneWidget);
      await _press(tester, LogicalKeyboardKey.escape);
      expect(search, findsNothing);

      await _press(tester, LogicalKeyboardKey.keyV, modifiers);
      expect(output, isNot(contains('clipboard payload')));
      output.clear();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.f8);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.f8);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.f8);
      await tester.pumpAndSettle();
      expect(output, ['clipboard payload']);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.macOS,
      TargetPlatform.windows,
    }),
  );

  testWidgets('文件窗格仅用新键位打开路径编辑并选中当前目录', (tester) async {
    final settings = Get.put(
      SettingsController(repository: InMemorySettingsRepository()),
    );
    await settings.updateShortcut(
      AppShortcut.filePath,
      ShortcutChord(LogicalKeyboardKey.f6.keyId, 0),
    );
    await tester.pumpWidget(
      ShadcnTestApp(
        home: FileBrowserPane(
          sessionId: 'file-shortcut',
          side: FileBrowserSide.local,
          cwd: '/work',
          entries: const [
            FileBrowserEntry(
              name: 'file',
              path: '/work/file',
              isDir: false,
              size: 1,
            ),
          ],
          loading: false,
          error: null,
          onNavigate: (_) {},
          onRefresh: () {},
          onOpen: (_) {},
          onTransfer: (_) {},
          onDrop: (_, _) {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('sftp-local-row-/work/file')));
    await tester.pumpAndSettle();
    await _press(tester, LogicalKeyboardKey.keyL, [
      LogicalKeyboardKey.metaLeft,
    ]);
    expect(find.byType(EditableText), findsNothing);
    await _press(tester, LogicalKeyboardKey.f6);
    final input = tester.widget<EditableText>(find.byType(EditableText));
    expect(input.focusNode.hasFocus, isTrue);
    expect(
      input.controller.selection.textInside(input.controller.text),
      '/work',
    );
  }, variant: const TargetPlatformVariant({TargetPlatform.macOS}));

  test('Windows 文件快捷方式不使用 Win 徽标键', () {
    const bindings = AppShortcutBindings(TargetPlatform.windows);
    final pathChords = bindings.effective(AppShortcut.filePath);
    final searchChords = bindings.effective(AppShortcut.fileSearch);
    expect(pathChords.any((chord) => chord.has(ShortcutChord.meta)), isFalse);
    expect(searchChords.any((chord) => chord.has(ShortcutChord.meta)), isFalse);
    expect(
      pathChords.any(
        (chord) =>
            chord.keyId == LogicalKeyboardKey.keyD.keyId &&
            chord.modifiers == ShortcutChord.alt,
      ),
      isTrue,
    );
  });
}

void _focusTerminal(WidgetTester tester) => tester
    .widget<TerminalView>(find.byType(TerminalView))
    .focusNode!
    .requestFocus();
