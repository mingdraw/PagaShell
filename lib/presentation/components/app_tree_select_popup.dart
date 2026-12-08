import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../theme/app_theme.dart';
import 'app_icon.dart';

class AppTreeSelectNode {
  const AppTreeSelectNode({required this.id, required this.child})
    : children = null;

  const AppTreeSelectNode.folder({
    required this.id,
    required this.child,
    required List<AppTreeSelectNode> this.children,
  });

  final String id;
  final Widget child;
  final List<AppTreeSelectNode>? children;
}

/// 树弹层统一处理递归、展开和键盘操作；业务侧保留筛选与校验。
class AppTreeSelectPopup extends StatelessWidget {
  const AppTreeSelectPopup({
    required this.keyPrefix,
    required this.rootsBuilder,
    this.initialExpanded = const [],
    this.selectedId,
    this.leadingBuilder,
    this.optionKeyPrefix,
    super.key,
  });

  final String keyPrefix;
  final Iterable<String> initialExpanded;
  final String? selectedId;
  final List<AppTreeSelectNode> Function() rootsBuilder;
  final List<Widget> Function()? leadingBuilder;
  final String? optionKeyPrefix;

  @override
  Widget build(BuildContext context) =>
      shadcn.SelectPopup<String>.noVirtualization(
        items: shadcn.SelectItemList(children: [_TreeRows(popup: this)]),
      );

  /// Shares the tree rows with button menus that return an ID through their overlay.
  Widget buildMenu(BuildContext context, {required Key key}) =>
      shadcn.SurfaceCard(
        key: key,
        padding: const EdgeInsets.all(6),
        child: SizedBox(
          width: 240,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 260),
            child: CallbackShortcuts(
              bindings: {
                const SingleActivator(LogicalKeyboardKey.escape): () =>
                    unawaited(shadcn.closeOverlay<String>(context)),
              },
              child: Focus(
                autofocus: true,
                child: SingleChildScrollView(
                  child: _TreeRows(
                    popup: this,
                    onSelected: (id) =>
                        unawaited(shadcn.closeOverlay<String>(context, id)),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
}

/// 状态在选项 delegate 内部，避免 SelectPopup 的缓存影响展开更新。
class _TreeRows extends StatefulWidget {
  const _TreeRows({required this.popup, this.onSelected});
  final AppTreeSelectPopup popup;
  final ValueChanged<String>? onSelected;

  @override
  State<_TreeRows> createState() => _TreeRowsState();
}

class _TreeRowsState extends State<_TreeRows> {
  late final Set<String> _expanded;
  bool _initialSelectionRevealed = false;

  @override
  void initState() {
    super.initState();
    _expanded = widget.popup.initialExpanded.toSet();
  }

  bool _revealSelection(List<AppTreeSelectNode> nodes, String selectedId) {
    for (final node in nodes) {
      final children = node.children;
      if (children == null) {
        if (node.id == selectedId) return true;
      } else if (_revealSelection(children, selectedId)) {
        _expanded.add(node.id);
        return true;
      }
    }
    return false;
  }

  void _toggle(String id) => setState(() {
    if (!_expanded.remove(id)) _expanded.add(id);
  });

  List<Widget> _rows(List<AppTreeSelectNode> nodes, int depth) {
    final popup = widget.popup;
    final onSelected = widget.onSelected;
    final rows = <Widget>[];
    final indent = depth.clamp(0, 5) * 14.0;
    for (final node in nodes) {
      if (node.children case final children?) {
        final expanded = _expanded.contains(node.id);
        rows.add(
          _FolderOption(
            key: ValueKey('${popup.keyPrefix}-folder-${node.id}'),
            indent: indent,
            expanded: expanded,
            onToggle: () => _toggle(node.id),
            child: node.child,
          ),
        );
        if (expanded) rows.addAll(_rows(children, depth + 1));
      } else {
        final key = ValueKey(
          '${popup.optionKeyPrefix ?? '${popup.keyPrefix}-option'}-${node.id}',
        );
        final child = Padding(
          padding: EdgeInsetsDirectional.only(start: 18 + indent),
          child: node.child,
        );
        rows.add(
          onSelected == null
              ? shadcn.SelectItemButton<String>(
                  key: key,
                  value: node.id,
                  child: child,
                )
              : shadcn.GhostButton(
                  key: key,
                  size: shadcn.ButtonSize.small,
                  alignment: AlignmentDirectional.centerStart,
                  onPressed: () => onSelected(node.id),
                  child: child,
                ),
        );
      }
    }
    return rows;
  }

  @override
  Widget build(BuildContext context) => Obx(() {
    final popup = widget.popup;
    final roots = popup.rootsBuilder();
    final selectedId = popup.selectedId;
    if (!_initialSelectionRevealed && selectedId != null) {
      _initialSelectionRevealed = _revealSelection(roots, selectedId);
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [...?popup.leadingBuilder?.call(), ..._rows(roots, 0)],
    );
  });
}

/// 文件夹只展开，不进入 Select 的值选择路径；Enter 与鼠标使用同一操作。
class _FolderOption extends StatelessWidget {
  const _FolderOption({
    required this.child,
    required this.indent,
    required this.expanded,
    required this.onToggle,
    super.key,
  });

  final Widget child;
  final double indent;
  final bool expanded;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) => Actions(
    actions: {
      ActivateIntent: CallbackAction<ActivateIntent>(
        onInvoke: (_) {
          onToggle();
          return null;
        },
      ),
    },
    child: shadcn.SubFocus(
      builder: (context, focus) => shadcn.WidgetStatesProvider(
        states: {if (focus.isFocused) WidgetState.hovered},
        child: Semantics(
          button: true,
          expanded: expanded,
          child: shadcn.Button(
            style: const shadcn.ButtonStyle.ghost().copyWith(
              padding: (_, _, _) =>
                  EdgeInsets.all(8 * shadcn.Theme.of(context).scaling),
            ),
            disableTransition: true,
            alignment: AlignmentDirectional.centerStart,
            onPressed: onToggle,
            child: Padding(
              padding: EdgeInsetsDirectional.only(start: indent),
              child: Row(
                children: [
                  AppIcon(
                    expanded ? AppIcons.chevronDown : AppIcons.chevronRight,
                    size: 16,
                  ),
                  const SizedBox(width: 2),
                  AppIcon(
                    expanded ? AppIcons.folderOpen : AppIcons.folder,
                    size: AppTheme.sidebarIconSize,
                  ),
                  const SizedBox(width: 6),
                  Expanded(child: child),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
}
