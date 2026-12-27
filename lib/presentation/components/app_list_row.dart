import 'package:flutter/widgets.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

/// shadcn 的可点击行，支持键盘焦点、悬停和嵌套操作按钮。
class const AppSurfaceAction({
  required final Widget child,
  final VoidCallback? onTap,
  final VoidCallback? onDoubleTap,
  final Color? hoverColor,
  final Color? hoverIconColor,
  final Color? selectedColor,
  final bool selected = false,
  final BorderRadius? borderRadius,
  final bool disableTransition = false,
  super.key,
}) extends StatelessWidget {
  @override
  Widget build(BuildContext context) => shadcn.Clickable(
    disableTransition: disableTransition,
    onPressed: onTap,
    onDoubleTap: onDoubleTap,
    iconTheme: hoverIconColor == null
        ? null
        : WidgetStateProperty.resolveWith(
            (states) => states.contains(WidgetState.hovered)
                ? IconThemeData(color: hoverIconColor)
                : null,
          ),
    decoration: WidgetStateProperty.resolveWith(
      (states) => BoxDecoration(
        borderRadius: borderRadius,
        color: selected
            ? selectedColor ??
                  hoverColor ??
                  shadcn.Theme.of(context).colorScheme.accent
            : states.contains(WidgetState.hovered)
            ? hoverColor ?? shadcn.Theme.of(context).colorScheme.accent
            : const Color(0x00000000),
      ),
    ),
    child: child,
  );
}

class const AppListRow({
  required final Widget title,
  final Widget? leading,
  final Widget? subtitle,
  final Widget? trailing,
  final VoidCallback? onTap,
  final bool selected = false,
  final BorderRadius? borderRadius,
  final double minHeight = 0,
  final EdgeInsetsGeometry contentPadding = const EdgeInsets.symmetric(
    horizontal: 12,
    vertical: 6,
  ),
  super.key,
}) extends StatelessWidget {
  @override
  Widget build(BuildContext context) => AppSurfaceAction(
    onTap: onTap,
    selected: selected,
    borderRadius: borderRadius,
    child: Padding(
      padding: contentPadding,
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: minHeight),
        child: Row(
          children: [
            if (leading != null) ...[leading!, const SizedBox(width: 10)],
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [title, ?subtitle],
              ),
            ),
            if (trailing != null) ...[const SizedBox(width: 8), trailing!],
          ],
        ),
      ),
    ),
  );
}
