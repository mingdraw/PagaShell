import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/identities/identity_controller.dart';
import '../../domain/entities/host.dart';
import '../../domain/entities/identity.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../../domain/ssh/ssh_public_key.dart';
import '../../domain/vault/secret_store.dart';
import '../components/app_select_field.dart';
import '../components/app_text_form_field.dart';
import '../components/copy_name.dart';
import '../components/export_file.dart';
import '../components/src/confirmation_dialog.dart';
import '../localization/app_translations.dart';
import '../navigation/app_navigation.dart';
import '../navigation/app_notice.dart';
import '../ssh/private_key_fields.dart';
import '../ssh/src/login_form.dart';
import '../ssh/ssh_agent_key_field.dart';
import 'ssh_key_generate_dialog.dart';

/// 新建 / 编辑凭证对话框。
///
/// [identity] 非空表示编辑：预填元数据，敏感字段留空则保持不变。
/// [copyFrom] 非空表示复制：预填全部内容，保存时创建独立的新凭证。
Future<void> showIdentityEditDialog(
  BuildContext context, {
  Identity? identity,
  Identity? copyFrom,
  String? initialFolderId,
  Future<bool> Function(Uint8List, String) savePublicKeyFile = saveExportFile,
}) {
  return AppNavigation.dialog<void>(
    _IdentityEditDialog(
      identity: identity,
      copyFrom: copyFrom,
      initialFolderId: initialFolderId,
      savePublicKeyFile: savePublicKeyFile,
    ),
  );
}

/// 确认删除凭证及其密文。
Future<void> confirmDeleteIdentity(
  BuildContext context,
  Identity identity,
) async {
  final ok = await AppNavigation.dialog<bool>(
    confirmationDialog(
      title: '删除凭证「@name」？'.trParams({'name': identity.name}),
      content: Text('将删除此凭证及其保存的密码或私钥。'.tr),
      action: '删除'.tr,
      destructive: true,
    ),
  );
  if (ok ?? false) {
    try {
      await Get.find<IdentityController>().remove(identity.id);
    } on StateError catch (e) {
      if (context.mounted) {
        AppNotice.error(e.message.toString().tr);
      }
    } on SecretStoreException catch (e) {
      if (context.mounted) {
        AppNotice.error(e.message.tr);
      }
    }
  }
}

class _IdentityEditDialog extends StatefulWidget {
  const _IdentityEditDialog({
    required this.savePublicKeyFile,
    this.identity,
    this.copyFrom,
    this.initialFolderId,
  }) : assert(identity == null || copyFrom == null);

  final Identity? identity;
  final Identity? copyFrom;
  final String? initialFolderId;
  final Future<bool> Function(Uint8List, String) savePublicKeyFile;

  @override
  State<_IdentityEditDialog> createState() => _IdentityEditDialogState();
}

