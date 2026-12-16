import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../../application/ai/ai_settings_controller.dart';
import '../../../application/session/session.dart';
import '../../../application/session/session_controller.dart';
import '../../../application/session/session_layout.dart';
import '../../../application/settings/settings_controller.dart';
import '../../../domain/rdp/rdp_engine.dart';
import '../../../domain/rdp/rdp_network_stats.dart';
import '../../ai/agent_workspace.dart';
import '../../components/app_icon.dart';
import '../../components/app_icon_button.dart';
import '../../components/app_menu.dart';
import '../../hosts/host_edit_dialog.dart';
import '../../navigation/app_notice.dart';
import '../../rdp/rdp_network_indicator.dart';
import '../../theme/app_theme.dart';
import '../connect_flow.dart';
import '../session_close_confirmation.dart';
import '../session_presentation.dart';
import 'settings_menu_button.dart';
import 'window_controls.dart';
import 'workspace_header_actions.dart';

String? _centerTitle(Session session) =>
    session.kind.isToolPage ? session.kindLabel : session.center?.title.tr;

String _displayTitle(Session session) =>
    session.kind == SessionKind.containerLogs
    ? '日志 · @title'.trParams({'title': session.title})
    : session.isLocalShell
    ? '本地终端'.tr
    : _centerTitle(session) ?? session.title;

String _sessionListLabel(Session session) =>
    session.kind == SessionKind.containerLogs ||
        session.kind == SessionKind.localTerminal
    ? _displayTitle(session)
    : _centerTitle(session) ?? '${session.title} · ${session.kindLabel}';

/// 会话标签与内容容器；内容的生命周期由工作区管理。
class SessionTabPane extends StatefulWidget {
  const SessionTabPane({
    required this.sessionsById,
    required this.tabs,
    required this.tabsById,
    required this.activeId,
    required this.child,
    this.fullscreen = false,
    this.onLocateService,
    super.key,
  });

  final Map<String, Session> sessionsById;
  final List<SessionTab> tabs;
  final Map<String, SessionTab> tabsById;
  final String? activeId;
  final Widget child;
  final bool fullscreen;
  final void Function(String id, bool gateway)? onLocateService;

  @override
  State<SessionTabPane> createState() => _SessionTabPaneState();
}

class _SessionTabPaneState extends State<SessionTabPane> {
  final _tabKeys = <String, GlobalKey>{};
  // TabPane 按对象身份识别拖动项，切换标签和刷新连接状态时保持包装对象稳定。
  final _tabItems = <String, shadcn.TabPaneData<String>>{};
  bool _revealScheduled = false;
  bool _ignoreSortFocus = false;
  double _paneWidth = 0;
  EdgeInsets? _headerInsets;
  bool? _sidebarVisible;

  @override
  void initState() {
    super.initState();
    _scheduleReveal();
  }

  @override
  void didUpdateWidget(SessionTabPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    final tabsChanged = !identical(oldWidget.tabs, widget.tabs);
    if (tabsChanged) {
      _tabKeys.removeWhere((id, _) => !widget.tabsById.containsKey(id));
      _tabItems.removeWhere((id, _) => !widget.tabsById.containsKey(id));
    }
    if (oldWidget.activeId != widget.activeId ||
        oldWidget.fullscreen != widget.fullscreen ||
        (tabsChanged &&
            !listEquals(
              oldWidget.tabsById.keys.toList(),
              widget.tabsById.keys.toList(),
            ))) {
      _scheduleReveal();
    }
  }

