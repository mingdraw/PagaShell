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
        surfaceOpacity: AppTheme.overlayOpacity(context),
        items: shadcn.SelectItemList(children: [_TreeRows(popup: this)]),
      );

  /// Shares the tree rows with button menus that return an ID through their overlay.
  Widget buildMenu(BuildContext context, {required Key key, Widget? header}) =>
      shadcn.SurfaceCard(
        key: key,
        surfaceOpacity: AppTheme.overlayOpacity(context),
        padding: const EdgeInsets.all(6),
        child: SizedBox(
          width: 240,
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              maxHeight: AppTheme.treeMenuMaxHeight,
            ),
            child: CallbackShortcuts(
              bindings: {
                const SingleActivator(LogicalKeyboardKey.escape): () =>
                    unawaited(shadcn.closeOverlay<String>(context)),
              },
              child: Focus(
                autofocus: header == null,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    ?header,
                    Flexible(
                      child: SingleChildScrollView(
                        child: _TreeRows(
                          popup: this,
                          onSelected: (id) => unawaited(
                            shadcn.closeOverlay<String>(context, id),
                          ),
                        ),
                      ),
                    ),
                  ],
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

  Widget _row(AppTreeSelectNode node, double indent) {
    final popup = widget.popup;
    final onSelected = widget.onSelected;
    if (node.children != null) {
      return _FolderOption(
        key: ValueKey('${popup.keyPrefix}-folder-${node.id}'),
        indent: indent,
        expanded: _expanded.contains(node.id),
        onToggle: () => _toggle(node.id),
        child: node.child,
      );
    }
    final key = ValueKey(
      '${popup.optionKeyPrefix ?? '${popup.keyPrefix}-option'}-${node.id}',
    );
    final child = Padding(
      padding: EdgeInsetsDirectional.only(start: 18 + indent),
      child: node.child,
    );
    return onSelected == null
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
          );
  }

  @override
  Widget build(BuildContext context) => Obx(() {
    final popup = widget.popup;
    final roots = popup.rootsBuilder();
    final selectedId = popup.selectedId;
    if (!_initialSelectionRevealed && selectedId != null) {
      _initialSelectionRevealed = _revealSelection(roots, selectedId);
    }
    final rows = <Widget Function()>[
      for (final item in popup.leadingBuilder?.call() ?? const <Widget>[])
        () => item,
    ];
    void visit(List<AppTreeSelectNode> nodes, int depth) {
      final indent = depth.clamp(0, 5) * 14.0;
      for (final node in nodes) {
        // 进入可见范围时才创建按钮，滚动一行时复用其余按钮。
        late final row = _row(node, indent);
        rows.add(() => row);
        if (node.children case final children?
            when _expanded.contains(node.id)) {
          visit(children, depth + 1);
        }
      }
    }

    visit(roots, 0);
    return _visibleRows(context, rows);
  });

  Widget _visibleRows(BuildContext context, List<Widget Function()> rows) {
    final position = Scrollable.of(context).position;
    final scale = shadcn.Theme.of(context).scaling;
    final extent = AppTheme.treeOptionHeight(context);
    final height = widget.onSelected == null
        ? shadcn.Select.kDefaultSelectMaxHeight * scale
        : AppTheme.treeMenuMaxHeight;
    // 保留弹层的滚动和焦点作用域。长列表上下各留一行供方向键聚焦，
    // 再留一行容纳不完整的首行。短列表保留自然高度，避免滚动时重建。
    final capacity = (height / extent).ceil() + 3;
    final windowed = rows.length > 2 * capacity;
    final count = windowed ? capacity : rows.length;
    final lastStart = rows.length - count;
    Widget frame(Widget row) => SizedBox(
      key: row.key == null ? null : ValueKey(row.key),
      height: windowed ? extent : null,
      child: row,
    );
    var start = -1;
    late Widget window;
    return ListenableBuilder(
      listenable: position,
      builder: (_, _) {
        final first = ((position.pixels / extent).floor() - 1).clamp(
          0,
          lastStart,
        );
        if (first == start) return window;
        start = first;
        return window = Padding(
          padding: EdgeInsets.only(
            top: first * extent,
            bottom: (lastStart - first) * extent,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (var i = first; i < first + count; i++) frame(rows[i]()),
            ],
          ),
        );
      },
    );
  }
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
