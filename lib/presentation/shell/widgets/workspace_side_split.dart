import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:pagashell/terminal/paga_terminal.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../theme/app_theme.dart';

/// 每条分隔线只调整一侧的绝对宽度，其余空间交给工作区。
/// 两侧独立收放，避免拖到边界时 Resizable 继续挤压另一侧。
class WorkspaceSideSplit extends StatefulWidget {
  const WorkspaceSideSplit({
    required this.leading,
    required this.overHeader,
    required this.visible,
    required this.fullscreen,
    required this.width,
    required this.minWidth,
    required this.maxWidth,
    required this.onResizeEnd,
    required this.side,
    required this.child,
    this.onResize,
    super.key,
  });

  final bool leading;
  final ValueListenable<bool> overHeader;
  final bool visible;
  final bool fullscreen;
  final double width;
  final double minWidth;
  final double maxWidth;
  final ValueChanged<double>? onResize;
  final ValueChanged<double> onResizeEnd;
  final Widget side;
  final Widget child;

  @override
  State<WorkspaceSideSplit> createState() => _WorkspaceSideSplitState();
}

class _WorkspaceSideSplitState extends State<WorkspaceSideSplit>
    with SingleTickerProviderStateMixin {
  late final shadcn.AbsoluteResizablePaneController _pane;
  late final AnimationController _expansion;
  double? _resizeStart;

  @override
  void initState() {
    super.initState();
    _pane = shadcn.AbsoluteResizablePaneController(
      widget.visible ? widget.width : 0,
    );
    _expansion =
        AnimationController(
            vsync: this,
            value: widget.visible ? 1 : 0,
            duration: AppTheme.sidebarTransitionDuration,
          )
          ..addListener(_syncWidth)
          ..addStatusListener((status) {
            if (!status.isAnimating) setState(() {});
          });
  }

  @override
  void didUpdateWidget(WorkspaceSideSplit oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.fullscreen ||
        oldWidget.fullscreen ||
        MediaQuery.disableAnimationsOf(context)) {
      _expansion.value = widget.visible ? 1 : 0;
    } else if (widget.visible != oldWidget.visible) {
      if (widget.visible) {
        _expansion.forward();
      } else {
        _expansion.reverse();
      }
    }
    if (_resizeStart == null || widget.width != oldWidget.width) _syncWidth();
  }

  void _syncWidth() {
    final size =
        Curves.easeInOutCubic.transform(_expansion.value) * widget.width;
    if (_pane.value != size) _pane.size = size;
  }

  @override
  void dispose() {
    _expansion.dispose();
    _pane.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final leading = widget.leading;
    final expanded = widget.visible && _expansion.isCompleted;
    final canDrag = expanded && widget.minWidth < widget.maxWidth;
    // 收放时只裁剪可见区域，保持侧栏内容和输入框的布局宽度。
    final contentWidth = expanded ? null : widget.width;
    final side = shadcn.ResizablePane.controlled(
      controller: _pane,
      minSize: expanded ? widget.minWidth : 0,
      maxSize: widget.maxWidth,
      onSizeChangeStart: (width) => _resizeStart = width,
      onSizeChange: widget.onResize,
      onSizeChangeCancel: (width) {
        _resizeStart = null;
        widget.onResize?.call(width);
      },
      onSizeChangeEnd: (width) {
        final start = _resizeStart;
        _resizeStart = null;
        if (width != start) widget.onResizeEnd(width);
      },
      child: IgnorePointer(
        ignoring: !widget.visible,
        child: ExcludeFocus(
          excluding: !widget.visible,
          child: ExcludeSemantics(
            excluding: !widget.visible,
            child: Offstage(
              key: ValueKey(
                leading ? 'sidebar-viewport' : 'agent-sidebar-viewport',
              ),
              offstage:
                  widget.fullscreen || (!leading && _expansion.isDismissed),
              child: TickerMode(
                enabled: !_expansion.isDismissed,
                child: OverflowBox(
                  alignment: leading
                      ? Alignment.centerLeft
                      : Alignment.centerRight,
                  minWidth: contentWidth,
                  maxWidth: contentWidth,
                  child: widget.side,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    final remaining = shadcn.ResizablePane.flex(
      child: TerminalResizeSuspension(
        suspended: _expansion.isAnimating,
        child: widget.child,
      ),
    );
    return ValueListenableBuilder<bool>(
      valueListenable: widget.overHeader,
      builder: (_, overHeader, _) => shadcn.ResizablePanel.horizontal(
        key: ValueKey(leading ? 'sidebar-resizable' : 'agent-resizable'),
        // 沿用工作区自身的边框，只保留可拖动的命中区域。
        dividerBuilder: null,
        draggerThickness: canDrag && !overHeader
            ? AppTheme.sidebarResizeWidth
            : 0,
        children: leading ? [side, remaining] : [remaining, side],
      ),
    );
  }
}
