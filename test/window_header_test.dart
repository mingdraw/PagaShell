import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/presentation/configuration/configuration_transfer_dialog.dart';
import 'package:pagashell/presentation/shell/widgets/sidebar.dart';
import 'package:pagashell/presentation/shell/widgets/window_controls.dart';
import 'package:pagashell/presentation/shell/widgets/workspace.dart';
import 'package:pagashell/presentation/theme/app_theme.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'support/fake_app_window.dart';
import 'support/in_memory_binding.dart';
import 'support/shadcn_test_app.dart';

void main() {
  tearDown(Get.reset);

  Future<void> pumpApp(
    WidgetTester tester,
    TargetPlatform platform, {
    FakeAppWindow? appWindow,
  }) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(appWindow: appWindow),
        platform: platform,
      ),
    );
    await tester.pumpAndSettle();
    appWindow?.calls.remove(
      'isMaximized',
    ); // Startup snapshot, before user interaction.
    addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));
  }

  Finder captionButton(String label) => find.byWidgetPredicate(
    (widget) => widget is Semantics && widget.properties.label == label,
  );

  Finder minimizeGlyph(TargetPlatform platform) =>
      platform == TargetPlatform.windows
      ? find.descendant(
          of: captionButton('最小化'),
          matching: find.byType(CustomPaint),
        )
      : find.descendant(
          of: find.byType(WindowButtons),
          matching: findAppIcon(AppIcons.minus),
        );

  for (final platform in [
    TargetPlatform.macOS,
    TargetPlatform.windows,
    TargetPlatform.linux,
  ]) {
    testWidgets('$platform 导入导出紧跟左侧栏开关，设置在 Agent 右边，按钮不触发拖窗', (tester) async {
      final calls = <String>[];
      final appWindow = FakeAppWindow();
      const nativeChannel = MethodChannel('pagashell/window');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        nativeChannel,
        (call) async {
          calls.add(call.method);
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          nativeChannel,
          null,
        ),
      );
      await pumpApp(tester, platform, appWindow: appWindow);
      final sidebarToggle = find.byKey(const ValueKey('sidebar-toggle'));
      final settingsButton = find.byKey(const ValueKey('app-settings-button'));
      final importButton = find.byKey(const ValueKey('import-configuration'));
      final exportButton = find.byKey(const ValueKey('export-configuration'));
      final agentButton = find.byKey(const ValueKey('agent-toggle'));
      final agentBounds = tester.getRect(agentButton);
      final settingsBounds = tester.getRect(settingsButton);
      final leftButtons = [sidebarToggle, importButton, exportButton];
      final leftBounds = leftButtons.map(tester.getRect).toList();
      final leftToolbarTop = platform == TargetPlatform.linux ? 4 : 0;
      for (final bounds in leftBounds) {
        expect(bounds.top, leftToolbarTop);
      }
      final rightToolbarTop = platform == TargetPlatform.windows ? 0 : 4;
      expect(agentBounds.top, rightToolbarTop);
      expect(settingsBounds.top, rightToolbarTop);
      expect(
        leftBounds.first.left,
        platform == TargetPlatform.macOS ? AppTheme.macWindowControlsWidth : 0,
      );
      for (var i = 1; i < leftBounds.length; i++) {
        expect(leftBounds[i].left, leftBounds[i - 1].right);
      }
      for (final button in [importButton, exportButton, settingsButton]) {
        expect(button, findsOneWidget);
        expect(tester.getSize(button), agentBounds.size);
        expect(
          tester.getRect(button).bottom,
          lessThanOrEqualTo(AppTheme.windowHeaderHeight),
        );
        await tester.drag(button, const Offset(40, 0));
      }
      expect(agentBounds.right, settingsBounds.left);
      expect(settingsBounds.right, switch (platform) {
        TargetPlatform.macOS => 1280,
        TargetPlatform.windows => 1280 - 46 * 3,
        _ => 1280 - 44 * 3,
      });
      await tester.pumpAndSettle();
      expect(calls, isEmpty);
      expect(appWindow.calls, isEmpty);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      final headerBlank = Offset(
        tester.getCenter(find.byType(Workspace)).dx,
        1,
      );
      await mouse.addPointer(location: headerBlank);
      addTearDown(mouse.removePointer);
      for (final entry in {
        settingsButton: '设置',
        importButton: '导入配置',
        exportButton: '导出配置',
      }.entries) {
        final iconButton = find.descendant(
          of: entry.key,
          matching: find.byType(shadcn.GhostButton),
        );
        expect(iconButton, findsOneWidget);
        await mouse.moveTo(tester.getCenter(entry.key));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 600));
        await tester.pump(const Duration(milliseconds: 250));
        expect(find.byType(shadcn.TooltipContainer), findsOneWidget);
        expect(find.text(entry.value), findsOneWidget);
        await mouse.moveTo(headerBlank);
        await tester.pumpAndSettle();
      }
      await tester.tap(exportButton);
      await tester.pumpAndSettle();
      expect(find.byType(ConfigurationTransferDialog), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      await tester.tap(sidebarToggle);
      await tester.pumpAndSettle();
      for (final button in [...leftButtons, settingsButton]) {
        expect(button.hitTestable(), findsOneWidget);
      }
      expect(leftButtons.map(tester.getRect), orderedEquals(leftBounds));
      expect(tester.getRect(settingsButton), settingsBounds);
      await tester.tap(sidebarToggle);
      await tester.pumpAndSettle();
      await tester.tap(agentButton);
      await tester.pumpAndSettle();
      expect(tester.getRect(agentButton), agentBounds);
      for (final button in [...leftButtons, settingsButton]) {
        expect(button.hitTestable(), findsOneWidget);
      }
      expect(leftButtons.map(tester.getRect), orderedEquals(leftBounds));
      expect(tester.getRect(settingsButton), settingsBounds);
      expect(tester.takeException(), isNull);
    });

    testWidgets('$platform 侧栏开关平滑渐变，连续切换不重建且配置按钮避让标签', (tester) async {
      await pumpApp(tester, platform);
      final sessions = Get.find<SessionController>();
      sessions.sessions.add(
        Session(
          id: 'animated-sidebar',
          host: const Host(id: 'animated', name: 'Header', hostname: 'test'),
          phase: SessionPhase.failed,
          error: 'fixture',
        ),
      );
      sessions.activate('animated-sidebar');
      await tester.pumpAndSettle();
      final toggle = find.byKey(const ValueKey('sidebar-toggle'));
      final exportButton = find.byKey(const ValueKey('export-configuration'));
      final sessionList = findAppIconButton('会话列表');
      final fill = find.byKey(const ValueKey('sidebar-toggle-fill'));
      final fade = find.descendant(
        of: fill,
        matching: find.byType(FadeTransition),
      );
      double opacity() => tester.widget<FadeTransition>(fade).opacity.value;
      final fillState = tester.state(fill);
      final fixedLeft = platform == TargetPlatform.macOS
          ? AppTheme.macWindowControlsWidth
          : 0.0;
      expect(tester.getRect(toggle).left, fixedLeft);
      expect(opacity(), 0);
      for (final expanded in [false, true]) {
        await tester.tap(toggle);
        await tester.pump();
        await tester.pump(AppTheme.sidebarTransitionDuration ~/ 2);
        final moving = tester.getRect(toggle);
        expect(moving.left, fixedLeft);
        expect(opacity(), greaterThan(0));
        expect(opacity(), lessThan(1));
        expect(tester.state(fill), same(fillState));
        final exportRight = tester.getRect(exportButton).right;
        expect(
          tester.getRect(sessionList).left,
          greaterThanOrEqualTo(exportRight - 0.5),
        );
        expect(
          tester.getRect(find.byType(shadcn.KeyedTabItem<String>)).left,
          greaterThanOrEqualTo(exportRight - 0.5),
        );
        await tester.pumpAndSettle();
        expect(opacity(), expanded ? 0 : 1);
        expect(tester.getRect(toggle).left, fixedLeft);
      }
      await tester.tap(toggle);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 80));
      final reversingOpacity = opacity();
      await tester.tap(toggle);
      await tester.pump();
      expect(opacity(), closeTo(reversingOpacity, 0.001));
      expect(tester.getRect(toggle).left, fixedLeft);
      await tester.pumpAndSettle();
      expect(opacity(), 0);
      expect(tester.state(fill), same(fillState));
      expect(tester.takeException(), isNull);
    });

    testWidgets('$platform 工作区铺满右侧，无标题栏状态栏，首尾标签不重建侧栏', (tester) async {
      await pumpApp(tester, platform);
      final sidebarState = tester.state(find.byType(Sidebar));
      final sessions = Get.find<SessionController>();
      final toggle = find.byKey(const ValueKey('sidebar-toggle'));
      final isMac = platform == TargetPlatform.macOS;
      for (final width in [800.0, 1280.0]) {
        tester.view.physicalSize = Size(width, 800);
        for (final hasSession in [false, true]) {
          if (hasSession) {
            sessions.sessions.add(
              Session(
                id: 'session',
                host: const Host(
                  id: 'h',
                  name: 'test-session',
                  hostname: 'test',
                ),
                phase: SessionPhase.failed,
                error: 'fixture',
              ),
            );
            sessions.activeSessionId.value = 'session';
          }
          await tester.pumpAndSettle();
          expect(find.text('PagaShell'), findsNothing);
          expect(findAppIconButton('快速连接'), findsNothing);
          final pane = find.byType(shadcn.TabPane<String>);
          expect(pane, findsOneWidget);
          expect(tester.widget<shadcn.TabPane<String>>(pane).barHeight, isNull);
          final theme = shadcn.Theme.of(tester.element(pane));
          final defaultHeight =
              theme.density.baseContainerPadding * theme.scaling * 2;
          expect(defaultHeight, lessThan(44));
          final content = tester.widget<shadcn.TabPane<String>>(pane).child;
          final contentContainer = tester.widget<shadcn.OutlinedContainer>(
            find
                .ancestor(
                  of: find.byWidget(content),
                  matching: find.byType(shadcn.OutlinedContainer),
                )
                .first,
          );
          expect(contentContainer.theme?.borderWidth, isNull);
          expect(contentContainer.theme?.borderStyle, isNull);
          expect(tester.widget<shadcn.TabPane<String>>(pane).border, isNull);
          expect(
            contentContainer.theme?.borderRadius,
            AppTheme.sessionPaneRadius(tester.element(pane)),
          );
          final radius = contentContainer.theme!.borderRadius! as BorderRadius;
          expect(radius.topLeft, radius.topRight);
          expect(radius.bottomLeft, radius.topLeft);
          expect(radius.bottomRight, radius.topLeft);
          expect(
            radius.topLeft,
            Radius.circular(
              isMac ? AppTheme.macSessionPaneRadius : theme.radiusLg,
            ),
          );
          expect(
            find.ancestor(of: pane, matching: find.byType(OverflowBox)),
            findsNothing,
          );
          final contentBounds = tester.getRect(find.byWidget(content));
          expect(contentBounds.left, AppTheme.sidebarWidth + theme.scaling);
          expect(contentBounds.right, width - theme.scaling);
          expect(contentBounds.bottom, 800 - theme.scaling);
          expect(
            tester.getTopLeft(find.byWidget(content)).dy,
            closeTo(defaultHeight + AppTheme.sessionPaneTopMargin, 1),
          );
          expect(toggle, findsOneWidget);
          final workspace = find.byType(Workspace);
          expect(
            tester.getTopLeft(workspace),
            const Offset(AppTheme.sidebarWidth, 0),
          );
          expect(
            tester.getSize(workspace),
            Size(width - AppTheme.sidebarWidth, 800),
          );
          final viewport = find.byKey(const ValueKey('sidebar-viewport'));
          expect(tester.getTopLeft(viewport).dy, 0);
          expect(tester.getSize(viewport).height, 800);
          final toolbarTop = platform == TargetPlatform.linux ? 4 : 0;
          final toolbarCenter = toolbarTop + defaultHeight / 2;
          expect(tester.getCenter(toggle).dy, closeTo(toolbarCenter, 0.5));
          expect(tester.state(find.byType(Sidebar)), same(sidebarState));
          expect(
            find.ancestor(of: toggle, matching: find.byType(WindowDragArea)),
            findsNothing,
          );
          if (isMac) {
            expect(find.byType(WindowButtons), findsNothing);
            expect(
              tester.getTopLeft(toggle).dx,
              greaterThanOrEqualTo(AppTheme.macWindowControlsWidth),
            );
          } else {
            expect(find.byType(WindowButtons), findsOneWidget);
            expect(tester.getTopRight(find.byType(WindowButtons)).dx, width);
            expect(
              tester.getCenter(minimizeGlyph(platform)).dy,
              closeTo(toolbarCenter, 0.5),
            );
          }
          if (hasSession) {
            final tab = find.byType(shadcn.KeyedTabItem<String>);
            expect(tester.getTopLeft(tab).dy, 4);
            expect(
              tester.getTopLeft(tab).dx,
              greaterThanOrEqualTo(
                tester.getTopLeft(find.byType(Workspace)).dx,
              ),
            );
            expect(tester.getSize(tab).height, defaultHeight);
            await sessions.closeActive();
            await tester.pumpAndSettle();
            expect(tester.state(find.byType(Sidebar)), same(sidebarState));
          }
          expect(tester.takeException(), isNull);
        }
      }
    });

    testWidgets('$platform 两侧收起后的展开入口贴边并避让窗口按钮', (tester) async {
      await pumpApp(tester, platform);
      final sessions = Get.find<SessionController>();
      sessions.sessions.add(
        Session(
          id: 'header',
          host: const Host(id: 'header', name: 'Header', hostname: 'test'),
          phase: SessionPhase.failed,
          error: 'fixture',
        ),
      );
      sessions.activate('header');
      await tester.pumpAndSettle();
      await tester.tap(findAppIconButton('隐藏侧边栏'));
      await tester.pumpAndSettle();
      for (final width in [800.0, 1280.0]) {
        tester.view.physicalSize = Size(width, 800);
        await tester.pumpAndSettle();
        final leftToggle = tester.getRect(
          find.byKey(const ValueKey('sidebar-toggle')),
        );
        final agentToggleFinder = find.byKey(const ValueKey('agent-toggle'));
        final agentToggle = tester.getRect(agentToggleFinder);
        final settingsButton = tester.getRect(
          find.byKey(const ValueKey('app-settings-button')),
        );
        final exportButton = tester.getRect(
          find.byKey(const ValueKey('export-configuration')),
        );
        expect(
          leftToggle.left,
          platform == TargetPlatform.macOS
              ? AppTheme.macWindowControlsWidth
              : 0,
        );
        expect(leftToggle.top, platform == TargetPlatform.linux ? 4 : 0);
        expect(agentToggle.top, platform == TargetPlatform.windows ? 0 : 4);
        expect(
          find.descendant(
            of: agentToggleFinder,
            matching: findAppIcon(AppIcons.bot),
          ),
          findsOneWidget,
        );
        expect(agentToggle.right, settingsButton.left);
        if (platform == TargetPlatform.macOS) {
          expect(settingsButton.right, width);
          expect(find.byType(WindowButtons), findsNothing);
        } else {
          final windowButtons = tester.getRect(find.byType(WindowButtons));
          expect(windowButtons.right, width);
          expect(settingsButton.right, windowButtons.left);
          expect(
            tester.getCenter(minimizeGlyph(platform)).dy,
            agentToggle.center.dy,
          );
        }
        final tab = find.byType(shadcn.KeyedTabItem<String>);
        final dragArea = find.descendant(
          of: find.byType(shadcn.TabPane<String>),
          matching: find.byType(WindowDragArea),
        );
        expect(
          tester.getRect(tab).left,
          greaterThanOrEqualTo(exportButton.right),
        );
        expect(tester.getRect(tab).right, lessThanOrEqualTo(agentToggle.left));
        expect(findAppIconButton('显示侧边栏').hitTestable(), findsOneWidget);
        expect(findAppIconButton('AI Agent').hitTestable(), findsOneWidget);
        for (final label in ['收起 Agent', 'AI Agent']) {
          await tester.tap(agentToggleFinder);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 30));
          expect(
            tester.getRect(dragArea).right,
            lessThanOrEqualTo(agentToggle.left + 0.5),
          );
          await tester.pumpAndSettle();
          expect(findAppIconButton(label).hitTestable(), findsOneWidget);
        }
        expect(tester.takeException(), isNull);
      }
    });
  }

  testWidgets('系统减少动画时侧栏开关立即切换，无过渡残留', (tester) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue =
        const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await pumpApp(tester, TargetPlatform.macOS);
    final toggle = find.byKey(const ValueKey('sidebar-toggle'));
    final expandedLeft = tester.getRect(toggle).left;
    final fade = find.descendant(
      of: find.byKey(const ValueKey('sidebar-toggle-fill')),
      matching: find.byType(FadeTransition),
    );
    for (final expanded in [false, true]) {
      await tester.tap(toggle);
      await tester.pump();
      expect(
        tester.widget<FadeTransition>(fade).opacity.value,
        expanded ? 0 : 1,
      );
      expect(
        tester.getRect(toggle).left,
        expanded ? expandedLeft : AppTheme.macWindowControlsWidth,
      );
    }
    expect(tester.takeException(), isNull);
  });

  for (final platform in [
    TargetPlatform.macOS,
    TargetPlatform.windows,
    TargetPlatform.linux,
  ]) {
    testWidgets('$platform 拖动标签只调整顺序，空白区域仍可拖动窗口', (tester) async {
      final calls = <String>[];
      final appWindow = FakeAppWindow();
      const nativeChannel = MethodChannel('pagashell/window');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        nativeChannel,
        (call) async {
          calls.add(call.method);
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          nativeChannel,
          null,
        ),
      );
      await pumpApp(tester, platform, appWindow: appWindow);
      final controller = Get.find<SessionController>();
      controller.sessions.assignAll([
        for (final name in ['Alpha', 'Beta', 'Gamma'])
          Session(
            id: name,
            host: Host(id: name, name: name, hostname: 'fixture.invalid'),
            phase: SessionPhase.failed,
            error: 'fixture',
          ),
      ]);
      controller.activate('Beta');
      await tester.pumpAndSettle();

      Finder tab(String id) => find.byWidgetPredicate(
        (widget) =>
            widget is shadcn.KeyedTabItem<String> && widget.tabKey == id,
      );
      expect(
        find.ancestor(of: tab('Alpha'), matching: find.byType(WindowDragArea)),
        findsNothing,
      );
      final source = tester.getRect(tab('Alpha'));
      final target = tester.getRect(tab('Gamma'));
      calls.clear();
      appWindow.calls.clear();
      final gesture = await tester.startGesture(
        source.centerLeft + const Offset(32, 0),
        kind: PointerDeviceKind.mouse,
      );
      await gesture.moveBy(const Offset(24, 0));
      await tester.pump();
      await gesture.moveTo(
        Offset(target.left + target.width * 0.75, target.center.dy),
      );
      await tester.pump(const Duration(milliseconds: 100));
      await gesture.up();
      await tester.pumpAndSettle();

      expect(controller.sessions.map((session) => session.id), [
        'Beta',
        'Gamma',
        'Alpha',
      ]);
      expect(controller.activeSessionId.value, 'Alpha');
      expect(calls, isEmpty);
      expect(appWindow.calls, isEmpty);
      calls.clear();
      appWindow.calls.clear();
      await tester.drag(find.byType(WindowDragArea).last, const Offset(40, 0));
      await tester.pumpAndSettle();
      if (platform == TargetPlatform.macOS) {
        expect(calls, ['startWindowDrag']);
        expect(appWindow.calls, isEmpty);
      } else {
        expect(calls, isEmpty);
        expect(appWindow.calls, ['startDragging']);
      }
      calls.clear();
      appWindow.calls.clear();
      final lastTab = tester.getRect(tab('Alpha'));
      final blankEnd =
          tester.getRect(find.byType(WindowDragArea).last).left - 8;
      final blankStart = lastTab.right + 24;
      expect(blankEnd, greaterThan(blankStart));
      final blank = Offset((blankStart + blankEnd) / 2, lastTab.center.dy);
      final blankGesture = await tester.startGesture(
        blank,
        kind: PointerDeviceKind.mouse,
      );
      await blankGesture.moveBy(const Offset(24, 0));
      await tester.pump();
      await blankGesture.moveBy(const Offset(40, 0));
      await tester.pump();
      await blankGesture.up();
      await tester.pumpAndSettle();
      if (platform == TargetPlatform.macOS) {
        expect(calls, ['startWindowDrag']);
        expect(appWindow.calls, isEmpty);
      } else {
        expect(calls, isEmpty);
        expect(appWindow.calls, ['startDragging']);
      }
      calls.clear();
      appWindow.calls.clear();
      await tester.drag(findAppIconButton('关闭标签').first, const Offset(40, 0));
      await tester.dragFrom(
        tester.getCenter(find.byType(Workspace)),
        const Offset(40, 0),
      );
      await tester.pumpAndSettle();
      expect(calls, isEmpty);
      expect(appWindow.calls, isEmpty);
      expect(controller.sessions, hasLength(3));
      expect(tester.takeException(), isNull);
    });
  }

  for (final (platform, hasSessions) in [
    (TargetPlatform.macOS, false),
    (TargetPlatform.macOS, true),
    (TargetPlatform.windows, true),
    (TargetPlatform.linux, true),
  ]) {
    testWidgets(
      '${platform.name} ${hasSessions ? '有' : '无'}标签时双击中间空白与顶部留白可放大还原',
      (tester) async {
        final appWindow = FakeAppWindow();
        final nativeCalls = <String>[];
        const nativeChannel = MethodChannel('pagashell/window');
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          nativeChannel,
          (call) async {
            nativeCalls.add(call.method);
            return null;
          },
        );
        addTearDown(() {
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            nativeChannel,
            null,
          );
        });
        await pumpApp(tester, platform, appWindow: appWindow);
        final controller = Get.find<SessionController>();
        if (hasSessions) {
          controller.sessions.assignAll([
            for (final name in ['Alpha', 'Beta'])
              Session(
                id: name,
                host: Host(id: name, name: name, hostname: 'fixture.invalid'),
                phase: SessionPhase.failed,
                error: 'fixture',
              ),
          ]);
          controller.activate('Beta');
          await tester.pumpAndSettle();
        }
        appWindow.calls.clear();
        nativeCalls.clear();

        Future<void> doubleTapAt(Offset position) async {
          await tester.tapAt(position);
          await tester.pump(const Duration(milliseconds: 100));
          await tester.tapAt(position);
          await tester.pumpAndSettle();
        }

        final trailing = tester.getRect(find.byType(WindowDragArea).last);
        final pane = tester.getRect(find.byType(shadcn.TabPane<String>));
        final blank = Offset(trailing.left - 40, trailing.center.dy);
        final topMargin = Offset(
          blank.dx,
          pane.top - AppTheme.sessionPaneTopMargin / 2,
        );
        for (final position in [blank, topMargin, trailing.center]) {
          await doubleTapAt(position);
          expect(appWindow.calls, ['isMaximized', 'maximize']);
          expect(appWindow.maximized, isTrue);
          appWindow.calls.clear();
          await doubleTapAt(position);
          expect(appWindow.calls, ['isMaximized', 'unmaximize']);
          expect(appWindow.maximized, isFalse);
          appWindow.calls.clear();
        }

        if (hasSessions) {
          final tab = find.byWidgetPredicate(
            (widget) =>
                widget is shadcn.KeyedTabItem<String> &&
                widget.tabKey == 'Alpha',
          );
          await doubleTapAt(
            tester.getRect(tab).centerLeft + const Offset(32, 0),
          );
          expect(controller.activeSessionId.value, 'Alpha');
          expect(controller.sessions, hasLength(2));
        }
        await doubleTapAt(tester.getCenter(find.byType(Workspace)));
        expect(appWindow.calls, isEmpty);
        expect(nativeCalls, isEmpty);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets('Windows 窗口按钮调用原生操作，空白可拖动及双击缩放，交互按钮不触发拖动', (tester) async {
    final appWindow = FakeAppWindow();
    await pumpApp(tester, TargetPlatform.windows, appWindow: appWindow);
    final toolbarBottom = tester
        .getRect(find.byKey(const ValueKey('app-settings-button')))
        .bottom;
    Offset nearTop(String label) {
      final bounds = tester.getRect(captionButton(label));
      expect(bounds.top, 0);
      expect(bounds.bottom, toolbarBottom);
      return bounds.topCenter + const Offset(0, 1);
    }

    appWindow.calls.clear();
    await tester.tapAt(nearTop('最小化'));
    await tester.tapAt(nearTop('最大化'));
    await tester.pumpAndSettle();
    await tester.tapAt(nearTop('还原'));
    await tester.tapAt(nearTop('关闭'));
    await tester.pumpAndSettle();
    expect(appWindow.calls, [
      'minimize',
      'isMaximized',
      'maximize',
      'isMaximized',
      'unmaximize',
      'close',
    ]);
    appWindow.calls.clear();
    await tester.tap(findAppIconButton('隐藏侧边栏'));
    await tester.pumpAndSettle();
    expect(appWindow.calls, isEmpty);
    final dragArea = find.byType(WindowDragArea).last;
    await tester.drag(dragArea, const Offset(40, 0));
    await tester.pumpAndSettle();
    expect(appWindow.calls, ['startDragging']);
    appWindow.calls.clear();
    await tester.tap(dragArea);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(dragArea);
    await tester.pumpAndSettle();
    expect(appWindow.calls, ['isMaximized', 'maximize']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Windows 最大化按钮上报逻辑坐标，跟随系统状态和窗口尺寸', (tester) async {
    final window = FakeAppWindow()..maximized = true;
    await pumpApp(tester, TargetPlatform.windows, appWindow: window);

    void expectBounds(Finder button) {
      final rect = tester.getRect(button);
      final bounds = window.maximizeButtonBounds!;
      expect(rect.top, 0);
      expect(rect.width, 46);
      expect(
        Rect.fromLTWH(bounds.left, bounds.top, bounds.width, bounds.height),
        rect,
      );
    }

    expect(captionButton('最大化'), findsNothing);
    expectBounds(captionButton('还原'));
    window.emitMaximized(false);
    await tester.pump();
    expect(captionButton('还原'), findsNothing);
    expectBounds(captionButton('最大化'));

    final previous = window.maximizeButtonBounds;
    tester.view.devicePixelRatio = 1.25;
    await tester.pumpAndSettle();
    expectBounds(captionButton('最大化'));
    expect(window.maximizeButtonBounds, isNot(previous));

    await tester.pumpWidget(const SizedBox.shrink());
    expect(window.maximizeButtonBounds, isNull);
  });
}
