import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/settings/settings_controller.dart';
import '../../application/tray/system_tray_controller.dart';
import '../../domain/entities/app_theme_mode.dart';
import '../../domain/entities/workspace_preferences.dart';
import '../components/app_icon.dart';
import '../components/app_radio_card_field.dart';
import '../components/app_select_field.dart';
import '../localization/app_translations.dart';
import '../navigation/app_notice.dart';

/// 引导和通用设置在各自的 Obx 中按需排列同一组控件。
class const AppearanceFields({
  required final SettingsController settings,
  required final VoidCallback onLocaleChanged,
  final bool enabled = true,
  final ValueChanged<bool>? onSavingChanged,
}) {
  Future<void> _save(Future<void> Function() change, String error) async {
    onSavingChanged?.call(true);
    try {
      await change();
    } on Object {
      AppNotice.error(error);
    } finally {
      onSavingChanged?.call(false);
    }
  }

  Widget theme() => AppRadioCardField<AppThemeMode>(
    label: '主题模式'.tr,
    compact: true,
    initialValue: settings.themeMode.value,
    items: [
      for (final (mode, icon, label) in const [
        (AppThemeMode.system, AppIcons.monitor, '自动'),
        (AppThemeMode.light, AppIcons.sun, '浅色'),
        (AppThemeMode.dark, AppIcons.moon, '深色'),
        (AppThemeMode.glass, AppIcons.layers, '玻璃'),
      ])
        AppRadioCardOption(value: mode, icon: icon, child: Text(label.tr)),
    ],
    onChanged: enabled
        ? (value) => _save(() => settings.setThemeMode(value), '主题模式保存失败，请重试')
        : null,
  );

  Widget mode({bool describe = false}) => AppRadioCardField<WorkspaceMode>(
    key: const ValueKey('workspace-mode'),
    label: '模式'.tr,
    compact: true,
    initialValue: settings.workspacePreferences.value.mode,
    items: [
      for (final mode in WorkspaceMode.values)
        AppRadioCardOption(
          value: mode,
          child: _ModePreview(mode, describe: describe),
        ),
    ],
    onChanged: enabled
        ? (mode) => _save(
            () => settings.setWorkspacePreferences(mode: mode),
            '模式保存失败，请重试',
          )
        : null,
  );

  Widget language({bool showLabel = true}) => AppSelectField<Locale>(
    label: '语言'.tr,
    showLabel: showLabel,
    initialValue:
        AppTranslations.localeForLanguageCode(settings.languageCode.value) ??
        Get.locale ??
        AppTranslations.defaultLocale,
    items: const [
      AppSelectOption(
        value: AppTranslations.defaultLocale,
        child: Text('简体中文'),
      ),
      AppSelectOption(
        value: AppTranslations.traditionalChineseLocale,
        child: Text('繁體中文'),
      ),
      AppSelectOption(
        value: AppTranslations.englishLocale,
        child: Text('English'),
      ),
    ],
    onChanged: !enabled || settings.savingLanguage.value
        ? null
        : (value) {
            if (value == null) return;
            _save(() => _setLanguage(value), '语言设置保存失败，请重试');
          },
  );

  Future<void> _setLanguage(Locale value) async {
    final code = AppTranslations.languageCodeForLocale(value);
    await settings.setLanguageCode(
      code,
      prepare: () async {
        await AppTranslations.prepareLocale(value);
        AppTranslations.registerLoaded();
      },
    );
    if (settings.languageCode.value != code) return;
    await Get.updateLocale(value);
    if (Get.isRegistered<SystemTrayController>()) {
      Get.find<SystemTrayController>().refreshMenu();
    }
    onLocaleChanged();
  }
}

class const _ModePreview(
  final WorkspaceMode mode, {
  required final bool describe,
}) extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final standard = mode == WorkspaceMode.standard;
    final highlightChat = describe && !standard;
    Widget pane(int flex, Color color, [AppIcons? icon]) => Expanded(
      flex: flex,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: color,
          borderRadius: BorderRadius.circular(3),
        ),
        child: Center(
          child: icon == null
              ? null
              : AppIcon(
                  icon,
                  size: 14,
                  color: icon == AppIcons.terminal || highlightChat
                      ? colors.primaryForeground
                      : colors.foreground,
                ),
        ),
      ),
    );
    final preview = Column(
      mainAxisSize: MainAxisSize.min,
      spacing: 6,
      children: [
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 148, maxHeight: 38),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 3,
            children: [
              pane(2, colors.border),
              if (standard) pane(5, colors.primary, AppIcons.terminal),
              pane(
                standard ? 3 : 8,
                highlightChat ? colors.primary : colors.secondary,
                AppIcons.bot,
              ),
            ],
          ),
        ),
        Text(
          (standard ? '标准模式' : 'AI 模式').tr,
          textAlign: TextAlign.center,
          style: describe
              ? const TextStyle(height: 1.4, fontWeight: FontWeight.w600)
              : null,
        ),
        if (describe)
          Text(
            (standard ? '以终端和远程桌面为主' : '以 AI 对话为主，按需展开工作区').tr,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 12,
              height: 1.4,
              color: colors.mutedForeground,
            ),
          ),
      ],
    );
    return describe
        ? Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: preview,
          )
        : preview;
  }
}
