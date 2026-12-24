import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/domain/entities/app_theme_mode.dart';
import 'package:pagashell/domain/entities/glass_style.dart';
import 'package:pagashell/domain/entities/host_label_catalog.dart';
import 'package:pagashell/presentation/localization/app_translations.dart';
import 'package:pagashell/presentation/shell/widgets/workspace.dart';
import 'package:pagashell/presentation/theme/app_theme.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../support/fake_app_window.dart';
import '../../support/in_memory_binding.dart';
import '../../support/in_memory_settings_repository.dart';
import '../../support/shadcn_test_app.dart';

class _GlassRepository extends InMemorySettingsRepository {
  _GlassRepository({super.themeMode = AppThemeMode.glass, super.glassStyle});
  final writes = <GlassStyle>[];
  bool fail = false;
  Completer<void>? pending;

  @override
  Future<void> saveGlassStyle(GlassStyle style) async {
    writes.add(style);
    await pending?.future;
    if (fail) throw StateError('write failed');
    await super.saveGlassStyle(style);
  }
}

class _DelayedGlassWindow extends FakeAppWindow {
  final ready = Completer<bool>();

  @override
  Future<bool> setGlassStyle(bool enabled) async {
    await super.setGlassStyle(enabled);
    if (!enabled) return false;
    return ready.future;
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

  const defaults = GlassStyle();
  const frameKey = ValueKey('glass-window-frame');
  final glass = find.widgetWithText(shadcn.RadioCard<AppThemeMode>, '玻璃');
  final light = find.widgetWithText(shadcn.RadioCard<AppThemeMode>, '浅色');
  final opacity = find.byKey(const ValueKey('glass-opacity'));
  final blur = find.byKey(const ValueKey('glass-blur'));
  final sample = find.descendant(
    of: find.byKey(const ValueKey('glass-preview')),
    matching: find.byType(shadcn.SurfaceCard),
  );
  shadcn.ThemeData theme(WidgetTester tester) =>
      shadcn.Theme.of(tester.element(find.byType(Workspace)));

  Future<void> reveal(WidgetTester tester, Finder target) async {
    await Scrollable.ensureVisible(tester.element(target), alignment: .5);
    await tester.pumpAndSettle();
    expect(target.hitTestable(), findsOneWidget);
  }

  Future<void> pump(
    WidgetTester tester,
    _GlassRepository repo,
    FakeAppWindow window, {
    TargetPlatform platform = TargetPlatform.macOS,
  }) async {
    await tester.pumpWidget(
      RepaintBoundary(
        key: frameKey,
        child: PagaShellApp(
          binding: InMemoryBinding(appWindow: window, settingsRepository: repo),
          platform: platform,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  // 直接检查合成后的像素。中间任一层绘制实色时，即使 Theme 正确也会遮住桌面。
  Future<void> checkFrame(
    WidgetTester tester, {
    required bool transparent,
  }) async {
    final frame = tester.renderObject<RenderRepaintBoundary>(
      find.byKey(frameKey),
    );
    final workspace = tester.getRect(find.byType(Workspace));
    final samples = [
      const Offset(8, 8),
      workspace.bottomLeft + const Offset(10, -10),
    ];
    final alpha = await tester.runAsync(() async {
      final image = await frame.toImage();
      try {
        final pixels = (await image.toByteData(
          format: ui.ImageByteFormat.rawRgba,
        ))!;
        return [
          for (final point in samples)
            pixels.getUint8(
              4 * (point.dy.floor() * image.width + point.dx.floor()) + 3,
            ),
        ];
      } finally {
        image.dispose();
      }
    });
    expect(
      alpha,
      everyElement(transparent ? inInclusiveRange(1, 254) : equals(255)),
    );
  }

  testWidgets('侧栏和工作区实际透出背景，调至不透明或关闭时恢复实底', (tester) async {
    final repo = _GlassRepository();
    final window = FakeAppWindow();
    await pump(tester, repo, window);
    final settings = Get.find<SettingsController>();
    await checkFrame(tester, transparent: true);
    expect(window.glassBlurRequests, [18]);
    await settings.setGlassStyle(defaults.copyWith(opacityPercent: 100));
    await tester.pumpAndSettle();
    await checkFrame(tester, transparent: false);
    expect(window.glassBlurRequests, [18, 0]);
    await settings.setGlassStyle(
      defaults.copyWith(opacityPercent: GlassStyle.minOpacity, blur: 0),
    );
    await tester.pumpAndSettle();
    await checkFrame(tester, transparent: true);
    expect(AppTheme.overlayOpacity(tester.element(find.byType(Workspace))), 1);
    await settings.setThemeMode(AppThemeMode.dark);
    await tester.pumpAndSettle();
    await checkFrame(tester, transparent: false);
    expect(window.glassRequests, [true, false]);
    expect(window.glassBlurRequests, [18, 0]);
    expect(settings.desktopBlurSupported.value, isFalse);
  });

  testWidgets('不透明度读数跟手，停顿后才预览，松手保存一次并在重新开启时恢复', (tester) async {
    final window = FakeAppWindow();
    final repo = _GlassRepository(themeMode: AppThemeMode.system);
    await pump(tester, repo, window);
    expect(window.glassRequests, isEmpty);
    expect(theme(tester).surfaceOpacity, isNull);
    await tester.tap(findAppIconButton('设置'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('glass-style')), findsNothing);
    expect(glass, findsOneWidget);
    expect(opacity, findsNothing);
    await reveal(tester, glass);
    await tester.tap(glass);
    await tester.pumpAndSettle();
    expect(repo.themeMode, AppThemeMode.glass);
    expect(theme(tester).brightness, Brightness.dark);
    expect(window.glassRequests, [true]);
    expect(window.glassBlurRequests, [18]);
    expect(find.text('模糊强度同时影响窗口背后的内容和应用内弹层。'), findsNothing);
    expect(find.textContaining('模糊强度仅影响应用内弹层'), findsNothing);
    expect(repo.writes, isEmpty);
    expect(theme(tester).surfaceOpacity, .68);
    expect(theme(tester).surfaceBlur, 18);
    await reveal(tester, opacity);
    final start = tester.getCenter(opacity);
    final drag = await tester.startGesture(
      start,
      kind: ui.PointerDeviceKind.mouse,
    );
    await drag.moveBy(const Offset(24, 0));
    await tester.pump(const Duration(milliseconds: 80));
    await drag.moveBy(const Offset(30, 0));
    await tester.pump(const Duration(milliseconds: 149));
    final percent = tester.widget<shadcn.Slider>(opacity).value.value.round();
    expect(percent, greaterThan(68));
    expect(find.text('$percent%'), findsOneWidget);
    expect(theme(tester).surfaceOpacity, .68);
    expect(shadcn.Theme.of(tester.element(sample)).surfaceOpacity, .68);
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump();
    expect(theme(tester).surfaceOpacity, percent / 100);
    expect(
      shadcn.Theme.of(tester.element(sample)).surfaceOpacity,
      percent / 100,
    );
    expect(repo.writes, isEmpty);
    await drag.up();
    await tester.pumpAndSettle();
    expect(repo.writes, hasLength(1));
    expect(theme(tester).surfaceOpacity, percent / 100);
    expect(repo.glassStyle.opacityPercent, percent);
    expect(window.glassBlurRequests, [18]);
    await tester.tapAt(tester.getRect(blur).centerRight - const Offset(5, 0));
    await tester.pumpAndSettle();
    final saved = repo.glassStyle;
    expect(saved.blur, greaterThan(18));
    expect(theme(tester).surfaceBlur, saved.blur);
    expect(window.glassRequests, [true]);
    expect(window.glassBlurRequests, [18, saved.blur]);
    await reveal(tester, light);
    await tester.tap(light);
    await tester.pumpAndSettle();
    expect(blur, findsNothing);
    expect(repo.themeMode, AppThemeMode.light);
    expect(repo.glassStyle, saved);
    expect(theme(tester).brightness, Brightness.light);
    expect(theme(tester).surfaceOpacity, isNull);
    expect(theme(tester).surfaceBlur, isNull);
    await reveal(tester, glass);
    await tester.tap(glass);
    await tester.pumpAndSettle();
    expect(repo.glassStyle, saved);
    expect(repo.writes, hasLength(2));
    expect(theme(tester).brightness, Brightness.dark);
    expect(theme(tester).surfaceOpacity, saved.opacityPercent / 100);
    expect(theme(tester).surfaceBlur, saved.blur);
    expect(window.glassRequests, [true, false, true]);
    final reset = find.byKey(const ValueKey('glass-reset'));
    await reveal(tester, reset);
    await tester.tap(reset);
    await tester.pumpAndSettle();
    expect(repo.glassStyle, defaults);
    expect(repo.themeMode, AppThemeMode.glass);
    expect(window.glassBlurRequests, [18, saved.blur, saved.blur, 18]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('持续拖动模糊滑块时不重建预览，停顿后更新 macOS 窗口，松手不重复调用', (tester) async {
    final repo = _GlassRepository();
    final window = FakeAppWindow();
    await pump(tester, repo, window);
    await tester.tap(findAppIconButton('设置'));
    await tester.pumpAndSettle();
    await reveal(tester, blur);
    final bounds = tester.getRect(blur);
    final drag = await tester.startGesture(
      bounds.centerLeft + Offset(bounds.width * .45, 0),
      kind: ui.PointerDeviceKind.mouse,
    );
    await drag.moveBy(const Offset(-24, 0));
    await tester.pump();
    await drag.moveBy(Offset(-bounds.width * .5, 0));
    await tester.pump(const Duration(milliseconds: 150));
    await tester.pumpAndSettle();
    expect(window.glassBlurRequests, [18, 0]);
    final original = tester.widget<shadcn.SurfaceCard>(sample);
    for (var i = 0; i < 64; i++) {
      await drag.moveBy(Offset(bounds.width / 64, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(tester.widget<shadcn.Slider>(blur).value.value, 40);
    expect(tester.widget<shadcn.SurfaceCard>(sample), same(original));
    expect(theme(tester).surfaceBlur, 0);
    expect(window.glassBlurRequests, [18, 0]);
    expect(repo.writes, isEmpty);
    await tester.pump(const Duration(milliseconds: 150));
    await tester.pumpAndSettle();
    expect(window.glassBlurRequests, [18, 0, 40]);
    expect(
      tester.widget<shadcn.SurfaceCard>(sample).theme!.surfaceBlur,
      40 / 3,
    );
    expect(theme(tester).surfaceBlur, 40);
    expect(theme(tester).surfaceOpacity, .68);
    expect(repo.writes, isEmpty);
    final preview = tester.widget<shadcn.SurfaceCard>(sample);
    await drag.up();
    await tester.pumpAndSettle();
    expect(repo.writes, [defaults.copyWith(blur: 40)]);
    expect(theme(tester).surfaceBlur, 40);
    expect(tester.widget<shadcn.SurfaceCard>(sample), same(preview));
    expect(window.glassBlurRequests, [18, 0, 40]);
    expect(window.glassRequests, [true]);
  });

  for (final id in ['glass-opacity', 'glass-blur']) {
    testWidgets('$id 连续拖动时滑块一帧内跟手，松手前最后一次移动不丢失', (tester) async {
      final repo = _GlassRepository();
      final window = FakeAppWindow();
      await pump(tester, repo, window);
      await tester.tap(findAppIconButton('设置'));
      await tester.pumpAndSettle();
      final slider = find.byKey(ValueKey(id));
      final thumb = find.descendant(
        of: slider,
        matching: find.byType(FocusableActionDetector),
      );
      await reveal(tester, slider);
      final bounds = tester.getRect(slider);
      final drag = await tester.startGesture(
        tester.getCenter(thumb),
        kind: ui.PointerDeviceKind.mouse,
      );
      await drag.moveBy(const Offset(-24, 0));
      await tester.pump();
      await drag.moveBy(Offset(-bounds.width, 0));
      await tester.pump(const Duration(milliseconds: 150));
      await tester.pumpAndSettle();
      final left = tester.getCenter(thumb).dx;
      final width = 2 * (bounds.center.dx - left);
      window.glassBlurRequests.clear();
      for (var i = 0; i < 5; i++) {
        await drag.moveBy(Offset(width / 10, 0));
      }
      await tester.pump(const Duration(milliseconds: 16));
      expect(tester.getCenter(thumb).dx, closeTo(bounds.center.dx, 1));
      expect(window.glassBlurRequests, isEmpty);
      expect(repo.writes, isEmpty);
      await drag.moveBy(Offset(width * .6, 0));
      await drag.up();
      await tester.pump();
      await tester.pump();
      expect(repo.writes, [
        id == 'glass-blur'
            ? defaults.copyWith(blur: 40)
            : defaults.copyWith(opacityPercent: 100),
      ]);
      expect(theme(tester).surfaceBlur, repo.glassStyle.blur);
      expect(
        theme(tester).surfaceOpacity,
        repo.glassStyle.opacityPercent / 100,
      );
      await tester.pump(const Duration(milliseconds: 250));
      await tester.pumpAndSettle();
      expect(repo.writes, hasLength(1));
      expect(window.glassBlurRequests, [id == 'glass-blur' ? 40 : 0]);
    });
  }

  testWidgets('一帧内反向拖回起点时不应用中途档位', (tester) async {
    final repo = _GlassRepository(glassStyle: defaults.copyWith(blur: 0));
    final window = FakeAppWindow();
    await pump(tester, repo, window);
    await tester.tap(findAppIconButton('设置'));
    await tester.pumpAndSettle();
    await reveal(tester, blur);
    final bounds = tester.getRect(blur);
    final drag = await tester.startGesture(
      bounds.centerLeft + const Offset(6, 0),
      kind: ui.PointerDeviceKind.mouse,
    );
    await drag.moveBy(const Offset(24, 0));
    await tester.pump();
    await drag.moveBy(const Offset(66, 0));
    await drag.moveBy(const Offset(-84, 0));
    await drag.up();
    await tester.pumpAndSettle();
    expect(repo.writes, isEmpty);
    expect(window.glassBlurRequests, [0]);
    expect(theme(tester).surfaceBlur, 0);
  });

  testWidgets('取消拖动撤回临时预览，未到期的防抖不会再次生效', (tester) async {
    final repo = _GlassRepository();
    final window = FakeAppWindow();
    await pump(tester, repo, window);
    await tester.tap(findAppIconButton('设置'));
    await tester.pumpAndSettle();
    await reveal(tester, blur);
    final drag = await tester.startGesture(tester.getCenter(blur));
    await drag.moveBy(const Offset(30, 0));
    await tester.pump();
    await drag.moveBy(Offset(tester.getSize(blur).width, 0));
    await tester.pump(const Duration(milliseconds: 150));
    await tester.pump();
    expect(theme(tester).surfaceBlur, 40);
    await drag.moveBy(const Offset(-50, 0));
    await tester.pump();
    await drag.cancel();
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pumpAndSettle();
    expect(theme(tester).surfaceBlur, 18);
    expect(tester.widget<shadcn.Slider>(blur).value.value, 18);
    expect(window.glassBlurRequests, [18, 40, 18]);
    expect(repo.writes, isEmpty);
  });

  testWidgets('拖动时设置页被移除不会遗留预览或延迟写入', (tester) async {
    final repo = _GlassRepository();
    final window = FakeAppWindow();
    await pump(tester, repo, window);
    final settings = Get.find<SettingsController>();
    await tester.tap(findAppIconButton('设置'));
    await tester.pumpAndSettle();
    await reveal(tester, blur);
    final drag = await tester.startGesture(tester.getCenter(blur));
    await drag.moveBy(const Offset(30, 0));
    await tester.pump();
    await drag.moveBy(const Offset(50, 0));
    await tester.pump(const Duration(milliseconds: 150));
    expect(settings.glassStyle.value.blur, greaterThan(18));
    await drag.moveBy(const Offset(-30, 0));
    await tester.pumpWidget(const SizedBox.shrink());
    await drag.cancel();
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pumpAndSettle();
    expect(settings.glassStyle.value, defaults);
    expect(repo.writes, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('拖动预览时切换主题会撤回临时值，返回玻璃使用已保存参数', (tester) async {
    final repo = _GlassRepository();
    final window = FakeAppWindow();
    await pump(tester, repo, window);
    final settings = Get.find<SettingsController>();
    await tester.tap(findAppIconButton('设置'));
    await tester.pumpAndSettle();
    await reveal(tester, blur);
    final drag = await tester.startGesture(tester.getCenter(blur));
    await drag.moveBy(const Offset(24, 0));
    await tester.pump();
    await drag.moveBy(Offset(tester.getSize(blur).width, 0));
    await tester.pump(const Duration(milliseconds: 150));
    expect(settings.glassStyle.value.blur, 40);
    await drag.moveBy(const Offset(-50, 0));
    await settings.setThemeMode(AppThemeMode.dark);
    await tester.pump();
    await drag.up();
    await tester.pumpAndSettle();
    expect(blur, findsNothing);
    expect(settings.glassStyle.value, defaults);
    expect(theme(tester).surfaceBlur, isNull);
    await settings.setThemeMode(AppThemeMode.glass);
    await tester.pumpAndSettle();
    expect(tester.widget<shadcn.Slider>(blur).value.value, 18);
    expect(window.glassRequests, [true, false, true]);
    expect(window.glassBlurRequests, [18, 40, 18]);
    expect(repo.writes, isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('宿主无法调节桌面模糊时仍透景，缩略图中不同强度的色块边界可区分', (tester) async {
    final repo = _GlassRepository();
    final window = FakeAppWindow()..glassBlurSupported = false;
    await pump(tester, repo, window);
    await checkFrame(tester, transparent: true);
    await tester.tap(findAppIconButton('设置'));
    await tester.pumpAndSettle();
    await reveal(tester, blur);
    expect(find.textContaining('模糊强度仅影响应用内弹层'), findsOneWidget);
    final settings = Get.find<SettingsController>();
    Future<int> contrast(int radius) async {
      settings.previewGlassStyle(defaults.copyWith(blur: radius));
      await tester.pumpAndSettle();
      final frame = tester.renderObject<RenderRepaintBoundary>(
        find.byKey(const ValueKey('glass-preview')),
      );
      return (await tester.runAsync(() async {
        final image = await frame.toImage();
        try {
          final pixels = (await image.toByteData())!;
          // 在终端图标左侧，比较青色条纹边缘两边的绿色分量。
          int green(double fraction) => pixels.getUint8(
            ((image.height ~/ 2) * image.width +
                        (image.width * fraction).round()) *
                    4 +
                1,
          );
          return (green(.36) - green(.23)).abs();
        } finally {
          image.dispose();
        }
      }))!;
    }

    final clear = await contrast(0);
    final medium = await contrast(18);
    final strong = await contrast(40);
    expect(clear, greaterThan(medium));
    expect(medium, greaterThan(strong));
    settings.previewGlassStyle(defaults.copyWith(opacityPercent: 100));
    await tester.pumpAndSettle();
    expect(find.text('降低不透明度后才能看到模糊效果。'), findsOneWidget);
  });

  testWidgets('高对比度模式使用实底，保留原来的玻璃主题偏好', (tester) async {
    final repo = _GlassRepository();
    final window = FakeAppWindow();
    final dispatcher = tester.binding.platformDispatcher;
    addTearDown(dispatcher.clearAccessibilityFeaturesTestValue);
    await pump(tester, repo, window, platform: TargetPlatform.windows);
    await checkFrame(tester, transparent: true);
    dispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(
      highContrast: true,
    );
    await tester.pumpAndSettle();
    await checkFrame(tester, transparent: false);
    dispatcher.clearAccessibilityFeaturesTestValue();
    await tester.pumpAndSettle();
    await checkFrame(tester, transparent: true);
    expect(repo.writes, isEmpty);
    expect(window.glassRequests, [true]);
  });

  testWidgets('等待原生透景时合并预览，保存失败后回到已保存的模糊半径', (tester) async {
    final repo = _GlassRepository(themeMode: AppThemeMode.light);
    final window = _DelayedGlassWindow();
    await pump(tester, repo, window);
    final settings = Get.find<SettingsController>();
    await settings.setThemeMode(AppThemeMode.glass);
    settings.previewGlassStyle(defaults.copyWith(blur: 12));
    settings.previewGlassStyle(defaults.copyWith(blur: 33));
    await tester.pump();
    expect(window.glassBlurRequests, isEmpty);
    window.ready.complete(true);
    await tester.pumpAndSettle();
    expect(window.glassBlurRequests, [33]);
    repo.fail = true;
    await expectLater(
      settings.setGlassStyle(defaults.copyWith(blur: 33)),
      throwsStateError,
    );
    await tester.pumpAndSettle();
    expect(window.glassBlurRequests, [33, 18]);
    expect(theme(tester).surfaceBlur, 18);
    expect(window.glassRequests, [true]);
  });

  for (final platform in [TargetPlatform.windows, TargetPlatform.linux]) {
    testWidgets('$platform 调节模糊时只更新应用内效果，保留原窗口材质', (tester) async {
      final repo = _GlassRepository();
      final window = FakeAppWindow();
      await pump(tester, repo, window, platform: platform);
      final settings = Get.find<SettingsController>();
      settings.previewGlassStyle(defaults.copyWith(blur: 35));
      await tester.pumpAndSettle();
      expect(theme(tester).surfaceBlur, 35);
      expect(window.glassRequests, [true]);
      expect(window.glassBlurRequests, isEmpty);
      expect(settings.desktopBlurSupported.value, isFalse);
      await checkFrame(tester, transparent: true);
    });
  }

  testWidgets('筛选弹层只模糊一次，关闭模糊后使用实底', (tester) async {
    final repo = _GlassRepository()
      ..hostLabelCatalog = HostLabelCatalog(
        tags: const [HostTagMeta(name: '远端')],
      );
    final window = FakeAppWindow();
    await pump(tester, repo, window);
    final settings = Get.find<SettingsController>();
    final card = find.byKey(const ValueKey('sidebar-filter-popover'));
    final filters = find.ancestor(
      of: card,
      matching: find.byType(BackdropFilter),
    );
    await tester.tap(find.byKey(const ValueKey('sidebar-filter-button')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(card, findsOneWidget);
    expect(filters, findsOneWidget);
    expect(
      find.descendant(of: card, matching: find.byType(BackdropFilter)),
      findsNothing,
    );
    expect(tester.widget<shadcn.SurfaceCard>(card).theme!.surfaceOpacity, .68);
    await settings.setGlassStyle(
      defaults.copyWith(blur: 0, opacityPercent: GlassStyle.minOpacity),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(filters, findsNothing);
    expect(tester.widget<shadcn.SurfaceCard>(card).theme!.surfaceOpacity, 1);
    expect(window.glassRequests, [true]);
    await tester.tapAt(const Offset(700, 400));
    await tester.pumpAndSettle();
  });

  testWidgets('键盘调节无需指针事件即可保存', (tester) async {
    final repo = _GlassRepository();
    final window = FakeAppWindow();
    await pump(tester, repo, window);
    await tester.tap(findAppIconButton('设置'));
    await tester.pumpAndSettle();
    Future<void> adjust(Finder target, LogicalKeyboardKey key) async {
      await reveal(tester, target);
      final slider = tester.widget<shadcn.Slider>(target);
      FocusManager.instance.rootScope.traversalDescendants
          .firstWhere(
            (node) =>
                node.canRequestFocus &&
                node.context?.findAncestorWidgetOfExactType<shadcn.Slider>() ==
                    slider,
          )
          .requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(key);
      await tester.pumpAndSettle();
    }

    await adjust(blur, LogicalKeyboardKey.arrowRight);
    expect(repo.glassStyle.blur, 19);
    expect(theme(tester).surfaceBlur, 19);
    await adjust(opacity, LogicalKeyboardKey.arrowLeft);
    expect(repo.glassStyle.opacityPercent, 67);
    expect(theme(tester).surfaceOpacity, .67);
    expect(window.glassBlurRequests, [18, 19]);
  });

  for (final platform in [
    TargetPlatform.macOS,
    TargetPlatform.windows,
    TargetPlatform.linux,
  ]) {
    testWidgets('$platform 玻璃固定深色，宿主不支持时保留实底，切换其他主题移除玻璃', (tester) async {
      final window = FakeAppWindow()..glassSupported = false;
      final repo = _GlassRepository(
        glassStyle: const GlassStyle(opacityPercent: 73, blur: 0),
      );
      await pump(tester, repo, window, platform: platform);
      final settings = Get.find<SettingsController>();
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      for (final brightness in [Brightness.dark, Brightness.light]) {
        tester.platformDispatcher.platformBrightnessTestValue = brightness;
        await tester.pumpAndSettle();
        final data = theme(tester);
        expect(data.brightness, Brightness.dark);
        expect(data.surfaceOpacity, .73);
        expect(data.surfaceBlur, 0);
        await checkFrame(tester, transparent: false);
        final inner = AppTheme.terminalTheme(
          tester.element(find.byType(Workspace)),
        );
        expect(inner.colorScheme.background, AppTheme.terminalBackground);
        expect(inner.surfaceBlur, 0);
        expect(inner.surfaceOpacity, 1);
      }
      for (final mode in [
        AppThemeMode.dark,
        AppThemeMode.light,
        AppThemeMode.system,
      ]) {
        await settings.setThemeMode(mode);
        await tester.pumpAndSettle();
        expect(theme(tester).surfaceOpacity, isNull);
        expect(theme(tester).surfaceBlur, isNull);
        expect(
          theme(tester).brightness,
          mode == AppThemeMode.dark ? Brightness.dark : Brightness.light,
        );
      }
      expect(window.glassRequests, [true, false]);
      expect(window.glassBlurRequests, isEmpty);
      expect(repo.writes, isEmpty);
      expect(tester.takeException(), isNull);
    });
  }

  test('快速调节顺序保存，写入失败后还原上次成功的参数', () async {
    final repo = _GlassRepository()..pending = Completer<void>();
    final settings = SettingsController(repository: repo);
    await settings.ready;
    final one = settings.setGlassStyle(defaults.copyWith(blur: 24));
    final two = settings.setGlassStyle(defaults.copyWith(blur: 30));
    await Future<void>.delayed(Duration.zero);
    expect(repo.writes, hasLength(1));
    expect(settings.glassStyle.value.blur, 30);
    repo.pending!.complete();
    await Future.wait([one, two]);
    expect(repo.glassStyle.blur, 30);
    repo.fail = true;
    await expectLater(settings.setGlassStyle(defaults), throwsStateError);
    expect(settings.glassStyle.value, repo.glassStyle);
    expect(settings.glassStyle.value.blur, 30);
  });

  test('初始读取完成前的改动不会被旧偏好覆盖', () async {
    final repo = _GlassRepository();
    final settings = SettingsController(repository: repo);
    final change = defaults.copyWith(blur: GlassStyle.maxBlur);
    await settings.setGlassStyle(change);
    expect(settings.glassStyle.value, change);
    expect(repo.glassStyle, change);
  });
}
