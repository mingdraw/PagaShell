import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:pagashell/terminal/paga_terminal.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../theme/app_theme.dart';

/// 侧栏和底栏共用的拖拽布局。展开策略和详情停靠仍由各面板决定。
class TerminalPanelLayout {
  TerminalPanelLayout(this._axis, TickerProvider vsync, this.preferred)
    : expansion = AnimationController(
        vsync: vsync,
        duration: AppTheme.sidebarTransitionDuration,
      ) {
    expansion.addListener(_animate);
  }

  final Axis _axis;
  final AnimationController expansion;
  final _terminal = shadcn.FlexibleResizablePaneController(1);
  final _panel = shadcn.AbsoluteResizablePaneController(0);
  double? preferred;
  late double _size;
  late double _max;

  bool get _side => _axis == Axis.horizontal;
  double get _min => _side
      ? AppTheme.serverStatusMinWidth
      : AppTheme.terminalQuickCommandsMinHeight;
  double get _terminalMin =>
      _side ? AppTheme.terminalPaneMinWidth : AppTheme.terminalPaneMinHeight;
  double get _fraction => Curves.easeInOutCubic.transform(expansion.value);

  void syncSize(double available) {
    _max = math.min(
      _side
          ? AppTheme.serverStatusMaxWidth
          : AppTheme.terminalQuickCommandsMaxHeight,
      math.max(0, available - _terminalMin - 1),
    );
    final fallback = _side
        ? AppTheme.serverStatusDefaultWidth
        : AppTheme.terminalQuickCommandsDefaultHeight;
    _size = (preferred ?? fallback).clamp(math.min(_min, _max), _max);
    _animate();
  }

  void _animate() => _panel.size = _size * _fraction;

  void dispose() {
    expansion.dispose();
    _terminal.dispose();
    _panel.dispose();
  }

  Widget build({
    required Widget terminal,
    required Widget Function() panel,
    required bool visible,
    required double available,
    required ValueChanged<double>? onResizeEnd,
    bool detailsAnimating = false,
  }) {
    final prefix = _side ? 'terminal-side-panel' : 'terminal-bottom-panel';
    final canDrag = visible && expansion.isCompleted && !detailsAnimating;
    const theme = shadcn.ResizableDraggerTheme(
      color: AppTheme.terminalSelectedBorder,
      iconColor: AppTheme.terminalForeground,
    );
    return shadcn.ResizablePanel(
      direction: _axis,
      key: ValueKey('$prefix-resizable'),
      dividerBuilder: (_) => SizedBox(
        width: _side ? _fraction : null,
        height: _side ? null : _fraction,
        child: const ColoredBox(color: AppTheme.terminalBorder),
      ),
      draggerThickness: canDrag ? 8 : 0,
      draggerBuilder: (_) {
        if (!canDrag) return const SizedBox.shrink();
        final key = ValueKey('$prefix-dragger');
        return _side
            ? shadcn.HorizontalResizableDragger(key: key, theme: theme)
            : shadcn.VerticalResizableDragger(key: key, theme: theme);
      },
      children: [
        shadcn.ResizablePane.controlled(
          controller: _terminal,
          minSize: math.min(_terminalMin, available),
          child: TerminalResizeSuspension(
            suspended: expansion.isAnimating || detailsAnimating,
            child: terminal,
          ),
        ),
        shadcn.ResizablePane.controlled(
          controller: _panel,
          minSize: !expansion.isCompleted
              ? 0
              : _side
              ? _min
              : math.min(_min, _max),
          maxSize: _max,
          onSizeChangeEnd: (size) {
            preferred = _size = size;
            onResizeEnd?.call(size);
          },
          child: Offstage(
            offstage: expansion.value == 0,
            child: TickerMode(
              enabled: expansion.value > 0,
              child: IgnorePointer(
                key: ValueKey('$prefix-viewport'),
                ignoring: !visible || expansion.isAnimating,
                child: ExcludeFocus(
                  excluding: !visible,
                  child: ExcludeSemantics(
                    excluding: !visible,
                    child: ClipRect(
                      child: LayoutBuilder(
                        builder: (_, bounds) {
                          // 过渡时裁剪固定尺寸的内容，避免将列表压缩至零。
                          final extent = expansion.isAnimating || !visible
                              ? math.max(_min, _size)
                              : _side
                              ? bounds.maxWidth
                              : bounds.maxHeight;
                          return OverflowBox(
                            alignment: _side
                                ? Alignment.centerLeft
                                : Alignment.topCenter,
                            minWidth: _side ? extent : null,
                            maxWidth: _side ? extent : null,
                            minHeight: _side ? null : extent,
                            maxHeight: _side ? null : extent,
                            child: panel(),
                          );
                        },
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
