import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../navigation/app_navigation.dart';
import '../../theme/app_theme.dart';
import '../app_dialog.dart';
import '../app_text_form_field.dart';

/// 路径使用即时校验，文件操作失败时保留名称供用户修改。
Future<String?> promptPathName({
  required String title,
  String initial = '',
  String? Function(String)? validator,
  Future<String?> Function(String name)? onCommit,
  bool smartPunctuation = false,
}) => AppNavigation.dialog<String>(
  NameDialog(
    title: title,
    initial: initial,
    onCommit: onCommit,
    path: true,
    field: (controller, submit, enabled) => AppTextFormField(
      controller: controller,
      autofocus: true,
      enabled: enabled,
      smartPunctuation: smartPunctuation,
      autovalidateMode: AutovalidateMode.onUserInteraction,
      decoration: AppInputDecoration(labelText: '名称'.tr),
      validator: (value) {
        final name = (value ?? '').trim();
        return name.isEmpty ? '必填'.tr : validator?.call(name);
      },
      onFieldSubmitted: submit,
    ),
  ),
);

/// 由弹窗持有输入框，在路由退出动画结束后随组件释放。
class const NameDialog({
  required final String title,
  required final String initial,
  required final Widget Function(
    TextEditingController,
    ValueChanged<String>,
    bool,
  )
  field,
  final Key? saveKey,
  final bool selectAll = false,
  final bool path = false,
  final Future<String?> Function(String name)? onCommit,
  super.key,
}) extends StatefulWidget {
  @override
  State<NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<NameDialog> {
  final _form = GlobalKey<FormState>();
  late final _controller = TextEditingController(text: widget.initial);
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    if (widget.selectAll) {
      _controller.selection = TextSelection(
        baseOffset: 0,
        extentOffset: widget.initial.length,
      );
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_saving || _form.currentState?.validate() != true) return;
    final name = _controller.text.trim();
    if (widget.onCommit case final commit?) {
      setState(() {
        _saving = true;
        _error = null;
      });
      final error = await commit(name);
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
      if (error != null) {
        setState(() {
          _saving = false;
          _error = error;
        });
        return;
      }
    }
    AppNavigation.closeDialog(result: name);
  }

  @override
  Widget build(BuildContext context) => AppDialog(
    title: Text(widget.title.tr),
    maxWidth: widget.path ? AppTheme.folderDialogMaxWidth : 400,
    scrollable: !widget.path,
    content: Form(
      key: _form,
      child: widget.field(_controller, (_) => _submit(), !_saving),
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
      shadcn.OutlineButton(
        onPressed: _saving ? null : () => AppNavigation.closeDialog<String>(),
        child: Text('取消'.tr),
      ),
      shadcn.PrimaryButton(
        key: widget.saveKey,
        onPressed: _saving ? null : _submit,
        child: Text((widget.path ? '确定' : '保存').tr),
      ),
    ],
  );
}
