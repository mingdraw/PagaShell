import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/application/tray/system_tray_controller.dart';
import 'package:pagashell/domain/entities/app_theme_mode.dart';
import 'package:pagashell/domain/entities/workspace_preferences.dart';
import 'package:pagashell/presentation/localization/app_translations.dart';
import 'package:pagashell/presentation/settings/settings_page.dart';
import 'package:pagashell/presentation/shell/window_close_confirmation.dart';
import 'package:pagashell/presentation/theme/app_theme.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'support/in_memory_binding.dart';
import 'support/in_memory_settings_repository.dart';
import 'support/widget_capture.dart';

class _DelayedSettings extends InMemorySettingsRepository {
  _DelayedSettings() : super(initialSetupCompleted: false);

  final themeWrite = Completer<void>();
  final modeWrite = Completer<void>();
  Completer<void>? completionWrite;
  bool failCompletion = true;
  int attempts = 0;

  @override
  Future<void> saveThemeMode(AppThemeMode mode) async {
    await themeWrite.future;
    await super.saveThemeMode(mode);
  }

  @override
  Future<void> saveWorkspacePreferences(
    WorkspacePreferences preferences,
  ) async {
    await modeWrite.future;
    await super.saveWorkspacePreferences(preferences);
  }

  @override
  Future<void> markInitialSetupCompleted() async {
    attempts++;
    await completionWrite?.future;
    if (failCompletion) throw StateError('Write failed');
    await super.markInitialSetupCompleted();
  }
}

class _UnavailableSettings extends InMemorySettingsRepository {
  _UnavailableSettings() : super(initialSetupCompleted: false);
  bool failRead = true;

  @override
  Future<bool> readInitialSetupCompleted() async {
    if (failRead) throw StateError('Read failed');
    return super.readInitialSetupCompleted();
  }

  @override
  Future<void> saveThemeMode(AppThemeMode mode) async {
    throw StateError('Write failed');
  }
}

