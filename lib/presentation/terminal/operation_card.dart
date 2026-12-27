import 'package:flutter/widgets.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../theme/app_theme.dart';

Widget operationCard(String id, List<Widget> children) => Padding(
  key: ValueKey(id),
  padding: const EdgeInsets.only(bottom: 6),
  child: DecoratedBox(
    decoration: BoxDecoration(
      color: AppTheme.terminalBackground,
      border: Border.all(color: AppTheme.terminalBorder),
      borderRadius: BorderRadius.circular(8),
    ),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: children,
      ),
    ),
  ),
);

Widget operationCardTitle(String name, {String? tooltip}) => Expanded(
  child: shadcn.Tooltip(
    tooltip: (context) =>
        AppTheme.tooltip(context, child: Text(tooltip ?? name)),
    child: Text(
      name,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
    ),
  ),
);

Widget operationCardButton(
  String id,
  String label,
  AppIcons icon,
  VoidCallback? onPressed, {
  String? tooltip,
  double size = 14,
  Color? color,
}) => SizedBox.square(
  dimension: 22,
  child: AppIconButton(
    key: ValueKey(id),
    semanticLabel: label,
    tooltip: tooltip ?? label,
    density: shadcn.ButtonDensity.compact,
    icon: AppIcon(
      icon,
      size: size,
      color: onPressed == null && color != null
          ? AppTheme.terminalMutedForeground
          : color,
    ),
    onPressed: onPressed,
  ),
);
