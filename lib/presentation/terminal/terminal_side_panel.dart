import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:pagashell/terminal/paga_terminal.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../theme/app_theme.dart';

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
class TerminalSidePanel extends StatefulWidget {
  const TerminalSidePanel({
    required this.availableWidth,
    required this.availableHeight,
    required this.terminal,
    required this.toolbarBuilder,
    required this.panelBuilder,
    this.details,
    this.onPanelChanged,
    this.preferredWidth,
    this.onResizeEnd,
    super.key,
  });

  final double availableWidth;
  final double availableHeight;
  final Widget terminal;
  final Widget? details;
  final VoidCallback? onPanelChanged;
  final double? preferredWidth;
  final ValueChanged<double>? onResizeEnd;
  final Widget Function(
    BuildContext context,
    TerminalSidePanelKind? visible,
    bool canExpand,
    ValueChanged<TerminalSidePanelKind> toggle,
  )
  toolbarBuilder;
  final Widget Function(
    BuildContext context,
    TerminalSidePanelKind selected,
    bool visible,
  )
  panelBuilder;

  @override
  State<TerminalSidePanel> createState() => TerminalSidePanelState();
}

class TerminalSidePanelState extends State<TerminalSidePanel>
    with TickerProviderStateMixin {
  final _terminalPane = shadcn.FlexibleResizablePaneController(1);
  final _sidePane = shadcn.AbsoluteResizablePaneController(0);
  final _detailsKey = GlobalKey();
  late final AnimationController _expansion;
  late final AnimationController _detailsExpansion;
  late final _transitions = Listenable.merge([_expansion, _detailsExpansion]);
  TerminalSidePanelKind _selected = TerminalSidePanelKind.status;
  bool _expanded = false;
  bool _panelMounted = false;
  Widget? _retainedDetails;
  double _panelWidth = AppTheme.serverStatusDefaultWidth;
  double? _preferredWidth;

  bool get canExpand =>
      widget.availableWidth >= 520 && widget.availableHeight >= 160;
  bool get _visible => _expanded && canExpand;
  TerminalSidePanelKind? get visiblePanel => _visible ? _selected : null;
  bool get isHistoryVisible =>
      _visible && _selected == TerminalSidePanelKind.history;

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
  bool get _canDrag =>
      _visible &&
      _expansion.isCompleted &&
      !(_docked && _detailsExpansion.isAnimating);
  bool get _animating =>
      _expansion.isAnimating || (_docked && _detailsExpansion.isAnimating);
  double get _fraction => Curves.easeInOutCubic.transform(_expansion.value);
  double get _maxWidth => math.min(
    AppTheme.serverStatusMaxWidth,
    math.max(
      0,
      widget.availableWidth -
          _reservedWidth -
          AppTheme.terminalPaneMinWidth -
          1,
    ),
  );

  void _syncWidth() {
    final maximum = _maxWidth;
    final minimum = math.min(AppTheme.serverStatusMinWidth, maximum);
    final preferred = _preferredWidth ?? AppTheme.serverStatusDefaultWidth;
    _panelWidth = preferred.clamp(minimum, maximum);
    _sidePane.size = _panelWidth * _fraction;
  }

  void _animateWidth() {
    _sidePane.size = _panelWidth * _fraction;
  }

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
    _expansion = AnimationController(
      vsync: this,
      duration: AppTheme.sidebarTransitionDuration,
    )..addListener(_animateWidth);
    _detailsExpansion = AnimationController(
      vsync: this,
      duration: AppTheme.sidebarTransitionDuration,
    )..addListener(_animateDetails);
    _preferredWidth = widget.preferredWidth;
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
      _preferredWidth = widget.preferredWidth;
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
    _expansion.dispose();
    _terminalPane.dispose();
    _sidePane.dispose();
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
              Expanded(child: _resizable(panel!)),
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

  Widget _resizable(Widget panel) => shadcn.ResizablePanel.horizontal(
    key: const ValueKey('terminal-side-panel-resizable'),
    dividerBuilder: (_) => SizedBox(
      width: _fraction,
      child: const ColoredBox(color: AppTheme.terminalBorder),
    ),
    draggerThickness: _canDrag ? 8 : 0,
    draggerBuilder: (_) => _canDrag
        ? const shadcn.HorizontalResizableDragger(
            key: ValueKey('terminal-side-panel-dragger'),
            theme: shadcn.ResizableDraggerTheme(
              color: AppTheme.terminalSelectedBorder,
              iconColor: AppTheme.terminalForeground,
            ),
          )
        : const SizedBox.shrink(),
    children: [
      shadcn.ResizablePane.controlled(
        controller: _terminalPane,
        minSize: math.min(AppTheme.terminalPaneMinWidth, widget.availableWidth),
        child: TerminalResizeSuspension(
          suspended: _animating,
          child: widget.terminal,
        ),
      ),
      shadcn.ResizablePane.controlled(
        controller: _sidePane,
        minSize: _expansion.isCompleted ? AppTheme.serverStatusMinWidth : 0,
        maxSize: _maxWidth,
        onSizeChangeEnd: (width) {
          _preferredWidth = width;
          _panelWidth = width;
          widget.onResizeEnd?.call(width);
        },
        child: Offstage(
          offstage: _expansion.value == 0,
          child: TickerMode(
            enabled: _expansion.value > 0,
            child: IgnorePointer(
              key: const ValueKey('terminal-side-panel-viewport'),
              ignoring: !_visible || _expansion.isAnimating,
              child: ExcludeFocus(
                excluding: !_visible,
                child: ExcludeSemantics(
                  excluding: !_visible,
                  child: ClipRect(
                    child: LayoutBuilder(
                      builder: (_, constraints) {
                        // 过渡期间固定内容宽度，裁剪代替把卡片挤压至零。
                        final width = _expansion.isAnimating || !_visible
                            ? math.max(
                                AppTheme.serverStatusMinWidth,
                                _panelWidth,
                              )
                            : constraints.maxWidth;
                        return OverflowBox(
                          alignment: Alignment.centerLeft,
                          minWidth: width,
                          maxWidth: width,
                          child: _panelContents(panel),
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
