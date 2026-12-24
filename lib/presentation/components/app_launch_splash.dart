import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../domain/entities/app_theme_mode.dart';
import '../theme/app_theme.dart';

/// Pure-Flutter splash displayed while startup settings, locale assets, or the
/// app lock check are initializing, avoiding a blank frame or flash before
/// `ShadcnApp` mounts.
class AppLaunchSplash extends StatelessWidget {
  const AppLaunchSplash({this.themeMode = AppThemeMode.system, super.key});

  final AppThemeMode themeMode;

  static const _brandAsset = 'assets/branding/app_icon_256.png';
  static const _windowChannel = MethodChannel('pagashell/window');

  /// Notifies the native macOS window to fade out its launch overlay once a
  /// ready Flutter frame has been painted.
  static void scheduleRevealContent({TargetPlatform? platform}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if ((platform ?? defaultTargetPlatform) != TargetPlatform.macOS) return;
      try {
        unawaited(
          _windowChannel
              .invokeMethod<void>('revealContent')
              .catchError((Object _) {}),
        );
      } on Object {
        // Ignore in headless tests without platform channels.
      }
    });
  }

  Brightness _resolveBrightness(BuildContext context) => switch (themeMode) {
    AppThemeMode.light => Brightness.light,
    AppThemeMode.dark || AppThemeMode.glass => Brightness.dark,
    AppThemeMode.system =>
      MediaQuery.maybePlatformBrightnessOf(context) ??
          WidgetsBinding.instance.platformDispatcher.platformBrightness,
  };

  @override
  Widget build(BuildContext context) {
    final brightness = _resolveBrightness(context);
    final isDark = brightness == Brightness.dark;
    final canvas = AppTheme.launchCanvas(brightness);
    final accent = AppTheme.launchAccent(brightness);
    final titleColor = isDark
        ? const Color(0xFFE7ECF2)
        : const Color(0xFF14181F);
    final trackColor = isDark
        ? const Color(0xFF232832)
        : const Color(0xFFE3E8EF);

    return Directionality(
      textDirection: TextDirection.ltr,
      child: ColoredBox(
        color: canvas,
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(18),
                child: Image.asset(
                  _brandAsset,
                  width: 68,
                  height: 68,
                  filterQuality: FilterQuality.medium,
                  errorBuilder: (context, _, _) => DecoratedBox(
                    decoration: BoxDecoration(
                      color: trackColor,
                      borderRadius: BorderRadius.circular(18),
                    ),
                    child: const SizedBox(width: 68, height: 68),
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Text(
                'PagaShell',
                style: TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w600,
                  letterSpacing: -0.3,
                  color: titleColor,
                  decoration: TextDecoration.none,
                ),
              ),
              const SizedBox(height: 16),
              ClipRRect(
                borderRadius: BorderRadius.circular(999),
                child: SizedBox(
                  width: 96,
                  height: 3,
                  child: ColoredBox(color: accent),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
