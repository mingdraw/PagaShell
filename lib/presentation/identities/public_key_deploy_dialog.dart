import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/identities/public_key_deploy_controller.dart';
import '../../application/session/session_controller.dart';
import '../../domain/entities/host.dart';
import '../../domain/entities/identity.dart';
import '../../domain/ssh/host_key.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../../domain/ssh/ssh_public_key.dart';
import '../components/app_dialog.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_select_field.dart';
import '../components/app_text_form_field.dart';
import '../components/export_file.dart';
import '../navigation/app_navigation.dart';
import '../ssh/host_key_confirmation.dart';
import '../ssh/private_key_fields.dart';
import '../theme/app_theme.dart';
import 'key_generation_state.dart';
import 'public_key_deploy_center_panel.dart';

/// 统一 SSH 免密部署入口：工作区会话控制器已就绪时直接打开全局唯一的「免密部署」页签，
/// 独立组件环境（无工作区时）降级为内嵌同一面板的弹窗。
Future<void> showPublicKeyDeployDialog(
  BuildContext context, {
  Identity? initialIdentity,
  Host? initialSourceHost,
  Future<bool> Function(Uint8List, String) saveFile = saveExportFile,
}) {
  if (Get.isRegistered<PublicKeyDeployController>() &&
      Get.isRegistered<SessionController>()) {
    final opened = Get.find<PublicKeyDeployController>().openDeployCenter(
      initialIdentity: initialIdentity,
      initialSourceHost: initialSourceHost,
    );
    if (opened != null) {
      return Future<void>.value();
    }
  }
  return AppNavigation.dialog<void>(
    AppDialog(
      key: const ValueKey('public-key-deploy-dialog'),
      title: Text('免密部署'.tr),
      maxWidth: 960,
      content: SizedBox(
        width: 900,
        height: 600,
        child: PublicKeyDeployCenterPanel(
          initialIdentity: initialIdentity,
          initialSourceHost: initialSourceHost,
          saveFile: saveFile,
        ),
      ),
      actions: [
        shadcn.OutlineButton(
          key: const ValueKey('deploy-close'),
          onPressed: () => AppNavigation.closeDialog<void>(),
          child: Text('关闭'.tr),
        ),
      ],
    ),
  );
}

/// 关闭当前及上层弹窗后，直接打开「免密部署」页签（无工作区时回退为弹窗）。
Future<void> openPublicKeyDeployFromDialog(
  BuildContext context, {
  Identity? initialIdentity,
  Host? initialSourceHost,
}) {
  AppNavigation.closeDialog<void>();
  if (Get.isRegistered<SessionController>()) {
    Get.key.currentState?.popUntil((route) => route is! PopupRoute);
  }
  return showPublicKeyDeployDialog(
    context,
    initialIdentity: initialIdentity,
    initialSourceHost: initialSourceHost,
  );
}

/// 免密部署期间首次连接/指纹变更核验弹窗。
Future<bool> showDeployHostKeyConfirmDialog(HostKeyReview review) async {
  final accepted = await AppNavigation.dialog<bool>(
    AppDialog(
      key: const ValueKey('deploy-host-key-dialog'),
      title: Text(review.hasChanged ? '主机指纹已变更'.tr : '确认主机指纹'.tr),
      maxWidth: 660,
      scrollable: true,
      content: HostKeyConfirmation(
        review: review,
        onDecision: (value) => AppNavigation.closeDialog<bool>(result: value),
      ),
    ),
    barrierDismissible: false,
  );
  return accepted == true;
}

/// 缺失已保存凭据时的一次性认证输入弹窗（绝不写入本地数据库或钥匙串）。
Future<SshCredentials?> showDeployCredentialPromptDialog(
  Host host, {
  required bool isGateway,
}) {
  return AppNavigation.dialog<SshCredentials>(
    _DeployCredentialDialog(host: host, isGateway: isGateway),
    barrierDismissible: false,
  );
}

