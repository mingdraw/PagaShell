import 'dart:math' as math;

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
    this.animate = true,
    this.slide = false,
    this.oppositeVisible = false,
    this.overlay = false,
    super.key,
  });

  final bool leading;
  final ValueListenable<bool> overHeader;
  final bool visible;
  final bool fullscreen;
  final bool animate;

  /// 内容跟随分隔线从窗口边缘滑入，默认固定在原位、只收放可见范围。
  final bool slide;

  /// 两侧宽度互相约束时，另一栏的开关也可能改变当前栏的目标宽度。
  final bool oppositeVisible;
  final bool overlay;
  final double width;
  final double minWidth;
  final double maxWidth;
  final ValueChanged<double>? onResize;
  final ValueChanged<double> onResizeEnd;
  final Widget side;
  final Widget child;

  /// 收起过程中继续绘制原内容，焦点、交互和采样则按开关状态立即停止。
  static bool isClosing(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_SideClosing>()?.closing ??
      false;

  @override
  State<WorkspaceSideSplit> createState() => _WorkspaceSideSplitState();
}

class _WorkspaceSideSplitState extends State<WorkspaceSideSplit>
    with SingleTickerProviderStateMixin {
  late final shadcn.AbsoluteResizablePaneController _pane;
  late final AnimationController _expansion;
  late Tween<double> _extent;
  double? _resizeStart;

  @override
  void initState() {
    super.initState();
    _pane = shadcn.AbsoluteResizablePaneController(
      widget.visible ? widget.width : 0,
    );
    _extent = Tween(begin: 0.0, end: widget.width);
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
    final target = widget.visible ? widget.width : 0.0;
    final toggled = widget.visible != oldWidget.visible;
    final adjusted = widget.visible && widget.width != oldWidget.width;
    if (!widget.animate ||
        !oldWidget.animate ||
        widget.overlay != oldWidget.overlay ||
        widget.fullscreen ||
        oldWidget.fullscreen ||
        (toggled && target == _pane.value) ||
        MediaQuery.disableAnimationsOf(context) ||
        (!toggled &&
            adjusted &&
            widget.oppositeVisible == oldWidget.oppositeVisible)) {
      // 拖动分隔线和调整窗口尺寸时直接跟随鼠标。
      _extent = Tween(begin: 0.0, end: widget.width);
      _expansion.value = widget.visible ? 1 : 0;
    } else if (toggled || adjusted) {
      if (target == _extent.end) {
        _expansion.forward();
      } else if (target == _extent.begin) {
        _expansion.reverse();
      } else {
        // 另一栏收放时，沿用本帧宽度，避免两栏同时跳到新的宽度上限。
        _extent = Tween(begin: _pane.value, end: target);
        _expansion.forward(from: 0);
      }
    }
    if (_resizeStart == null || widget.width != oldWidget.width) _syncWidth();
  }

  void _syncWidth() {
    final size = _extent.transform(
      Curves.easeInOutCubic.transform(_expansion.value),
    );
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
    final moving = _expansion.isAnimating;
    final expanded = widget.visible && !moving;
    final dismissed = !widget.visible && !moving;
    final canDrag = expanded && widget.minWidth < widget.maxWidth;
    // 收放时只裁剪可见区域，保持侧栏内容和输入框的布局宽度。
    final widest = math.max(_extent.begin!, _extent.end!);
    final resizing =
        moving && math.min(_extent.begin!, _extent.end!) >= widget.minWidth;
    final fixedWidth = moving
        ? math.max(widest, widget.minWidth)
        : widget.width;
    final contentWidth = expanded || resizing ? null : fixedWidth;
    final alignLeft = widget.slide && !widget.overlay ? !leading : leading;
    final viewport = IgnorePointer(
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
                widget.fullscreen || ((!leading || widget.slide) && dismissed),
            child: TickerMode(
              enabled: !dismissed,
              child: OverflowBox(
                alignment: alignLeft
                    ? Alignment.centerLeft
                    : Alignment.centerRight,
                minWidth: contentWidth,
                maxWidth: contentWidth,
                child: _SideClosing(
                  closing: !widget.visible && moving,
                  child: widget.side,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    // 窄窗口下工作区覆盖对话。保持两页原宽，避免把输入框压到零宽。
    if (widget.overlay) {
      return Stack(
        fit: StackFit.expand,
        children: [
          ExcludeFocus(
            excluding: widget.visible,
            child: Offstage(
              offstage: expanded,
              child: TickerMode(enabled: !expanded, child: widget.child),
            ),
          ),
          AnimatedBuilder(
            animation: _expansion,
            child: viewport,
            builder: (context, child) => Transform.translate(
              offset: Offset(widget.width - _pane.value, 0),
              child: child,
            ),
          ),
        ],
      );
    }
    final side = shadcn.ResizablePane.controlled(
      controller: _pane,
      minSize: expanded ? widget.minWidth : 0,
      maxSize: moving ? math.max(widget.maxWidth, widest) : widget.maxWidth,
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
      child: viewport,
    );
    final remaining = shadcn.ResizablePane.flex(
      child: TerminalResizeSuspension(suspended: moving, child: widget.child),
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

class _SideClosing extends InheritedWidget {
  const _SideClosing({required this.closing, required super.child});
  final bool closing;

  @override
  bool updateShouldNotify(_SideClosing oldWidget) =>
      closing != oldWidget.closing;
}
