import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:pagashell/terminal/paga_terminal.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/ai/ai_settings_controller.dart';
import '../../application/settings/settings_controller.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../navigation/app_notice.dart';
import '../rdp/rdp_fullscreen_scope.dart';
import '../shell/agent_sidebar_scope.dart';
import '../shell/widgets/settings_menu_button.dart';
import '../shell/widgets/window_controls.dart';
import '../shell/widgets/workspace_header_actions.dart';
import '../theme/app_theme.dart';
import 'agent_panel.dart';

class AgentToggleButton extends StatelessWidget {
  const AgentToggleButton({this.expanded = false, super.key});
  final bool expanded;

  @override
  Widget build(BuildContext context) => AppIconButton(
    key: const ValueKey('agent-toggle'),
    semanticLabel: (expanded ? '收起 Agent' : 'AI Agent').tr,
    tooltip: (expanded ? '收起 Agent' : '展开 Agent').tr,
    icon: const AppIcon(AppIcons.bot, size: 16),
    onPressed: () => toggleAgentPanel(),
  );
}

void toggleAgentPanel() {
  final settings = Get.find<AiSettingsController>();
  unawaited(
    settings.setPanel(visible: !settings.state.value.panelVisible).catchError((
      Object _,
    ) {
      AppNotice.error('AI 设置保存失败，请重试');
    }),
  );
}

/// 在主工作区外侧提供独立右栏，收放方式与左侧服务栏一致。
/// 窄窗口暂时收起左栏，保留中间工作区与独立右栏，收放后恢复左栏。
class AgentWorkspace extends StatefulWidget {
  const AgentWorkspace({required this.sidebar, required this.child, super.key});
  final Widget sidebar;
  final Widget child;
  @override
  State<AgentWorkspace> createState() => _AgentWorkspaceState();
}