void main() {
  const boundary = ValueKey('setup-capture');
  final dialog = find.byKey(const ValueKey('initial-setup'));
  final finish = find.byKey(const ValueKey('initial-setup-finish'));
  final language = find.byType(shadcn.Select<Locale>);
  final aiHome = find.byKey(const ValueKey('ai-conversation'));

  setUpAll(
    () => loadCaptureFonts(fonts: const [geistSans, geistMono, lucideIcons]),
  );
  setUp(() => Get.locale = AppTranslations.defaultLocale);
  tearDown(() {
    Get.reset();
    Get.locale = null;
    Get.fallbackLocale = null;
    Get.clearTranslations();
  });

  Future<void> launch(
    WidgetTester tester,
    InMemorySettingsRepository settings, {
    TargetPlatform platform = TargetPlatform.macOS,
    Size size = const Size(960, 640),
  }) async {
    await tester.binding.setSurfaceSize(size);
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      RepaintBoundary(
        key: boundary,
        child: PagaShellApp(
          binding: InMemoryBinding(settingsRepository: settings),
          platform: platform,
        ),
      ),
    );
    await tester.pumpAndSettle();
    if (widgetCaptureDir.isNotEmpty && dialog.evaluate().isNotEmpty) {
      await tester.runAsync(
        () => precacheImage(
          const AssetImage('assets/branding/app_icon_256.png'),
          tester.element(dialog),
        ),
      );
      await tester.pumpAndSettle();
    }
  }

  Future<void> restart(
    WidgetTester tester,
    InMemorySettingsRepository settings,
  ) async {
    await tester.pumpWidget(const SizedBox.shrink());
    Get.reset();
    Get.locale = AppTranslations.defaultLocale;
    await launch(tester, settings);
  }

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  Future<void> chooseLanguage(WidgetTester tester, String name) async {
    await tap(tester, language);
    // Get.updateLocale performs a reassemble outside the test clock.
    await tester.runAsync(() async {
      await tester.tap(find.text(name).last);
      await Future<void>.delayed(Duration.zero);
    });
    // performReassemble awaits endOfFrame before returning to the real clock.
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    await tester.pumpAndSettle();
  }

  T? choice<T>(WidgetTester tester) => tester
      .widget<shadcn.RadioGroup<T>>(
        find.descendant(
          of: dialog,
          matching: find.byType(shadcn.RadioGroup<T>),
        ),
      )
      .value;

  testWidgets('新安装默认自动主题和标准模式，切换语言、主题和模式即时生效，之后仍可在通用设置更改', (tester) async {
    await tester.runAsync(AppTranslations.load);
    final settings = InMemorySettingsRepository(initialSetupCompleted: false);
    await launch(tester, settings);
    expect(dialog, findsOneWidget);
    expect(choice<AppThemeMode>(tester), AppThemeMode.system);
    expect(choice<WorkspaceMode>(tester), WorkspaceMode.standard);
    expect(
      tester.widget<shadcn.Select<Locale>>(language).value,
      AppTranslations.defaultLocale,
    );
    expect(finish.hitTestable(), findsOneWidget);
    await captureWidget(tester, boundary, 'initial-setup-light');

    await tap(
      tester,
      find.widgetWithText(shadcn.RadioCard<AppThemeMode>, '深色'),
    );
    expect(settings.themeMode, AppThemeMode.dark);
    expect(
      shadcn.Theme.of(tester.element(dialog)).colorScheme.brightness,
      Brightness.dark,
    );
    await tap(
      tester,
      find.widgetWithText(shadcn.RadioCard<WorkspaceMode>, 'AI 模式'),
    );
    expect(settings.workspacePreferences.mode, WorkspaceMode.ai);
    expect(aiHome, findsOneWidget);
    expect(settings.initialSetupCompleted, isFalse);
    await chooseLanguage(tester, 'English');
    expect(dialog, findsOneWidget);
    expect(find.text('Welcome to PagaShell'), findsOneWidget);
    expect(find.text('Get started'), findsOneWidget);
    expect(settings.languageCode, 'en');
    await captureWidget(tester, boundary, 'initial-setup-dark-en');
    expect(tester.widget<shadcn.PrimaryButton>(finish).onPressed, isNotNull);
    expect(ModalRoute.of(tester.element(dialog))?.isCurrent, isTrue);
    expect(Get.isDialogOpen, isTrue);
    await tap(tester, finish);
    expect(settings.initialSetupCompleted, isTrue);
    expect(dialog, findsNothing);
    expect(aiHome, findsOneWidget);

    openSettingsPage();
    await tester.pumpAndSettle();
    await tap(
      tester,
      find.widgetWithText(shadcn.RadioCard<WorkspaceMode>, 'Standard mode'),
    );
    await tap(
      tester,
      find.widgetWithText(shadcn.RadioCard<AppThemeMode>, 'Light'),
    );
    await chooseLanguage(tester, '简体中文');
    await restart(tester, settings);
    expect(dialog, findsNothing);
    expect(aiHome, findsNothing);
    expect(Get.locale, AppTranslations.defaultLocale);
    expect(Get.find<SettingsController>().themeMode.value, AppThemeMode.light);
    expect(tester.takeException(), isNull);
  });

  testWidgets('升级沿用玻璃主题、繁体语言及 AI 模式，直接确认不覆盖原有选择', (tester) async {
    await tester.runAsync(AppTranslations.load);
    const preferences = WorkspacePreferences(
      mode: WorkspaceMode.ai,
      aiSidebarWidth: 306,
      aiWorkspaceWidth: 580,
    );
    final settings = InMemorySettingsRepository(
      initialSetupCompleted: false,
      languageCode: 'zh_TW',
      themeMode: AppThemeMode.glass,
      workspacePreferences: preferences,
    );
    await launch(
      tester,
      settings,
      platform: TargetPlatform.macOS,
      size: const Size(800, 600),
    );
    expect(find.text('歡迎使用 PagaShell'), findsOneWidget);
    expect(choice<AppThemeMode>(tester), AppThemeMode.glass);
    expect(AppTheme.isGlass(tester.element(dialog)), isTrue);
    expect(choice<WorkspaceMode>(tester), WorkspaceMode.ai);
    expect(
      tester.widget<shadcn.Select<Locale>>(language).value,
      AppTranslations.traditionalChineseLocale,
    );
    expect(finish.hitTestable(), findsOneWidget);
    await captureWidget(tester, boundary, 'initial-setup-glass-tw');
    await tap(tester, finish);
    expect(settings.initialSetupCompleted, isTrue);
    expect(settings.workspacePreferences, same(preferences));
    expect(settings.themeMode, AppThemeMode.glass);
    expect(settings.languageCode, 'zh_TW');
    await restart(tester, settings);
    expect(dialog, findsNothing);
    expect(aiHome, findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('点击遮罩或 Escape 不会完成引导，中途退出会在下次启动保留已选主题', (tester) async {
    final settings = InMemorySettingsRepository(initialSetupCompleted: false);
    await launch(
      tester,
      settings,
      platform: TargetPlatform.linux,
      size: const Size(640, 480),
    );
    await tester.tapAt(const Offset(5, 5));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(dialog, findsOneWidget);
    await tap(
      tester,
      find.widgetWithText(shadcn.RadioCard<AppThemeMode>, '浅色'),
    );
    expect(finish.hitTestable(), findsOneWidget);
    await restart(tester, settings);
    expect(dialog, findsOneWidget);
    expect(settings.initialSetupCompleted, isFalse);
    expect(choice<AppThemeMode>(tester), AppThemeMode.light);
    expect(tester.takeException(), isNull);
  });

  testWidgets('Windows 小窗口放大字号后可以滚动选择模式，底部操作保持可见', (tester) async {
    await tester.runAsync(AppTranslations.load);
    tester.platformDispatcher.textScaleFactorTestValue = 1.35;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final settings = InMemorySettingsRepository(
      initialSetupCompleted: false,
      languageCode: 'en',
    );
    await launch(
      tester,
      settings,
      platform: TargetPlatform.windows,
      size: const Size(640, 480),
    );
    expect(language.hitTestable(), findsOneWidget);
    expect(finish.hitTestable(), findsOneWidget);
    final buttonRect = tester.getRect(finish);
    final aiMode = find.widgetWithText(
      shadcn.RadioCard<WorkspaceMode>,
      'AI mode',
    );
    await tester.ensureVisible(aiMode);
    await tester.pumpAndSettle();
    expect(tester.getRect(finish), buttonRect);
    expect(aiMode.hitTestable(), findsOneWidget);
    await tap(tester, aiMode);
    expect(settings.workspacePreferences.mode, WorkspaceMode.ai);
    expect(finish.hitTestable(), findsOneWidget);
    await tap(tester, finish);
    expect(dialog, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('完成标记读取异常不阻塞启动，恢复后补显，偏好保存失败保留原值', (tester) async {
    final settings = _UnavailableSettings();
    await launch(tester, settings);
    expect(dialog, findsNothing);
    expect(settings.initialSetupCompleted, isFalse);
    settings.failRead = false;
    await restart(tester, settings);
    await tap(
      tester,
      find.widgetWithText(shadcn.RadioCard<AppThemeMode>, '深色'),
    );
    expect(choice<AppThemeMode>(tester), AppThemeMode.system);
    expect(settings.themeMode, AppThemeMode.system);
    expect(settings.initialSetupCompleted, isFalse);
    expect(tester.widget<shadcn.PrimaryButton>(finish).onPressed, isNotNull);
    expect(find.text('主题模式保存失败，请重试'), findsOneWidget);
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(find.text('主题模式保存失败，请重试'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('偏好写入期间不可提前完成，标记失败允许重试或下次再说', (tester) async {
    final settings = _DelayedSettings();
    await launch(tester, settings);
    // 两次操作在控件禁用前的同一帧发出。
    await tester.tap(find.widgetWithText(shadcn.RadioCard<AppThemeMode>, '深色'));
    await tester.tap(
      find.widgetWithText(shadcn.RadioCard<WorkspaceMode>, 'AI 模式'),
    );
    await tester.pumpAndSettle();
    expect(tester.widget<shadcn.PrimaryButton>(finish).onPressed, isNull);
    expect(settings.attempts, 0);
    settings.themeWrite.complete();
    await tester.pumpAndSettle();
    expect(tester.widget<shadcn.PrimaryButton>(finish).onPressed, isNull);
    settings.modeWrite.complete();
    await tester.pumpAndSettle();
    expect(settings.workspacePreferences.mode, WorkspaceMode.ai);
    await tap(tester, finish);
    expect(settings.initialSetupCompleted, isFalse);
    expect(find.text('重试'), findsOneWidget);
    await tap(tester, find.text('下次再说'));
    expect(dialog, findsNothing);
    await restart(tester, settings);
    expect(choice<AppThemeMode>(tester), AppThemeMode.dark);
    await tap(tester, finish);
    settings.failCompletion = false;
    await tap(tester, find.text('重试'));
    expect(settings.attempts, 3);
    expect(settings.initialSetupCompleted, isTrue);
    expect(dialog, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('直接确认记住当前系统语言，保存期间弹出关窗确认时只关闭已完成的引导', (tester) async {
    await tester.runAsync(AppTranslations.load);
    Get.locale = null;
    tester.platformDispatcher.localeTestValue = const Locale('zh', 'TW');
    addTearDown(tester.platformDispatcher.clearLocaleTestValue);
    final settings = _DelayedSettings()
      ..failCompletion = false
      ..completionWrite = Completer<void>();
    await launch(tester, settings);
    expect(find.text('歡迎使用 PagaShell'), findsOneWidget);
    await tap(tester, finish);
    expect(settings.attempts, 1);
    final confirm = confirmBackgroundServicesOnClose({
      BackgroundService.portForward,
    });
    await tester.pumpAndSettle();
    settings.completionWrite!.complete();
    await tester.pumpAndSettle();
    expect(settings.initialSetupCompleted, isTrue);
    expect(settings.languageCode, 'zh_TW');
    expect(
      find.byKey(const ValueKey('window-close-confirmation')),
      findsOneWidget,
    );
    await tap(tester, find.text('取消'));
    expect(await confirm, isNull);
    expect(dialog, findsNothing);
    expect(Get.isDialogOpen, isNot(true));
    await restart(tester, settings);
    expect(Get.locale, AppTranslations.traditionalChineseLocale);
    expect(dialog, findsNothing);
    expect(tester.takeException(), isNull);
  });
}
