import 'dart:async';
import 'dart:ui' show AppExitType;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/settings/app_password_controller.dart';
import '../components/app_dialog.dart';
import '../components/app_launch_splash.dart';
import '../components/app_text_form_field.dart';
import '../localization/app_translations.dart';
import '../navigation/app_navigation.dart';
import '../theme/app_theme.dart';
import 'settings_page_layout.dart';

/// Do not mount the workspace (including GetX bindings and auto-start services)
/// until the local credential check has completed.
class AppPasswordGate extends StatefulWidget {
  const AppPasswordGate({
    required this.controller,
    required this.child,
    this.showWindow,
    this.initialRequiresUnlock,
    this.preResolvedUnlocked = false,
    super.key,
  });

  final AppPasswordController controller;
  final Widget child;
  final VoidCallback? showWindow;
  final Future<bool>? initialRequiresUnlock;
  final bool preResolvedUnlocked;

  @override
  State<AppPasswordGate> createState() => _AppPasswordGateState();
}

class _AppPasswordGateState extends State<AppPasswordGate> {
  bool _open = false;
  bool _checking = true;
  bool _failed = false;
  bool _contentRevealed = false;

  @override
  void initState() {
    super.initState();
    if (widget.preResolvedUnlocked) {
      _open = true;
      _checking = false;
      return;
    }
    unawaited(_check(initialCheck: widget.initialRequiresUnlock));
  }

  Future<void> _check({Future<bool>? initialCheck}) async {
    try {
      if (!await (initialCheck ?? widget.controller.requiresUnlock())) {
        if (mounted) setState(() => _open = true);
        return;
      }
      _failed = false;
    } on Object {
      _failed = true;
    }
    if (!mounted) return;
    final locale =
        AppTranslations.localeForLanguageCode(
          WidgetsBinding.instance.platformDispatcher.locale.toLanguageTag(),
        ) ??
        AppTranslations.defaultLocale;
    try {
      await AppTranslations.prepareLocale(locale);
      AppTranslations.registerLoaded();
      Get.locale = locale;
    } on Object {
      Get.locale = AppTranslations.defaultLocale;
    }
    if (!mounted) return;
    setState(() => _checking = false);
    widget.showWindow?.call();
  }

  @override
  Widget build(BuildContext context) {
    if (_open) return widget.child;
    if (_checking) return const AppLaunchSplash();
    if (!_contentRevealed) {
      _contentRevealed = true;
      AppLaunchSplash.scheduleRevealContent();
    }
    return shadcn.ShadcnApp(
      debugShowCheckedModeBanner: false,
      theme: AppTheme.lightFor(defaultTargetPlatform),
      darkTheme: AppTheme.darkFor(defaultTargetPlatform),
      locale: Get.locale,
      supportedLocales: AppTranslations.supportedLocales,
      home: shadcn.Scaffold(
        child: _failed
            ? AppDialog(
                title: const Text('PagaShell'),
                content: Text('无法检查应用主密码，请解锁系统钥匙串后重试。'.tr),
                actions: [
                  _quitButton(),
                  shadcn.PrimaryButton(
                    onPressed: () {
                      setState(() => _checking = true);
                      unawaited(_check());
                    },
                    child: Text('重试'.tr),
                  ),
                ],
              )
            : _PasswordForm(
                controller: widget.controller,
                onUnlocked: () => setState(() => _open = true),
              ),
      ),
    );
  }
}

Widget _quitButton() => shadcn.OutlineButton(
  onPressed: () =>
      ServicesBinding.instance.exitApplication(AppExitType.required),
  child: Text('退出应用'.tr),
);

class AppPasswordSection extends StatelessWidget {
  const AppPasswordSection({super.key});

