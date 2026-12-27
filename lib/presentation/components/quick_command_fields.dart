import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../domain/terminal/quick_command.dart';
import '../navigation/app_navigation.dart';
import 'app_dialog.dart';
import 'app_text_form_field.dart';

Widget quickCommandGroupField({
  required Key key,
  required TextEditingController controller,
  required Iterable<String> existingTitles,
  bool enabled = true,
  bool autofocus = false,
  ValueChanged<String>? onFieldSubmitted,
}) => AppTextFormField(
  key: key,
  controller: controller,
  enabled: enabled,
  autofocus: autofocus,
  decoration: AppInputDecoration(
    labelText: '分组名称'.tr,
    hintText: '例如：Kubernetes、项目发布'.tr,
  ),
  validator: (value) => QuickCommandCategory.validateTitle(
    value,
    existingTitles: existingTitles,
  )?.tr,
  onFieldSubmitted: onFieldSubmitted,
);

/// 从历史添加时还要选择分组，命令已有内容，初始焦点落在说明上。
Widget quickCommandDialog<T>({
  required String title,
  required GlobalKey<FormState> form,
  required TextEditingController command,
  required TextEditingController summary,
  required VoidCallback onSave,
  List<Widget>? groupFields,
  bool saving = false,
}) {
  final fromHistory = groupFields != null;
  return AppDialog(
    maxWidth: 460,
    title: Text(title),
    scrollable: true,
    content: Form(
      key: form,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          ...?groupFields,
          AppTextFormField(
            key: fromHistory
                ? const ValueKey('history-save-command-input')
                : const ValueKey('settings-quick-cmd-input'),
            controller: command,
            enabled: !saving,
            autofocus: !fromHistory,
            smartPunctuation: false,
            autocorrect: false,
            enableSuggestions: false,
            decoration: AppInputDecoration(
              labelText: '指令内容'.tr,
              hintText: '例如：kubectl get pods -A'.tr,
              helperText: '支持保留末尾空格，点击后将填入当前聚焦终端且不会自动执行'.tr,
            ),
            validator: (value) => QuickCommand.validateCommand(value)?.tr,
          ),
          const SizedBox(height: 14),
          AppTextFormField(
            key: fromHistory
                ? const ValueKey('history-save-summary-input')
                : const ValueKey('settings-quick-cmd-summary-input'),
            controller: summary,
            autofocus: fromHistory,
            enabled: !saving,
            decoration: AppInputDecoration(
              labelText: '用途说明'.tr,
              hintText: '悬停时显示的功能介绍（选填）'.tr,
            ),
            validator: (value) => QuickCommand.validateSummary(value)?.tr,
            onFieldSubmitted: (_) => onSave(),
          ),
        ],
      ),
    ),
    actions: [
      shadcn.OutlineButton(
        enabled: !saving,
        onPressed: () => AppNavigation.closeDialog<T>(),
        child: Text('取消'.tr),
      ),
      shadcn.PrimaryButton(
        key: fromHistory
            ? const ValueKey('history-save-confirm')
            : const ValueKey('settings-quick-cmd-save'),
        enabled: !saving,
        onPressed: onSave,
        child: Text('保存'.tr),
      ),
    ],
  );
}
