import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/ai/agent_controller.dart';
import 'package:pagashell/application/ai/ai_settings_controller.dart';
import 'package:pagashell/application/call_statistics.dart';
import 'package:pagashell/application/forward/global_port_forward_controller.dart';
import 'package:pagashell/application/forward/x11_forwarding_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/session/recording_library.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/domain/ai/agent_skill.dart';
import 'package:pagashell/domain/entities/app_theme_mode.dart';
import 'package:pagashell/domain/entities/glass_style.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/settings_tab.dart';
import 'package:pagashell/domain/entities/sidebar_state.dart';
import 'package:pagashell/presentation/components/app_icon_button.dart';
import 'package:pagashell/presentation/localization/app_translations.dart';
import 'package:pagashell/presentation/settings/settings_page_layout.dart';
import 'package:pagashell/presentation/shell/widgets/session_tab_pane.dart';
import 'package:pagashell/presentation/terminal/terminal_recording.dart';
import 'package:pagashell/presentation/theme/app_theme.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../support/fake_terminal_tools.dart';
import '../support/glass_tooltip.dart';
import '../support/in_memory_binding.dart';
import '../support/in_memory_settings_repository.dart';
import '../support/shadcn_test_app.dart';

const _frame = ValueKey('glass-surfaces');
Finder _key(String name) => find.byKey(ValueKey(name));

Future<TestGesture> _mouse(WidgetTester tester) async {
  final mouse = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
  await mouse.addPointer(location: Offset.zero);
  addTearDown(mouse.removePointer);
  return mouse;
}

Future<void> _hoverTooltip(
  WidgetTester tester,
  TestGesture mouse,
  Finder target,
) async {
  await mouse.moveTo(tester.getCenter(target));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 600));
  await tester.pump(const Duration(milliseconds: 250));
  expect(find.byType(shadcn.TooltipContainer), findsOneWidget);
}

