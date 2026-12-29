import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/ai/agent_controller.dart';
import '../../application/ai/ai_settings_controller.dart';
import '../../application/hosts/host_controller.dart';
import '../../application/session/session.dart';
import '../../application/session/session_controller.dart';
import '../../application/session/session_layout.dart';
import '../../application/settings/settings_controller.dart';
import '../../domain/entities/host.dart';
import '../../domain/entities/host_tree_item.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_list_row.dart';
import '../components/app_menu.dart';
import '../navigation/app_notice.dart';
import '../shell/agent_sidebar_scope.dart';
import '../shell/session_presentation.dart';
import '../shell/widgets/host_tree_drag.dart';
import '../shell/widgets/session_tab_pane.dart';
import '../shell/widgets/settings_menu_button.dart';
import '../shell/widgets/window_controls.dart';
import '../shell/widgets/workspace_header_actions.dart';
import '../shell/widgets/workspace_side_split.dart';
import '../shell/workspace_visibility.dart';
import '../theme/app_theme.dart';
import '../workbench/workbench_controls.dart';
import '../workbench/workbench_page.dart' show WorkbenchBackground;
import 'agent_history_view.dart';
import 'agent_panel.dart';

part 'agent_mode_workspace.dart';
part 'agent_mode_tabs.dart';

class AgentToggleButton extends StatelessWidget {
  const AgentToggleButton({this.expanded = false, this.onDropHost, super.key});
  final bool expanded;
  final ValueChanged<Host>? onDropHost;

  Host? _resolveHost(HostTreeItem item) {
    if (item is! ServiceTerminalDrag || !Get.isRegistered<HostController>()) {
      return null;
    }
    return Get.find<HostController>().byId(item.id);
  }

  @override
  Widget build(BuildContext context) {
    final button = AppIconButton(
      key: const ValueKey('agent-toggle'),
      semanticLabel: (expanded ? '收起 Agent' : 'AI Agent').tr,
      tooltip: (expanded ? '收起 Agent' : '展开 Agent').tr,
      icon: const AppIcon(AppIcons.bot, size: 16),
      onPressed: () => toggleAgentPanel(),
    );
    final dropHandler = onDropHost;
    if (dropHandler == null) return button;
    final colors = shadcn.Theme.of(context).colorScheme;
    return DragTarget<HostTreeItem>(
      key: const ValueKey('agent-toggle-service-drop'),
      onWillAcceptWithDetails: (details) => _resolveHost(details.data) != null,
      onAcceptWithDetails: (details) {
        if (_resolveHost(details.data) case final host?) {
          dropHandler(host);
        }
      },
      builder: (context, candidates, _) => DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(6),
          border: candidates.isEmpty
              ? null
              : Border.all(color: colors.primary, width: 1.5),
        ),
        child: button,
      ),
    );
  }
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
class const AgentWorkspace({
  required final Widget sidebar,
  required final Widget child,
  final ValueChanged<String>? onShowStatus,
  super.key,
}) extends StatefulWidget {
  @override
  State<AgentWorkspace> createState() => _AgentWorkspaceState();
}

class _AgentWorkspaceState extends State<AgentWorkspace> {
  final _agentPanel = GlobalKey<AgentPanelState>();
  bool _panelMounted = false;
  Worker? _conversationSelection;
  final _overHeader = ValueNotifier<bool>(false);

