import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../domain/ssh/ssh_engine.dart';
import '../components/app_dialog.dart';
import '../localization/app_translations.dart';
import '../navigation/app_navigation.dart';

/// 远程操作成功才返回 true。执行期间阻止返回和重复提交，失败后保留输入。
abstract class OperationDialogState<T extends StatefulWidget> extends State<T> {
  bool _busy = false;
  bool get busy => _busy;
  String? error;

  Future<void> runOperation(
    Future<void> Function() action,
    String fallback,
  ) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      error = null;
    });
    try {
      await action();
      if (!mounted) return;
      setState(() => _busy = false);
      AppNavigation.closeDialog(result: true);
    } on Object catch (failure) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        error = failure is SshEngineException ? failure.message : fallback;
      });
    }
  }

  Widget operationDialog({
    required String title,
    required Widget content,
    required String progress,
    required Key confirmKey,
    required VoidCallback onConfirm,
    String? confirmLabel,
    bool destructive = true,
    bool scrollable = true,
    Color? errorColor,
    ({TextEditingController input, String expected})? confirmation,
  }) {
    Widget confirm(bool enabled) {
      final onPressed = enabled && !busy ? onConfirm : null;
      final label = Text((confirmLabel ?? title).tr);
      return destructive
          ? shadcn.DestructiveButton(
              key: confirmKey,
              onPressed: onPressed,
              child: label,
            )
          : shadcn.PrimaryButton(
              key: confirmKey,
              onPressed: onPressed,
              child: label,
            );
    }

    return PopScope(
      canPop: !busy,
      child: AppDialog(
        title: Text(title.tr),
        scrollable: scrollable,
        content: content,
        feedback: busy
            ? Row(
                children: [
                  const SizedBox.square(
                    dimension: 14,
                    child: shadcn.CircularProgressIndicator(),
                  ),
                  const SizedBox(width: 10),
                  Expanded(child: Text(progress.tr)),
                ],
              )
            : error == null
            ? null
            : Text(
                AppTranslations.error(error!),
                style: TextStyle(
                  color:
                      errorColor ??
                      shadcn.Theme.of(context).colorScheme.destructive,
                ),
              ),
        actions: [
          shadcn.OutlineButton(
            onPressed: busy
                ? null
                : () => AppNavigation.closeDialog(result: false),
            child: Text('取消'.tr),
          ),
          if (confirmation == null)
            confirm(true)
          else
            ValueListenableBuilder(
              valueListenable: confirmation.input,
              builder: (_, value, _) =>
                  confirm(value.text == confirmation.expected),
            ),
        ],
      ),
    );
  }
}