/// 在远端源 SSH 服务上生成新密钥对的紧凑子对话框。
Future<RemotePublicKeyEntry?> showRemoteKeyGenerateDialog(
  BuildContext context, {
  required Host sourceHost,
  required PublicKeyDeployController deployController,
  required DeployHostKeyPrompter confirmHostKey,
  required DeployCredentialPrompter promptCredentials,
}) {
  return AppNavigation.dialog<RemotePublicKeyEntry>(
    _RemoteKeyGenerateDialog(
      sourceHost: sourceHost,
      deployController: deployController,
      confirmHostKey: confirmHostKey,
      promptCredentials: promptCredentials,
    ),
  );
}

class const _RemoteKeyGenerateDialog({
  required final Host sourceHost,
  required final PublicKeyDeployController deployController,
  required final DeployHostKeyPrompter confirmHostKey,
  required final DeployCredentialPrompter promptCredentials,
}) extends StatefulWidget {
  @override
  State<_RemoteKeyGenerateDialog> createState() =>
      _RemoteKeyGenerateDialogState();
}

class _RemoteKeyGenerateDialogState
    extends KeyGenerationState<_RemoteKeyGenerateDialog> {
  static final RegExp _fileNamePattern = RegExp(
    r'^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$',
  );

  late final TextEditingController _fileName = TextEditingController(
    text: algorithm.defaultFileName,
  );
  bool _fileNameEdited = false;

  @override
  String get id => 'remote';

  @override
  String get initialComment {
    final host = widget.sourceHost;
    final user = host.username.trim();
    return user.isEmpty ? host.name : '$user@${host.name}';
  }

  @override
  void dispose() {
    _fileName.dispose();
    super.dispose();
  }

  String? _validateFileName(String? value) {
    var trimmed = (value ?? '').trim();
    if (trimmed.isEmpty) return '必填'.tr;
    if (trimmed.endsWith('.pub')) {
      trimmed = trimmed.substring(0, trimmed.length - 4);
    }
    if (trimmed.isEmpty ||
        trimmed.contains('..') ||
        trimmed.contains('/') ||
        trimmed.contains(r'\') ||
        !_fileNamePattern.hasMatch(trimmed)) {
      return '文件名仅支持字母、数字、点、下划线和短横线，且不能包含路径分隔符或 ..'.tr;
    }
    return null;
  }

  @override
  Future<void> submit() async {
    if (!beginGeneration()) return;
    await generate(
      () => widget.deployController.generateRemoteKeyPair(
        widget.sourceHost,
        algorithm: algorithm,
        fileName: _fileName.text.trim(),
        comment: comment,
        confirmHostKey: widget.confirmHostKey,
        promptCredentials: widget.promptCredentials,
      ),
      '远端密钥生成失败，请重试',
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    return generationDialog('在源服务生成新密钥'.tr, [
      Text(
        '将在 @host 的 ~/.ssh/ 下生成新密钥对（若文件已存在则拒绝覆盖），仅返回 .pub 公钥。'.trParams({
          'host': widget.sourceHost.name,
        }),
        style: TextStyle(fontSize: 12, color: colors.mutedForeground),
      ),
      const SizedBox(height: 12),
      algorithmField(
        onChanged: (value) {
          if (!_fileNameEdited) _fileName.text = value.defaultFileName;
        },
      ),
      const SizedBox(height: 12),
      AppTextFormField(
        key: const ValueKey('remote-keygen-filename'),
        controller: _fileName,
        enabled: !generating,
        enableSuggestions: false,
        autocorrect: false,
        smartPunctuation: false,
        onChanged: (_) => _fileNameEdited = true,
        validator: _validateFileName,
        decoration: AppInputDecoration(
          labelText: '密钥文件名（位于 ~/.ssh/）'.tr,
          hintText: algorithm.defaultFileName,
        ),
      ),
      const SizedBox(height: 12),
      commentField('附加在公钥末尾的备注信息'.tr, last: true),
    ]);
  }
}

/// 缺失已保存凭据时的临时认证输入弹窗（绝不写入本地数据库或钥匙串）。
class const _DeployCredentialDialog({
  required final Host host,
  required final bool isGateway,
}) extends StatefulWidget {
  @override
  State<_DeployCredentialDialog> createState() =>
      _DeployCredentialDialogState();
}

class _DeployCredentialDialogState extends State<_DeployCredentialDialog> {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _username = TextEditingController(
    text: widget.host.username,
  );
  final TextEditingController _password = TextEditingController();
  final TextEditingController _privateKey = TextEditingController();
  final TextEditingController _passphrase = TextEditingController();

  AuthType _authType = AuthType.password;
  bool _obscurePassword = true;

  @override
  void dispose() {
    _username.dispose();
    _password.dispose();
    _privateKey.dispose();
    _passphrase.dispose();
    super.dispose();
  }

  void _submit() {
    if (!_formKey.currentState!.validate()) return;
    final user = _username.text.trim();
    final credentials = _authType == AuthType.privateKey
        ? SshCredentials.privateKey(
            _privateKey.text.trim(),
            passphrase: _passphrase.text.isEmpty ? null : _passphrase.text,
            username: user.isEmpty ? null : user,
          )
        : SshCredentials.password(
            _password.text,
            username: user.isEmpty ? null : user,
          );
    AppNavigation.closeDialog(result: credentials);
  }

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    return AppDialog(
      key: const ValueKey('deploy-credential-dialog'),
      scrollable: true,
      title: Text(
        (widget.isGateway ? '输入网关凭据：@name' : '输入服务凭据：@name').trParams({
          'name': widget.host.name,
        }),
      ),
      content: SizedBox(
        width: 420,
        child: Form(
          key: _formKey,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                widget.host.address,
                style: TextStyle(fontSize: 12, color: colors.mutedForeground),
              ),
              const SizedBox(height: 12),
              AppTextFormField(
                key: const ValueKey('deploy-cred-username'),
                controller: _username,
                enableSuggestions: false,
                autocorrect: false,
                smartPunctuation: false,
                validator: (v) =>
                    (v == null || v.trim().isEmpty) ? '必填'.tr : null,
                decoration: AppInputDecoration(labelText: '用户名'.tr),
              ),
              const SizedBox(height: 12),
              AppSelectField<AuthType>(
                key: const ValueKey('deploy-cred-auth-type'),
                initialValue: _authType,
                label: '认证方式'.tr,
                items: [
                  AppSelectOption(
                    value: AuthType.password,
                    child: Text('密码'.tr),
                  ),
                  AppSelectOption(
                    value: AuthType.privateKey,
                    child: Text('私钥'.tr),
                  ),
                ],
                onChanged: (type) {
                  if (type != null) setState(() => _authType = type);
                },
              ),
              const SizedBox(height: 12),
              if (_authType == AuthType.privateKey)
                PrivateKeyFields(
                  privateKey: _privateKey,
                  passphrase: _passphrase,
                )
              else
                AppTextFormField(
                  key: const ValueKey('deploy-cred-password'),
                  controller: _password,
                  autofocus: true,
                  obscureText: _obscurePassword,
                  validator: (value) =>
                      (value == null || value.isEmpty) ? '请输入密码'.tr : null,
                  onFieldSubmitted: (_) => _submit(),
                  decoration: AppInputDecoration(
                    labelText: '密码'.tr,
                    suffixIcon: AppIconButton(
                      density: shadcn.ButtonDensity.compact,
                      icon: AppIcon(
                        _obscurePassword ? AppIcons.eyeOff : AppIcons.eye,
                        size: AppTheme.inputIconSize,
                      ),
                      onPressed: () =>
                          setState(() => _obscurePassword = !_obscurePassword),
                    ),
                  ),
                ),
              const SizedBox(height: 12),
              Text(
                '仅用于本次免密部署操作，不会保存到本地存储。'.tr,
                style: TextStyle(fontSize: 12, color: colors.mutedForeground),
              ),
            ],
          ),
        ),
      ),
      actions: [
        shadcn.OutlineButton(
          onPressed: () => AppNavigation.closeDialog<SshCredentials>(),
          child: Text('取消'.tr),
        ),
        shadcn.PrimaryButton(
          key: const ValueKey('deploy-cred-submit'),
          onPressed: _submit,
          child: Text('继续'.tr),
        ),
      ],
    );
  }
}
