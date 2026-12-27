import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../components/app_dialog.dart';
import '../../components/app_icon.dart';
import '../../components/app_text_form_field.dart';
import '../../navigation/app_navigation.dart';

/// 按名称逐项精确确认。按回车或旧按钮回调也必须重新检查全部输入。
Widget terminationDialog({
  required String title,
  required Color danger,
  required List<Widget> details,
  required String action,
  required Key confirmKey,
  required Map<String, ({TextEditingController input, List<int> pids})> groups,
  bool bulk = false,
}) {
  bool valid() =>
      groups.isNotEmpty &&
      groups.entries.every((e) => e.key == e.value.input.text);

  void confirm() {
    if (valid()) AppNavigation.closeDialog(result: true);
  }

  return AppDialog(
    title: Row(
      spacing: 8,
      children: [
        AppIcon(AppIcons.triangleAlert, size: 20, color: danger),
        Expanded(child: Text(title.tr)),
      ],
    ),
    scrollable: true,
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: bulk
          ? CrossAxisAlignment.stretch
          : CrossAxisAlignment.start,
      children: [
        ...details,
        Text('结束进程可能中断服务并导致未保存的数据丢失。'.tr, style: TextStyle(color: danger)),
        const SizedBox(height: 16),
        for (final MapEntry(key: name, value: group) in groups.entries) ...[
          if (bulk) ...[
            Text(
              '$name · PID ${group.pids.join(', ')}',
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 8),
          ],
          Text('请输入进程名称「@name」以确认，必须完全一致（区分大小写）。'.trParams({'name': name})),
          const SizedBox(height: 8),
          AppTextFormField(
            key: bulk
                ? ValueKey('network-port-terminate-name-${group.pids.first}')
                : const ValueKey('process-terminate-name'),
            controller: group.input,
            autofocus: name == groups.keys.first,
            enableSuggestions: false,
            autocorrect: false,
            smartPunctuation: false,
            decoration: AppInputDecoration(hintText: '输入进程名称'.tr),
            onFieldSubmitted: (_) => confirm(),
          ),
          if (bulk) const SizedBox(height: 16),
        ],
      ],
    ),
    actions: [
      shadcn.OutlineButton(
        onPressed: () => AppNavigation.closeDialog(result: false),
        child: Text('取消'.tr),
      ),
      ListenableBuilder(
        listenable: Listenable.merge(groups.values.map((v) => v.input)),
        builder: (_, _) => shadcn.DestructiveButton(
          key: confirmKey,
          onPressed: valid() ? confirm : null,
          child: Text(action.tr),
        ),
      ),
    ],
  );
}