class _IdentityEditDialogState extends State<_IdentityEditDialog>
    with LoginForm {
  @override
  bool get forIdentity => true;

  @override
  Future<SshCredentials?> readCopy() =>
      Get.find<IdentityController>().credentialsOf(widget.copyFrom!);

  Identity? get _source => widget.identity ?? widget.copyFrom;
  String? get _folderId => _source?.folderId ?? widget.initialFolderId;
  late final _name = TextEditingController(
    text: widget.copyFrom == null
        ? _source?.name ?? ''
        : copyName(
            widget.copyFrom!.name,
            isTaken: (name) => Get.find<IdentityController>().isNameTaken(
              name,
              folderId: _folderId,
            ),
          ),
  );
  late final _rdpDomain = TextEditingController(text: _source?.rdpDomain);
  late AuthType _authType = _source?.authType ?? AuthType.password;
  AsyncSnapshot<SshPublicKeyInfo>? _publicKey;
  Timer? _deriveTimer;
  (String, String) _lastInput = ('', '');

  bool get _isEdit => widget.identity != null;
  bool get _supported =>
      _authType == AuthType.password ||
      (serviceType == ServiceType.ssh &&
          (_authType == AuthType.privateKey || _authType == AuthType.agent));
  bool get _isSshPrivateKey =>
      serviceType == ServiceType.ssh && _authType == AuthType.privateKey;

  @override
  void initState() {
    super.initState();
    serviceType = _source?.serviceType ?? ServiceType.ssh;
    usernameInput = TextEditingController(
      text: _source?.username ?? serviceType.defaultUsername,
    );
    fingerprintInput.text = _source?.agentFingerprint ?? '';
    if (!_isEdit) {
      privateKeyInput.addListener(_onKeyInputChanged);
      passphraseInput.addListener(_onKeyInputChanged);
    }
    if (widget.copyFrom != null && _authType != AuthType.agent) {
      unawaited(copyLogin());
    }
  }

  void _onKeyInputChanged() {
    final input = (privateKeyInput.text, passphraseInput.text);
    if (input == _lastInput) return;
    _lastInput = input;
    if (!_isSshPrivateKey ||
        !Get.find<IdentityController>().canGenerateKeyPair) {
      return;
    }

    _deriveTimer?.cancel();
    if (input.$1.trim().isEmpty) {
      setState(() => _publicKey = null);
    } else {
      _deriveTimer = Timer(
        const Duration(milliseconds: 180),
        _deriveCurrentKey,
      );
    }
  }

  Future<void> _deriveCurrentKey() async {
    final (key, passphrase) = _lastInput;
    if (key.trim().isEmpty) return;
    // 每个等待快照也标识该次请求，输入清空或生成新密钥后旧结果自动失效。
    final pending = AsyncSnapshot<SshPublicKeyInfo>.waiting();
    setState(() => _publicKey = pending);
    AsyncSnapshot<SshPublicKeyInfo> next;
    try {
      final info = await Get.find<IdentityController>().derivePublicKey(
        key,
        passphrase: passphrase.isEmpty ? null : passphrase,
      );
      next = AsyncSnapshot.withData(ConnectionState.done, info);
    } on Object catch (e) {
      next = AsyncSnapshot.withError(
        ConnectionState.done,
        e is SshEngineException ? e.message : '解析公钥失败，请检查私钥与口令',
      );
    }
    if (mounted && identical(pending, _publicKey)) {
      setState(() => _publicKey = next);
    }
  }

  Future<void> _openGenerateKeyPairDialog() async {
    final user = usernameInput.text.trim();
    final initialComment = user.isEmpty ? 'pagashell' : '$user@pagashell';
    final generated = await showSshKeyGenerateDialog(
      context,
      initialComment: initialComment,
    );
    if (!mounted || generated == null) return;
    privateKeyInput.text = generated.keyPair.privateKeyPem;
    passphraseInput.text = generated.passphrase;
    if (_isEdit) return;
    // 写入控制器的通知是同步的，已生成公钥时无需再解析一遍。
    _deriveTimer?.cancel();
    setState(
      () => _publicKey = AsyncSnapshot.withData(
        ConnectionState.done,
        generated.keyPair.publicKeyInfo,
      ),
    );
  }

  @override
  void dispose() {
    _deriveTimer?.cancel();
    _name.dispose();
    _rdpDomain.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (!canSave || !_supported || !formKey.currentState!.validate()) return;
    await saveLogin(() async {
      final controller = Get.find<IdentityController>();
      final username = usernameInput.text.trim();
      final name = _name.text.trim();
      final displayName = name.isEmpty ? username : name;
      if (_isEdit) {
        await controller.updateIdentity(
          id: widget.identity!.id,
          name: displayName,
          username: username,
          password: passwordInput.text.isEmpty ? null : passwordInput.text,
          authType: _authType,
          privateKey: privateKeyInput.text.trim().isEmpty
              ? null
              : privateKeyInput.text,
          passphrase: passphraseInput.text,
          rdpDomain: serviceType == ServiceType.rdp ? _rdpDomain.text : '',
          agentFingerprint: _authType == AuthType.agent
              ? fingerprintInput.text
              : null,
        );
      } else if (_authType == AuthType.password) {
        await controller.saveWithPassword(
          name: displayName,
          username: username,
          password: passwordInput.text,
          folderId: _folderId,
          serviceType: serviceType,
          rdpDomain: _rdpDomain.text,
        );
      } else if (_authType == AuthType.agent) {
        await controller.saveWithAgent(
          name: displayName,
          username: username,
          folderId: _folderId,
          agentFingerprint: fingerprintInput.text,
        );
      } else {
        await controller.saveWithPrivateKey(
          name: displayName,
          username: username,
          privateKey: privateKeyInput.text,
          passphrase: passphraseInput.text,
          folderId: _folderId,
        );
      }
      if (mounted) AppNavigation.closeDialog<void>();
    });
  }

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final hint = TextStyle(fontSize: 12, color: colors.mutedForeground);
    return loginDialog<void>(
      title: _isEdit ? '编辑凭证' : '新建凭证',
      onSave: _supported ? _save : null,
      fields: [
        AppTextFormField(
          controller: _name,
          enabled: !saving,
          autofocus: true,
          validator: (value) {
            final name = (value ?? '').trim();
            final username = usernameInput.text.trim();
            if (serviceType == ServiceType.vnc &&
                name.isEmpty &&
                username.isEmpty) {
              return '必填'.tr;
            }
            return Get.find<IdentityController>().isNameTaken(
                  name.isEmpty ? username : name,
                  folderId: _folderId,
                  excludeId: widget.identity?.id,
                )
                ? '同级下已存在同名凭证'.tr
                : null;
          },
          decoration: AppInputDecoration(
            labelText: '名称'.tr,
            hintText: serviceType == ServiceType.vnc
                ? '填写用户名时可留空'.tr
                : '留空则使用用户名'.tr,
          ),
        ),
        const SizedBox(height: 12),
        serviceTypeField(
          !canEditLogin || _isEdit
              ? null
              : (_) {
                  if (serviceType != ServiceType.ssh) {
                    _authType = AuthType.password;
                  }
                },
        ),
        const SizedBox(height: 12),
        usernameField(),
        const SizedBox(height: 12),
        if (serviceType == ServiceType.rdp) ...[
          AppTextFormField(
            key: const ValueKey('identity-rdp-domain'),
            controller: _rdpDomain,
            enabled: !saving,
            decoration: AppInputDecoration(labelText: 'Windows 域（可选）'.tr),
          ),
          const SizedBox(height: 12),
        ],
        if (serviceType == ServiceType.ssh) ...[
          AppSelectField<AuthType>(
            key: ValueKey('identity-auth-$serviceType'),
            initialValue: _authType,
            label: '认证方式'.tr,
            items: [
              AppSelectOption(value: AuthType.password, child: Text('密码'.tr)),
              AppSelectOption(value: AuthType.privateKey, child: Text('私钥'.tr)),
              const AppSelectOption(
                value: AuthType.agent,
                child: Text('SSH Agent'),
              ),
              if (!_supported)
                AppSelectOption(value: _authType, child: Text('暂不支持此认证方式'.tr)),
            ],
            onChanged: !canEditLogin || _isEdit
                ? null
                : (type) {
                    if (type != null) setState(() => _authType = type);
                  },
          ),
          const SizedBox(height: 12),
        ],
        if (_authType == AuthType.privateKey) ...[
          PrivateKeyFields(
            privateKey: privateKeyInput,
            passphrase: passphraseInput,
            preserveExisting: _isEdit,
            enabled: canEditLogin,
            exportName: _name.text,
            onGenerateKeyPair:
                serviceType == ServiceType.ssh &&
                    Get.find<IdentityController>().canGenerateKeyPair
                ? () => unawaited(_openGenerateKeyPairDialog())
                : null,
            loadPrivateKey: !_isEdit
                ? null
                : () async =>
                      (await Get.find<IdentityController>().credentialsOf(
                        widget.identity!,
                      ))?.privateKey,
          ),
          if (!_isEdit && _isSshPrivateKey && _publicKey != null) ...[
            const SizedBox(height: 12),
            if (_publicKey!.data case final publicKey?)
              SshPublicKeyPreviewCard(
                key: const ValueKey('identity-public-key-card'),
                publicKey: publicKey,
                exportName: _name.text.trim().isNotEmpty
                    ? _name.text.trim()
                    : (usernameInput.text.trim().isNotEmpty
                          ? usernameInput.text.trim()
                          : 'id_pagashell'),
                saveFile: widget.savePublicKeyFile,
              )
            else
              Align(
                alignment: Alignment.centerLeft,
                child: Text(switch (_publicKey!.error) {
                  final String message => AppTranslations.error(message),
                  _ => '正在解析公钥…'.tr,
                }, style: hint),
              ),
          ],
        ] else if (_authType == AuthType.agent && _supported)
          SshAgentKeyField(controller: fingerprintInput, enabled: canEditLogin)
        else if (_authType == AuthType.password)
          passwordField(
            hint: _isEdit ? '留空则保持不变' : null,
            validator: _isEdit ? null : requiredText,
          ),
        const SizedBox(height: 12),
        Text(
          !_supported
              ? '请新建支持的凭证后重新绑定服务'.tr
              : _authType == AuthType.privateKey
              ? '私钥和口令一起加密保存在本机，可供多个服务复用'.tr
              : _authType == AuthType.agent
              ? 'SSH Agent 负责签名，PagaShell 不保存私钥'.tr
              : '密码加密保存在本机，可供多个服务复用'.tr,
          style: hint,
        ),
        if (formError != null) ...[
          const SizedBox(height: 12),
          Text(formError!.tr, style: TextStyle(color: colors.destructive)),
        ],
        ?retryCopy,
      ],
    );
  }
}