  void _scheduleReveal() {
    if (_revealScheduled) return;
    _revealScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _revealScheduled = false;
      if (mounted) _revealActiveTab();
    });
  }

  void _revealActiveTab() {
    final activeIndex = widget.tabs.indexWhere(
      (tab) => tab.id == widget.activeId,
    );
    if (activeIndex < 0) return;

    BuildContext? tabContext;
    var nearestIndex = -1;
    for (var index = 0; index < widget.tabs.length; index++) {
      final context = _tabKeys[widget.tabs[index].id]?.currentContext;
      if (context != null &&
          (nearestIndex < 0 ||
              (index - activeIndex).abs() <
                  (nearestIndex - activeIndex).abs())) {
        tabContext = context;
        nearestIndex = index;
      }
    }
    if (tabContext == null) return;
    final tab = tabContext.findRenderObject();
    final position = Scrollable.maybeOf(
      tabContext,
      axis: Axis.horizontal,
    )?.position;
    if (tab is! RenderBox ||
        !tab.hasSize ||
        position == null ||
        !position.hasContentDimensions) {
      return;
    }
    final viewport = RenderAbstractViewport.maybeOf(tab);
    if (viewport == null) return;

    final start = viewport.getOffsetToReveal(tab, 0).offset;
    if (nearestIndex != activeIndex) {
      // TabPane 懒加载远处的标签，先根据已布局标签靠近，再精确定位。
      final theme = shadcn.Theme.of(context);
      final extent = tab.size.width + theme.density.baseGap * theme.scaling;
      final target = (start + (activeIndex - nearestIndex) * extent).clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      );
      if ((target - position.pixels).abs() > 0.5) {
        position.jumpTo(target);
        _scheduleReveal();
      }
      return;
    }

    // 包含官方标签两侧伸出的圆角，已经完整可见时保持当前滚动位置。
    final radius = AppTheme.sessionPaneRadius(context);
    final leading = start - radius.bottomLeft.x;
    final trailing =
        viewport.getOffsetToReveal(tab, 1).offset + radius.bottomRight.x;
    final target =
        (trailing <= leading
                ? position.pixels.clamp(trailing, leading)
                : leading)
            .clamp(position.minScrollExtent, position.maxScrollExtent);
    if ((target - position.pixels).abs() > 0.5) {
      unawaited(
        position.animateTo(
          target,
          duration: AppTheme.sessionTabScrollDuration,
          curve: Curves.easeOutCubic,
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final headerInsets = WorkspaceHeaderInsets.maybeOf(context);
    if (headerInsets != null) return _layoutPane(headerInsets: headerInsets);
    final settings = Get.find<SettingsController>();
    return Obx(
      () => _layoutPane(
        sidebarVisible: settings.sidebarVisible.value,
        toolbarWidth: settings.sidebarWidth.value,
      ),
    );
  }

  Widget _layoutPane({
    EdgeInsets? headerInsets,
    bool sidebarVisible = false,
    double toolbarWidth = 0,
  }) => LayoutBuilder(
    builder: (context, constraints) {
      if (_paneWidth != constraints.maxWidth ||
          _headerInsets != headerInsets ||
          _sidebarVisible != sidebarVisible) {
        _paneWidth = constraints.maxWidth;
        _headerInsets = headerInsets;
        _sidebarVisible = sidebarVisible;
        _scheduleReveal();
      }
      if (widget.fullscreen) return widget.child;
      return headerInsets == null
          ? _buildStandalonePane(context, sidebarVisible, toolbarWidth)
          : _buildPane(context, headerInsets);
    },
  );

  Widget _buildStandalonePane(
    BuildContext context,
    bool sidebarVisible,
    double toolbarWidth,
  ) {
    final isMac = shadcn.Theme.of(context).platform == TargetPlatform.macOS;
    const buttonSize = AppTheme.windowToolbarButtonSize;
    final left = isMac && !sidebarVisible
        ? AppTheme.macWindowControlsWidth
        : 0.0;
    final toolbarRight = isMac
        ? AppTheme.macWindowToolbarRightInset
        : AppTheme.captionButtonWidth(context) * 3;
    final actions = _trailingHeaderActions();
    final leading = WorkspaceHeaderActions(
      availableWidth: toolbarWidth - left - (sidebarVisible ? 0 : buttonSize),
    );
    return Stack(
      fit: StackFit.expand,
      children: [
        _buildPane(
          context,
          EdgeInsets.only(
            left: left + leading.width + (sidebarVisible ? 0 : buttonSize),
            right: toolbarRight + actions.length * buttonSize,
          ),
        ),
        Positioned(
          top: 0,
          left: left,
          height: AppTheme.windowHeaderHeight,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (!sidebarVisible)
                const WindowHeaderButton(child: SidebarToggleButton()),
              leading,
            ],
          ),
        ),
        Positioned(
          top: 0,
          right: toolbarRight,
          height: AppTheme.windowHeaderHeight,
          child: Row(mainAxisSize: MainAxisSize.min, children: actions),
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
  }

  List<Widget> _trailingHeaderActions() => [
    if (Get.isRegistered<AiSettingsController>())
      const WindowHeaderButton(child: AgentToggleButton()),
    const WindowHeaderButton(child: SettingsMenuButton()),
  ];

  Widget _buildPane(BuildContext context, EdgeInsets headerInsets) {
    final tabs = widget.tabs;
    final allSessionsById = widget.sessionsById;
    final activeId = widget.activeId;
    final paneRadius = AppTheme.sessionPaneRadius(context);
    // 侧栏收起时，工具栏会伸入工作区。两段相接的圆角随避让宽度一起展开。
    final leftCurve = Radius.circular(
      math.min(headerInsets.left, paneRadius.bottomLeft.x),
    );
    final dashboardLeft = headerInsets.left + leftCurve.x;
    final dashboardEnd =
        dashboardLeft + AppTheme.dashboardTabWidth + AppTheme.dashboardTabGap;
    // 优先给固定入口和会话标签留空间，窄窗口下拖窗区至少保留一个按钮的宽度。
    final tabSpace =
        _paneWidth -
        headerInsets.right -
        dashboardEnd -
        AppTheme.windowToolbarButtonSize;
    final dragWidth = tabs.isEmpty
        ? AppTheme.windowDragWidth
        : (tabSpace - 2 * AppTheme.sessionTabMinWidth).clamp(
            AppTheme.windowToolbarButtonSize,
            AppTheme.windowDragWidth,
          );
    final controller = Get.find<SessionController>();
    final activeIndex = tabs.indexWhere((tab) => tab.id == activeId);
    return ColoredBox(
      color: AppTheme.sidebar(context),
      child: WindowDragRegion(
        height: AppTheme.windowHeaderHeight,
        child: _PaneWithDashboardTab(
          left: dashboardLeft,
          selected: activeId == null,
          radius: paneRadius.copyWith(bottomLeft: leftCurve),
          child: shadcn.TabPane<String>(
            barHeight: AppTheme.sessionTabBarHeight,
            borderRadius: activeId == null
                ? paneRadius.copyWith(topLeft: leftCurve)
                : paneRadius,
            items: [
              for (final tab in tabs)
                _tabItems.putIfAbsent(tab.id, () => shadcn.TabPaneData(tab.id)),
            ],
            // 首页固定在列表之外，-1 让所有可滚动标签都保持未选中。
            focused: activeIndex,
            onFocused: (index) {
              if (_ignoreSortFocus) return;
              if (index >= 0 && index < tabs.length) {
                controller.activateTab(tabs[index].id);
                _scheduleReveal();
              }
            },
            onSort: (items) {
              // TabPane 排序后会回传旧位置索引；保留拖动开始时按 ID 激活的标签。
              _ignoreSortFocus = true;
              WidgetsBinding.instance.addPostFrameCallback((_) {
                _ignoreSortFocus = false;
              });
              controller.reorder(items.map((item) => item.data));
              _scheduleReveal();
            },
            backgroundColor: activeId == null
                ? AppTheme.dashboardHeader(context)
                : AppTheme.background(context),
            leading: [
              // TabPane 在 leading 前已保留左下圆角的宽度。
              SizedBox(width: dashboardEnd - paneRadius.bottomLeft.x),
              if (tabs.isNotEmpty)
                WindowDragBlocker(
                  child: AppMenuButton<String>(
                    icon: const AppIcon(AppIcons.chevronDown, size: 16),
                    semanticLabel: '会话列表'.tr,
                    selectedValue: activeId,
                    items: [
                      for (final tab in tabs)
                        (
                          tab.id,
                          _sessionListLabel(
                            allSessionsById[tab.selectedSessionId]!,
                          ),
                        ),
                    ],
                    onSelected: (value) {
                      controller.activateTab(value);
                      _scheduleReveal();
                    },
                  ),
                ),
            ],
            trailing: [
              Padding(
                padding: EdgeInsets.only(
                  right: math.max(
                    0,
                    headerInsets.right - paneRadius.bottomRight.x,
                  ),
                ),
                child: SizedBox(
                  width: dragWidth,
                  child: const WindowDragArea(),
                ),
              ),
            ],
            itemBuilder: (context, item, index) {
              final tab = widget.tabsById[item.data]!;
              final session = allSessionsById[tab.selectedSessionId]!;
              final tabSessions = [
                for (final id in tab.sessionIds) ?allSessionsById[id],
              ];
              final canDuplicate =
                  session.kind == SessionKind.terminal ||
                  session.kind == SessionKind.remoteDesktop ||
                  session.isLocalShell;
              final canTransfer = controller.canOpenFileTransfer(session.id);
              final canReconnect = controller.canReconnect(session.id);
              final hasRightTabs = index < tabs.length - 1;
              final isGlobalCenterTab =
                  session.center != null || session.kind.isToolPage;
              final isLogs = session.kind == SessionKind.containerLogs;
              final isLocal = session.kind == SessionKind.localTerminal;
              final hosts = isGlobalCenterTab
                  ? null
                  : savedHostControllerForSession(
                      session,
                      allowContainer: true,
                    );
              final sessionActions = <(String, String)>[
                if (canDuplicate)
                  (
                    'new-session',
                    (session.isLocalShell ? '打开本地终端' : '新建会话').tr,
                  ),
                if (canTransfer) ('open-transfer', '文件传输'.tr),
                if (canReconnect)
                  (
                    'reconnect',
                    (session.isLocalShell
                            ? '重新启动'
                            : isLogs
                            ? '重新拉流'
                            : '重新连接')
                        .tr,
                  ),
                if (!isGlobalCenterTab && !isLogs && session.address.isNotEmpty)
                  ('copy-address', '复制地址'.tr),
              ];
              final closeActions = <(String, String)>[
                ('close-current', '关闭当前标签'.tr),
                ('close-right', '关闭右侧标签'.tr),
                ('close-others', '关闭其他标签'.tr),
                ('close-all', '关闭全部标签'.tr),
              ];
              const tabMenuIcons = <String, AppIcons>{
                'reconnect': AppIcons.rotateCw,
                'copy-address': AppIcons.copy,
                'locate-service': AppIcons.folderMarker,
              };
              void onTabAction(String action) {
                switch (action) {
                  case 'new-session':
                    if (isLocal) {
                      unawaited(controller.openLocalTerminal());
                    } else {
                      unawaited(duplicateSessionConnection(context, session));
                    }
                  case 'open-transfer':
                    unawaited(controller.openFileTransfer(session.id));
                  case 'reconnect':
                    unawaited(
                      !isLogs &&
                              !isLocal &&
                              session.phase == SessionPhase.failed
                          ? retryFailedSession(context, session)
                          : controller.reconnect(session.id),
                    );
                  case 'copy-address':
                    unawaited(
                      Clipboard.setData(ClipboardData(text: session.address)),
                    );
                    AppNotice.success('已复制'.tr);
                  case 'edit':
                    unawaited(showSessionHostEditDialog(context, session));
                  case 'locate-service':
                    widget.onLocateService?.call(
                      session.host.id,
                      session.kind.usesGatewayEndpoint,
                    );
                  case 'close-current':
                    unawaited(requestSessionTabClose(controller, [tab.id]));
                  case 'close-right':
                    final currentTabs = controller.tabs;
                    final currentIndex = currentTabs.indexWhere(
                      (item) => item.id == tab.id,
                    );
                    if (currentIndex >= 0 &&
                        currentIndex < currentTabs.length - 1) {
                      unawaited(
                        requestSessionTabClose(
                          controller,
                          currentTabs
                              .sublist(currentIndex + 1)
                              .map((other) => other.id),
                        ),
                      );
                    }
                  case 'close-others':
                    unawaited(
                      requestSessionTabClose(
                        controller,
                        controller.tabs
                            .where((other) => other.id != tab.id)
                            .map((other) => other.id),
                        keepSessionId: tab.id,
                      ),
                    );
                  case 'close-all':
                    unawaited(
                      requestSessionTabClose(
                        controller,
                        controller.tabs.map((tab) => tab.id),
                      ),
                    );
                }
              }

              final tabItem = shadcn.KeyedTabItem<String>(
                key: tab.id,
                child: _SessionTab(
                  session: session,
                  tab: tab,
                  tabSessions: tabSessions,
                  active: index == activeIndex,
                ),
              );
              Widget menu({required bool saved}) {
                final actions = [
                  ...sessionActions,
                  if (saved &&
                      !isLogs &&
                      session.kind != SessionKind.containerTerminal)
                    (
                      'edit',
                      (session.kind.usesGatewayEndpoint ? '编辑网关' : '编辑服务').tr,
                    ),
                  if (saved && widget.onLocateService != null)
                    ('locate-service', '在侧栏中定位'.tr),
                ];
                return shadcn.ContextMenu(
                  items: [
                    if (actions.isNotEmpty) ...[
                      ...appMenuItems<String>(
                        actions,
                        onTabAction,
                        icons: tabMenuIcons,
                      ),
                      const shadcn.MenuDivider(),
                    ],
                    ...appMenuItems<String>(
                      closeActions,
                      onTabAction,
                      disabledValues: {
                        if (!hasRightTabs) 'close-right',
                        if (tabs.length < 2) 'close-others',
                      },
                    ),
                  ],
                  child: tabItem,
                );
              }

              return shadcn.TabChildWidget(
                indexed: true,
                child: WindowDragBlocker(
                  child: Builder(
                    builder: (context) => KeyedSubtree(
                      // 拖动副本在滚动列表之外，不能复用定位标签所用的 GlobalKey。
                      key:
                          Scrollable.maybeOf(context, axis: Axis.horizontal) ==
                              null
                          ? null
                          : _tabKeys.putIfAbsent(tab.id, GlobalKey.new),
                      child: hosts == null
                          ? menu(saved: false)
                          : Obx(
                              () => menu(
                                saved: hosts.byId(session.host.id) != null,
                              ),
                            ),
                    ),
                  ),
                ),
              );
            },
            child: widget.child,
          ),
        ),
      ),
    );
  }
}

/// 将固定图标放在 TabPane 的圆角内边距之外，贴边部分也能点击。
class _PaneWithDashboardTab extends StatelessWidget {
  const _PaneWithDashboardTab({
    required this.left,
    required this.selected,
    required this.radius,
    required this.child,
  });

  final double left;
  final bool selected;
  final BorderRadius radius;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    return Stack(
      fit: StackFit.expand,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: AppTheme.sessionPaneTopMargin),
          child: child,
        ),
        Positioned(
          top: AppTheme.sessionPaneTopMargin,
          left: left,
          child: WindowDragBlocker(
            child: Semantics(
              label: '仪表盘'.tr,
              button: true,
              selected: selected,
              child: shadcn.Clickable(
                key: const ValueKey('open-dashboard'),
                disableHoverEffect: true,
                disableTransition: true,
                mouseCursor: const WidgetStatePropertyAll(
                  SystemMouseCursors.click,
                ),
                onPressed: Get.find<SessionController>().openDashboard,
                child: CustomPaint(
                  key: const ValueKey('dashboard-tab-surface'),
                  painter: selected
                      ? _DashboardTabPainter(
                          background: AppTheme.dashboardHeader(context),
                          // 贴边时与 TabPane 内容框的默认描边同色。
                          border: radius.bottomLeft == Radius.zero
                              ? colors.muted
                              : colors.border,
                          radius: radius,
                        )
                      : null,
                  child: SizedBox(
                    width: AppTheme.dashboardTabWidth,
                    height: AppTheme.sessionTabBarHeight,
                    child: Center(
                      child: AppIcon(
                        AppIcons.dashboard,
                        size: 16,
                        color: selected
                            ? colors.foreground
                            : colors.mutedForeground,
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

/// 贴边时左侧描边与内容框共线，右侧沿用 TabPane 的外弧。
class _DashboardTabPainter extends CustomPainter {
  const _DashboardTabPainter({
    required this.background,
    required this.border,
    required this.radius,
  });

  final Color background;
  final Color border;
  final BorderRadius radius;

  @override
  void paint(Canvas canvas, Size size) {
    const stroke = 1.0;
    final width = size.width;
    final bottom = size.height;
    final path = Path();
    final docked = radius.bottomLeft == Radius.zero;
    final left = docked ? stroke / 2 : 0.0;
    if (docked) {
      path.moveTo(left, bottom + stroke);
    } else {
      path
        ..moveTo(-radius.bottomLeft.x, bottom + stroke)
        ..quadraticBezierTo(0, bottom, 0, bottom - radius.bottomLeft.y);
    }
    path
      ..lineTo(left, radius.topLeft.y)
      ..quadraticBezierTo(left, 0, radius.topLeft.x, 0)
      ..lineTo(width - radius.topRight.x, 0)
      ..quadraticBezierTo(width, 0, width, radius.topRight.y)
      ..lineTo(width, bottom - radius.bottomRight.y)
      ..quadraticBezierTo(
        width,
        bottom,
        width + radius.bottomRight.x,
        bottom + stroke,
      );
    final fill = Paint()..color = background;
    // 125% 等非整数缩放下，顶边可能落在物理像素中间。只让填色向页内
    // 多覆盖一行，避免两个抗锯齿边缘叠加时透出底下的分隔线。
    canvas.drawRect(
      Rect.fromLTRB(stroke, bottom, width, bottom + stroke + 1),
      fill,
    );
    // 与 TabPane 的滚动区裁剪范围一致，弧线末端不能越过内容框顶边。
    canvas.save();
    canvas.clipRect(
      Rect.fromLTRB(
        -radius.bottomLeft.x,
        -stroke,
        width + radius.bottomRight.x,
        bottom + stroke,
      ),
    );
    canvas.drawPath(path, fill);
    canvas.drawPath(
      path,
      Paint()
        ..color = border
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_DashboardTabPainter oldDelegate) =>
      background != oldDelegate.background ||
      border != oldDelegate.border ||
      radius != oldDelegate.radius;
}

class _SessionTab extends StatefulWidget {
  const _SessionTab({
    required this.session,
    required this.tab,
    required this.tabSessions,
    required this.active,
  });

  final Session session;
  final SessionTab tab;
  final List<Session> tabSessions;
  final bool active;

  @override
  State<_SessionTab> createState() => _SessionTabState();
}

class _SessionTabState extends State<_SessionTab> {
  final _layerLink = LayerLink();
  OverlayEntry? _tooltipEntry;
  Timer? _tooltipTimer;
  bool _hovered = false;
  int? _middlePointer;

  @override
  void didUpdateWidget(covariant _SessionTab oldWidget) {
    super.didUpdateWidget(oldWidget);
    final tooltip = _tooltipEntry;
    if (tooltip != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && identical(_tooltipEntry, tooltip)) {
          tooltip.markNeedsBuild();
        }
      });
    }
  }

  @override
  void dispose() {
    _hideTooltip();
    super.dispose();
  }

  String _tooltipText([RdpNetworkStats? overrideNetworkStats]) {
    if (widget.session.kind == SessionKind.settings) return '应用设置'.tr;
    if (widget.session.kind.isToolPage) return widget.session.kindLabel;
    if (widget.session.isLocalShell) {
      final status = switch (_groupPhase) {
        SessionPhase.ready => '运行中',
        SessionPhase.closed => '本地终端已退出',
        SessionPhase.failed => '无法启动本地终端',
        _ => '正在启动本地终端…',
      };
      return '${'本地终端'.tr} · ${status.tr}';
    }
    if (widget.session.kind == SessionKind.containerLogs) {
      final session = widget.session;
      final id = session.dockerTarget!.id;
      final shortId = id.substring(0, math.min(id.length, 12));
      final status = switch (session.phase) {
        SessionPhase.ready => '实时跟踪中',
        SessionPhase.closed => '日志流已结束',
        SessionPhase.failed => '已断开',
        _ => '正在打开容器日志…',
      };
      return '${_displayTitle(session)}\n$shortId · ${session.address} · ${status.tr}';
    }
    final session = widget.session;
    final center = session.center;
    if (center != null && center.available) return center.status().tooltip;
    if (center == WorkspaceCenter.deploy) return '免密部署'.tr;
    final desktopSession = session.desktopSession;
    final networkStats =
        overrideNetworkStats ??
        (desktopSession is RdpNetworkSession
            ? desktopSession.latestNetworkStats
            : null);
    final title =
        '${session.title} · ${session.address} · '
        '${'@kind（@phase）'.trParams({'kind': session.kindLabel, 'phase': _groupPhase.labelFor(session.kind)})}';
    final networkLine =
        session.phase == SessionPhase.ready && networkStats != null
        ? rdpNetworkTooltip(networkStats)
        : null;
    if (widget.tabSessions.length < 2) {
      return networkLine == null ? title : '$title\n$networkLine';
    }
    return [
      title,
      ?networkLine,
      for (final pane in widget.tabSessions)
        '${pane.title} · ${pane.address} · ${pane.phase.labelFor(pane.kind)}',
    ].join('\n');
  }

  void _showTooltipLater() {
    _tooltipTimer?.cancel();
    _tooltipTimer = Timer(const Duration(milliseconds: 500), () {
      if (!mounted || _tooltipEntry != null) return;
      final overlay = Overlay.maybeOf(context);
      if (overlay == null) return;
      final screenWidth = MediaQuery.sizeOf(context).width;
      final render = context.findRenderObject();
      final alignRight =
          render is RenderBox &&
          render.hasSize &&
          render.localToGlobal(Offset.zero).dx + 260 > screenWidth - 8;
      final desktopSession = widget.session.desktopSession;
      final networkSession = desktopSession is RdpNetworkSession
          ? desktopSession
          : null;
      final entry = OverlayEntry(
        builder: (_) => Positioned(
          left: 0,
          top: 0,
          child: CompositedTransformFollower(
            link: _layerLink,
            targetAnchor: alignRight
                ? Alignment.bottomRight
                : Alignment.bottomLeft,
            followerAnchor: alignRight ? Alignment.topRight : Alignment.topLeft,
            offset: const Offset(0, 6),
            child: IgnorePointer(
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: math.max(120, screenWidth - 16),
                ),
                child: shadcn.TooltipContainer(
                  child: networkSession == null
                      ? Text(_tooltipText())
                      : StreamBuilder<RdpNetworkStats>(
                          initialData: networkSession.latestNetworkStats,
                          stream: networkSession.networkStats,
                          builder: (_, snapshot) =>
                              Text(_tooltipText(snapshot.data)),
                        ),
                ),
              ),
            ),
          ),
        ),
      );
      _tooltipEntry = entry;
      overlay.insert(entry);
    });
  }

  void _hideTooltip() {
    _tooltipTimer?.cancel();
    _tooltipTimer = null;
    _tooltipEntry?.remove();
    _tooltipEntry?.dispose();
    _tooltipEntry = null;
  }

  SessionPhase get _groupPhase {
    final group = widget.tabSessions.isEmpty
        ? [widget.session]
        : widget.tabSessions;
    if (group.any((item) => item.phase == SessionPhase.failed)) {
      return SessionPhase.failed;
    }
    return group.firstWhereOrNull((item) => item.phase.isBusy)?.phase ??
        group
            .firstWhereOrNull((item) => item.phase == SessionPhase.ready)
            ?.phase ??
        SessionPhase.closed;
  }

  bool _insideTab(Offset position) =>
      (Offset.zero & context.size!).contains(position);

  void _wheel(PointerSignalEvent event) {
    if (event is! PointerScrollEvent ||
        event.scrollDelta.dy == 0 ||
        event.scrollDelta.dx != 0) {
      return;
    }
    final position = Scrollable.maybeOf(
      context,
      axis: Axis.horizontal,
    )?.position;
    if (position == null ||
        !position.hasContentDimensions ||
        position.maxScrollExtent <= position.minScrollExtent) {
      return;
    }
    final delta = position.axisDirection == AxisDirection.left
        ? -event.scrollDelta.dy
        : event.scrollDelta.dy;
    GestureBinding.instance.pointerSignalResolver.register(
      event,
      (_) => position.pointerScroll(delta),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final session = widget.session;
    final tab = widget.tab;
    final center = session.center;
    return MouseRegion(
      onEnter: (_) {
        if (!_hovered) setState(() => _hovered = true);
      },
      onExit: (_) {
        _hideTooltip();
        if (_hovered) setState(() => _hovered = false);
      },
      child: Listener(
        behavior: HitTestBehavior.translucent,
        onPointerSignal: _wheel,
        onPointerDown: (event) {
          _hideTooltip();
          if (event.buttons == kMiddleMouseButton) {
            _middlePointer = event.pointer;
          }
        },
        onPointerMove: (event) {
          if (event.pointer == _middlePointer &&
              !_insideTab(event.localPosition)) {
            _middlePointer = null;
          }
        },
        onPointerUp: (event) {
          if (event.pointer == _middlePointer) {
            _middlePointer = null;
            if (!_insideTab(event.localPosition)) return;
            unawaited(
              requestSessionTabClose(Get.find<SessionController>(), [tab.id]),
            );
          }
        },
        onPointerCancel: (event) {
          if (event.pointer == _middlePointer) _middlePointer = null;
        },
        child: ConstrainedBox(
          constraints: const BoxConstraints(
            minWidth: AppTheme.sessionTabMinWidth,
          ),
          child: shadcn.Label(
            leading: center != null && center.available
                ? Obx(
                    () => AppIcon(
                      center.icon,
                      size: 14,
                      color: center.status().dot ?? StatusColors.closed,
                    ),
                  )
                : AppIcon(
                    session.sessionIcon,
                    size: 14,
                    color: session.kind.isToolPage
                        ? (widget.active
                              ? colors.foreground
                              : colors.mutedForeground)
                        : _groupPhase.statusColor,
                  ),
            trailing: Opacity(
              opacity: widget.active || _hovered ? 1.0 : 0.0,
              child: AppIconButton(
                key: ValueKey('session-tab-close-${tab.id}'),
                semanticLabel: '关闭标签'.tr,
                density: shadcn.ButtonDensity.compact,
                onPressed: () => requestSessionTabClose(
                  Get.find<SessionController>(),
                  [tab.id],
                ),
                icon: const AppIcon(AppIcons.x, size: 12),
              ),
            ),
            child: MouseRegion(
              onEnter: (_) => _showTooltipLater(),
              onExit: (_) => _hideTooltip(),
              child: CompositedTransformTarget(
                link: _layerLink,
                child: () {
                  final desktopSession = session.desktopSession;
                  final networkSession =
                      session.kind == SessionKind.remoteDesktop &&
                          session.phase == SessionPhase.ready &&
                          desktopSession is RdpNetworkSession
                      ? desktopSession
                      : null;
                  final displayTitle = _displayTitle(session);
                  final label = Text(
                    tab.sessionIds.length > 1
                        ? '$displayTitle · ${tab.sessionIds.length}'
                        : displayTitle,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: widget.active
                          ? colors.foreground
                          : colors.mutedForeground,
                    ),
                  );
                  if (networkSession == null) {
                    return ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 140),
                      child: label,
                    );
                  }
                  return ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 196),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Flexible(child: label),
                        RdpTabNetworkIndicator(session: networkSession),
                      ],
                    ),
                  );
                }(),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
