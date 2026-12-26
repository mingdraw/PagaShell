import 'package:flutter/widgets.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../components/app_icon.dart';
import '../components/app_list_row.dart';
import '../theme/app_theme.dart';

/// 工作台分区和 AI 侧栏使用相同的选中线、悬停底色及键盘操作。
class WorkbenchSectionTab extends StatelessWidget {
  const WorkbenchSectionTab({
    required this.tabKey,
    required this.selected,
    required this.onPressed,
    required this.child,
    this.semanticLabel,
    super.key,
  });
  final Key tabKey;
  final bool selected;
  final VoidCallback onPressed;
  final Widget child;
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) => Semantics(
    selected: selected,
    button: true,
    label: semanticLabel,
    child: AppSurfaceAction(
      key: tabKey,
      onTap: onPressed,
      selected: selected,
      selectedColor: shadcn.Colors.transparent,
      borderRadius: BorderRadius.circular(6),
      hoverColor: AppTheme.workbenchTint(context),
      child: Stack(
        alignment: Alignment.center,
        children: [
          child,
          if (selected)
            Positioned(
              left: 8,
              right: 8,
              bottom: 0,
              height: 2,
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: AppTheme.workbenchAccent(context),
                  borderRadius: const BorderRadius.vertical(
                    top: Radius.circular(2),
                  ),
                ),
              ),
            ),
        ],
      ),
    ),
  );
}

/// 快速连接和主对话输入区共用的外框。焦点变化只更新外框，不重建编辑器。
class WorkbenchCommandSurface extends StatefulWidget {
  const WorkbenchCommandSurface({
    required this.surfaceKey,
    required this.focusNode,
    required this.child,
    super.key,
  });

  final Key surfaceKey;
  final FocusNode focusNode;
  final Widget child;

  @override
  State<WorkbenchCommandSurface> createState() =>
      _WorkbenchCommandSurfaceState();
}

class _WorkbenchCommandSurfaceState extends State<WorkbenchCommandSurface> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) => MouseRegion(
    onEnter: (_) => setState(() => _hovered = true),
    onExit: (_) => setState(() => _hovered = false),
    child: ListenableBuilder(
      listenable: widget.focusNode,
      child: widget.child,
      builder: (context, child) {
        final focused = widget.focusNode.hasFocus;
        final accent = AppTheme.workbenchAccent(context);
        final border = AppTheme.workbenchBorder(context);
        return DecoratedBox(
          key: widget.surfaceKey,
          decoration: BoxDecoration(
            color: AppTheme.isGlass(context)
                ? null
                : AppTheme.workbenchCommandSurface(context),
            gradient: AppTheme.glassHighlight(context, panel: true),
            border: Border.all(
              color: focused
                  ? accent
                  : _hovered
                  ? Color.lerp(border, accent, 0.4)!
                  : border,
            ),
            borderRadius: BorderRadius.circular(AppTheme.workbenchPanelRadius),
            boxShadow: AppTheme.workbenchCommandShadow(
              context,
              focused: focused,
            ),
          ),
          child: child,
        );
      },
    ),
  );
}

/// 沿用工作台快速连接的强调色和按压反馈。
class WorkbenchPrimaryButton extends StatelessWidget {
  const WorkbenchPrimaryButton({
    required this.buttonKey,
    required this.label,
    required this.onPressed,
    this.icon,
    this.iconOnly = false,
    super.key,
  }) : assert(!iconOnly || icon != null);

  final Key buttonKey;
  final String label;
  final VoidCallback? onPressed;
  final AppIcons? icon;
  final bool iconOnly;

  @override
  Widget build(BuildContext context) {
    final enabled = onPressed != null;
    final bg = enabled
        ? AppTheme.workbenchAccent(context)
        : AppTheme.workbenchTint(context, selected: true);
    final fg = enabled
        ? AppTheme.workbenchPrimaryFg(context)
        : AppTheme.workbenchSecondary(context);
    final button = shadcn.ButtonStyleOverride(
      decoration: (_, states, _) => BoxDecoration(
        color: Color.lerp(
          bg,
          fg,
          !enabled
              ? 0
              : states.contains(WidgetState.pressed)
              ? 0.14
              : states.contains(WidgetState.hovered)
              ? 0.08
              : 0,
        ),
        borderRadius: BorderRadius.circular(8),
      ),
      padding: (_, _, _) => iconOnly
          ? const EdgeInsets.all(8)
          : const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
      textStyle: (_, _, style) => style.copyWith(
        color: fg,
        fontSize: 12.5,
        fontWeight: FontWeight.w600,
      ),
      child: shadcn.PrimaryButton(
        key: buttonKey,
        size: shadcn.ButtonSize.small,
        onPressed: onPressed,
        leading: icon == null || iconOnly
            ? null
            : AppIcon(icon!, size: 14, color: fg),
        child: iconOnly
            ? AppIcon(icon!, size: 16, color: fg, semanticLabel: label)
            : Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
    );
    if (!iconOnly) return button;
    return shadcn.Tooltip(
      tooltip: (context) => AppTheme.tooltip(context, child: Text(label)),
      child: button,
    );
  }
}

/// 工作台页头以及会话关联的终端、文件和监控操作。
class WorkbenchActionButton extends StatelessWidget {
  const WorkbenchActionButton({
    required this.icon,
    required this.title,
    required this.onPressed,
    this.buttonKey,
    super.key,
  });
  final AppIcons icon;
  final String title;
  final VoidCallback onPressed;
  final Key? buttonKey;

  @override
  Widget build(BuildContext context) {
    final border = AppTheme.workbenchBorder(context);
    final surface = AppTheme.workbenchSurface(context);
    final accent = AppTheme.workbenchAccent(context);
    return shadcn.ButtonStyleOverride(
      decoration: (_, states, _) => BoxDecoration(
        color: Color.lerp(
          surface,
          accent,
          states.contains(WidgetState.pressed)
              ? 0.12
              : states.contains(WidgetState.hovered)
              ? 0.06
              : 0,
        ),
        borderRadius: BorderRadius.circular(7),
        border: Border.all(
          color: states.contains(WidgetState.hovered)
              ? Color.lerp(border, accent, 0.42)!
              : border,
        ),
        boxShadow: AppTheme.workbenchCardShadow(context),
      ),
      child: shadcn.OutlineButton(
        key: buttonKey,
        size: shadcn.ButtonSize.small,
        leading: AppIcon(icon, size: 15, color: accent),
        onPressed: onPressed,
        child: Text(title),
      ),
    );
  }
}