Future<SessionController> _pump(
  WidgetTester tester, {
  TargetPlatform platform = TargetPlatform.macOS,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(1280, 800);
  addTearDown(tester.view.reset);
  final tools = FakeTerminalTools();
  await tester.pumpWidget(
    RepaintBoundary(
      key: _frame,
      child: PagaShellApp(
        platform: platform,
        binding: InMemoryBinding(
          settingsRepository: InMemorySettingsRepository(
            themeMode: AppThemeMode.glass,
            languageCode: 'zh',
          ),
          localTerminalEngine: tools,
          recordingsLibrary: RecordingLibrary(
            tools,
            tools,
            () async => '/recordings',
          ),
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
  await Get.find<HostController>().save(
    const Host(
      id: 'a',
      name: 'Web',
      hostname: 'web.example.test',
      username: 'ops',
    ),
  );
  await tester.pumpAndSettle();
  return Get.find<SessionController>();
}

Future<ByteData> _framePixels(
  WidgetTester tester,
  RenderRepaintBoundary frame,
) async {
  final pixels = await tester.runAsync(() async {
    final image = await frame.toImage();
    try {
      return await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    } finally {
      image.dispose();
    }
  });
  return pixels!;
}

// 按控件实际位置采样合成结果，避开字体、光标和图标造成的少量不透明像素。
Future<void> _checkSurfaces(
  WidgetTester tester,
  List<Finder> areas, {
  bool glass = true,
}) async {
  await tester.pumpAndSettle();
  final frame = tester.renderObject<RenderRepaintBoundary>(find.byKey(_frame));
  final pixels = await _framePixels(tester, frame);
  for (final area in areas) {
    final rect = tester.getRect(area).intersect(frame.paintBounds).deflate(2);
    expect(rect.isEmpty, isFalse, reason: area.toString());
    var total = 0;
    var translucent = 0;
    for (var y = rect.top.ceil(); y < rect.bottom; y += 3) {
      for (var x = rect.left.ceil(); x < rect.right; x += 3) {
        final alpha = pixels.getUint8(
          (y * frame.size.width.toInt() + x) * 4 + 3,
        );
        if (alpha > 0 && alpha < 255) translucent++;
        total++;
      }
    }
    expect(
      translucent / total,
      glass ? greaterThan(.65) : isZero,
      reason: '$area 半透明采样点 $translucent / $total',
    );
  }
}

void main() {
  setUp(() => Get.locale = AppTranslations.defaultLocale);
  tearDown(() {
    Get.reset();
    Get.locale = null;
    Get.fallbackLocale = null;
    Get.clearTranslations();
  });

  testWidgets('侧栏搜索框和选中结果透出底色，普通主题恢复实底', (tester) async {
    await _pump(tester);
    final field = _key('sidebar-search');
    final selected = find.byKey(const ValueKey((SidebarSection.services, 'a')));
    await _checkSurfaces(tester, [field]);
    await tester.enterText(field, 'Web');
    await _checkSurfaces(tester, [field, selected]);
    final colors = shadcn.Theme.of(tester.element(field)).colorScheme;
    expect(colors.ring, colors.primary);
    await tester.tap(_key('sidebar-search-clear'));
    await tester.pumpAndSettle();
    expect(_key('sidebar-search-results'), findsNothing);
    for (final mode in [AppThemeMode.light, AppThemeMode.dark]) {
      await Get.find<SettingsController>().setThemeMode(mode);
      await _checkSurfaces(tester, [field], glass: false);
      expect(tester.widget<shadcn.TextField>(field).decoration, isNull);
    }
  });

  testWidgets('白色桌面上搜索和助手输入框在最低不透明度仍可辨识', (tester) async {
    await _pump(tester);
    await Get.find<AiSettingsController>().setPanel(visible: true);
    final field = _key('sidebar-search');
    final input = find.descendant(
      of: _key('agent-input'),
      matching: find.byType(shadcn.TextField),
    );
    for (final style in const [
      GlassStyle(),
      GlassStyle(opacityPercent: GlassStyle.minOpacity, blur: 0),
    ]) {
      await Get.find<SettingsController>().setGlassStyle(style);
      await tester.pumpAndSettle();
      final theme = shadcn.Theme.of(tester.element(field));
      final window = AppTheme.windowDecoration(theme, native: true);
      final text = theme.colorScheme.mutedForeground.computeLuminance();
      for (final target in [field, input]) {
        final box = tester.widget<shadcn.TextField>(target).decoration!;
        for (final tint in window.gradient!.colors) {
          final base = Color.alphaBlend(tint, const Color(0xFFFFFFFF));
          final fill = Color.alphaBlend(box.color!, base);
          expect(
            (text + .05) / (fill.computeLuminance() + .05),
            greaterThanOrEqualTo(4.5),
          );
        }
      }
    }
  });

  testWidgets('长路径在提示框内换行，快捷键保持清晰', (tester) async {
    final path = '/${List.filled(12, 'application').join('/')}/example.log';
    await tester.pumpWidget(
      ShadcnTestApp(
        theme: AppTheme.withGlass(
          AppTheme.shadcnDark,
          const GlassStyle(opacityPercent: GlassStyle.minOpacity, blur: 3),
        ),
        home: shadcn.Scaffold(
          child: Center(
            child: AppIconButton(
              tooltip: path,
              shortcutLabel: '⌘K',
              icon: const AppIcon(AppIcons.folder),
              onPressed: () {},
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final mouse = await _mouse(tester);
    await _hoverTooltip(tester, mouse, find.byType(AppIconButton));
    expectGlassTooltip(tester, [
      find.text(path),
      find.text('⌘K'),
    ], blurred: true);
    final pathSize = tester.getSize(find.text(path));
    expect(pathSize.width, lessThan(480));
    expect(
      pathSize.height,
      greaterThan(tester.getSize(find.text('⌘K')).height),
    );
    await mouse.moveTo(Offset.zero);
    await tester.pumpAndSettle();
  });

  testWidgets('调用统计说明和热图悬浮卡片在最浅玻璃底色上保持文字对比度', (tester) async {
    await _pump(tester);
    await Get.find<SettingsController>().setGlassStyle(
      const GlassStyle(opacityPercent: GlassStyle.minOpacity, blur: 3),
    );
    Get.find<CallStatistics>().recordAgent((
      timestamp: DateTime(2026, 12, 22, 10, 15, 13),
      durationMs: 1250,
      outcome: CallOutcome.failed,
    ));
    await tester.pumpAndSettle();
    final chart = _key('workbench-agent-chart');
    await tester.ensureVisible(chart);
    await tester.pumpAndSettle();
    final mouse = await _mouse(tester);
    await _hoverTooltip(tester, mouse, find.text('各取最近 50 次'));
    expectGlassTooltip(tester, [
      find.textContaining('每格表示一次调用'),
    ], blurred: true);
    await mouse.moveTo(Offset.zero);
    await tester.pumpAndSettle();
    await mouse.moveTo(tester.getTopRight(chart) + const Offset(-4, 10));
    await tester.pump();
    expect(_key('workbench-call-hover-card'), findsOneWidget);
    expectGlassTooltip(tester, [
      find.text('失败'),
      find.text('1.25 s'),
      find.textContaining('10:15:13'),
    ], blurred: true);
    await mouse.moveTo(Offset.zero);
    await tester.pumpAndSettle();
    expect(find.byType(shadcn.TooltipContainer), findsNothing);
  });

  for (final platform in [
    TargetPlatform.macOS,
    TargetPlatform.windows,
    TargetPlatform.linux,
  ]) {
    testWidgets('$platform 玻璃背景在标题栏、两侧栏与工作区的交界处连续', (tester) async {
      final sessions = await _pump(tester, platform: platform);
      sessions.openSettings();
      await Get.find<AiSettingsController>().setPanel(visible: true);
      await tester.pumpAndSettle();
      final frame = tester.renderObject<RenderRepaintBoundary>(
        find.byKey(_frame),
      );
      final pixels = await _framePixels(tester, frame);
      final width = frame.size.width.toInt();
      int sample(int x, int y, int channel) =>
          pixels.getUint8((y * width + x) * 4 + channel);

      final left = tester.getRect(_key('sidebar-viewport')).right.round();
      final right = tester.getRect(_key('agent-sidebar-viewport')).left.round();
      // 标题栏空白处和圆角外侧应只透出同一层窗口渐变，避开工作区描边。
      for (final x in [left, right]) {
        for (final y in [6, frame.size.height.toInt() - 3]) {
          for (var channel = 0; channel < 4; channel++) {
            expect(
              sample(x - 2, y, channel),
              closeTo(sample(x + 1, y, channel), 2),
              reason: '($x, $y) 通道 $channel',
            );
          }
        }
      }
      // 沿侧栏的空白边缘纵向检查标题栏，避开页签下方的工作区描边。
      for (final x in [left - 2, right + 1]) {
        for (var y = 6; y <= AppTheme.windowHeaderHeight + 4; y++) {
          for (var channel = 0; channel < 4; channel++) {
            expect(
              sample(x, y, channel),
              closeTo(sample(x, y - 1, channel), 2),
              reason: '标题栏 ($x, $y) 通道 $channel',
            );
          }
        }
      }
    });

    testWidgets('$platform 工具栏与会话页签提示跟随玻璃样式，切换主题恢复默认提示', (tester) async {
      final sessions = await _pump(tester, platform: platform);
      final settings = Get.find<SettingsController>();
      final button = _key('app-settings-button');
      final tooltip = find.byType(shadcn.TooltipContainer);
      final mouse = await _mouse(tester);

      Future<void> leave() async {
        await mouse.moveTo(Offset.zero);
        await tester.pumpAndSettle();
        expect(tooltip, findsNothing);
      }

      await _hoverTooltip(tester, mouse, button);
      expectGlassTooltip(tester, [find.text('设置')], blurred: true);
      await leave();
      sessions.openSettings();
      await settings.setGlassStyle(const GlassStyle(blur: 0));
      await tester.pumpAndSettle();
      await _hoverTooltip(
        tester,
        mouse,
        find.descendant(
          of: find.byType(SessionTabPane),
          matching: find.text('设置'),
        ),
      );
      expectGlassTooltip(tester, [find.text('应用设置')], blurred: false);
      await leave();
      for (final mode in [AppThemeMode.light, AppThemeMode.dark]) {
        await settings.setThemeMode(mode);
        await tester.pumpAndSettle();
        await _hoverTooltip(tester, mouse, button);
        expect(tester.widget<shadcn.TooltipContainer>(tooltip).theme, isNull);
        await leave();
      }
    });

    testWidgets('$platform 缩窄窗口并收放助手时，四个主题选项可以换行', (tester) async {
      final sessions = await _pump(tester, platform: platform);
      sessions.openSettings();
      final ai = Get.find<AiSettingsController>();
      await ai.setPanel(visible: true);
      await tester.pumpAndSettle();
      final options = find.byType(shadcn.RadioCard<AppThemeMode>);
      var wrapped = false;
      for (final width in [1150, 1080, 960, 880, 800]) {
        tester.view.physicalSize = Size(width.toDouble(), 600);
        await tester.pump(const Duration(milliseconds: 16));
        wrapped |=
            tester.getTopLeft(options.first).dy <
            tester.getTopLeft(options.last).dy;
      }
      expect(wrapped, isTrue);
      await ai.setPanel(visible: false);
      await tester.pumpAndSettle();
      await ai.setPanel(visible: true);
      await tester.pumpAndSettle();
      expect(options.hitTestable(), findsNWidgets(4));
      expect(_key('agent-input').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('转发、代理和免密部署的服务卡片及输入框保留玻璃底色', (tester) async {
    final sessions = await _pump(tester);
    final forward = Get.find<GlobalPortForwardController>();
    await forward.ready;
    await forward.addService('a');
    sessions.openGlobalPortForward();
    await _checkSurfaces(tester, [
      _key('global-forward-search'),
      _key('global-forward-svc-a'),
    ]);
    final x11 = Get.find<X11ForwardingController>();
    await x11.ready;
    await x11.addService('a');
    sessions.openX11Center();
    await _checkSurfaces(tester, [
      find
          .ancestor(
            of: _key('global-x11-display-status'),
            matching: find.byType(Container),
          )
          .first,
      _key('global-x11-svc-a'),
    ]);
    sessions.openGlobalDynamicProxy();
    await _checkSurfaces(tester, [
      _key('global-proxy-http-port'),
      _key('global-proxy-mode-rule'),
    ]);
    sessions.openGlobalPublicKeyDeploy();
    await _checkSurfaces(tester, [
      _key('deploy-mode-local'),
      _key('deploy-target-search'),
      _key('deploy-target-a'),
    ]);
  });

  testWidgets('远程代码开发、回放列表及设置卡片不铺实色背景', (tester) async {
    final sessions = await _pump(tester);
    sessions.openRemoteCode();
    await _checkSurfaces(tester, [_key('project-guide')]);
    sessions.openRecordings();
    await _checkSurfaces(tester, [find.byType(RecordingPage)]);
    sessions.openSettings();
    await _checkSurfaces(tester, [find.byType(SettingsSectionCard).first]);
    sessions.selectSettingsTab(SettingsTab.quickCommands);
    await _checkSurfaces(tester, [_key('settings-quick-commands-empty')]);
  });

  testWidgets('助手提示、消息和输入框透景，低模糊时会话菜单仍可读', (tester) async {
    await _pump(tester);
    await Get.find<AiSettingsController>().setPanel(visible: true);
    await _checkSurfaces(tester, [
      _key('agent-welcome-prompt-0'),
      _key('agent-input'),
    ]);
    final skill = AgentSkill.builtIn.first;
    final mouse = await _mouse(tester);
    await _hoverTooltip(tester, mouse, find.text(skill.title.tr));
    expectGlassTooltip(tester, [
      find.text(skill.description.tr),
    ], blurred: true);
    await mouse.moveTo(Offset.zero);
    await tester.pumpAndSettle();
    Get.find<AgentController>().entries.assignAll([
      AgentEntry(AgentEntryKind.user, '检查服务状态'),
      AgentEntry(AgentEntryKind.assistant, '请选择服务。'),
    ]);
    await _checkSurfaces(tester, [find.text('检查服务状态')]);
    final menu = _key('agent-mention-popover');
    final filters = find.ancestor(
      of: menu,
      matching: find.byType(BackdropFilter),
    );
    Future<void> openMenu() async {
      await tester.tap(_key('agent-add-context'));
      // 锚定弹层持续跟踪位置，只等待打开动画。
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));
      expect(menu, findsOneWidget);
    }

    await openMenu();
    expect(filters, findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await Get.find<SettingsController>().setGlassStyle(
      const GlassStyle(blur: 0),
    );
    await tester.pumpAndSettle();
    await openMenu();
    expect(filters, findsNothing);
    expect(tester.widget<shadcn.SurfaceCard>(menu).theme?.surfaceOpacity, 1);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
  });
}
