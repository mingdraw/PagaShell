import 'package:flutter/widgets.dart';

import '../theme/app_theme.dart';
import 'terminal_panel_layout.dart';

/// 终端底部可调高的抽屉容器；收起与调整高度时保留上方终端状态与滚动位置。
class const TerminalBottomPanel({
  required final double availableHeight,
  required final bool expanded,
  required final Widget terminal,
  required final Widget Function(BuildContext context, bool visible)
  panelBuilder,
  final double? preferredHeight,
  final ValueChanged<double>? onResizeEnd,
  super.key,
}) extends StatefulWidget {
  static bool canExpandForHeight(double availableHeight) =>
      availableHeight >= AppTheme.terminalQuickCommandsExpandMinHeight;

  @override
  State<TerminalBottomPanel> createState() => _TerminalBottomPanelState();
}

class _TerminalBottomPanelState extends State<TerminalBottomPanel>
    with SingleTickerProviderStateMixin {
  late final TerminalPanelLayout _layout;
  AnimationController get _expansion => _layout.expansion;
  bool _panelMounted = false;
  double _target = 0;

  bool get _canExpand =>
      TerminalBottomPanel.canExpandForHeight(widget.availableHeight);
  bool get _visible => widget.expanded && _canExpand;

  void _syncAnimation() {
    if (_visible) _panelMounted = true;
    final target = _visible ? 1.0 : 0.0;
    if (!_canExpand || MediaQuery.disableAnimationsOf(context)) {
      _target = target;
      _expansion.value = target;
    } else if (_target != target) {
      _target = target;
      _expansion.animateTo(target);
    }
  }

  @override
  void initState() {
    super.initState();
    _layout = TerminalPanelLayout(Axis.vertical, this, widget.preferredHeight)
      ..syncSize(widget.availableHeight);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncAnimation();
  }

  @override
  void didUpdateWidget(TerminalBottomPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.preferredHeight != widget.preferredHeight) {
      _layout.preferred = widget.preferredHeight;
    }
    if (oldWidget.availableHeight != widget.availableHeight ||
        oldWidget.preferredHeight != widget.preferredHeight) {
      _layout.syncSize(widget.availableHeight);
    }
    _syncAnimation();
  }

  @override
  void dispose() {
    _layout.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _expansion,
    child: _panelMounted
        ? widget.panelBuilder(context, _visible)
        : const SizedBox.shrink(),
    builder: (_, panel) => _layout.build(
      terminal: widget.terminal,
      panel: () => panel!,
      visible: _visible,
      available: widget.availableHeight,
      onResizeEnd: widget.onResizeEnd,
    ),
  );
}
