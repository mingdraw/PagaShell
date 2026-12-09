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
import '../../../application/forward/global_port_forward_controller.dart';
import '../../../application/identities/public_key_deploy_controller.dart';
import '../../../application/proxy/global_dynamic_proxy_controller.dart';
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
import 'settings_menu_button.dart';
import 'window_controls.dart';
import 'workspace_header_actions.dart';

String _sessionKindLabel(SessionKind kind) => switch (kind) {
  SessionKind.terminal => '终端'.tr,
  SessionKind.localTerminal => '本地终端'.tr,
  SessionKind.containerTerminal => '容器终端'.tr,
  SessionKind.containerLogs => '容器日志'.tr,
  SessionKind.fileTransfer => '文件传输'.tr,
  SessionKind.portForward => '端口转发'.tr,
  SessionKind.dynamicProxy => '动态代理'.tr,
  SessionKind.publicKeyDeploy => '公钥部署'.tr,
  SessionKind.remoteDesktop => '远程桌面'.tr,
  SessionKind.settings => '设置'.tr,
};

String? _centerTitle(Session session) => switch (session.id) {
  SessionController.globalPortForwardSessionId => '端口转发'.tr,
  SessionController.globalDynamicProxySessionId => '动态代理'.tr,
  SessionController.globalPublicKeyDeploySessionId => '公钥部署'.tr,
  SessionController.settingsSessionId => '设置'.tr,
  _ => session.kind == SessionKind.publicKeyDeploy ? '公钥部署'.tr : null,
};

String _displayTitle(Session session) =>
    session.kind == SessionKind.containerLogs
    ? '日志 · @title'.trParams({'title': session.title})
    : session.kind == SessionKind.localTerminal
    ? '本地终端'.tr
    : _centerTitle(session) ?? session.title;