  // 两种模式共用同一个面板。仅在首次打开时恢复，收起再展开要保留
  // 当前草稿、手动新建的空对话和已选的会话引用。
  void _mountPanel(SettingsController settings) {
    if (_panelMounted) return;
    _panelMounted = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final agent = Get.find<AgentController>();
      void remember(String? id) {
        if (!mounted || id == null || agent.project != null) return;
        unawaited(
          settings.setWorkspacePreferences(lastConversationId: id).catchError((
            Object _,
          ) {
            if (mounted) AppNotice.error('保存失败，请重试');
          }),
        );
      }

      _conversationSelection = ever(agent.currentConversationId, remember);
      if (agent.currentConversationId.value case final id?) {
        remember(id);
        return;
      }
      unawaited(
        agent.restoreLastConversation(
          settings.workspacePreferences.value.lastConversationId,
          canApply: () =>
              mounted &&
              _agentPanel.currentState?.canRestoreConversation == true,
        ),
      );
    });
  }

  Future<void> _withVisiblePanel(
    FutureOr<void> Function(AgentPanelState) action,
  ) async {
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
    if (!mounted) return;
    final panel = _agentPanel.currentState;
    if (panel != null) await action(panel);
  }

  Future<void> _saveSidebarWidth(double width) async {
    try {
      await Get.find<SettingsController>().setSidebarWidth(width);
    } on Object {
      if (mounted) AppNotice.error('保存失败，请重试'.tr);
    }
  }

  Future<void> _saveAgentWidth(double width) async {
    try {
      await Get.find<AiSettingsController>().setPanel(
        width: width - AppTheme.agentResizeWidth,
      );
    } on Object {
      if (!mounted) return;
      setState(() {});
      AppNotice.error('AI 设置保存失败，请重试');
    }
  }

  Widget _buildAgentPanel(BuildContext context, bool isMac) {
    return ColoredBox(
      color: AppTheme.shellSidebar(context),
      child: Padding(
        padding: const EdgeInsets.only(left: AppTheme.agentResizeWidth),
        child: Column(
          children: [
            SizedBox(
              height: AppTheme.windowHeaderHeight,
              child: Row(
                children: [
                  const Expanded(child: WindowDragArea()),
                  if (!isMac)
                    SizedBox(width: AppTheme.captionButtonWidth(context) * 3),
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
    );
  }

  @override
  void dispose() {
    _conversationSelection?.dispose();
    _overHeader.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) =>
          Obx(() => _buildLayout(context, constraints.maxWidth)),
    );
  }

  Widget _buildLayout(BuildContext context, double windowWidth) {
    final settings = Get.find<SettingsController>();
    final ai = Get.isRegistered<AiSettingsController>()
        ? Get.find<AiSettingsController>()
        : null;
    if (settings.isAiMode &&
        ai != null &&
        Get.isRegistered<AgentController>()) {
      _mountPanel(settings);
      return _AiModeWorkspace(
        panelKey: _agentPanel,
        overHeader: _overHeader,
        windowWidth: windowWidth,
        sidebar: widget.sidebar,
        onShowStatus: widget.onShowStatus,
        child: widget.child,
      );
    }
    final agent = ai?.state.value;
    final agentVisible = agent?.panelVisible ?? false;
    if (agentVisible) _mountPanel(settings);
    final sidebarVisible = settings.sidebarVisible.value;
    final sidebarWidth = settings.sidebarWidth.value.clamp(
      AppTheme.sidebarMinWidth,
      AppTheme.sidebarMaxWidth,
    );
    const minPanel = AppTheme.agentMinWidth + AppTheme.agentResizeWidth;
    const maxPanel = AppTheme.agentMaxWidth + AppTheme.agentResizeWidth;
    final available = windowWidth - AppTheme.agentMinWorkspaceWidth;
    final compact = available - (sidebarVisible ? sidebarWidth : 0) < minPanel;
    final hideSidebar = agentVisible && compact;
    final showSidebar = sidebarVisible && !hideSidebar;
    // 关闭动画结束前仍需按展开时的可用宽度排版，避免左栏恢复时挤压输入框。
    final panelMax =
        (available - (sidebarVisible && !compact ? sidebarWidth : 0)).clamp(
          AppTheme.agentResizeWidth,
          maxPanel,
        );
    final panelMin = math.min(minPanel, panelMax);
    final panelWidth = ((agent?.panelWidth ?? 0) + AppTheme.agentResizeWidth)
        .clamp(panelMin, panelMax);
    final sidebarMax = agentVisible && showSidebar
        ? (available - panelWidth).clamp(sidebarWidth, AppTheme.sidebarMaxWidth)
        : AppTheme.sidebarMaxWidth;

    final isMac = shadcn.Theme.of(context).platform == TargetPlatform.macOS;
    const buttonSize = AppTheme.windowToolbarButtonSize;
    final left = isMac ? AppTheme.macWindowControlsWidth : 0.0;
    final toolbarRight = isMac
        ? AppTheme.macWindowToolbarRightInset
        : AppTheme.captionButtonWidth(context) * 3;
    final leadingActions = WorkspaceHeaderActions();
    final trailingActions = WorkspaceHeaderTrailingActions();
    final leadingWidth = left + buttonSize + leadingActions.width;
    final trailingWidth =
        toolbarRight +
        buttonSize * (ai == null ? 1 : 2) +
        trailingActions.width;
    final panel = ai == null ? null : _buildAgentPanel(context, isMac);

    final layout = Stack(
      fit: StackFit.expand,
      children: [
        WorkspaceSideSplit(
          leading: true,
          overHeader: _overHeader,
          visible: showSidebar,
          width: sidebarWidth,
          minWidth: AppTheme.sidebarMinWidth,
          maxWidth: sidebarMax,
          onResize: (width) => settings.sidebarWidth.value = width,
          onResizeEnd: (width) => unawaited(_saveSidebarWidth(width)),
          side: widget.sidebar,
          child: LayoutBuilder(
            builder: (context, afterSidebar) {
              final center = LayoutBuilder(
                builder: (context, constraints) {
                  // 按本帧实际占用宽度避让固定在窗口两端的标题按钮。
                  final leading = windowWidth - afterSidebar.maxWidth;
                  final trailing = afterSidebar.maxWidth - constraints.maxWidth;
                  return WorkspaceHeaderInsets(
                    insets: EdgeInsets.only(
                      left: math.max(0, leadingWidth - leading),
                      right: math.max(0, trailingWidth - trailing),
                    ),
                    child: widget.child,
                  );
                },
              );
              if (panel == null) return center;
              return WorkspaceSideSplit(
                leading: false,
                overHeader: _overHeader,
                visible: agentVisible,
                width: panelWidth,
                minWidth: panelMin,
                maxWidth: panelMax,
                onResizeEnd: (width) => unawaited(_saveAgentWidth(width)),
                side: panel,
                child: center,
              );
            },
          ),
        ),
        _HeaderMouseRegion(_overHeader),
        Positioned(
          top: 0,
          left: left,
          height: AppTheme.windowHeaderHeight,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const WindowHeaderButton(child: SidebarToggleButton()),
              leadingActions,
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
              if (ai != null)
                WindowHeaderButton(
                  child: AgentToggleButton(
                    expanded: agentVisible,
                    onDropHost: (host) => unawaited(
                      _withVisiblePanel(
                        (panel) => panel.openAndAttachHost(host),
                      ),
                    ),
                  ),
                ),
              trailingActions,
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
    );
    if (ai == null) return layout;
    return AgentSidebarScope(
      sidebarHiddenForSpace: hideSidebar,
      showSidebar: () async {
        await ai.setPanel(visible: false);
        await settings.setSidebarVisible(true);
      },
      onQuoteTerminalSelection: (text) => unawaited(
        _withVisiblePanel((panel) => panel.quoteTerminalSelection(text)),
      ),
      child: layout,
    );
  }
}

/// 分隔线的命中区贯穿全高，进入标题栏后把点击留给贴边标签和拖窗区域。
class const _HeaderMouseRegion(final ValueNotifier<bool> overHeader)
    extends StatelessWidget {
  @override
  Widget build(BuildContext context) => Positioned(
    top: 0,
    left: 0,
    right: 0,
    height: AppTheme.windowHeaderHeight,
    child: MouseRegion(
      opaque: false,
      hitTestBehavior: HitTestBehavior.translucent,
      onEnter: (_) => overHeader.value = true,
      onExit: (_) => overHeader.value = false,
    ),
  );
}
