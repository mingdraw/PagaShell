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
