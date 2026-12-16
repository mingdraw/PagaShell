import 'package:flutter/widgets.dart';
import 'package:get/get.dart';

import '../../components/app_icon.dart';
import '../../components/app_icon_button.dart';
import '../../settings/settings_page.dart';

/// 顶部统一设置入口，打开或聚焦工作区内的设置标签。
class SettingsMenuButton extends StatelessWidget {
  const SettingsMenuButton({super.key});

  @override
  Widget build(BuildContext context) => AppIconButton(
    key: const ValueKey('app-settings-button'),
    semanticLabel: '设置'.tr,
    tooltip: '设置'.tr,
    icon: const AppIcon(AppIcons.settings, size: 16),
    onPressed: openSettingsPage,
  );
}
