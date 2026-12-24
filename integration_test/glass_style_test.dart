import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/domain/entities/app_theme_mode.dart';
import 'package:pagashell/domain/entities/glass_style.dart';
import 'package:pagashell/infrastructure/window/native_app_window.dart';
import 'package:pagashell/presentation/shell/widgets/workspace.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;
import 'package:window_manager/window_manager.dart';

import '../test/support/in_memory_binding.dart';
import '../test/support/in_memory_settings_repository.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  tearDown(Get.reset);

  testWidgets('原生窗口恢复深色玻璃主题，调节参数后切换普通主题能回到实色', (tester) async {
    final window = WindowManager.instance.getCurrent()!;
    final host = NativeAppWindow(window: window);
    if (Platform.isWindows) {
      // 与 main.dart 一致，让 Flutter 页签覆盖原生标题栏区域。
      final originalStyle = window.titleBarStyle;
      window.titleBarStyle = TitleBarStyle.hidden;
      addTearDown(() => window.titleBarStyle = originalStyle);
    }
    final originalBackground = Platform.isMacOS
        ? window.backgroundColor.toColor()
        : null;
    addTearDown(() async {
      await host.setGlassStyle(false);
    });
    const initial = GlassStyle();
    await tester.pumpWidget(
      PagaShellApp(
        // 启用生产环境的 Windows 原生明暗模式同步。
        onWindowsWindowReady: Platform.isWindows ? () {} : null,
        binding: InMemoryBinding(
          appWindow: host,
          settingsRepository: InMemorySettingsRepository(
            themeMode: AppThemeMode.glass,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    shadcn.ThemeData theme() =>
        shadcn.Theme.of(tester.element(find.byType(Workspace)));
    expect(theme().brightness, Brightness.dark);
    expect(theme().surfaceOpacity, .68);
    expect(theme().surfaceBlur, 18);
    final settings = Get.find<SettingsController>();
    if (Platform.isMacOS) {
      // 仅设置 Acrylic 仍可能完全挡住后方内容，必须验证原生窗口底色。
      expect(window.backgroundColor.a, 0);
      expect(window.visualEffect, VisualEffect.none);
      expect(window.opacity, 1);
      // 旧系统可能只支持透景。能调节时，真实通道和设置页应报告同一能力。
      expect(settings.desktopBlurSupported.value, await host.setGlassBlur(18));
    } else if (Platform.isWindows &&
        Window.isVisualEffectSupported(VisualEffect.acrylic)) {
      expect(window.visualEffect, VisualEffect.acrylic);
      expect(window.titleBarStyle, TitleBarStyle.hidden);
      expect(window.opacity, 1);
    }
    final canBlur = settings.desktopBlurSupported.value;
    settings.previewGlassStyle(initial.copyWith(blur: GlassStyle.maxBlur));
    await tester.pumpAndSettle();
    expect(theme().surfaceBlur, GlassStyle.maxBlur);
    expect(theme().surfaceOpacity, .68);
    expect(settings.desktopBlurSupported.value, canBlur);
    if (Platform.isMacOS) {
      expect(window.backgroundColor.a, 0);
      expect(window.visualEffect, VisualEffect.none);
    }
    final adjusted = initial.copyWith(blur: 0, opacityPercent: 85);
    await settings.setGlassStyle(adjusted);
    await tester.pumpAndSettle();
    expect(theme().surfaceBlur, 0);
    expect(theme().surfaceOpacity, .85);
    if (Platform.isMacOS) expect(window.backgroundColor.a, 0);
    await settings.setThemeMode(AppThemeMode.light);
    await tester.pumpAndSettle();
    expect(theme().brightness, Brightness.light);
    expect(theme().surfaceOpacity, isNull);
    expect(theme().surfaceBlur, isNull);
    expect(settings.desktopBlurSupported.value, isFalse);
    expect(window.visualEffect, VisualEffect.none);
    expect(window.opacity, 1);
    if (Platform.isWindows) {
      expect(window.titleBarStyle, TitleBarStyle.hidden);
    }
    if (originalBackground != null) {
      expect(window.backgroundColor.toColor(), originalBackground);
      expect(await host.setGlassBlur(18), isFalse);
      await settings.setThemeMode(AppThemeMode.glass);
      await tester.pumpAndSettle();
      expect(theme().brightness, Brightness.dark);
      expect(window.backgroundColor.a, 0);
      expect(settings.desktopBlurSupported.value, canBlur);
      expect(theme().surfaceOpacity, .85);
    }
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });
}