class _AgentWorkspaceState extends State<AgentWorkspace>
    with SingleTickerProviderStateMixin {
  final _panelKey = GlobalKey();
  final _agentPanel = GlobalKey<AgentPanelState>();
  final _workspaceKey = GlobalKey();
  late final AnimationController _panelExpansion;
  Worker? _aiWorker;
  double? _dragWidth;
  bool _panelMounted = false;
  bool _panelInitialized = false;
  bool _panelTarget = false;
  bool _fullscreen = false;
  bool _disableAnimations = false;
  bool _syncingPanel = false;

  @override
  void initState() {
    super.initState();
    _panelExpansion = AnimationController(
      vsync: this,
      duration: AppTheme.sidebarTransitionDuration,
    )..addStatusListener(_onPanelStatus);
    if (Get.isRegistered<AiSettingsController>()) {
      _aiWorker = ever(
        Get.find<AiSettingsController>().state,
        (_) => _syncPanelAnimation(),
      );
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _fullscreen = RdpFullscreenScope.maybeOf(context)?.fullscreen ?? false;
    _disableAnimations = MediaQuery.disableAnimationsOf(context);
    _syncPanelAnimation(fromLifecycle: true);
  }

  @override
  void dispose() {
    _aiWorker?.dispose();
    _panelExpansion.dispose();
    super.dispose();
  }

  void _onPanelStatus(AnimationStatus _) {
    if (!_syncingPanel && mounted) setState(() {});
  }

  void _syncPanelAnimation({bool fromLifecycle = false}) {
    final visible =
        Get.isRegistered<AiSettingsController>() &&
        Get.find<AiSettingsController>().state.value.panelVisible &&
        !_fullscreen;
    if (visible) _panelMounted = true;
    final duration = _fullscreen || _disableAnimations
        ? Duration.zero
        : AppTheme.sidebarTransitionDuration;
    _panelExpansion.duration = duration;
    final wasAnimating = _panelExpansion.isAnimating;
    _syncingPanel = fromLifecycle;
    try {
      if (!_panelInitialized || duration == Duration.zero) {
        _panelInitialized = true;
        _panelTarget = visible;
        _panelExpansion.value = visible ? 1 : 0;
      } else if (_panelTarget != visible) {
        _panelTarget = visible;
        _panelExpansion.animateTo(visible ? 1 : 0);
      }
    } finally {
      _syncingPanel = false;
    }
    if (!fromLifecycle &&
        mounted &&
        wasAnimating != _panelExpansion.isAnimating) {
      setState(() {});
    }
  }

  void _quoteTerminalSelection(String text) {
    unawaited(_openAgentWithQuote(text));
  }

  Future<void> _openAgentWithQuote(String text) async {
    final settings = Get.find<AiSettingsController>();
    try {
      if (!settings.state.value.panelVisible) {
        await settings.setPanel(visible: true);
      }
    } on Object {
      AppNotice.error('AI 设置保存失败，请重试');
      return;
    }
    await WidgetsBinding.instance.endOfFrame;
    if (mounted) _agentPanel.currentState?.quoteTerminalSelection(text);
  }

  @override
  Widget build(BuildContext context) {
    final fullscreen = RdpFullscreenScope.maybeOf(context)?.fullscreen ?? false;
    final generalSettings = Get.find<SettingsController>();
    if (!Get.isRegistered<AiSettingsController>()) {
      return Obx(() {
        final width = generalSettings.sidebarWidth.value;
        return LayoutBuilder(
          builder: (context, constraints) => _buildLayout(
            context,
            constraints.maxWidth,
            fullscreen: fullscreen,
            toolbarWidth: width,
          ),
        );
      });
    }
    final settings = Get.find<AiSettingsController>();
    final theme = shadcn.Theme.of(context);
    final isMac = theme.platform == TargetPlatform.macOS;
    return Obx(() {
      final state = settings.state.value;
      final sidebarVisible = generalSettings.sidebarVisible.value;
      final currentSidebarWidth = generalSettings.sidebarWidth.value;
      return LayoutBuilder(
        builder: (context, constraints) {
          final visible = state.panelVisible && !fullscreen;
          if (visible) _panelMounted = true;
          final sidebarWidth = sidebarVisible ? currentSidebarWidth : 0.0;
          final compact =
              constraints.maxWidth - sidebarWidth <
              AppTheme.agentMinWidth +
                  AppTheme.agentMinWorkspaceWidth +
                  AppTheme.agentResizeWidth;
          final maxWidth = math.max(
            0.0,
            math.min(
              AppTheme.agentMaxWidth,
              constraints.maxWidth -
                  (compact ? 0 : sidebarWidth) -
                  AppTheme.agentMinWorkspaceWidth -
                  AppTheme.agentResizeWidth,
            ),
          );
          final width = (_dragWidth ?? state.panelWidth).clamp(
            math.min(AppTheme.agentMinWidth, maxWidth),
            maxWidth,
          );
          final panel = AnimatedBuilder(
            animation: _panelExpansion,
            builder: (context, child) {
              final value = Curves.easeInOutCubic.transform(
                _panelExpansion.value,
              );
              return IgnorePointer(
                ignoring: !visible,
                child: ExcludeSemantics(
                  excluding: !visible,
                  child: ExcludeFocus(
                    excluding: !visible,
                    child: ClipRect(
                      key: const ValueKey('agent-sidebar-viewport'),
                      child: Offstage(
                        offstage: value == 0,
                        child: TickerMode(
                          enabled: value > 0,
                          child: Align(
                            alignment: Alignment.centerRight,
                            widthFactor: value,
                            child: child,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              );
            },
            child: SizedBox(
              key: _panelKey,
              width: width + AppTheme.agentResizeWidth,
              height: constraints.maxHeight,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  MouseRegion(
                    cursor: SystemMouseCursors.resizeColumn,
                    child: GestureDetector(
                      key: const ValueKey('agent-resize-handle'),
                      behavior: HitTestBehavior.opaque,
                      onHorizontalDragUpdate: (details) => setState(
                        () => _dragWidth = (width - details.delta.dx).clamp(
                          math.min(AppTheme.agentMinWidth, maxWidth),
                          maxWidth,
                        ),
                      ),
                      onHorizontalDragEnd: (_) {
                        final saved = _dragWidth;
                        _dragWidth = null;
                        unawaited(
                          settings.setPanel(width: saved).catchError((
                            Object _,
                          ) {
                            AppNotice.error('AI 设置保存失败，请重试');
                          }),
                        );
                      },
                      onHorizontalDragCancel: () =>
                          setState(() => _dragWidth = null),
                      child: SizedBox(
                        width: AppTheme.agentResizeWidth,
                        child: ColoredBox(color: AppTheme.sidebar(context)),
                      ),
                    ),
                  ),
                  Expanded(
                    child: ColoredBox(
                      color: AppTheme.sidebar(context),
                      child: Column(
                        children: [
                          SizedBox(
                            height: AppTheme.windowHeaderHeight,
                            child: Row(
                              children: [
                                const Expanded(child: WindowDragArea()),
                                if (!isMac)
                                  SizedBox(
                                    width:
                                        AppTheme.captionButtonWidth(context) *
                                        3,
                                  ),
                              ],
                            ),
                          ),
                          Expanded(
                            child: _panelMounted
                                ? AgentPanel(key: _agentPanel)
                                : const SizedBox.shrink(),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          );
          return AgentSidebarScope(
            sidebarHiddenForSpace: visible && compact,
            showSidebar: () async {
              await settings.setPanel(visible: false);
              await generalSettings.setSidebarVisible(true);
            },
            onQuoteTerminalSelection: _quoteTerminalSelection,
            child: _buildLayout(
              context,
              constraints.maxWidth,
              fullscreen: fullscreen,
              toolbarWidth: currentSidebarWidth,
              panel: panel,
              agentButton: AgentToggleButton(expanded: visible),
            ),
          );
        },
      );
    });
  }

  Widget _buildLayout(
    BuildContext context,
    double windowWidth, {
    required bool fullscreen,
    required double toolbarWidth,
    Widget? panel,
    Widget? agentButton,
  }) {
    final isMac = shadcn.Theme.of(context).platform == TargetPlatform.macOS;
    const buttonSize = AppTheme.windowToolbarButtonSize;
    final left = isMac ? AppTheme.macWindowControlsWidth : 0.0;
    final toolbarRight = isMac
        ? AppTheme.macWindowToolbarRightInset
        : AppTheme.captionButtonWidth(context) * 3;
    // 收起侧栏时保留展开宽度下的按钮，动画期间仅调整页签避让。
    final actions = WorkspaceHeaderActions(
      availableWidth: toolbarWidth - left - buttonSize,
    );
    final leadingWidth = left + buttonSize + actions.width;
    final trailingCount = agentButton == null ? 1 : 2;
    final trailingWidth = toolbarRight + buttonSize * trailingCount;
    final workspace = TerminalResizeSuspension(
      suspended: _panelExpansion.isAnimating,
      child: KeyedSubtree(key: _workspaceKey, child: widget.child),
    );
    return Stack(
      fit: StackFit.expand,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Offstage(offstage: fullscreen, child: widget.sidebar),
            Expanded(
              child: LayoutBuilder(
                builder: (context, afterSidebar) => Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(
                      child: LayoutBuilder(
                        builder: (context, center) {
                          // 以侧栏本帧的可见宽度为准，标题按钮仍固定在窗口两端。
                          final sidebarWidth =
                              windowWidth - afterSidebar.maxWidth;
                          final panelWidth =
                              afterSidebar.maxWidth - center.maxWidth;
                          return WorkspaceHeaderInsets(
                            insets: EdgeInsets.only(
                              left: math.max(0, leadingWidth - sidebarWidth),
                              right: math.max(0, trailingWidth - panelWidth),
                            ),
                            child: workspace,
                          );
                        },
                      ),
                    ),
                    ?panel,
                  ],
                ),
              ),
            ),
          ],
        ),
        if (!fullscreen) ...[
          Positioned(
            top: 0,
            left: left,
            height: AppTheme.windowHeaderHeight,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const WindowHeaderButton(child: SidebarToggleButton()),
                actions,
              ],
            ),
          ),
          Positioned(
            top: 0,
            right: toolbarRight,
            height: AppTheme.windowHeaderHeight,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (agentButton case final button?)
                  WindowHeaderButton(child: button),
                const WindowHeaderButton(child: SettingsMenuButton()),
              ],
            ),
          ),
          if (!isMac)
            const Positioned(
              top: 0,
              right: 0,
              height: AppTheme.windowHeaderHeight,
              child: WindowDragBlocker(child: WindowButtons()),
            ),
        ],
      ],
    );
  }
}
