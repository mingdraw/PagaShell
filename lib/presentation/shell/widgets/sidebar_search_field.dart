import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../components/app_icon.dart';
import '../../components/app_icon_button.dart';
import '../../theme/app_theme.dart';

/// 资源树与对话历史共用搜索栏。各自保留控制器、快捷键和搜索逻辑。
class const SidebarSearchField({
  required final Key fieldKey,
  required final Key clearKey,
  required final TextEditingController controller,
  required final FocusNode focusNode,
  required final String hint,
  required final VoidCallback onClear,
  final ValueChanged<String>? onChanged,
  super.key,
}) extends StatelessWidget {
  @override
  Widget build(BuildContext context) => shadcn.TextField(
    key: fieldKey,
    controller: controller,
    focusNode: focusNode,
    onChanged: onChanged,
    borderRadius: AppTheme.sidebarSearchRadius,
    decoration: AppTheme.glassInput(
      context,
      radius: AppTheme.sidebarSearchRadius,
    ),
    filled: true,
    padding: AppTheme.sidebarSearchPadding,
    style: const TextStyle(fontSize: AppTheme.sidebarSearchFontSize),
    hintText: hint,
    placeholder: Text(hint, maxLines: 1, overflow: TextOverflow.ellipsis),
    features: [
      const shadcn.InputFeature.leading(
        AppIcon(AppIcons.search, size: AppTheme.sidebarSearchIconSize),
      ),
      if (controller.text.isNotEmpty)
        shadcn.InputFeature.trailing(
          SizedBox.square(
            dimension: 18,
            child: AppIconButton.text(
              key: clearKey,
              semanticLabel: '清空搜索'.tr,
              tooltip: '清空搜索'.tr,
              density: shadcn.ButtonDensity.compact,
              onPressed: onClear,
              icon: const AppIcon(AppIcons.x, size: 12),
            ),
          ),
        ),
    ],
  );
}
