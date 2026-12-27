import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../../domain/entities/host.dart';
import '../../../domain/ssh/ssh_engine.dart';
import '../../../domain/vault/secret_store.dart';
import '../../components/app_dialog.dart';
import '../../components/app_icon.dart';
import '../../components/app_icon_button.dart';
import '../../components/app_radio_card_field.dart';
import '../../components/app_text_form_field.dart';
import '../../navigation/app_navigation.dart';
import '../../theme/app_theme.dart';

enum _Phase { editing, copying, retry, saving }

/// 服务、网关和可复用凭证的输入由当前弹窗持有，关闭后一起释放。
mixin LoginForm<T extends StatefulWidget> on State<T> {
  final formKey = GlobalKey<FormState>();
  final passwordInput = TextEditingController();
  final privateKeyInput = TextEditingController();
  final passphraseInput = TextEditingController();
  final fingerprintInput = TextEditingController();
  late final TextEditingController usernameInput;
  late ServiceType serviceType;
  bool _obscure = true;
  _Phase _phase = _Phase.editing;
  String? formError;

  bool get forIdentity;
  Future<SshCredentials?> readCopy();

  bool get saving => _phase == _Phase.saving;
  bool get copying => _phase == _Phase.copying;
  bool get canSave => _phase == _Phase.editing;
  bool get canEditLogin => !saving && !copying;

  @override
  void dispose() {
    usernameInput.dispose();
    passwordInput.dispose();
    privateKeyInput.dispose();
    passphraseInput.dispose();
    fingerprintInput.dispose();
    super.dispose();
  }

  Future<void> copyLogin() async {
    if (!canEditLogin) return;
    setState(() {
      _phase = _Phase.copying;
      formError = null;
    });
    try {
      final credentials = await readCopy();
      if (!mounted) return;
      setState(() {
        passwordInput.text = credentials?.password ?? '';
        privateKeyInput.text = credentials?.privateKey ?? '';
        passphraseInput.text = credentials?.passphrase ?? '';
        _phase = _Phase.editing;
        if (forIdentity && credentials == null) formError = '凭证密文不存在，请重新输入';
      });
    } on Object catch (e) {
      if (!mounted) return;
      setState(() {
        _phase = _Phase.retry;
        formError = switch (e) {
          SecretStoreException(:final message) ||
          SshEngineException(:final message) when forIdentity => message,
          _ => '无法读取系统钥匙串，请解锁后重试',
        };
      });
    }
  }

  Future<void> saveLogin(Future<void> Function() commit) async {
    if (!canSave) return;
    setState(() {
      _phase = _Phase.saving;
      formError = null;
    });
    try {
      await commit();
    } on Object catch (e) {
      if (mounted) {
        formError = switch (e) {
          SecretStoreException(:final message) ||
          SshEngineException(:final message) => message,
          StateError(:final message) when !forIdentity => message.toString(),
          _ => '保存失败，请重试',
        };
      }
    } finally {
      if (mounted) setState(() => _phase = _Phase.editing);
    }
  }

  String? requiredText(String? value) =>
      value == null || value.trim().isEmpty ? '必填'.tr : null;

  Widget serviceTypeField(ValueChanged<ServiceType>? onSwitchFrom) =>
      AppRadioCardField<ServiceType>(
        key: ValueKey(forIdentity ? 'identity-service-type' : 'service-type'),
        initialValue: serviceType,
        label: (forIdentity ? '凭证类型' : '服务类型').tr,
        compact: !forIdentity,
        items: [
          for (final type in ServiceType.values)
            if (!forIdentity || !type.usesTerminalLogin)
              AppRadioCardOption(
                value: type,
                icon: AppIcons.forServiceType(type),
                child: Text(type.label),
              ),
        ],
        onChanged: onSwitchFrom == null
            ? null
            : (type) {
                if (type == serviceType) return;
                setState(() {
                  if (usernameInput.text.trim().isEmpty ||
                      usernameInput.text == serviceType.defaultUsername) {
                    usernameInput.text = type.defaultUsername;
                  }
                  final previous = serviceType;
                  serviceType = type;
                  onSwitchFrom(previous);
                });
              },
      );

  Widget usernameField() {
    final vnc = serviceType == ServiceType.vnc;
    return AppTextFormField(
      key: ValueKey(forIdentity ? 'identity-username' : 'host-username'),
      controller: usernameInput,
      enabled: !forIdentity || !saving,
      decoration: AppInputDecoration(
        labelText: (vnc ? '用户名（可选）' : '用户名').tr,
        hintText: vnc ? 'macOS 屏幕共享填写系统用户名；标准 VNC 留空'.tr : null,
      ),
      validator: vnc ? null : requiredText,
    );
  }

  Widget passwordField({
    String? hint,
    String label = '密码',
    FormFieldValidator<String>? validator,
  }) => AppTextFormField(
    key: ValueKey(forIdentity ? 'identity-password' : 'host-password'),
    controller: passwordInput,
    enabled: !copying && (!forIdentity || !saving),
    obscureText: _obscure,
    validator: validator,
    decoration: AppInputDecoration(
      labelText: label.tr,
      hintText: hint?.tr,
      suffixIcon: AppIconButton(
        density: shadcn.ButtonDensity.compact,
        icon: AppIcon(
          _obscure ? AppIcons.eyeOff : AppIcons.eye,
          size: AppTheme.inputIconSize,
        ),
        onPressed: () => setState(() => _obscure = !_obscure),
      ),
    ),
  );

  Widget? get retryCopy => _phase != _Phase.retry
      ? null
      : shadcn.OutlineButton(onPressed: copyLogin, child: Text('重试'.tr));

  Widget loginDialog<R>({
    required String title,
    required List<Widget> fields,
    required VoidCallback? onSave,
    VoidCallback? onConnect,
  }) => PopScope<R>(
    canPop: !saving,
    child: AppDialog(
      scrollable: true,
      title: Text(title.tr),
      content: SizedBox(
        width: 420,
        child: Form(
          key: formKey,
          child: Column(mainAxisSize: MainAxisSize.min, children: fields),
        ),
      ),
      actions: [
        shadcn.OutlineButton(
          onPressed: saving ? null : () => AppNavigation.closeDialog<void>(),
          child: Text('取消'.tr),
        ),
        if (onConnect != null)
          shadcn.OutlineButton(
            key: const ValueKey('host-save-connect'),
            onPressed: canSave && onSave != null ? onConnect : null,
            child: Text('保存并连接'.tr),
          ),
        shadcn.PrimaryButton(
          onPressed: canSave ? onSave : null,
          child: Text(switch (_phase) {
            _Phase.copying => '读取中…'.tr,
            _Phase.saving => '保存中…'.tr,
            _ => '保存'.tr,
          }),
        ),
      ],
    ),
  );
}
