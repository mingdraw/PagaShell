import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/identities/identity_controller.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../../domain/ssh/ssh_public_key.dart';
import '../../domain/vault/secret_store.dart';
import '../components/app_copy_button.dart';
import '../components/app_dialog.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_select_field.dart';
import '../components/app_text_form_field.dart';
import '../components/export_file.dart';
import '../localization/app_translations.dart';
import '../navigation/app_navigation.dart';
import '../navigation/app_notice.dart';
import '../theme/app_theme.dart';

/// 导出 OpenSSH 单行公钥文件（`.pub`）。
Future<bool> exportPublicKeyFile(
  String publicKeyOpenSsh, {
  String suggestedBaseName = 'id_pagashell',
  Future<bool> Function(Uint8List, String) saveFile = saveExportFile,
}) async {
  final normalized = publicKeyOpenSsh.trim();
  if (normalized.isEmpty) return false;
  final stripped = suggestedBaseName.trim().replaceFirst(
    RegExp(r'\.pub$', caseSensitive: false),
    '',
  );
  final sanitized = stripped.replaceAll(
    RegExp(r'[^\p{L}\p{N}_.-]', unicode: true),
    '_',
  );
  final fileName = '${sanitized.isEmpty ? 'id_pagashell' : sanitized}.pub';
  final bytes = Uint8List.fromList(utf8.encode('$normalized\n'));
  try {
    final saved = await saveFile(bytes, fileName);
    if (saved) AppNotice.success('公钥文件已导出'.tr);
    return saved;
  } on Object {
    AppNotice.error('公钥导出失败，请检查文件写入权限');
    return false;
  }
}

/// 展示公钥算法、SHA-256 指纹与 OpenSSH 单行公钥，并提供复制与导出。
class SshPublicKeyPreviewCard extends StatefulWidget {
  const SshPublicKeyPreviewCard({
    required this.publicKey,
    this.title,
    this.exportName = 'id_pagashell',
    this.saveFile = saveExportFile,
    super.key,
  });

  final SshPublicKeyInfo publicKey;
  final String? title;
  final String exportName;
  final Future<bool> Function(Uint8List, String) saveFile;

  @override
  State<SshPublicKeyPreviewCard> createState() =>
      _SshPublicKeyPreviewCardState();
}

class _SshPublicKeyPreviewCardState extends State<SshPublicKeyPreviewCard> {
  static const _copiedFeedbackDuration = Duration(milliseconds: 1500);

  bool _exporting = false;
  bool _copied = false;
  Timer? _copiedTimer;

