import 'package:flutter/widgets.dart';
import 'package:get/get.dart';

import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_menu.dart';
import '../settings/shortcut_bindings.dart';
import '../theme/app_theme.dart';

/// The button, overflow menu and key binding share the same enabled action.
class TerminalTool {
  const TerminalTool(
    this.command,
    this.name,
    this.icon,
    this.onPressed, {
    this.label,
    this.tooltip,
    this.selected = false,
    this.accent,
    this.divider = false,
  });

  final AppShortcut command;
  final String name;
  final AppIcons icon;
  final VoidCallback? onPressed;
  final String? label;
  final String? tooltip;
  final bool selected;
  final Color? accent;
  final bool divider;

  String get description => label ?? command.label.tr;
  String hint(AppShortcutBindings bindings) {
    final keys = bindings.label(command);
    final title = tooltip ?? description;
    return keys.isEmpty ? title : '$title ($keys)';
  }
}

class TerminalToolStrip extends StatelessWidget {
  const TerminalToolStrip({
    required this.tools,
    required this.border,
    super.key,
  });

  final List<TerminalTool> tools;
  final Color border;

  @override
  Widget build(BuildContext context) => ShortcutBindingBuilder(
    builder: (bindings) => LayoutBuilder(
      builder: (context, constraints) {
        const size = AppTheme.terminalToolbarButtonSize;
        final buttons = <Widget>[];
        // Keep service status anchored at the right, including while a narrow
        // window has temporarily collapsed the panel.
        final pinStatus =
            tools.isNotEmpty &&
            tools.last.command == AppShortcut.serverStatus &&
            constraints.maxWidth >= size * 2 + 4;
        final end = tools.length - (pinStatus ? 1 : 0);
        var remaining = constraints.maxWidth - (pinStatus ? size + 4 : 0);
        for (var index = 0; index < end; index++) {
          final tool = tools[index];
          final gap = index == 0
              ? 0.0
              : tool.divider
              ? 9.0
              : 4.0;
          final more = index < end - 1 ? size + 4 : 0;
          if (remaining < gap + size + more) {
            final overflow = tools.sublist(index, end);
            if (index > 0) buttons.add(const SizedBox(width: 4));
            buttons.add(
              SizedBox(
                width: (remaining - (index == 0 ? 0 : 4)).clamp(0, size),
                height: size,
                child: AppMenuButton<TerminalTool>(
                  key: const ValueKey('terminal-toolbar-more'),
                  semanticLabel: '更多工具'.tr,
                  tooltip: '更多工具'.tr,
                  items: [
                    for (final item in overflow) (item, item.hint(bindings)),
                  ],
                  disabledValues: {
                    for (final item in overflow)
                      if (item.onPressed == null) item,
                  },
                  icons: {
                    for (final item in overflow)
                      item: item.selected ? AppIcons.check : item.icon,
                  },
                  onSelected: (item) => item.onPressed?.call(),
                ),
              ),
            );
            break;
          }
          remaining -= gap + size;
          if (index > 0) {
            buttons.add(
              tool.divider
                  ? Container(
                      width: 1,
                      height: 14,
                      margin: const EdgeInsets.symmetric(horizontal: 4),
                      color: border,
                    )
                  : const SizedBox(width: 4),
            );
          }
          buttons.add(_button(tool, bindings));
        }
        if (pinStatus) {
          if (buttons.isNotEmpty) buttons.add(const SizedBox(width: 4));
          buttons.add(_button(tools.last, bindings));
        }
        return Row(mainAxisSize: MainAxisSize.min, children: buttons);
      },
    ),
  );

  Widget _button(TerminalTool tool, AppShortcutBindings bindings) {
    const size = AppTheme.terminalToolbarButtonSize;
    return Container(
      width: size,
      height: size,
      decoration: tool.selected
          ? BoxDecoration(
              color: AppTheme.terminalControlBackground,
              border: Border.all(
                color: tool.accent ?? AppTheme.terminalSelectedBorder,
              ),
              borderRadius: BorderRadius.circular(6),
            )
          : null,
      child: AppIconButton(
        key: ValueKey('terminal-${tool.name}'),
        semanticLabel: tool.description,
        tooltip: tool.tooltip ?? tool.description,
        shortcutLabel: bindings.label(tool.command),
        onPressed: tool.onPressed,
        icon: AppIcon(
          tool.icon,
          size: 16,
          color:
              tool.accent ??
              (tool.selected ? AppTheme.terminalForeground : null),
        ),
      ),
    );
  }
}
