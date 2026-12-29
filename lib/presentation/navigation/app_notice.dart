import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../localization/app_translations.dart';
import '../theme/app_theme.dart';

/// shadcn 提示条；调用方只传经过脱敏的用户文案。
abstract final class AppNotice {
  static final _active =
      Expando<Map<(AppIcons, String), shadcn.ToastOverlay>>();

  static Widget surfaceTheme(BuildContext context, Widget child) =>
      shadcn.ComponentTheme<shadcn.ToastTheme>(
        data: const shadcn.ToastTheme(
          toastConstraints: BoxConstraints(maxWidth: 400),
        ),
        child: child,
      );

  static void error(String message) {
    _show(
      AppTranslations.error(message),
      AppIcons.circleAlert,
      StatusColors.failed,
    );
  }

  static void success(String message) {
    _show(message.tr, AppIcons.check, StatusColors.ready);
  }

  static void warning(String message) {
    _show(message, AppIcons.circleAlert, StatusColors.connecting);
  }

  static void _show(String message, AppIcons icon, Color accent) {
    final context = Get.key.currentState?.overlay?.context;
    if (context == null) return;
    final notices = _active[context] ??= {};
    final key = (icon, message);
    if (notices[key]?.isShowing == true) return;
    late final shadcn.ToastOverlay handle;
    handle = shadcn.showToast(
      context: context,
      location: shadcn.ToastLocation.bottomCenter,
      onClosed: () {
        if (identical(notices[key], handle)) notices.remove(key);
      },
      builder: (context, overlay) => RepaintBoundary(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 400),
          child: shadcn.SurfaceCard(
            surfaceBlur: 0,
            surfaceOpacity: AppTheme.overlayOpacity(context),
            borderColor: accent.withValues(alpha: 0.45),
            child: shadcn.Row(
              mainAxisSize: shadcn.MainAxisSize.min,
              children: [
                AppIcon(icon, size: 16, color: accent),
                const shadcn.SizedBox(width: 10),
                shadcn.Flexible(child: shadcn.Text(message)),
                const shadcn.SizedBox(width: 8),
                SizedBox.square(
                  dimension: 20,
                  child: AppIconButton.text(
                    key: const ValueKey('app-notice-close'),
                    semanticLabel: '关闭提示'.tr,
                    tooltip: '关闭'.tr,
                    density: shadcn.ButtonDensity.compact,
                    onPressed: overlay.close,
                    icon: const AppIcon(AppIcons.x, size: 12),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    notices[key] = handle;
  }
}
