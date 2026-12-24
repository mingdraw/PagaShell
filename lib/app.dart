import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'application/app_binding.dart';
import 'application/settings/settings_controller.dart';
import 'application/tray/system_tray_controller.dart';
import 'domain/entities/app_theme_mode.dart';
import 'domain/repositories/settings_repository.dart';
import 'domain/window/app_window.dart';
import 'presentation/components/app_launch_splash.dart';
import 'presentation/localization/app_translations.dart';
import 'presentation/navigation/app_notice.dart';
import 'presentation/navigation/app_routes.dart';
import 'presentation/theme/app_theme.dart';

class PagaShellApp extends StatefulWidget {
  const PagaShellApp({
    super.key,
    this.binding,
    this.platform,
    this.onWindowsWindowReady,
  });

  /// 依赖装配。默认使用持久化的 [AppBinding]；测试可注入内存实现的替身。
  final Bindings? binding;

  /// 默认使用运行平台；组件测试可显式指定目标桌面平台。
  final TargetPlatform? platform;

  /// Called once Windows startup preferences have been applied to the runner.
  final VoidCallback? onWindowsWindowReady;

  @override
  State<PagaShellApp> createState() => _PagaShellAppState();
}

class _PagaShellAppState extends State<PagaShellApp> {
  static const _windowChannel = MethodChannel('pagashell/window');
  late final SettingsController _settings;
  Worker? _themeSync;
  Worker? _glassSync;
  final _nativeGlass = false.obs;
  bool _glassRequested = false;
  int? _requestedGlassBlur;
  int _glassRevision = 0;
  bool _localeReady = false;
  bool _contentRevealed = false;

  @override
  void initState() {
    super.initState();
    Get.locale ??= AppTranslations.initialLocaleForDevice(
      WidgetsBinding.instance.platformDispatcher.locale,
    );
    Get.fallbackLocale = AppTranslations.defaultLocale;
    final initialLocale = Get.locale;
    if (initialLocale != null &&
        initialLocale != AppTranslations.defaultLocale &&
        !AppTranslations.hasLocale(initialLocale)) {
      unawaited(
        AppTranslations.prepareLocale(initialLocale).catchError((Object _) {}),
      );
    }
    AppTranslations.registerLoaded();
    Get.addPages(AppRoutes.pages);
    (widget.binding ?? AppBinding()).dependencies();
    _settings = Get.find<SettingsController>();
    final preferencesReady = _prepareInitialPreferences();
    if (widget.onWindowsWindowReady case final ready?) {
      unawaited(
        Future.wait([preferencesReady, _prepareWindowsWindow()])
            .whenComplete(ready),
      );
    }
  }

  Future<void> _prepareInitialPreferences() async {
    await _settings.ready;
    if (!mounted) return;
    final glassReady = _prepareGlass();
    var locale =
        AppTranslations.localeForLanguageCode(_settings.languageCode.value) ??
        Get.locale ??
        AppTranslations.defaultLocale;
    try {
      await AppTranslations.prepareLocale(locale);
    } on Object {
      // Asset failures should still allow the user to open settings or quit.
      locale = AppTranslations.defaultLocale;
    }
    if (!mounted) return;
    AppTranslations.registerLoaded();
    Get.locale = locale;
    if (Get.isRegistered<SystemTrayController>()) {
      Get.find<SystemTrayController>().refreshMenu();
    }
    await glassReady;
    if (!mounted) return;
    setState(() => _localeReady = true);
  }

  Future<void> _prepareGlass() async {
    _glassSync = everAll([_settings.themeMode, _settings.glassStyle], (_) {
      if (_settings.isGlassTheme != _glassRequested) {
        unawaited(_syncGlass());
      } else if (_glassRequested) {
        unawaited(_syncGlassBlur());
      }
    });
    if (_settings.isGlassTheme) await _syncGlass();
  }

  Future<void> _syncGlass() async {
    final revision = ++_glassRevision;
    _glassRequested = _settings.isGlassTheme;
    if (!_glassRequested) {
      _nativeGlass.value = false;
      _requestedGlassBlur = null;
      _settings.desktopBlurSupported.value = false;
    }
    var supported = false;
    try {
      supported = await Get.find<AppWindow>()
          .setGlassStyle(_glassRequested)
          .timeout(const Duration(seconds: 2));
    } on Object {
      // 无合成器、旧版宿主或通道不可用时，使用不透明的应用内渐变。
    }
    if (mounted && revision == _glassRevision) {
      _nativeGlass.value = _glassRequested && supported;
      if (_nativeGlass.value) await _syncGlassBlur();
    }
  }

  Future<void> _syncGlassBlur() async {
    if (!_nativeGlass.value ||
        (widget.platform ?? defaultTargetPlatform) != TargetPlatform.macOS) {
      return;
    }
    // 透景初始化期间也可能有拖动，始终读取最新值。实底无需合成桌面。
    final style = _settings.glassStyle.value;
    final radius = style.opacityPercent == 100 ? 0 : style.blur;
    if (_requestedGlassBlur == radius) return;
    _requestedGlassBlur = radius;
    final revision = _glassRevision;
    var supported = false;
    try {
      supported = await Get.find<AppWindow>()
          .setGlassBlur(radius)
          .timeout(const Duration(seconds: 2));
    } on Object {
      // 旧版宿主或系统不支持调节半径时，仍可透出桌面并模糊应用内弹层。
    }
    if (mounted &&
        revision == _glassRevision &&
        radius == _requestedGlassBlur) {
      _settings.desktopBlurSupported.value = supported;
    }
  }

