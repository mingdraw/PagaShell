import 'package:flutter/rendering.dart' show SelectedContent;
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

/// Shared text selection for a sequence of separately rendered blocks.
class AppSelectableRegion extends StatelessWidget {
  const AppSelectableRegion({
    required this.child,
    this.preserveSelectionOnUpdate = false,
    super.key,
  });

  final Widget child;
  final bool preserveSelectionOnUpdate;

  @override
  Widget build(BuildContext context) => SelectableRegion(
    selectionControls: shadcn.shadcnTextSelectionHandleControls,
    contextMenuBuilder: (context, state) => shadcn.ContextMenuPopup(
      anchorContext: state.context,
      position: state.contextMenuAnchors.primaryAnchor + const Offset(8, -8),
      children: [
        for (final item in state.contextMenuButtonItems)
          if (item.type == ContextMenuButtonType.copy ||
              item.type == ContextMenuButtonType.selectAll)
            shadcn.MenuButton(
              onPressed: (_) => item.onPressed?.call(),
              child: Text(
                (item.type == ContextMenuButtonType.copy ? '复制' : '全选').tr,
              ),
            ),
      ],
    ),
    child: AppBlockSelection(
      preserveSelectionOnUpdate: preserveSelectionOnUpdate,
      child: child,
    ),
  );
}

/// Use inside a scrollable's selection handler to preserve block boundaries.
class AppBlockSelection extends StatefulWidget {
  const AppBlockSelection({
    required this.child,
    this.preserveSelectionOnUpdate = false,
    super.key,
  });

  final Widget child;
  final bool preserveSelectionOnUpdate;

  @override
  State<AppBlockSelection> createState() => _AppBlockSelectionState();
}

class _AppBlockSelectionState extends State<AppBlockSelection> {
  final _selection = _BlockSelectionDelegate();

  @override
  void didUpdateWidget(covariant AppBlockSelection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.preserveSelectionOnUpdate) _selection.anchorToText();
  }

  @override
  Widget build(BuildContext context) =>
      SelectionContainer(delegate: _selection, child: widget.child);

  @override
  void dispose() {
    _selection.dispose();
    super.dispose();
  }
}

class _BlockSelectionDelegate extends StaticSelectionContainerDelegate {
  void anchorToText() {
    // 流式追加前按实际选中文字校准端点。鼠标拖到行尾空白处时，
    // 直接重放原始鼠标坐标会把后到的同一行文字也选中。
    if (value.hasSelection) didReceiveSelectionBoundaryEvents();
  }

  @override
  SelectedContent? getSelectedContent() {
    // Flutter's default joins separate text widgets with no separator.
    final blocks = [
      for (final selectable in selectables)
        if (selectable.getSelectedContent() case final content?
            when content.plainText.isNotEmpty)
          content.plainText,
    ];
    return blocks.isEmpty
        ? null
        : SelectedContent(plainText: blocks.join('\n'));
  }
}
