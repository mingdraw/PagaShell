import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/settings/settings_controller.dart';
import '../components/app_dialog.dart';
import '../components/app_icon.dart';
import '../localization/app_translations.dart';
import '../navigation/app_navigation.dart';
import '../theme/app_theme.dart';
import 'appearance_fields.dart';

Future<void> showInitialSetupDialog(SettingsController settings) =>
    AppNavigation.dialog<void>(
      _InitialSetupDialog(settings: settings),
      barrierDismissible: false,
    );

class const _InitialSetupDialog({required final SettingsController settings})
    extends StatefulWidget {
  @override
  State<_InitialSetupDialog> createState() => _InitialSetupDialogState();
}

class _InitialSetupDialogState extends State<_InitialSetupDialog> {
  int _pendingChanges = 0;
  bool _finishing = false;
  bool _failed = false;

  bool get _busy => _pendingChanges > 0 || _finishing;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 保存期间若弹出关窗确认，等引导重新位于顶层后再关闭它。
    if (ModalRoute.isCurrentOf(context) == true &&
        _finishing &&
        !widget.settings.needsInitialSetup) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _closeIfCurrent());
    }
  }

  void _closeIfCurrent() {
    if (mounted && ModalRoute.isCurrentOf(context) == true) {
      AppNavigation.closeDialog<void>();
    }
  }

  Future<void> _finish() async {
    if (_busy) return;
    setState(() => _finishing = true);
    try {
      await widget.settings.completeInitialSetup(
        language: AppTranslations.languageCodeForLocale(
          Get.locale ?? AppTranslations.defaultLocale,
        ),
      );
    } on Object {
      if (mounted) {
        setState(() {
          _failed = true;
          _finishing = false;
        });
      }
      return;
    }
    _closeIfCurrent();
  }

  @override
  Widget build(BuildContext context) {
    final theme = AppTheme.initialSetupTheme(context);
    final colors = theme.colorScheme;
    final busy = _busy;
    final fields = AppearanceFields(
      settings: widget.settings,
      enabled: !busy,
      onSavingChanged: (saving) {
        if (mounted) setState(() => _pendingChanges += saving ? 1 : -1);
      },
      onLocaleChanged: () {
        if (mounted) setState(() {});
      },
    );
    return PopScope(
      canPop: false,
      child: shadcn.Theme(
        data: theme,
        child: Obx(
          () => AppDialog(
            key: const ValueKey('initial-setup'),
            maxWidth: AppTheme.initialSetupMaxWidth,
            scrollable: true,
            title: Row(
              spacing: 12,
              children: [
                Image.asset(
                  'assets/branding/app_icon_256.png',
                  width: 40,
                  height: 40,
                  excludeFromSemantics: true,
                ),
                Expanded(child: Text('欢迎使用 PagaShell'.tr)),
                SizedBox(
                  width: AppTheme.initialSetupLanguageWidth,
                  child: fields.language(showLabel: false),
                ),
              ],
            ),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 20,
              children: [fields.theme(), fields.mode(describe: true)],
            ),
            feedback: _failed
                ? Text(
                    '无法保存引导状态。可重试，或下次启动时再设置。'.tr,
                    style: TextStyle(color: colors.destructive),
                  )
                : null,
            actions: [
              Row(
                spacing: 12,
                children: [
                  if (_failed)
                    shadcn.GhostButton(
                      onPressed: busy
                          ? null
                          : () => AppNavigation.closeDialog<void>(),
                      child: Text('下次再说'.tr),
                    )
                  else
                    Expanded(
                      child: Text(
                        '可随时在「设置 → 通用」中更改这些选项。'.tr,
                        style: TextStyle(
                          fontSize: 12,
                          color: colors.mutedForeground,
                        ),
                      ),
                    ),
                  if (_failed) const Spacer(),
                  shadcn.PrimaryButton(
                    key: const ValueKey('initial-setup-finish'),
                    onPressed: busy ? null : _finish,
                    trailing: const AppIcon(AppIcons.arrowRight, size: 16),
                    child: Text(
                      (_finishing
                              ? '正在保存…'
                              : _failed
                              ? '重试'
                              : '开始使用')
                          .tr,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
