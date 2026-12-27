import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../theme/app_theme.dart';
import 'terminal_panel_layout.dart';

enum TerminalSidePanelKind {
  status,
  processes,
  docker,
  networkPorts,
  firewall,
  crontab,
  history,
}

/// 终端共用一个可调宽的侧面板；收起和切换内容时保留子组件状态。
class const TerminalSidePanel({
  required final double availableWidth,
  required final double availableHeight,
  required final Widget terminal,
  required final Widget Function(
    BuildContext context,
    TerminalSidePanelKind? visible,
    bool canExpand,
    ValueChanged<TerminalSidePanelKind> toggle,
  )
  toolbarBuilder,
  required final Widget Function(
    BuildContext context,
    TerminalSidePanelKind selected,
    bool visible,
  )
  panelBuilder,
  final Widget? details,
  final VoidCallback? onPanelChanged,
  final double? preferredWidth,
  final ValueChanged<double>? onResizeEnd,
  super.key,
}) extends StatefulWidget {
  @override
  State<TerminalSidePanel> createState() => TerminalSidePanelState();
}

class TerminalSidePanelState extends State<TerminalSidePanel>
    with TickerProviderStateMixin {
  late final TerminalPanelLayout _layout;
  AnimationController get _expansion => _layout.expansion;
  final _detailsKey = GlobalKey();
  late final AnimationController _detailsExpansion;
  late final _transitions = Listenable.merge([_expansion, _detailsExpansion]);
  TerminalSidePanelKind _selected = TerminalSidePanelKind.status;
  bool _expanded = false;
  bool _panelMounted = false;
  Widget? _retainedDetails;

  bool get canExpand =>
      widget.availableWidth >= 520 && widget.availableHeight >= 160;
  bool get _visible => _expanded && canExpand;
  TerminalSidePanelKind? get visiblePanel => _visible ? _selected : null;

  bool toggle(TerminalSidePanelKind kind) {
    if (!canExpand) return false;
    _toggle(kind);
    return _visible && _selected == kind;
  }

  double get _detailsRoom =>
      widget.availableWidth -
      AppTheme.terminalPaneMinWidth -
      AppTheme.serverStatusMinWidth -
      2;
  bool get _docked => _detailsRoom >= AppTheme.terminalInspectorMinWidth;
  double get _dockedWidth =>
      math.min(AppTheme.terminalInspectorWidth, _detailsRoom);
  bool get _overlaysList =>
      widget.availableHeight < AppTheme.terminalInspectorStackMinHeight;
  double get _detailsHeight =>
      _overlaysList ? widget.availableHeight : widget.availableHeight * .55;
  double get _detailsFraction =>
      Curves.easeInOutCubic.transform(_detailsExpansion.value);
  double get _reservedWidth => _docked ? _dockedWidth * _detailsFraction : 0;
  void _syncWidth() => _layout.syncSize(widget.availableWidth - _reservedWidth);

  void _animateDetails() {
    if (widget.details == null && _detailsExpansion.value == 0) {
      _retainedDetails = null;
    }
    if (_docked) _syncWidth();
  }

  void _syncAnimations() {
    if (_visible) _panelMounted = true;
    if (widget.details case final details?) _retainedDetails = details;
    final animate = canExpand && !MediaQuery.disableAnimationsOf(context);
    void sync(AnimationController controller, bool visible) {
      if (!animate) {
        final target = visible ? 1.0 : 0.0;
        if (controller.value != target || controller.isAnimating) {
          controller.value = target;
        }
      } else if (controller.isForwardOrCompleted != visible) {
        if (visible) {
          controller.forward();
        } else {
          controller.reverse();
        }
      }
    }

    sync(_expansion, _visible);
    sync(_detailsExpansion, _visible && widget.details != null);
    if (widget.details == null && _detailsExpansion.value == 0) {
      _retainedDetails = null;
    }
  }

  void _toggle(TerminalSidePanelKind kind) {
    final changed = _selected != kind;
    setState(() {
      _expanded = changed || !_expanded;
      _selected = kind;
    });
    if (changed) widget.onPanelChanged?.call();
    _syncAnimations();
  }

  @override
  void initState() {
    super.initState();
    _layout = TerminalPanelLayout(Axis.horizontal, this, widget.preferredWidth);
    _detailsExpansion = AnimationController(
      vsync: this,
      duration: AppTheme.sidebarTransitionDuration,
    )..addListener(_animateDetails);
    _syncWidth();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncAnimations();
  }

  @override
  void didUpdateWidget(TerminalSidePanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.preferredWidth != widget.preferredWidth) {
      _layout.preferred = widget.preferredWidth;
    }
    if (oldWidget.availableWidth != widget.availableWidth ||
        oldWidget.availableHeight != widget.availableHeight ||
        oldWidget.preferredWidth != widget.preferredWidth) {
      _syncWidth();
    }
    _syncAnimations();
  }

  @override
  void dispose() {
    _detailsExpansion.dispose();
    _layout.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(
    children: [
      widget.toolbarBuilder(
        context,
        _visible ? _selected : null,
        canExpand,
        _toggle,
      ),
      Expanded(
        // 动画只改变容器尺寸，工具栏和已挂载的列表不必逐帧重建。
        child: AnimatedBuilder(
          animation: _transitions,
          child: _panelMounted
              ? widget.panelBuilder(context, _selected, _visible)
              : const SizedBox.shrink(),
          builder: (_, panel) => Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: _layout.build(
                  terminal: widget.terminal,
                  panel: () => _panelContents(panel!),
                  visible: _visible,
                  available: widget.availableWidth,
                  onResizeEnd: widget.onResizeEnd,
                  detailsAnimating: _docked && _detailsExpansion.isAnimating,
                ),
              ),
              if (_docked && _retainedDetails != null)
                SizedBox(width: _reservedWidth, child: _detailsViewport()),
            ],
          ),
        ),
      ),
    ],
  );

  Widget _detailsViewport() {
    final docked = _docked;
    final interactive =
        _visible && widget.details != null && _detailsExpansion.isCompleted;
    return Offstage(
      offstage: _detailsFraction == 0,
      child: IgnorePointer(
        ignoring: !interactive,
        child: ExcludeFocus(
          excluding: !interactive,
          child: ExcludeSemantics(
            excluding: !interactive,
            child: ClipRect(
              key: const ValueKey('terminal-operations-inspector'),
              // Keep the detail layout at its full size while revealing it.
              child: OverflowBox(
                alignment: docked ? Alignment.centerLeft : Alignment.topCenter,
                minWidth: docked ? _dockedWidth : null,
                maxWidth: docked ? _dockedWidth : null,
                minHeight: docked ? null : _detailsHeight,
                maxHeight: docked ? null : _detailsHeight,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: AppTheme.terminalBackground,
                    border: docked
                        ? const Border(
                            left: BorderSide(color: AppTheme.terminalBorder),
                          )
                        : const Border(
                            top: BorderSide(color: AppTheme.terminalBorder),
                          ),
                  ),
                  child: Padding(
                    padding: docked
                        ? const EdgeInsets.only(left: 1)
                        : const EdgeInsets.only(top: 1),
                    child: TickerMode(
                      enabled: _detailsFraction > 0,
                      child: KeyedSubtree(
                        key: _detailsKey,
                        child: _retainedDetails!,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _panelContents(Widget panel) {
    final stacked = !_docked && _retainedDetails != null;
    final height = stacked ? _detailsHeight * _detailsFraction : 0.0;
    return Stack(
      fit: StackFit.expand,
      children: [
        Positioned.fill(bottom: _overlaysList ? 0 : height, child: panel),
        if (stacked)
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            height: height,
            child: _detailsViewport(),
          ),
      ],
    );
  }
}
