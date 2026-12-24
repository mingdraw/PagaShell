import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/session/recording_library.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/presentation/shell/widgets/sidebar.dart';
import 'package:pagashell/presentation/shell/widgets/window_controls.dart';
import 'package:pagashell/presentation/shell/widgets/workspace.dart';
import 'package:pagashell/presentation/theme/app_theme.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'support/fake_app_window.dart';
import 'support/fake_terminal_tools.dart';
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
    testWidgets('$platform 转发和代理紧跟左侧栏开关，设置在 Agent 右边，按钮不触发拖窗', (tester) async {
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
      calls.remove('revealContent'); // Startup reveal, before user interaction.
      final sidebarToggle = find.byKey(const ValueKey('sidebar-toggle'));
      final settingsButton = find.byKey(const ValueKey('app-settings-button'));
      expect(find.byKey(const ValueKey('import-configuration')), findsNothing);
      expect(find.byKey(const ValueKey('export-configuration')), findsNothing);
      final forward = find.byKey(
        const ValueKey('global-forward-header-button'),
      );
      final x11 = find.byKey(const ValueKey('global-x11-header-button'));
      final proxy = find.byKey(const ValueKey('global-proxy-header-button'));
      final deploy = find.byKey(
        const ValueKey('global-public-key-deploy-header-button'),
      );
      final agentButton = find.byKey(const ValueKey('agent-toggle'));
      final codeButton = find.byKey(const ValueKey('open-code-projects'));
      final transferButton = find.byKey(const ValueKey('open-file-transfer'));
      final workbench = find.byKey(const ValueKey('open-workbench'));
      final workbenchBounds = tester.getRect(workbench);
      expect(
        workbenchBounds,
        const Rect.fromLTWH(
          AppTheme.sidebarWidth,
          AppTheme.sessionPaneTopMargin,
          AppTheme.workbenchTabWidth,
          AppTheme.sessionTabBarHeight,
        ),
      );
      final agentBounds = tester.getRect(agentButton);
      final codeBounds = tester.getRect(codeButton);
      final transferBounds = tester.getRect(transferButton);
      final settingsBounds = tester.getRect(settingsButton);
      final leftButtons = [sidebarToggle, forward, x11, proxy, deploy];
      final leftBounds = leftButtons.map(tester.getRect).toList();
      for (final bounds in [
        ...leftBounds,
        agentBounds,
        codeBounds,
        transferBounds,
        settingsBounds,
      ]) {
        expect(bounds.top, 4);
        expect(bounds.size, const Size.square(28));
      }
      expect(
        leftBounds.first.left,
        platform == TargetPlatform.macOS ? AppTheme.macWindowControlsWidth : 0,
      );
      for (var i = 1; i < leftBounds.length; i++) {
        expect(leftBounds[i].left, leftBounds[i - 1].right);
      }
      for (final button in [
        forward,
        x11,
        proxy,
        deploy,
        workbench,
        codeButton,
        transferButton,
        settingsButton,
      ]) {
        expect(button, findsOneWidget);
        await tester.drag(button, const Offset(40, 0));
      }
      expect(agentBounds.right, codeBounds.left);
      expect(codeBounds.right, transferBounds.left);
      expect(transferBounds.right, settingsBounds.left);
      expect(settingsBounds.right, switch (platform) {
        TargetPlatform.macOS => 1280 - 4,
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
      Future<void> checkWorkbenchHover() async {
        final tab = tester.widget<shadcn.Clickable>(workbench);
        expect(tab.disableHoverEffect, isTrue);
        await mouse.moveTo(tester.getCenter(workbench));
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        await tester.pumpAndSettle();
        expect(tester.getRect(workbench), workbenchBounds);
        expect(find.byType(shadcn.TooltipContainer), findsNothing);
        expect(
          find.descendant(of: workbench, matching: find.byType(Text)),
          findsNothing,
        );
        await mouse.moveTo(headerBlank);
        await tester.pumpAndSettle();
      }

      await checkWorkbenchHover();
      for (final entry in {
        settingsButton: '设置',
        forward: '端口转发：未运行',
        x11: 'X11 转发 · 未运行',
        proxy: '动态代理：未运行',
        deploy: '免密部署',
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
        expect(
          find.widgetWithText(shadcn.TooltipContainer, entry.value),
          findsOneWidget,
        );
        await mouse.moveTo(headerBlank);
        await tester.pumpAndSettle();
      }
      await tester.tap(proxy);
      await tester.pumpAndSettle();
      await checkWorkbenchHover();
      expect(tester.getRect(workbench), workbenchBounds);
      expect(
        Get.find<SessionController>().activeSession?.kind,
        SessionKind.dynamicProxy,
      );
      final menu = findAppIconButton('会话列表');
      final menuBounds = tester.getRect(menu);
      expect(
        menuBounds.left - workbenchBounds.right,
        inInclusiveRange(
          AppTheme.workbenchTabGap,
          AppTheme.workbenchTabGap + 4,
        ),
      );
      // 旧布局中这里是 TabPane 留给圆角的空白，贴边后也应能激活首页。
      await tester.tapAt(workbenchBounds.centerLeft + const Offset(2, 0));
      await tester.pumpAndSettle();
      expect(Get.find<SessionController>().activeSessionId.value, isNull);
      expect(tester.getRect(menu), menuBounds);
      await tester.tap(sidebarToggle);
      await tester.pumpAndSettle();
      for (final button in [...leftButtons, workbench, menu, settingsButton]) {
        expect(button.hitTestable(), findsOneWidget);
      }
      final pane = find.byType(shadcn.TabPane<String>);
      final radius = AppTheme.sessionPaneRadius(tester.element(pane));
      final detached = tester.getRect(workbench);
      expect(
        detached.left - radius.bottomLeft.x,
        greaterThanOrEqualTo(leftBounds.last.right),
      );
      expect(detached.right, lessThanOrEqualTo(tester.getRect(menu).left));
      expect(tester.widget<shadcn.TabPane<String>>(pane).borderRadius, radius);
      expect(leftButtons.map(tester.getRect), orderedEquals(leftBounds));
      expect(tester.getRect(settingsButton), settingsBounds);
      await tester.tap(sidebarToggle);
      await tester.pumpAndSettle();
      expect(tester.getRect(workbench), workbenchBounds);
      expect(tester.getRect(menu), menuBounds);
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

    testWidgets('$platform 侧栏开关平滑渐变，连续切换不重建且左侧工具栏避让标签', (tester) async {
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
      final deploy = find.byKey(
        const ValueKey('global-public-key-deploy-header-button'),
      );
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
        final toolbarRight = tester.getRect(deploy).right;
        final workbench = tester.getRect(
          find.byKey(const ValueKey('open-workbench')),
        );
        expect(workbench.left, greaterThanOrEqualTo(toolbarRight - 0.5));
        expect(
          tester.getRect(sessionList).left,
          greaterThanOrEqualTo(workbench.right),
        );
        expect(
          tester.getRect(find.byType(shadcn.KeyedTabItem<String>)).left,
          greaterThanOrEqualTo(toolbarRight - 0.5),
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
          final theme = shadcn.Theme.of(tester.element(pane));
          final content = tester.widget<shadcn.TabPane<String>>(pane).child;
          final contentCard = find
              .ancestor(
                of: find.byWidget(content),
                matching: find.byType(shadcn.OutlinedContainer),
              )
              .first;
          final contentContainer = tester.widget<shadcn.OutlinedContainer>(
            contentCard,
          );
          expect(contentContainer.theme?.borderWidth, isNull);
          expect(contentContainer.theme?.borderStyle, isNull);
          expect(
            tester.widget<shadcn.TabPane<String>>(pane).border,
            BorderSide(
              color: theme.colorScheme.muted,
              width: 1 * theme.scaling,
            ),
          );
          final radius = contentContainer.theme!.borderRadius! as BorderRadius;
          final normalRadius = AppTheme.sessionPaneRadius(tester.element(pane));
          expect(
            radius,
            hasSession
                ? normalRadius
                : normalRadius.copyWith(topLeft: Radius.zero),
          );
          expect(
            radius.topRight,
            Radius.circular(
              isMac ? AppTheme.macSessionPaneRadius : theme.radiusLg,
            ),
          );
          final workbench = tester.getRect(
            find.byKey(const ValueKey('open-workbench')),
          );
          expect(workbench.bottomLeft, tester.getTopLeft(contentCard));
          expect(
            find.ancestor(of: pane, matching: find.byType(OverflowBox)),
            findsNothing,
          );
          final contentBounds = tester.getRect(find.byWidget(content));
          expect(contentBounds.left, AppTheme.sidebarWidth + theme.scaling);
          expect(contentBounds.right, width - theme.scaling);
          expect(contentBounds.bottom, 800 - theme.scaling);
          expect(tester.getTopLeft(contentCard).dy, 36);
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
          expect(tester.getTopLeft(find.byType(Sidebar)).dy, 36);
          expect(tester.getCenter(toggle).dy, 18);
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
            final caption = tester.getRect(find.byType(WindowButtons));
            expect(caption.top, 0);
            expect(caption.right, width);
            expect(caption.bottom, tester.getTopLeft(contentCard).dy);
            expect(tester.getCenter(minimizeGlyph(platform)).dy, 18);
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
            expect(tester.getSize(tab).height, 32);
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
        final deployButton = tester.getRect(
          find.byKey(const ValueKey('global-public-key-deploy-header-button')),
        );
        expect(
          leftToggle.left,
          platform == TargetPlatform.macOS
              ? AppTheme.macWindowControlsWidth
              : 0,
        );
        expect(leftToggle.top, 4);
        expect(agentToggle.top, 4);
        expect(settingsButton.top, 4);
        expect(
          find.descendant(
            of: agentToggleFinder,
            matching: findAppIcon(AppIcons.bot),
          ),
          findsOneWidget,
        );
        final codeButton = tester.getRect(
          find.byKey(const ValueKey('open-code-projects')),
        );
        final transferButton = tester.getRect(
          find.byKey(const ValueKey('open-file-transfer')),
        );
        expect(agentToggle.right, codeButton.left);
        expect(codeButton.right, transferButton.left);
        expect(transferButton.right, settingsButton.left);
        if (platform == TargetPlatform.macOS) {
          expect(settingsButton.right, width - 4);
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
          greaterThanOrEqualTo(deployButton.right),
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
    Offset nearEdge(String label, {bool bottom = false}) {
      final bounds = tester.getRect(captionButton(label));
      expect(bounds.top, 0);
      expect(bounds.bottom, 36);
      return bottom
          ? bounds.bottomCenter - const Offset(0, 1)
          : bounds.topCenter + const Offset(0, 1);
    }

    appWindow.calls.clear();
    await tester.tapAt(nearEdge('最小化'));
    await tester.tapAt(nearEdge('最大化'));
    await tester.pumpAndSettle();
    await tester.tapAt(nearEdge('还原', bottom: true));
    await tester.tapAt(nearEdge('关闭', bottom: true));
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
    Color glyphColor() =>
        IconTheme.of(tester.element(minimizeGlyph(TargetPlatform.windows)))
            .color!;
    final focused = glyphColor();
    appWindow.emitFocused(false);
    await tester.pump();
    expect(glyphColor(), focused.withValues(alpha: 0.55));
    appWindow.emitFocused(true);
    await tester.pump();
    expect(glyphColor(), focused);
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
      expect(rect.height, 36);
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

  for (final platform in [
    TargetPlatform.macOS,
    TargetPlatform.windows,
    TargetPlatform.linux,
  ]) {
    testWidgets('$platform 左右分流排布在宽窄侧栏和折叠展开下均保持一键直达且稳定', (tester) async {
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

      final tools = FakeTerminalTools();
      final recordings = RecordingLibrary(
        tools,
        tools,
        () async => '/recordings',
      );
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        PagaShellApp(
          binding: InMemoryBinding(
            appWindow: appWindow,
            localTerminalEngine: tools,
            recordingsLibrary: recordings,
          ),
          platform: platform,
        ),
      );
      await tester.pumpAndSettle();
      calls.remove('revealContent');
      appWindow.calls.remove('isMaximized');
      addTearDown(() => tester.pumpWidget(const SizedBox.shrink()));

      final settings = Get.find<SettingsController>();
      final sessions = Get.find<SessionController>();
      final toggle = find.byKey(const ValueKey('sidebar-toggle'));
      final forward = find.byKey(
        const ValueKey('global-forward-header-button'),
      );
      final x11 = find.byKey(const ValueKey('global-x11-header-button'));
      final proxy = find.byKey(const ValueKey('global-proxy-header-button'));
      final deploy = find.byKey(
        const ValueKey('global-public-key-deploy-header-button'),
      );
      final agent = find.byKey(const ValueKey('agent-toggle'));
      final code = find.byKey(const ValueKey('open-code-projects'));
      final local = find.byKey(const ValueKey('open-local-terminal'));
      final transfer = find.byKey(const ValueKey('open-file-transfer'));
      final playback = find.byKey(const ValueKey('open-playback'));
      final appSettings = find.byKey(const ValueKey('app-settings-button'));
      final workbench = find.byKey(const ValueKey('open-workbench'));

      final leftButtons = [toggle, forward, x11, proxy, deploy];
      final rightButtons = [
        agent,
        code,
        local,
        transfer,
        playback,
        appSettings,
      ];
      final expectedLeft = leftButtons.map(tester.getRect).toList();
      final expectedRight = rightButtons.map(tester.getRect).toList();

      for (final rect in [...expectedLeft, ...expectedRight]) {
        expect(rect.top, 4);
        expect(rect.size, const Size.square(28));
      }
      expect(
        expectedLeft.first.left,
        platform == TargetPlatform.macOS ? AppTheme.macWindowControlsWidth : 0,
      );
      for (var i = 1; i < expectedLeft.length; i++) {
        expect(expectedLeft[i].left, expectedLeft[i - 1].right);
      }
      expect(
        tester.getRect(workbench).left,
        greaterThanOrEqualTo(expectedLeft.last.right),
      );
      for (var i = 1; i < expectedRight.length; i++) {
        expect(expectedRight[i].left, expectedRight[i - 1].right);
      }
      expect(expectedRight.last.right, switch (platform) {
        TargetPlatform.macOS => 1280 - AppTheme.macWindowToolbarRightInset,
        TargetPlatform.windows => 1280 - AppTheme.windowButtonWidth * 3,
        _ => 1280 - 44 * 3,
      });

      for (final button in [code, local, transfer, playback]) {
        await tester.drag(button, const Offset(40, 0));
      }
      await tester.pumpAndSettle();
      expect(calls, isEmpty);
      expect(appWindow.calls, isEmpty);

      // 1. 宽侧栏 (264) -> 最窄侧栏 (200)：左右所有按钮坐标完全不变、无溢出、无多余向下箭头。
      expect(
        find.byKey(const ValueKey('workspace-header-overflow')),
        findsNothing,
      );
      expect(findAppIcon(AppIcons.chevronDown), findsNothing);
      settings.sidebarWidth.value = AppTheme.sidebarMinWidth;
      await tester.pumpAndSettle();
      expect(leftButtons.map(tester.getRect), orderedEquals(expectedLeft));
      // macOS 的交通灯与五个按钮比最窄侧栏宽，工作区必须避让实际占用宽度。
      expect(
        tester.getRect(workbench).left,
        greaterThanOrEqualTo(expectedLeft.last.right),
      );
      expect(workbench.hitTestable(), findsOneWidget);
      expect(x11.hitTestable(), findsOneWidget);
      expect(rightButtons.map(tester.getRect), orderedEquals(expectedRight));
      expect(
        find.byKey(const ValueKey('workspace-header-overflow')),
        findsNothing,
      );
      expect(findAppIcon(AppIcons.chevronDown), findsNothing);

      // 打开会话后仅会话列表有 1 个向下箭头，标签右边缘避让右侧全部操作。
      sessions.sessions.add(
        Session(
          id: 'split-check',
          host: const Host(id: 's', name: 'SplitCheck', hostname: 'split.test'),
          phase: SessionPhase.failed,
          error: 'fixture',
        ),
      );
      sessions.activate('split-check');
      await tester.pumpAndSettle();
      expect(findAppIcon(AppIcons.chevronDown), findsOneWidget);

      // 2. 分别在宽 (264)/窄 (200) 记忆宽度下折叠侧栏：左右按钮与工作区位置均一致。
      settings.sidebarWidth.value = AppTheme.sidebarWidth;
      await tester.pumpAndSettle();
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      final collapsedLeft = leftButtons.map(tester.getRect).toList();
      final collapsedRight = rightButtons.map(tester.getRect).toList();
      final collapsedWorkbench = tester.getRect(workbench);
      expect(collapsedLeft, orderedEquals(expectedLeft));
      expect(collapsedRight, orderedEquals(expectedRight));

      final tab = find.byType(shadcn.KeyedTabItem<String>);
      expect(
        tester.getRect(tab).left,
        greaterThanOrEqualTo(collapsedLeft.last.right),
      );
      expect(
        tester.getRect(tab).right,
        lessThanOrEqualTo(collapsedRight.first.left),
      );

      await tester.tap(toggle);
      await tester.pumpAndSettle();
      settings.sidebarWidth.value = AppTheme.sidebarMinWidth;
      await tester.pumpAndSettle();
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(leftButtons.map(tester.getRect), orderedEquals(collapsedLeft));
      expect(rightButtons.map(tester.getRect), orderedEquals(collapsedRight));
      expect(tester.getRect(workbench), collapsedWorkbench);

      // 折叠态下开关 Agent 面板后，右侧 [AI, 本地终端, 回放, 设置] 仍固定且可点击。
      await tester.tap(agent);
      await tester.pumpAndSettle();
      expect(rightButtons.map(tester.getRect), orderedEquals(expectedRight));
      for (final button in rightButtons) {
        expect(button.hitTestable(), findsOneWidget);
      }
      expect(tester.takeException(), isNull);
    });
  }
}
