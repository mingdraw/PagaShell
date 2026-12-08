import 'package:flutter/widgets.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../components/app_icon.dart';
import '../theme/app_theme.dart';

/// 统一标签微型胶囊组件：支持标准与紧凑（侧边栏）尺寸、可选软淡色、选中高亮及点击/移除交互。
///
/// 胶囊淡色仅作用于标签自身，绝不影响关联服务的图标色标。
class HostTagPill extends StatelessWidget {
  const HostTagPill({
    required this.label,
    this.colorValue,
    this.compact = false,
    this.showColorDot = true,
    this.selected = false,
    this.count,
    this.onTap,
    this.onRemove,
    this.maxWidth,
    this.tooltip,
    super.key,
  });

  final String label;
  final int? colorValue;
  final bool compact;
  final bool showColorDot;
  final bool selected;
  final int? count;
  final VoidCallback? onTap;
  final VoidCallback? onRemove;
  final double? maxWidth;
  final String? tooltip;

  @override
  Widget build(BuildContext context) {
    final style = AppTheme.hostTagStyle(context, colorValue);
    final colors = shadcn.Theme.of(context).colorScheme;
    final borderColor = selected ? colors.primary : style.border;
    final backgroundColor = selected && colorValue == null
        ? colors.primary.withValues(alpha: 0.12)
        : style.background;
    final foregroundColor = selected && colorValue == null
        ? colors.primary
        : style.foreground;

    final pill = Container(
      height: compact ? 18 : 22,
      constraints: BoxConstraints(maxWidth: maxWidth ?? (compact ? 96 : 180)),
      padding: EdgeInsets.symmetric(horizontal: compact ? 5 : 8),
      decoration: BoxDecoration(
        color: backgroundColor,
        border: Border.all(color: borderColor, width: selected ? 1.2 : 1),
        borderRadius: BorderRadius.circular(compact ? 4 : 5),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (!compact && showColorDot && colorValue != null) ...[
            DecoratedBox(
              decoration: BoxDecoration(
                color: Color(colorValue!),
                shape: BoxShape.circle,
              ),
              child: const SizedBox.square(dimension: 6),
            ),
            const SizedBox(width: 5),
          ],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: compact ? 10 : 11,
                fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                height: 1.1,
                color: foregroundColor,
              ),
            ),
          ),
          if (count != null) ...[
            const SizedBox(width: 4),
            Text(
              '$count',
              style: TextStyle(
                fontSize: compact ? 9.5 : 10,
                color: foregroundColor.withValues(alpha: 0.8),
                height: 1.1,
              ),
            ),
          ],
          if (onRemove != null) ...[
            const SizedBox(width: 3),
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onRemove,
              child: Padding(
                padding: const EdgeInsets.all(1),
                child: AppIcon(
                  AppIcons.x,
                  size: compact ? 10 : 11,
                  color: foregroundColor,
                ),
              ),
            ),
          ],
        ],
      ),
    );

    final interactive = onTap == null
        ? pill
        : GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: MouseRegion(cursor: SystemMouseCursors.click, child: pill),
          );

    if (tooltip case final message? when message.isNotEmpty) {
      return shadcn.Tooltip(
        tooltip: (_) => shadcn.TooltipContainer(child: Text(message)),
        child: interactive,
      );
    }
    return interactive;
  }
}

/// 侧边栏单行溢出标签指示（如 `+2`），悬停显示完整标签列表。
class HostTagOverflowPill extends StatelessWidget {
  const HostTagOverflowPill({
    required this.overflowCount,
    required this.allTags,
    super.key,
  });

  final int overflowCount;
  final List<String> allTags;

  @override
  Widget build(BuildContext context) {
    final style = AppTheme.hostTagStyle(context, null);
    return shadcn.Tooltip(
      tooltip: (_) => shadcn.TooltipContainer(child: Text(allTags.join(' · '))),
      child: Container(
        height: 18,
        padding: const EdgeInsets.symmetric(horizontal: 5),
        decoration: BoxDecoration(
          color: style.background,
          border: Border.all(color: style.border),
          borderRadius: BorderRadius.circular(4),
        ),
        child: Center(
          child: Text(
            '+$overflowCount',
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w500,
              height: 1.1,
              color: style.foreground,
            ),
          ),
        ),
      ),
    );
  }
}
