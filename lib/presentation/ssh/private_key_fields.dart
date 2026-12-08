import 'dart:async';
import 'dart:convert';

import 'package:file_selector/file_selector.dart';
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
class PrivateKeyFields extends StatefulWidget {
  const PrivateKeyFields({
    required this.privateKey,
    required this.passphrase,
    this.preserveExisting = false,
    this.enabled = true,
    this.pickFile,
    this.loadPrivateKey,
    this.allowExport = true,
    this.exportName = 'id_pagashell',
    this.saveFile = saveExportFile,
    this.onGenerateKeyPair,
    this.generating = false,
    super.key,
  });

  final TextEditingController privateKey;
  final TextEditingController passphrase;
  final bool preserveExisting;
  final bool enabled;
  final Future<XFile?> Function()? pickFile;
  final Future<String?> Function()? loadPrivateKey;
  final bool allowExport;
  final String exportName;
  final Future<bool> Function(Uint8List, String) saveFile;
  final VoidCallback? onGenerateKeyPair;
  final bool generating;

  @override
  State<PrivateKeyFields> createState() => _PrivateKeyFieldsState();
}

class _PrivateKeyFieldsState extends State<PrivateKeyFields> {
  static const _maxBytes = 1024 * 1024;
  final _keyField = GlobalKey<FormFieldState<void>>();
  bool _importing = false;
  bool _pasting = false;
  bool _exporting = false;
  bool _obscurePassphrase = true;
  bool _updatingInternally = false;
  late String _lastPrivateKeyText;
  String? _filename;
  String? _error;

  bool get _enabled =>
      widget.enabled &&
      !widget.generating &&
      !_importing &&
      !_pasting &&
      !_exporting;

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
    if (_updatingInternally) return;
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
    _updatingInternally = true;
    try {
      widget.privateKey.text = contents;
      _lastPrivateKeyText = contents;
    } finally {
      _updatingInternally = false;
    }
    setState(() {
      _filename = filename;
      _error = null;
    });
    if (_keyField.currentState?.hasError ?? false) {
      _keyField.currentState!.validate();
    }
  }

  Future<void> _paste() async {
    if (!_enabled) return;
    setState(() {
      _pasting = true;
      _error = null;
    });
    try {
      final contents = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
      if (!mounted) return;
      if (contents == null || contents.trim().isEmpty) {
        setState(() => _error = '剪贴板中没有可粘贴的私钥文本');
      } else if (utf8.encode(contents).length > _maxBytes) {
        setState(() => _error = '私钥内容不能超过 1 MiB');
      } else {
        _replaceKey(contents);
      }
    } on Object {
      if (mounted) setState(() => _error = '无法读取剪贴板文本');
    } finally {
      if (mounted) setState(() => _pasting = false);
    }
  }

  Future<void> _import() async {
    if (!_enabled) return;
    setState(() {
      _importing = true;
      _error = null;
    });
    try {
      final file = await (widget.pickFile?.call() ?? openFile());
      if (file == null) return;
      if (await file.length() > _maxBytes) {
        if (mounted) setState(() => _error = '私钥文件不能超过 1 MiB');
        return;
      }
      final contents = await file.readAsString();
      if (!mounted) return;
      if (utf8.encode(contents).length > _maxBytes) {
        setState(() => _error = '私钥文件不能超过 1 MiB');
        return;
      }
      _replaceKey(contents, filename: file.name);
    } on Object {
      if (mounted) setState(() => _error = '无法读取私钥，请选择 OpenSSH、PEM 或 PPK 文本文件');
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  Future<void> _export() async {
    if (!_enabled) return;
    setState(() {
      _exporting = true;
      _error = null;
    });
    try {
      final key = widget.privateKey.text.trim().isNotEmpty
          ? widget.privateKey.text
          : await widget.loadPrivateKey?.call();
      if (!mounted) return;
      if (key == null || key.trim().isEmpty) {
        setState(() => _error = '没有可导出的私钥，请先导入或保存私钥');
        return;
      }
      final bytes = Uint8List.fromList(utf8.encode(key));
      if (bytes.length > _maxBytes) {
        setState(() => _error = '私钥内容不能超过 1 MiB');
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
    } on Object {
      if (mounted) setState(() => _error = '私钥导出失败，请检查钥匙串和文件写入权限');
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final enabled = _enabled;
    final colors = shadcn.Theme.of(context).colorScheme;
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
                            const SingleActivator(
                              LogicalKeyboardKey.keyV,
                              meta: true,
                              includeRepeats: false,
                            ): () =>
                                unawaited(_paste()),
                            const SingleActivator(
                              LogicalKeyboardKey.keyV,
                              control: true,
                              includeRepeats: false,
                            ): () =>
                                unawaited(_paste()),
                          },
                          child: Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              if (widget.onGenerateKeyPair != null)
                                shadcn.OutlineButton(
                                  key: const ValueKey('generate-private-key'),
                                  size: shadcn.ButtonSize.small,
                                  onPressed: enabled
                                      ? widget.onGenerateKeyPair
                                      : null,
                                  leading: const AppIcon(
                                    AppIcons.keyPlus,
                                    size: 13,
                                  ),
                                  child: Text(
                                    widget.generating ? '生成中…'.tr : '生成密钥对'.tr,
                                  ),
                                ),
                              shadcn.OutlineButton(
                                key: const ValueKey('paste-private-key'),
                                size: shadcn.ButtonSize.small,
                                onPressed: enabled ? _paste : null,
                                leading: const AppIcon(
                                  AppIcons.clipboardPaste,
                                  size: 13,
                                ),
                                child: Text('粘贴私钥'.tr),
                              ),
                              Wrap(
                                spacing: 8,
                                runSpacing: 8,
                                children: [
                                  shadcn.OutlineButton(
                                    key: const ValueKey('import-private-key'),
                                    size: shadcn.ButtonSize.small,
                                    onPressed: enabled ? _import : null,
                                    leading: const AppIcon(
                                      AppIcons.fileImport,
                                      size: 13,
                                    ),
                                    child: Text(
                                      _importing ? '读取中…'.tr : '导入私钥文件'.tr,
                                    ),
                                  ),
                                  if (canExport)
                                    shadcn.OutlineButton(
                                      key: const ValueKey('export-private-key'),
                                      size: shadcn.ButtonSize.small,
                                      onPressed: enabled ? _export : null,
                                      leading: const AppIcon(
                                        AppIcons.fileExport,
                                        size: 13,
                                      ),
                                      child: Text(
                                        _exporting ? '导出中…'.tr : '导出私钥文件'.tr,
                                      ),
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
