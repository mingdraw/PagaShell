import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../components/app_copy_button.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../theme/app_theme.dart';

typedef OperationsDetailsBuilder = Widget Function(VoidCallback onBack);
typedef ShowOperationsDetails = void Function(
  Object source,
  OperationsDetailsBuilder build,
);

class OperationsDetailsScaffold extends StatelessWidget {
  const OperationsDetailsScaffold({
    required this.title,
    required this.onBack,
    required this.onRefresh,
    required this.backKey,
    required this.refreshKey,
    required this.hasError,
    required this.child,
    this.actions = const [],
    super.key,
  });

  final String title;
  final VoidCallback onBack;
  final VoidCallback? onRefresh;
  final Key backKey;
  final Key refreshKey;
  final bool hasError;
  final Widget child;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(4, 4, 6, 4),
        child: Row(
          spacing: 4,
          children: [
            AppIconButton(
              key: backKey,
              semanticLabel: '返回'.tr,
              tooltip: '返回'.tr,
              onPressed: onBack,
              icon: const AppIcon(AppIcons.arrowLeft, size: 15),
            ),
            Expanded(
              child: Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            ...actions,
            shadcn.GhostButton(
              key: refreshKey,
              size: shadcn.ButtonSize.small,
              leading: AppIcon.refresh(loading: onRefresh == null, size: 15),
              onPressed: onRefresh,
              child: Text((hasError ? '重试' : '刷新').tr),
            ),
          ],
        ),
      ),
      const shadcn.Divider(),
      Expanded(
        child: SingleChildScrollView(
          padding: AppTheme.dialogScrollPadding(context),
          child: child,
        ),
      ),
    ],
  );
}

class OperationsDetailField extends StatelessWidget {
  const OperationsDetailField({
    required this.label,
    required this.value,
    this.valueKey,
    this.copyKey,
    this.copyable = false,
    super.key,
  });

  final String label;
  final String value;
  final Key? valueKey;
  final Key? copyKey;
  final bool copyable;

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: colors.accent,
          borderRadius: BorderRadius.circular(6),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(8, 6, 8, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      label,
                      style: TextStyle(
                        fontSize: 11,
                        color: colors.mutedForeground,
                      ),
                    ),
                  ),
                  if (copyable)
                    AppCopyButton(
                      key: copyKey,
                      text: value,
                      size: 12,
                      semanticLabel: '复制 @label'.trParams({'label': label}),
                    ),
                ],
              ),
              shadcn.SelectableText(
                value,
                key: valueKey,
                style: const TextStyle(fontSize: 12),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
