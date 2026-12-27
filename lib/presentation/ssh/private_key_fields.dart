import 'dart:async';
import 'dart:convert';

import 'package:file_drop/file_drop.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_text_form_field.dart';
import '../components/export_file.dart';
import '../navigation/app_notice.dart';
import '../theme/app_theme.dart';

/// 从文件、剪贴板或本地密钥生成器载入私钥；只在表单控制器中保存内容。
class const PrivateKeyFields({
  required final TextEditingController privateKey,
  required final TextEditingController passphrase,
  final bool preserveExisting = false,
  final bool enabled = true,
  final Future<XFile?> Function()? pickFile,
  final Future<String?> Function()? loadPrivateKey,
  final bool allowExport = true,
  final String exportName = 'id_pagashell',
  final Future<bool> Function(Uint8List, String) saveFile = saveExportFile,
  final VoidCallback? onGenerateKeyPair,
  final bool generating = false,
  super.key,
}) extends StatefulWidget {
  @override
  State<PrivateKeyFields> createState() => _PrivateKeyFieldsState();
}

enum _KeyAction {
  paste('无法读取剪贴板文本'),
  importKey('无法读取私钥，请选择 OpenSSH、PEM 或 PPK 文本文件'),
  exportKey('私钥导出失败，请检查钥匙串和文件写入权限');

  const _KeyAction(this.failure);
  final String failure;
}

class _PrivateKeyFieldsState extends State<PrivateKeyFields> {
  static const _maxBytes = 1024 * 1024;
  final _keyField = GlobalKey<FormFieldState<void>>();
  _KeyAction? _action;
  bool _obscurePassphrase = true;
  late String _lastPrivateKeyText;
  String? _filename;
  String? _error;

  bool get _enabled => widget.enabled && !widget.generating && _action == null;

  @override
  void initState() {
    super.initState();
    _lastPrivateKeyText = widget.privateKey.text;
    widget.privateKey.addListener(_onPrivateKeyChanged);
  }

