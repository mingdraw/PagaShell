import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../theme/app_theme.dart';
import 'app_icon.dart';
import 'app_icon_button.dart';

List<shadcn.MenuItem> appMenuItems<T>(
  List<(T, String)> items,
  ValueChanged<T> onSelected, {
  T? selectedValue,
  Set<T> disabledValues = const {},
  Set<T> destructiveValues = const {},
  Map<T, AppIcons> icons = const {},
}) => [
  for (var index = 0; index < items.length; index++) ...[
    if (index > 0 &&
        (items[index].$1 == 'delete' ||
            destructiveValues.contains(items[index].$1)))
      const shadcn.MenuDivider(),
    _AppMenuItem(
      label: items[index].$2,
      icon: items[index].$1 == selectedValue
          ? AppIcons.check
          : icons[items[index].$1] ??
                _menuIcon(items[index].$1) ??
                (destructiveValues.contains(items[index].$1)
                    ? AppIcons.trash2
                    : null),
      destructive:
          items[index].$1 == 'delete' ||
          destructiveValues.contains(items[index].$1),
      enabled: !disabledValues.contains(items[index].$1),
      onPressed: () => onSelected(items[index].$1),
    ),
  ],
];

AppIcons? _menuIcon(Object? action) => switch (action) {
  'new-session' => AppIcons.terminal,
  'container-terminal' => AppIcons.terminal,
  'container-upgrade' => AppIcons.circleArrowUp,
  'open-transfer' => AppIcons.folderOpen,
  'new-host' => AppIcons.fileTerminal,
  'new-gateway' => AppIcons.network,
  'dynamic-proxy' => AppIcons.proxy,
  'port-forward' || 'new-forward' || 'start' => AppIcons.arrowLeftRight,
  'x11-forward' => AppIcons.monitor,
  'stop' => AppIcons.square,
  'new-folder' || 'new-subfolder' => AppIcons.folderPlus,
  'new-identity' => AppIcons.fileKey,
  'deploy-public-key' => AppIcons.shieldKey,
  'edit' || 'rename' => AppIcons.pencil,
  'edit-labels' => AppIcons.tag,
  'copy' => AppIcons.copy,
  'export' => AppIcons.fileExport,
  'delete' => AppIcons.trash2,
  'download' => AppIcons.download,
  'upload' => AppIcons.upload,
  'open' => AppIcons.folderOpen,
  _ => null,
};

/// 保留 shadcn 的菜单键盘导航；样式只跟随当前项的悬停或焦点。
class _AppMenuItem extends StatelessWidget implements shadcn.MenuItem {
  const _AppMenuItem({
    required this.label,
    required this.icon,
    required this.destructive,
    required this.onPressed,
    required this.enabled,
  });

  final String label;
  final AppIcons? icon;
  final bool destructive;
  final VoidCallback onPressed;
  final bool enabled;

  @override
  bool get hasLeading => icon != null;

  @override
  shadcn.OverlayController? get overlayController => null;

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final baseForeground = destructive
        ? AppTheme.menuDanger(context)
        : colors.foreground;
    final foreground = enabled
        ? baseForeground
        : baseForeground.withValues(alpha: .4);
    return shadcn.WidgetStatesProvider.boundary(
      child: shadcn.ButtonStyleOverride(
        padding: (_, _, _) => AppTheme.menuItemPadding,
        margin: (_, _, _) => const EdgeInsets.symmetric(vertical: 1),
        textStyle: (_, _, style) => style.copyWith(
          fontSize: 13,
          fontWeight: FontWeight.w400,
          color: foreground,
        ),
        iconTheme: (_, _, style) => style.copyWith(size: 15, color: foreground),
        decoration: (context, states, _) {
          final focus = context
              .findAncestorStateOfType<State<shadcn.SubFocus>>();
          final active = focus is shadcn.SubFocusState
              ? (focus as shadcn.SubFocusState).isFocused
              : states.contains(WidgetState.hovered) ||
                    states.contains(WidgetState.focused) ||
                    states.contains(WidgetState.pressed);
          return BoxDecoration(
            color: active
                ? destructive
                      ? foreground.withValues(alpha: 0.12)
                      : colors.accent
                : const Color(0x00000000),
            borderRadius: BorderRadius.circular(AppTheme.menuItemRadius),
          );
        },
        child: shadcn.MenuButton(
          enabled: enabled,
          leading: icon == null ? null : AppIcon(icon!),
          onPressed: enabled ? (_) => onPressed() : null,
          child: Text(label),
        ),
      ),
    );
  }
}

class AppMenuButton<T> extends StatelessWidget {
  const AppMenuButton({
    required this.items,
    required this.onSelected,
    this.actions = const [],
    this.emptyLabel,
    this.semanticLabel = '',
    this.selectedValue,
    this.disabledValues = const {},
    this.destructiveValues = const {},
    this.icons = const {},
    this.enabled = true,
    this.onMenuVisibilityChanged,
    this.tooltip,
    this.density = shadcn.ButtonDensity.icon,
    this.icon = const AppIcon(AppIcons.ellipsis, size: 16),
    super.key,
  });
  final List<(T, String)> items;
  final List<(T, String)> actions;
  final String? emptyLabel;
  final ValueChanged<T> onSelected;
  final T? selectedValue;
  final Set<T> disabledValues;
  final Set<T> destructiveValues;
  final Map<T, AppIcons> icons;
  final bool enabled;
  final ValueChanged<bool>? onMenuVisibilityChanged;
  final String? tooltip;
  final shadcn.ButtonDensity density;
  final String semanticLabel;
  final Widget icon;

  @override
  Widget build(BuildContext context) => Builder(
    builder: (anchorContext) => AppIconButton(
      icon: icon,
      semanticLabel: semanticLabel,
      tooltip: tooltip,
      density: density,
      onPressed: !enabled
          ? null
          : () {
              onMenuVisibilityChanged?.call(true);
              final overlay = shadcn.showDropdown<void>(
                context: anchorContext,
                builder: (context) => shadcn.DropdownMenu(
                  theme: shadcn.DropdownMenuTheme(
                    surfaceOpacity: AppTheme.overlayOpacity(context),
                  ),
                  children: [
                    if (items.isEmpty && emptyLabel != null)
                      shadcn.MenuLabel(child: Text(emptyLabel!)),
                    ...appMenuItems(
                      items,
                      onSelected,
                      selectedValue: selectedValue,
                      disabledValues: disabledValues,
                      destructiveValues: destructiveValues,
                      icons: icons,
                    ),
                    if (actions.isNotEmpty) ...[
                      const shadcn.MenuDivider(),
                      ...appMenuItems(
                        actions,
                        onSelected,
                        disabledValues: disabledValues,
                        destructiveValues: destructiveValues,
                        icons: icons,
                      ),
                    ],
                  ],
                ),
              );
              if (onMenuVisibilityChanged != null) {
                unawaited(
                  overlay.future.whenComplete(
                    () => onMenuVisibilityChanged!(false),
                  ),
                );
              }
            },
    ),
  );
}
