import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../theme/app_theme.dart';

/// Each retained host/tool pair owns its own search focus.
class TerminalToolScope extends InheritedWidget {
  const TerminalToolScope({
    required this.searchFocus,
    required this.onFocusTerminal,
    required this.onClose,
    required super.child,
    super.key,
  });

  final FocusNode searchFocus;
  final VoidCallback onFocusTerminal;
  final VoidCallback onClose;

  static TerminalToolScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<TerminalToolScope>();

  @override
  bool updateShouldNotify(TerminalToolScope oldWidget) =>
      searchFocus != oldWidget.searchFocus ||
      onFocusTerminal != oldWidget.onFocusTerminal ||
      onClose != oldWidget.onClose;
}

class TerminalToolHeader extends StatelessWidget {
  const TerminalToolHeader({
    required this.id,
    required this.icon,
    required this.heading,
    required this.actions,
    this.onClose,
    this.closeLabel,
    this.divider = false,
    super.key,
  });

  final String id;
  final AppIcons icon;
  final Widget heading;
  final List<Widget> actions;
  final VoidCallback? onClose;
  final String? closeLabel;
  final bool divider;

  @override
  Widget build(BuildContext context) {
    final close = onClose ?? TerminalToolScope.maybeOf(context)?.onClose;
    final label = closeLabel ?? '收起工具面板'.tr;
    return Container(
      height: 44,
      padding: const EdgeInsets.fromLTRB(12, 0, 8, 0),
      decoration: divider
          ? const BoxDecoration(
              border: Border(
                bottom: BorderSide(color: AppTheme.terminalBorder),
              ),
            )
          : null,
      child: Row(
        children: [
          AppIcon(icon, size: 15, color: AppTheme.serverStatusCpuColor),
          const SizedBox(width: 8),
          Expanded(
            child: DefaultTextStyle.merge(
              style: const TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: AppTheme.terminalForeground,
              ),
              child: heading,
            ),
          ),
          ...actions,
          if (close != null)
            SizedBox.square(
              dimension: AppTheme.terminalToolbarButtonSize,
              child: AppIconButton(
                key: ValueKey('$id-close'),
                semanticLabel: label,
                tooltip: label,
                density: shadcn.ButtonDensity.compact,
                onPressed: close,
                icon: const AppIcon(AppIcons.x, size: 14),
              ),
            ),
        ],
      ),
    );
  }
}