String _sessionListLabel(Session session) =>
    session.kind == SessionKind.containerLogs ||
        session.kind == SessionKind.localTerminal
    ? _displayTitle(session)
    : _centerTitle(session) ??
          '${session.title} · ${_sessionKindLabel(session.kind)}';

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
  double? _paneWidth;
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
      () => _layoutPane(sidebarVisible: settings.sidebarVisible.value),
    );
  }

  Widget _layoutPane({EdgeInsets? headerInsets, bool sidebarVisible = false}) =>
      LayoutBuilder(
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
              ? _buildStandalonePane(context, sidebarVisible)
              : _buildPane(context, headerInsets);
        },
      );

  Widget _buildStandalonePane(BuildContext context, bool sidebarVisible) {
    final isMac = shadcn.Theme.of(context).platform == TargetPlatform.macOS;
    const buttonSize = AppTheme.windowToolbarButtonSize;
    final left = isMac && !sidebarVisible
        ? AppTheme.macWindowControlsWidth
        : 0.0;
    final toolbarRight = isMac
        ? AppTheme.macWindowToolbarRightInset
        : AppTheme.captionButtonWidth(context) * 3;
    final actions = _trailingHeaderActions();
    return Stack(
      fit: StackFit.expand,
      children: [
        _buildPane(
          context,
          EdgeInsets.only(
            left:
                left +
                WorkspaceHeaderActions.width +
                (sidebarVisible ? 0 : buttonSize),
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
              const WorkspaceHeaderActions(),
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
    final controller = Get.find<SessionController>();
    final activeIndex = tabs.indexWhere((tab) => tab.id == activeId);
    return ColoredBox(
      color: AppTheme.sidebar(context),
      child: WindowDragRegion(
        height: AppTheme.windowHeaderHeight,
        child: Padding(
          padding: const EdgeInsets.only(top: AppTheme.sessionPaneTopMargin),
          child: shadcn.TabPane<String>(
            barHeight: AppTheme.sessionTabBarHeight,
            borderRadius: paneRadius,
            items: [
              for (final tab in tabs)
                _tabItems.putIfAbsent(tab.id, () => shadcn.TabPaneData(tab.id)),
            ],
            focused: activeIndex < 0 ? 0 : activeIndex,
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
            backgroundColor: AppTheme.background(context),
            leading: [
              SizedBox(
                width: math.max(0, headerInsets.left - paneRadius.bottomLeft.x),
              ),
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
                child: const SizedBox(
                  width: AppTheme.windowDragWidth,
                  child: WindowDragArea(),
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
                  session.kind == SessionKind.localTerminal;
              final canTransfer = controller.canOpenFileTransfer(session.id);
              final canReconnect = controller.canReconnect(session.id);
              final hasRightTabs = index < tabs.length - 1;
              final isGlobalCenterTab =
                  session.id == SessionController.globalDynamicProxySessionId ||
                  session.id == SessionController.globalPortForwardSessionId ||
                  session.id ==
                      SessionController.globalPublicKeyDeploySessionId ||
                  session.kind == SessionKind.publicKeyDeploy ||
                  session.kind == SessionKind.settings;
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
                  ('new-session', (isLocal ? '打开本地终端' : '新建会话').tr),
                if (canTransfer) ('open-transfer', '文件传输'.tr),
                if (canReconnect)
                  (
                    'reconnect',
                    (isLocal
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
                                saved: hosts.hosts.any(
                                  (h) => h.id == session.host.id,
                                ),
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

  bool get _isGlobalProxyTab =>
      widget.session.id == SessionController.globalDynamicProxySessionId;

  bool get _isGlobalForwardTab =>
      widget.session.id == SessionController.globalPortForwardSessionId;

  bool get _isGlobalPublicKeyDeployTab =>
      widget.session.id == SessionController.globalPublicKeyDeploySessionId ||
      widget.session.kind == SessionKind.publicKeyDeploy;

  String _tooltipText([RdpNetworkStats? overrideNetworkStats]) {
    if (widget.session.kind == SessionKind.settings) return '应用设置'.tr;
    if (widget.session.kind == SessionKind.localTerminal) {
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
    if (_isGlobalForwardTab &&
        Get.isRegistered<GlobalPortForwardController>()) {
      final global = Get.find<GlobalPortForwardController>();
      final running = global.runningServiceCount;
      if (running > 0) {
        return '端口转发：运行中 · @services 服务 · @mappings 映射'.trParams({
          'services': '$running',
          'mappings': '${global.runningMappingCount}',
        });
      }
      if (global.busyServiceCount > 0) return '端口转发：连接中'.tr;
      if (global.failedServiceCount > 0) return '端口转发：连接异常'.tr;
      return '端口转发：未运行'.tr;
    }
    if (_isGlobalPublicKeyDeployTab) {
      if (Get.isRegistered<PublicKeyDeployController>()) {
        final deploy = Get.find<PublicKeyDeployController>();
        if (deploy.isDeploying.value) {
          final total = deploy.totalRunTargetCount;
          if (total > 0) {
            return '公钥部署：部署中 · @done/@total'.trParams({
              'done': '${deploy.completedRunTargetCount}',
              'total': '$total',
            });
          }
          return '公钥部署：部署中'.tr;
        }
        if (deploy.hasActiveRunResults) {
          final failed = deploy.failedRunTargetCount;
          if (failed > 0) {
            return '公钥部署：部分失败 · @failed 失败'.trParams({'failed': '$failed'});
          }
          final cancelled = deploy.cancelledRunTargetCount;
          final ok = deploy.succeededRunTargetCount;
          if (cancelled > 0) {
            return '公钥部署：已取消 · @ok/@total 成功'.trParams({
              'ok': '$ok',
              'total': '${deploy.totalRunTargetCount}',
            });
          }
          return '公钥部署：已完成 · @ok 成功'.trParams({'ok': '$ok'});
        }
      }
      return '公钥部署'.tr;
    }
    if (_isGlobalProxyTab && Get.isRegistered<GlobalDynamicProxyController>()) {
      final global = Get.find<GlobalDynamicProxyController>();
      if (global.needsRestoreCleanup) return '动态代理：待恢复'.tr;
      return switch (global.phase.value) {
        GlobalProxyPhase.stopped => '动态代理：未运行'.tr,
        GlobalProxyPhase.starting => '动态代理：正在启动'.tr,
        GlobalProxyPhase.stopping => '动态代理：正在停止'.tr,
        GlobalProxyPhase.running => () {
          final tags = <String>[
            '@count 网关'.trParams({'count': '${global.connectedGatewayCount}'}),
            if (global.systemProxyActive) '系统代理'.tr,
            if (global.tunActive) '虚拟网卡'.tr,
          ];
          return '动态代理：运行中 · @tags'.trParams({'tags': tags.join(' · ')});
        }(),
      };
    }
    final session = widget.session;
    final desktopSession = session.desktopSession;
    final networkStats =
        overrideNetworkStats ??
        (desktopSession is RdpNetworkSession
            ? desktopSession.latestNetworkStats
            : null);
    final title =
        '${session.title} · ${session.address} · '
        '${'@kind（@phase）'.trParams({'kind': _sessionKindLabel(session.kind), 'phase': _phaseLabel(session.kind, _groupPhase)})}';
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
        '${pane.title} · ${pane.address} · ${_phaseLabel(pane.kind, pane.phase)}',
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

  Color get _statusColor {
    if (_isGlobalForwardTab &&
        Get.isRegistered<GlobalPortForwardController>()) {
      final global = Get.find<GlobalPortForwardController>();
      if (global.failedServiceCount > 0 && global.runningServiceCount == 0) {
        return StatusColors.failed;
      }
      if (global.busyServiceCount > 0 || global.errorPortServiceCount > 0) {
        return StatusColors.connecting;
      }
      return global.runningServiceCount > 0
          ? StatusColors.ready
          : StatusColors.closed;
    }
    if (_isGlobalPublicKeyDeployTab &&
        Get.isRegistered<PublicKeyDeployController>()) {
      final deploy = Get.find<PublicKeyDeployController>();
      if (deploy.isDeploying.value) return StatusColors.connecting;
      if (deploy.hasActiveRunResults) {
        if (deploy.failedRunTargetCount > 0) return StatusColors.failed;
        if (deploy.succeededRunTargetCount > 0 &&
            deploy.cancelledRunTargetCount == 0) {
          return StatusColors.ready;
        }
      }
      return StatusColors.closed;
    }
    if (widget.session.id == SessionController.globalDynamicProxySessionId &&
        Get.isRegistered<GlobalDynamicProxyController>()) {
      final global = Get.find<GlobalDynamicProxyController>();
      if (global.needsRestoreCleanup) return StatusColors.failed;
      return switch (global.phase.value) {
        GlobalProxyPhase.running =>
          global.failedGatewayCount > 0
              ? StatusColors.connecting
              : StatusColors.ready,
        GlobalProxyPhase.starting ||
        GlobalProxyPhase.stopping => StatusColors.connecting,
        GlobalProxyPhase.stopped => StatusColors.closed,
      };
    }
    return switch (_groupPhase) {
      SessionPhase.failed => StatusColors.failed,
      SessionPhase.ready => StatusColors.ready,
      SessionPhase.closed => StatusColors.closed,
      _ => StatusColors.connecting,
    };
  }

  String _phaseLabel(SessionKind kind, SessionPhase phase) => switch (phase) {
    SessionPhase.ready => '已连接'.tr,
    SessionPhase.failed => '失败'.tr,
    SessionPhase.closed => (kind.usesGatewayEndpoint ? '未启用' : '已断开').tr,
    SessionPhase.stopping => '正在停止'.tr,
    SessionPhase.hostKeyPending => '等待确认主机指纹'.tr,
    SessionPhase.authenticating => '正在认证'.tr,
    SessionPhase.credentialsPending => '等待输入密码'.tr,
    SessionPhase.reconnecting => '正在重新连接'.tr,
    _ => '正在连接'.tr,
  };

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
            leading:
                _isGlobalForwardTab &&
                    Get.isRegistered<GlobalPortForwardController>()
                ? Obx(() {
                    final global = Get.find<GlobalPortForwardController>();
                    global.config.value;
                    global.serviceRuntimes.length;
                    for (final runtime in global.serviceRuntimes.values) {
                      runtime.phase;
                      runtime.hasPortLevelError;
                    }
                    return AppIcon(
                      AppIcons.arrowLeftRight,
                      size: 14,
                      color: _statusColor,
                    );
                  })
                : _isGlobalProxyTab &&
                      Get.isRegistered<GlobalDynamicProxyController>()
                ? Obx(() {
                    final global = Get.find<GlobalDynamicProxyController>();
                    // 订阅各运行状态，确保标签图标颜色随全局代理状态实时更新。
                    global.phase.value;
                    global.systemProxyPhase.value;
                    global.tunPhase.value;
                    global.gatewayRuntimes.length;
                    for (final runtime in global.gatewayRuntimes.values) {
                      runtime.phase;
                    }
                    return AppIcon(
                      AppIcons.proxy,
                      size: 14,
                      color: _statusColor,
                    );
                  })
                : _isGlobalPublicKeyDeployTab &&
                      Get.isRegistered<PublicKeyDeployController>()
                ? Obx(() {
                    final deploy = Get.find<PublicKeyDeployController>();
                    deploy.isDeploying.value;
                    deploy.activeRunTargetIds.length;
                    deploy.activeRunResults.length;
                    return AppIcon(
                      AppIcons.shieldKey,
                      size: 14,
                      color: _statusColor,
                    );
                  })
                : AppIcon(
                    switch (session.kind) {
                      SessionKind.fileTransfer => AppIcons.folderOpen,
                      SessionKind.portForward => AppIcons.arrowLeftRight,
                      SessionKind.dynamicProxy => AppIcons.proxy,
                      SessionKind.publicKeyDeploy => AppIcons.shieldKey,
                      SessionKind.terminal ||
                      SessionKind.localTerminal => AppIcons.terminal,
                      SessionKind.containerTerminal => AppIcons.container,
                      SessionKind.containerLogs => AppIcons.fileText,
                      SessionKind.settings => AppIcons.settings,
                      SessionKind.remoteDesktop => AppIcons.forServiceType(
                        session.host.serviceType,
                      ),
                    },
                    size: 14,
                    color: session.kind == SessionKind.settings
                        ? (widget.active
                              ? colors.foreground
                              : colors.mutedForeground)
                        : _statusColor,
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
