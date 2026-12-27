import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../navigation/app_navigation.dart';
import '../app_dialog.dart';

/// 只有明确按下确认才返回 true。调用方仍须核对操作对象是否有效。
AppDialog confirmationDialog({
  required String title,
  required Widget content,
  required String action,
  Key? key,
  Key? actionKey,
  Key? cancelKey,
  bool destructive = false,
  bool scrollable = false,
  bool? cancelResult = false,
}) {
  void confirm() => AppNavigation.closeDialog(result: true);

  return AppDialog(
    key: key,
    title: Text(title),
    content: content,
    scrollable: scrollable,
    actions: [
      shadcn.OutlineButton(
        key: cancelKey,
        onPressed: () => AppNavigation.closeDialog<bool>(result: cancelResult),
        child: Text('取消'.tr),
      ),
      if (destructive)
        shadcn.DestructiveButton(
          key: actionKey,
          onPressed: confirm,
          child: Text(action),
        )
      else
        shadcn.PrimaryButton(
          key: actionKey,
          onPressed: confirm,
          child: Text(action),
        ),
    ],
  );
}