  @override
  void didUpdateWidget(covariant SshPublicKeyPreviewCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.publicKey.publicKeyOpenSsh !=
            widget.publicKey.publicKeyOpenSsh &&
        _copied) {
      _copiedTimer?.cancel();
      _copiedTimer = null;
      _copied = false;
    }
  }

  @override
  void dispose() {
    _copiedTimer?.cancel();
    super.dispose();
  }

  Future<void> _copyPublicKey() async {
    final value = widget.publicKey.publicKeyOpenSsh;
    final ok = await copyAppText(value);
    if (!mounted || widget.publicKey.publicKeyOpenSsh != value) return;
    _copiedTimer?.cancel();
    _copiedTimer = null;
    setState(() => _copied = ok);
    if (!ok) return;
    _copiedTimer = Timer(_copiedFeedbackDuration, () {
      if (mounted) setState(() => _copied = false);
    });
  }

  Future<void> _exportPublicKey() async {
    if (_exporting) return;
    setState(() => _exporting = true);
    try {
      await exportPublicKeyFile(
        widget.publicKey.publicKeyOpenSsh,
        suggestedBaseName: widget.exportName,
        saveFile: widget.saveFile,
      );
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final info = widget.publicKey;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppTheme.surface(context),
        border: Border.all(color: AppTheme.border(context)),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              const AppIcon(AppIcons.fileKey, size: 15),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  widget.title ?? '公钥信息'.tr,
                  style: const TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              shadcn.OutlineBadge(
                child: Text(
                  info.algorithm,
                  style: const TextStyle(fontSize: 11),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: shadcn.SelectableText(
                  info.fingerprintSha256,
                  style: TextStyle(
                    fontFamily: 'Cascadia Mono',
                    fontSize: 11,
                    color: colors.mutedForeground,
                  ),
                ),
              ),
              const SizedBox(width: 4),
              AppCopyButton(
                key: const ValueKey('public-key-copy-fingerprint'),
                text: info.fingerprintSha256,
                size: 12,
                semanticLabel: '复制指纹'.tr,
              ),
            ],
          ),
          const SizedBox(height: 6),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            decoration: BoxDecoration(
              color: colors.background,
              border: Border.all(color: AppTheme.border(context)),
              borderRadius: BorderRadius.circular(6),
            ),
            child: shadcn.SelectableText(
              info.publicKeyOpenSsh,
              maxLines: 3,
              style: const TextStyle(fontFamily: 'Cascadia Mono', fontSize: 11),
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              shadcn.OutlineButton(
                key: const ValueKey('copy-public-key'),
                size: shadcn.ButtonSize.small,
                onPressed: () => unawaited(_copyPublicKey()),
                leading: AppIcon(
                  _copied ? AppIcons.check : AppIcons.copy,
                  size: 13,
                  color: _copied ? StatusColors.ready : null,
                ),
                child: Text(_copied ? '已复制'.tr : '复制公钥'.tr),
              ),
              shadcn.OutlineButton(
                key: const ValueKey('export-public-key'),
                size: shadcn.ButtonSize.small,
                onPressed: _exporting
                    ? null
                    : () => unawaited(_exportPublicKey()),
                leading: const AppIcon(AppIcons.fileExport, size: 13),
                child: Text(_exporting ? '导出中…'.tr : '导出公钥 (.pub)'.tr),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// 离线生成本地 SSH 密钥对对话框；返回生成的密钥对及口令（私钥仅在内存中传递）。
Future<({GeneratedSshKeyPair keyPair, String passphrase})?>
showSshKeyGenerateDialog(BuildContext context, {String initialComment = ''}) {
  return AppNavigation.dialog<
    ({GeneratedSshKeyPair keyPair, String passphrase})
  >(_SshKeyGenerateDialog(initialComment: initialComment));
}

class _SshKeyGenerateDialog extends StatefulWidget {
  const _SshKeyGenerateDialog({required this.initialComment});

  final String initialComment;

  @override
  State<_SshKeyGenerateDialog> createState() => _SshKeyGenerateDialogState();
}

class _SshKeyGenerateDialogState extends State<_SshKeyGenerateDialog> {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _comment = TextEditingController(
    text: widget.initialComment,
  );
  final TextEditingController _passphrase = TextEditingController();
  final TextEditingController _confirmPassphrase = TextEditingController();

  SshKeyAlgorithm _algorithm = SshKeyAlgorithm.ed25519;
  bool _obscurePassphrase = true;
  bool _obscureConfirm = true;
  bool _generating = false;
  String? _error;

  @override
  void dispose() {
    _comment.dispose();
    _passphrase.dispose();
    _confirmPassphrase.dispose();
    super.dispose();
  }

  String _algorithmLabel(SshKeyAlgorithm algorithm) =>
      algorithm == SshKeyAlgorithm.ed25519 ? 'Ed25519（推荐）'.tr : algorithm.label;

  String? _validateComment(String? value) {
    final text = value ?? '';
    if (text.contains('\n') || text.contains('\r') || text.contains('\x00')) {
      return '密钥注释不能包含换行或控制字符'.tr;
    }
    if (text.trim().length > 256) {
      return '密钥注释不能超过 256 个字符'.tr;
    }
    return null;
  }

  String? _validateConfirmPassphrase(String? value) {
    final phrase = _passphrase.text;
    final confirm = value ?? '';
    if (phrase.isEmpty && confirm.isEmpty) return null;
    if (phrase != confirm) return '两次输入的口令不一致'.tr;
    return null;
  }

  Future<void> _generate() async {
    if (_generating || !_formKey.currentState!.validate()) return;
    setState(() {
      _generating = true;
      _error = null;
    });
    final controller = Get.find<IdentityController>();
    final passphrase = _passphrase.text;
    try {
      final keyPair = await controller.generateKeyPair(
        algorithm: _algorithm,
        comment: _comment.text.trim(),
        passphrase: passphrase.isEmpty ? null : passphrase,
      );
      if (mounted) {
        AppNavigation.closeDialog(
          result: (keyPair: keyPair, passphrase: passphrase),
        );
      }
    } on SshEngineException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } on SecretStoreException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } on Object {
      if (mounted) setState(() => _error = '生成 SSH 密钥对失败，请重试');
    } finally {
      if (mounted) setState(() => _generating = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    return PopScope<void>(
      canPop: !_generating,
      child: AppDialog(
        key: const ValueKey('ssh-key-generate-dialog'),
        scrollable: true,
        title: Text('生成 SSH 密钥对'.tr),
        feedback: _error == null
            ? null
            : Text(
                AppTranslations.error(_error!),
                style: TextStyle(color: colors.destructive),
              ),
        content: SizedBox(
          width: 420,
          child: Form(
            key: _formKey,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                AppSelectField<SshKeyAlgorithm>(
                  key: const ValueKey('ssh-keygen-algorithm'),
                  initialValue: _algorithm,
                  label: '密钥算法'.tr,
                  items: [
                    for (final algorithm in SshKeyAlgorithm.values)
                      AppSelectOption(
                        value: algorithm,
                        child: Text(_algorithmLabel(algorithm)),
                      ),
                  ],
                  onChanged: _generating
                      ? null
                      : (value) {
                          if (value != null) {
                            setState(() => _algorithm = value);
                          }
                        },
                ),
                const SizedBox(height: 12),
                AppTextFormField(
                  key: const ValueKey('ssh-keygen-comment'),
                  controller: _comment,
                  enabled: !_generating,
                  enableSuggestions: false,
                  autocorrect: false,
                  smartPunctuation: false,
                  validator: _validateComment,
                  decoration: AppInputDecoration(
                    labelText: '注释（可选）'.tr,
                    hintText: '例如 user@pagashell，将附加在公钥末尾'.tr,
                  ),
                ),
                const SizedBox(height: 12),
                AppTextFormField(
                  key: const ValueKey('ssh-keygen-passphrase'),
                  controller: _passphrase,
                  enabled: !_generating,
                  obscureText: _obscurePassphrase,
                  enableSuggestions: false,
                  autocorrect: false,
                  smartPunctuation: false,
                  decoration: AppInputDecoration(
                    labelText: '私钥口令（可选）'.tr,
                    hintText: '留空则生成未加密私钥'.tr,
                    suffixIcon: AppIconButton(
                      density: shadcn.ButtonDensity.compact,
                      semanticLabel: '切换口令可见性'.tr,
                      onPressed: _generating
                          ? null
                          : () => setState(
                              () => _obscurePassphrase = !_obscurePassphrase,
                            ),
                      icon: AppIcon(
                        _obscurePassphrase ? AppIcons.eyeOff : AppIcons.eye,
                        size: AppTheme.inputIconSize,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                AppTextFormField(
                  key: const ValueKey('ssh-keygen-confirm-passphrase'),
                  controller: _confirmPassphrase,
                  enabled: !_generating,
                  obscureText: _obscureConfirm,
                  enableSuggestions: false,
                  autocorrect: false,
                  smartPunctuation: false,
                  validator: _validateConfirmPassphrase,
                  onFieldSubmitted: (_) => unawaited(_generate()),
                  decoration: AppInputDecoration(
                    labelText: '确认私钥口令'.tr,
                    hintText: '再次输入口令以确认'.tr,
                    suffixIcon: AppIconButton(
                      density: shadcn.ButtonDensity.compact,
                      semanticLabel: '切换确认口令可见性'.tr,
                      onPressed: _generating
                          ? null
                          : () => setState(
                              () => _obscureConfirm = !_obscureConfirm,
                            ),
                      icon: AppIcon(
                        _obscureConfirm ? AppIcons.eyeOff : AppIcons.eye,
                        size: AppTheme.inputIconSize,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Text(
                  '密钥完全在本机离线生成，私钥内容不会显示或离开本机。'.tr,
                  style: TextStyle(fontSize: 12, color: colors.mutedForeground),
                ),
              ],
            ),
          ),
        ),
        actions: [
          shadcn.OutlineButton(
            onPressed: _generating
                ? null
                : () => AppNavigation.closeDialog<void>(),
            child: Text('取消'.tr),
          ),
          shadcn.PrimaryButton(
            key: const ValueKey('ssh-keygen-submit'),
            onPressed: _generating ? null : () => unawaited(_generate()),
            child: Text(_generating ? '生成中…'.tr : '生成'.tr),
          ),
        ],
      ),
    );
  }
}
