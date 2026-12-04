import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../../application/session/session_controller.dart';
import '../../components/app_icon.dart';
import '../../components/app_icon_button.dart';
import '../../settings/settings_page.dart';

/// 顶部统一设置入口，打开或聚焦工作区内的设置标签。
class SettingsMenuButton extends StatelessWidget {
  const SettingsMenuButton({super.key});

  @override
  Widget build(BuildContext context) {
    final theme = shadcn.Theme.of(context);
    Widget button(bool active) => Semantics(
      selected: active,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: active ? theme.colorScheme.accent : null,
          borderRadius: theme.borderRadiusMd,
        ),
        child: AppIconButton(
          key: const ValueKey('app-settings-button'),
          semanticLabel: '设置'.tr,
          tooltip: '设置'.tr,
          icon: const AppIcon(AppIcons.settings, size: 16),
          onPressed: openSettingsPage,
        ),
      ),
    );
    if (!Get.isRegistered<SessionController>()) return button(false);
    final sessions = Get.find<SessionController>();
    return Obx(
      () => button(
        sessions.activeSessionId.value == SessionController.settingsSessionId,
      ),
    );
  }
}