  @override
  void didUpdateWidget(covariant PrivateKeyFields oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.privateKey != widget.privateKey) {
      oldWidget.privateKey.removeListener(_onPrivateKeyChanged);
      _lastPrivateKeyText = widget.privateKey.text;
      widget.privateKey.addListener(_onPrivateKeyChanged);
    }
  }

  @override
  void dispose() {
    widget.privateKey.removeListener(_onPrivateKeyChanged);
    super.dispose();
  }

  void _onPrivateKeyChanged() {
    final current = widget.privateKey.text;
    if (current == _lastPrivateKeyText) return;
    _lastPrivateKeyText = current;
    if (_filename != null || _error != null) {
      setState(() {
        _filename = null;
        _error = null;
      });
    }
    if (_keyField.currentState?.hasError ?? false) {
      _keyField.currentState!.validate();
    }
  }

  void _replaceKey(String contents, {String? filename}) {
    // 先记录值，内部写入的同步通知不会再清空文件名或触发二次校验。
    _lastPrivateKeyText = contents;
    widget.privateKey.text = contents;
    setState(() {
      _filename = filename;
      _error = null;
    });
    if (_keyField.currentState?.hasError ?? false) {
      _keyField.currentState!.validate();
    }
  }

  Future<void> _perform(_KeyAction action) async {
    if (!_enabled) return;
    setState(() {
      _action = action;
      _error = null;
    });
    try {
      if (action == _KeyAction.exportKey) {
        await _export();
        return;
      }
      String? contents;
      XFile? file;
      if (action == _KeyAction.paste) {
        contents = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
      } else {
        file = await (widget.pickFile?.call() ?? openFile());
        if (file == null) return;
        if (await file.length() > _maxBytes) {
          if (mounted) _error = '私钥文件不能超过 1 MiB';
          return;
        }
        contents = await file.readAsString();
      }
      if (!mounted) return;
      if (contents == null || contents.trim().isEmpty) {
        _error = action == _KeyAction.paste ? '剪贴板中没有可粘贴的私钥文本' : '私钥文件为空';
      } else if (utf8.encode(contents).length > _maxBytes) {
        _error = action == _KeyAction.paste
            ? '私钥内容不能超过 1 MiB'
            : '私钥文件不能超过 1 MiB';
      } else {
        _replaceKey(contents, filename: file?.name);
      }
    } on Object {
      if (mounted) _error = action.failure;
    } finally {
      if (mounted) setState(() => _action = null);
    }
  }

  Future<void> _export() async {
    final key = widget.privateKey.text.trim().isNotEmpty
        ? widget.privateKey.text
        : await widget.loadPrivateKey?.call();
    if (!mounted) return;
    if (key == null || key.trim().isEmpty) {
      _error = '没有可导出的私钥，请先导入或保存私钥';
      return;
    }
    final bytes = Uint8List.fromList(utf8.encode(key));
    if (bytes.length > _maxBytes) {
      _error = '私钥内容不能超过 1 MiB';
      return;
    }
    final name = widget.exportName.replaceAll(
      RegExp(r'[^\p{L}\p{N}_.-]', unicode: true),
      '_',
    );
    final extension = key.startsWith('PuTTY-User-Key-File-') ? 'ppk' : 'key';
    final saved = await widget.saveFile(
      bytes,
      '${name.isEmpty ? 'id_pagashell' : name}.$extension',
    );
    if (saved && mounted) AppNotice.success('私钥文件已导出'.tr);
  }

  @override
  Widget build(BuildContext context) {
    final enabled = _enabled;
    final colors = shadcn.Theme.of(context).colorScheme;
    Widget button(
      String key,
      String label,
      AppIcons icon,
      VoidCallback? onPressed,
    ) => shadcn.OutlineButton(
      key: ValueKey(key),
      size: shadcn.ButtonSize.small,
      onPressed: enabled ? onPressed : null,
      leading: AppIcon(icon, size: 13),
      child: Text(label.tr),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        FormField<void>(
          key: _keyField,
          validator: (_) {
            final value = widget.privateKey.text;
            if (value.trim().isEmpty && !widget.preserveExisting) {
              return '请导入或粘贴私钥'.tr;
            }
            if (utf8.encode(value).length > _maxBytes) {
              return '私钥内容不能超过 1 MiB'.tr;
            }
            return null;
          },
          builder: (field) => ListenableBuilder(
            listenable: widget.privateKey,
            builder: (context, _) {
              final hasKey = widget.privateKey.text.trim().isNotEmpty;
              final canExport =
                  widget.allowExport &&
                  (widget.loadPrivateKey != null || hasKey);
              final hasConfiguredKey = hasKey || widget.preserveExisting;
              final filename = _filename;
              final description = filename != null
                  ? '已导入：@filename'.trParams({'filename': filename})
                  : hasKey
                  ? '已载入私钥，内容已隐藏'.tr
                  : widget.preserveExisting
                  ? '已保存；留空保持原私钥与口令'.tr
                  : '导入文件或粘贴私钥'.tr;
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '私钥内容'.tr,
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: AppTheme.surface(context),
                      border: Border.all(
                        color: field.hasError
                            ? colors.destructive
                            : AppTheme.border(context),
                      ),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            AppIcon(
                              hasConfiguredKey
                                  ? AppIcons.shieldCheck
                                  : AppIcons.fileKey,
                              size: 15,
                              color: hasConfiguredKey
                                  ? StatusColors.ready
                                  : colors.mutedForeground,
                            ),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                description,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 13,
                                  color: hasConfiguredKey
                                      ? colors.foreground
                                      : colors.mutedForeground,
                                ),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        CallbackShortcuts(
                          bindings: {
                            for (final mac in [true, false])
                              SingleActivator(
                                LogicalKeyboardKey.keyV,
                                meta: mac,
                                control: !mac,
                                includeRepeats: false,
                              ): () =>
                                  unawaited(_perform(_KeyAction.paste)),
                          },
                          child: Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              if (widget.onGenerateKeyPair != null)
                                button(
                                  'generate-private-key',
                                  widget.generating ? '生成中…' : '生成密钥对',
                                  AppIcons.keyPlus,
                                  widget.onGenerateKeyPair,
                                ),
                              button(
                                'paste-private-key',
                                '粘贴私钥',
                                AppIcons.clipboardPaste,
                                () => _perform(_KeyAction.paste),
                              ),
                              Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                children: [
                                  button(
                                    'import-private-key',
                                    _action == _KeyAction.importKey
                                        ? '读取中…'
                                        : '导入私钥文件',
                                    AppIcons.fileImport,
                                    () => _perform(_KeyAction.importKey),
                                  ),
                                  if (canExport)
                                    button(
                                      'export-private-key',
                                      _action == _KeyAction.exportKey
                                          ? '导出中…'
                                          : '导出私钥文件',
                                      AppIcons.fileExport,
                                      () => _perform(_KeyAction.exportKey),
                                    ),
                                ],
                              ),
                            ],
                          ),
                        ),
                        if (hasKey) ...[
                          const SizedBox(height: 10),
                          Container(height: 1, color: AppTheme.border(context)),
                          const SizedBox(height: 8),
                          Align(
                            alignment: AlignmentDirectional.centerEnd,
                            child: shadcn.GhostButton(
                              size: shadcn.ButtonSize.small,
                              onPressed: enabled ? () => _replaceKey('') : null,
                              leading: const AppIcon(AppIcons.x, size: 14),
                              child: Text('清空私钥'.tr),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 6),
                  Text(
                    field.errorText ?? 'OpenSSH / PEM / PPK，最多 1 MiB'.tr,
                    style: TextStyle(
                      fontSize: 12,
                      color: field.hasError
                          ? colors.destructive
                          : colors.mutedForeground,
                    ),
                  ),
                ],
              );
            },
          ),
        ),
        const SizedBox(height: 12),
        AppTextFormField(
          controller: widget.passphrase,
          enabled: enabled,
          obscureText: _obscurePassphrase,
          enableSuggestions: false,
          autocorrect: false,
          smartPunctuation: false,
          decoration: AppInputDecoration(
            labelText: '私钥口令（可选）'.tr,
            hintText: '导入加密私钥时填写，未加密则留空'.tr,
            suffixIcon: AppIconButton(
              density: shadcn.ButtonDensity.compact,
              onPressed: enabled
                  ? () =>
                        setState(() => _obscurePassphrase = !_obscurePassphrase)
                  : null,
              icon: AppIcon(
                _obscurePassphrase ? AppIcons.eyeOff : AppIcons.eye,
                size: AppTheme.inputIconSize,
              ),
            ),
          ),
          validator: (value) =>
              widget.preserveExisting &&
                  widget.privateKey.text.trim().isEmpty &&
                  (value?.isNotEmpty ?? false)
              ? '更换口令时请重新导入私钥'.tr
              : null,
        ),
        if (_error != null) ...[
          const SizedBox(height: 8),
          Text(
            _error!.tr,
            style: TextStyle(
              color: shadcn.Theme.of(context).colorScheme.destructive,
            ),
          ),
        ],
      ],
    );
  }
}