  Widget _buildSurface(BuildContext context, Widget child) {
    final base = shadcn.Theme.of(context);
    final highContrast = MediaQuery.highContrastOf(context);
    final content = AppNotice.surfaceTheme(context, child);
    return Obx(() {
      final theme = _settings.isGlassTheme
          ? AppTheme.withGlass(base, _settings.glassStyle.value)
          : base;
      return shadcn.Theme(
        data: theme,
        child: DecoratedBox(
          decoration: AppTheme.windowDecoration(
            theme,
            native: _nativeGlass.value && !highContrast,
          ),
          child: content,
        ),
      );
    });
  }

  Future<void> _prepareWindowsWindow() async {
    await _settings.ready;
    if (!mounted) return;
    _themeSync = ever(
      _settings.themeMode,
      (mode) => unawaited(_syncNativeTheme(mode)),
    );
    await Future.wait([
      _syncNativeTheme(_settings.themeMode.value),
      _restoreWindowPlacement(),
    ]);
  }

  Future<void> _syncNativeTheme(AppThemeMode mode) async {
    final brightness = mode == AppThemeMode.glass ? AppThemeMode.dark : mode;
    try {
      await _windowChannel
          .invokeMethod<void>('setThemeBrightness', brightness.name)
          .timeout(const Duration(seconds: 2));
    } on Exception {
      // Use the runner's system theme if the channel is unavailable.
    }
  }

  Future<void> _restoreWindowPlacement() async {
    final repository = Get.find<SettingsRepository>();
    if (repository is! WindowPlacementRepository) return;
    try {
      final placement = await (repository as WindowPlacementRepository)
          .readWindowPlacement()
          .timeout(const Duration(seconds: 2));
      if (!mounted || placement == null) return;
      await _windowChannel
          .invokeMethod<void>('restoreWindowPlacement', placement.toJson())
          .timeout(const Duration(seconds: 2));
    } on Object {
      // The runner can open at its default position if restoration fails.
    }
  }

  @override
  void dispose() {
    _themeSync?.dispose();
    _glassSync?.dispose();
    super.dispose();
  }

  void _scheduleContentReveal(TargetPlatform platform) {
    if (_contentRevealed) return;
    _contentRevealed = true;
    AppLaunchSplash.scheduleRevealContent(platform: platform);
  }

  @override
  Widget build(BuildContext context) {
    if (!_localeReady) {
      return Obx(() => AppLaunchSplash(themeMode: _settings.themeMode.value));
    }
    return Obx(() {
      // 首帧使用已保存的模式，避免启动时先显示系统主题再跳变。
      if (!_settings.isLoaded.value) {
        return AppLaunchSplash(themeMode: _settings.themeMode.value);
      }
      final savedLocale = AppTranslations.localeForLanguageCode(
        _settings.languageCode.value,
      );
      if (savedLocale != null &&
          Get.locale != savedLocale &&
          AppTranslations.hasLocale(savedLocale)) {
        Get.locale = savedLocale;
        if (Get.isRegistered<SystemTrayController>()) {
          Get.find<SystemTrayController>().refreshMenu();
        }
      }
      final targetPlatform = widget.platform ?? defaultTargetPlatform;
      _scheduleContentReveal(targetPlatform);
      return shadcn.ShadcnApp(
        title: 'PagaShell',
        debugShowCheckedModeBanner: false,
        enableScrollInterception: false,
        scrollBehavior: _DesktopScrollBehavior(targetPlatform),
        surfaceBuilder: _buildSurface,
        locale: Get.locale ?? AppTranslations.defaultLocale,
        supportedLocales: AppTranslations.supportedLocales,
        themeMode: switch (_settings.themeMode.value) {
          AppThemeMode.system => shadcn.ThemeMode.system,
          AppThemeMode.light => shadcn.ThemeMode.light,
          AppThemeMode.dark || AppThemeMode.glass => shadcn.ThemeMode.dark,
        },
        theme: AppTheme.lightFor(
          targetPlatform,
          overridePlatform: widget.platform != null,
        ),
        darkTheme: AppTheme.darkFor(
          targetPlatform,
          overridePlatform: widget.platform != null,
        ),
        scaling: shadcn.AdaptiveScaling.desktop,
        navigatorKey: Get.key,
        navigatorObservers: [GetObserver(null, Get.routing)],
        initialRoute: AppRoutes.workspace,
        // The default initial-route generator also requests '/'. Our fallback
        // maps that to ShellPage too, registering two native close listeners.
        onGenerateInitialRoutes: (initialRoute) => [
          _generateRoute(RouteSettings(name: initialRoute)),
        ],
        onGenerateRoute: _generateRoute,
      );
    });
  }

  Route<void> _generateRoute(RouteSettings settings) {
    final page = AppRoutes.pages.firstWhere(
      (page) => page.name == settings.name,
      orElse: () => AppRoutes.pages.first,
    );
    return GetPageRoute<void>(
      settings: settings,
      routeName: page.name,
      page: page.page,
      binding: page.binding,
      bindings: page.bindings,
      middlewares: page.middlewares,
      transition: Transition.noTransition,
    );
  }
}

class _DesktopScrollBehavior extends shadcn.ShadcnScrollBehavior {
  const _DesktopScrollBehavior(this.platform);

  final TargetPlatform platform;

  @override
  ScrollPhysics getScrollPhysics(BuildContext context) => switch (platform) {
    TargetPlatform.windows ||
    TargetPlatform.linux => const ClampingScrollPhysics(),
    _ => super.getScrollPhysics(context),
  };
}
