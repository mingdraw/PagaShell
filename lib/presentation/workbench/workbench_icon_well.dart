import 'package:flutter/widgets.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../domain/entities/host.dart';
import '../components/app_icon.dart';
import '../theme/app_theme.dart';

/// 服务、会话、联想列表和工具入口共用的图标底板。
class WorkbenchIconWell extends StatelessWidget {
  const WorkbenchIconWell({
    required this.icon,
    required this.color,
    this.tinted = false,
    this.size = 32,
    this.iconSize = 16,
    this.radius = 8,
    super.key,
  });

  /// 默认图标与地址文字采用相同对比度，悬停也不覆盖用户设置的色标。
  factory WorkbenchIconWell.service(
    BuildContext context, {
    required AppIcons icon,
    required Host host,
    bool active = false,
    double size = 32,
  }) => WorkbenchIconWell(
    icon: icon,
    color: host.colorValue != null
        ? AppTheme.hostIconColor(context, host)
        : active
        ? AppTheme.workbenchAccent(context)
        : AppTheme.workbenchSecondary(context),
    tinted: host.colorValue != null || active,
    size: size,
  );

  final AppIcons icon;
  final Color color;
  final bool tinted;
  final double size;
  final double iconSize;
  final double radius;

  @override
  Widget build(BuildContext context) {
    final dark = shadcn.Theme.of(context).brightness == Brightness.dark;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(radius),
        color: tinted
            ? color.withValues(alpha: dark ? 0.14 : 0.085)
            : AppTheme.workbenchIconWell(context),
        border: Border.all(
          color: tinted
              ? color.withValues(alpha: dark ? 0.21 : 0.15)
              : AppTheme.workbenchSubtleBorder(context),
        ),
      ),
      alignment: Alignment.center,
      child: AppIcon(icon, size: iconSize, color: color),
    );
  }
}
