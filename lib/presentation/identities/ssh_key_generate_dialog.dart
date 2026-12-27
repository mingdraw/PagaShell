import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/identities/identity_controller.dart';
import '../../domain/ssh/ssh_public_key.dart';
import '../components/app_copy_button.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_text_form_field.dart';
import '../components/export_file.dart';
import '../navigation/app_navigation.dart';
import '../navigation/app_notice.dart';
import '../theme/app_theme.dart';
import 'key_generation_state.dart';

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
class const SshPublicKeyPreviewCard({
  required final SshPublicKeyInfo publicKey,
  final String? title,
  final String exportName = 'id_pagashell',
  final Future<bool> Function(Uint8List, String) saveFile = saveExportFile,
  super.key,
}) extends StatefulWidget {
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

class const _SshKeyGenerateDialog({required final String initialComment})
    extends StatefulWidget {
  @override
  State<_SshKeyGenerateDialog> createState() => _SshKeyGenerateDialogState();
}

class _SshKeyGenerateDialogState
    extends KeyGenerationState<_SshKeyGenerateDialog> {
  final TextEditingController _passphrase = TextEditingController();
  final TextEditingController _confirmPassphrase = TextEditingController();
  bool _obscurePassphrase = true;
  bool _obscureConfirm = true;

  @override
  String get id => 'ssh';

  @override
  String get initialComment => widget.initialComment;

  @override
  void dispose() {
    _passphrase.dispose();
    _confirmPassphrase.dispose();
    super.dispose();
  }

  @override
  Future<void> submit() async {
    if (!beginGeneration()) return;
    final controller = Get.find<IdentityController>();
    final passphrase = _passphrase.text;
    await generate(() async {
      final keyPair = await controller.generateKeyPair(
        algorithm: algorithm,
        comment: comment,
        passphrase: passphrase.isEmpty ? null : passphrase,
      );
      return (keyPair: keyPair, passphrase: passphrase);
    }, '生成 SSH 密钥对失败，请重试');
  }

  Widget _passphraseField({bool confirm = false}) {
    final obscure = confirm ? _obscureConfirm : _obscurePassphrase;
    return AppTextFormField(
      key: ValueKey(
        confirm ? 'ssh-keygen-confirm-passphrase' : 'ssh-keygen-passphrase',
      ),
      controller: confirm ? _confirmPassphrase : _passphrase,
      enabled: !generating,
      obscureText: obscure,
      enableSuggestions: false,
      autocorrect: false,
      smartPunctuation: false,
      validator: confirm
          ? (value) =>
                (value ?? '') == _passphrase.text ? null : '两次输入的口令不一致'.tr
          : null,
      onFieldSubmitted: confirm ? (_) => unawaited(submit()) : null,
      decoration: AppInputDecoration(
        labelText: (confirm ? '确认私钥口令' : '私钥口令（可选）').tr,
        hintText: (confirm ? '再次输入口令以确认' : '留空则生成未加密私钥').tr,
        suffixIcon: AppIconButton(
          density: shadcn.ButtonDensity.compact,
          semanticLabel: (confirm ? '切换确认口令可见性' : '切换口令可见性').tr,
          onPressed: generating
              ? null
              : () => setState(() {
                  if (confirm) {
                    _obscureConfirm = !_obscureConfirm;
                  } else {
                    _obscurePassphrase = !_obscurePassphrase;
                  }
                }),
          icon: AppIcon(
            obscure ? AppIcons.eyeOff : AppIcons.eye,
            size: AppTheme.inputIconSize,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    return generationDialog('生成 SSH 密钥对'.tr, [
      algorithmField(),
      const SizedBox(height: 12),
      commentField('例如 user@pagashell，将附加在公钥末尾'.tr),
      const SizedBox(height: 12),
      _passphraseField(),
      const SizedBox(height: 12),
      _passphraseField(confirm: true),
      const SizedBox(height: 12),
      Text(
        '密钥完全在本机离线生成，私钥内容不会显示或离开本机。'.tr,
        style: TextStyle(fontSize: 12, color: colors.mutedForeground),
      ),
    ]);
  }
}
