import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../domain/ssh/ssh_engine.dart';
import '../../domain/ssh/ssh_public_key.dart';
import '../../domain/vault/secret_store.dart';
import '../components/app_dialog.dart';
import '../components/app_select_field.dart';
import '../components/app_text_form_field.dart';
import '../localization/app_translations.dart';
import '../navigation/app_navigation.dart';

String keyOperationError(Object error, String fallback) => switch (error) {
  SshEngineException(:final message) ||
  SecretStoreException(:final message) => message,
  _ => fallback,
};

/// 只共享算法、注释和表单状态。口令与远端文件名分别由各自的表单持有。
abstract class KeyGenerationState<W extends StatefulWidget> extends State<W> {
  final _formKey = GlobalKey<FormState>();
  late final _comment = TextEditingController(text: initialComment);
  SshKeyAlgorithm algorithm = SshKeyAlgorithm.ed25519;
  bool _generating = false;
  String? _error;

  String get id;
  String get initialComment;
  String get comment => _comment.text.trim();
  bool get generating => _generating;
  Future<void> submit();

  @override
  void dispose() {
    _comment.dispose();
    super.dispose();
  }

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

  bool beginGeneration() {
    if (_generating || !_formKey.currentState!.validate()) return false;
    setState(() {
      _generating = true;
      _error = null;
    });
    return true;
  }

  Future<void> generate<T>(Future<T> Function() run, String fallback) async {
    try {
      final result = await run();
      if (mounted) AppNavigation.closeDialog(result: result);
    } on Object catch (error) {
      if (mounted) {
        setState(() => _error = keyOperationError(error, fallback));
      }
    } finally {
      if (mounted) setState(() => _generating = false);
    }
  }

  Widget algorithmField({ValueChanged<SshKeyAlgorithm>? onChanged}) =>
      AppSelectField<SshKeyAlgorithm>(
        key: ValueKey('$id-keygen-algorithm'),
        initialValue: algorithm,
        label: '密钥算法'.tr,
        items: [
          for (final option in SshKeyAlgorithm.values)
            AppSelectOption(
              value: option,
              child: Text(
                option == SshKeyAlgorithm.ed25519
                    ? 'Ed25519（推荐）'.tr
                    : option.label,
              ),
            ),
        ],
        onChanged: _generating
            ? null
            : (value) {
                if (value == null) return;
                setState(() {
                  algorithm = value;
                  onChanged?.call(value);
                });
              },
      );

  Widget commentField(String hint, {bool last = false}) => AppTextFormField(
    key: ValueKey('$id-keygen-comment'),
    controller: _comment,
    enabled: !_generating,
    enableSuggestions: false,
    autocorrect: false,
    smartPunctuation: false,
    validator: _validateComment,
    onFieldSubmitted: last ? (_) => unawaited(submit()) : null,
    decoration: AppInputDecoration(labelText: '注释（可选）'.tr, hintText: hint),
  );

  Widget generationDialog(String title, List<Widget> fields) {
    final colors = shadcn.Theme.of(context).colorScheme;
    return PopScope<void>(
      canPop: !_generating,
      child: AppDialog(
        key: ValueKey('$id-key-generate-dialog'),
        scrollable: true,
        title: Text(title),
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
              children: fields,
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
            key: ValueKey('$id-keygen-submit'),
            onPressed: _generating ? null : () => unawaited(submit()),
            child: Text(_generating ? '生成中…'.tr : '生成'.tr),
          ),
        ],
      ),
    );
  }
}