  @override
  Widget build(BuildContext context) {
    final controller = Get.find<AppPasswordController>();
    void edit({bool disable = false}) {
      unawaited(
        AppNavigation.dialog<void>(
          _PasswordForm(controller: controller, disable: disable),
          barrierDismissible: false,
        ),
      );
    }

    return SettingsSectionCard(
      title: '应用主密码',
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 12,
        children: [
          Text('启用后，每次启动 PagaShell 都需要验证主密码。主密码仅保护应用入口，不改变凭据保险库的加密方式。'.tr),
          Obx(
            () => Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                shadcn.OutlineButton(
                  size: shadcn.ButtonSize.small,
                  onPressed: () => edit(),
                  child: Text(
                    (controller.enabled.value ? '更改主密码' : '启用主密码').tr,
                  ),
                ),
                if (controller.enabled.value)
                  shadcn.OutlineButton(
                    size: shadcn.ButtonSize.small,
                    onPressed: () => edit(disable: true),
                    child: Text('停用主密码'.tr),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _PasswordForm extends StatefulWidget {
  const _PasswordForm({
    required this.controller,
    this.onUnlocked,
    this.disable = false,
  });
  final AppPasswordController controller;
  final VoidCallback? onUnlocked;
  final bool disable;

  @override
  State<_PasswordForm> createState() => _PasswordFormState();
}

class _PasswordFormState extends State<_PasswordForm> {
  final _current = TextEditingController();
  final _replacement = TextEditingController();
  final _confirm = TextEditingController();
  bool _busy = false;
  String? _error;

  bool get _unlock => widget.onUnlocked != null;
  bool get _newPassword => !_unlock && !widget.disable;

  @override
  void dispose() {
    for (final field in [_current, _replacement, _confirm]) {
      field.dispose();
    }
    super.dispose();
  }

  Future<void> _submit() async {
    if (_busy) return;
    if (_newPassword && _replacement.text.trim().isEmpty) {
      setState(() => _error = '主密码不能为空');
      return;
    }
    if (_newPassword && _replacement.text != _confirm.text) {
      setState(() => _error = '两次输入的主密码不一致');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final ok = _unlock
          ? await widget.controller.unlock(_current.text)
          : await widget.controller.change(
              current: _current.text,
              replacement: widget.disable ? null : _replacement.text,
            );
      if (!mounted) return;
      if (!ok) {
        _current.clear();
        setState(() => _error = '主密码不正确');
      } else if (_unlock) {
        widget.onUnlocked!();
      } else {
        AppNavigation.closeDialog<void>();
      }
    } on Object {
      if (mounted) setState(() => _error = '主密码操作失败，请检查系统钥匙串后重试。');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _field(
    TextEditingController controller,
    String label, {
    bool autofocus = false,
    bool last = false,
  }) => AppTextFormField(
    controller: controller,
    key: ValueKey(label),
    decoration: AppInputDecoration(labelText: label.tr),
    obscureText: true,
    enableSuggestions: false,
    autocorrect: false,
    smartPunctuation: false,
    autofocus: autofocus,
    enabled: !_busy,
    onFieldSubmitted: last ? (_) => _submit() : null,
  );

  @override
  Widget build(BuildContext context) {
    final current = _unlock || widget.controller.enabled.value;
    final title = _unlock
        ? '解锁 PagaShell'
        : widget.disable
        ? '停用主密码'
        : current
        ? '更改主密码'
        : '启用主密码';
    return PopScope(
      canPop: !_unlock && !_busy,
      child: AppDialog(
        title: Text(title.tr),
        scrollable: true,
        content: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: 12,
          children: [
            if (current)
              _field(_current, '当前主密码', autofocus: true, last: !_newPassword),
            if (_newPassword) ...[
              _field(_replacement, '新主密码', autofocus: !current),
              _field(_confirm, '确认主密码', last: true),
              Text('请妥善保管主密码。忘记后无法在应用内找回。'.tr),
            ],
          ],
        ),
        feedback: _error == null
            ? null
            : Text(
                _error!.tr,
                style: TextStyle(
                  color: shadcn.Theme.of(context).colorScheme.destructive,
                ),
              ),
        actions: [
          if (_unlock)
            _quitButton()
          else
            shadcn.OutlineButton(
              onPressed: _busy ? null : () => AppNavigation.closeDialog<void>(),
              child: Text('取消'.tr),
            ),
          shadcn.PrimaryButton(
            onPressed: _busy ? null : _submit,
            child: Text(
              (_busy
                      ? '处理中…'
                      : _unlock
                      ? '解锁'
                      : widget.disable
                      ? '停用主密码'
                      : '保存')
                  .tr,
            ),
          ),
        ],
      ),
    );
  }
}
