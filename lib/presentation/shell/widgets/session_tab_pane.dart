import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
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

String? _centerTitle(Session session) => session.isFileWorkspace
    ? session.fileTransferTitle
    : session.kind.isToolPage
    ? session.kindLabel
    : session.center?.title.tr;

String _displayTitle(Session session) => session.x11Active
    ? 'X11 · ${session.title}'
    : session.kind == SessionKind.containerLogs
    ? '日志 · @title'.trParams({'title': session.title})
    : session.isLocalShell
    ? '本地终端'.tr
    : _centerTitle(session) ?? session.title;

String _sessionListLabel(Session session) =>
    session.x11Active ||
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
    this.connectionsOnly = false,
    this.onSelectChat,
    this.hideTabBar = false,
    this.onLocateService,
    super.key,
  }) : assert(!connectionsOnly || onSelectChat == null);

  final Map<String, Session> sessionsById;
  final List<SessionTab> tabs;
  final Map<String, SessionTab> tabsById;
  final String? activeId;
  final Widget child;
  final bool fullscreen;
  final bool connectionsOnly;

  /// AI 主窗口以对话为固定入口，管理标签和右侧连接分别排序、批量关闭。
  final VoidCallback? onSelectChat;
  bool get managementOnly => onSelectChat != null;
  final bool hideTabBar;
  final void Function(String id, bool gateway)? onLocateService;

  @override
  State<SessionTabPane> createState() => _SessionTabPaneState();
}

class _SessionTabPaneState extends State<SessionTabPane> {
  static const _scrollButtonSize = 24.0;
  static const _scrollControlsDockedRight = 4.0;
  static const _scrollControlsToolbarGap = 6.0;
  static const _scrollControlsListGap = 2.0;

  final _tabKeys = <String, GlobalKey>{};
  // TabPane 按对象身份识别拖动项，切换标签和刷新连接状态时保持包装对象稳定。
  final _tabItems = <String, shadcn.TabPaneData<String>>{};
  bool _revealScheduled = false;
  bool _revealImmediate = false;
  bool _ignoreSortFocus = false;
  bool _canScrollLeft = false;
  bool _canScrollRight = false;
  bool _hasTabOverflow = false;
  bool _scrollSyncScheduled = false;
  Object? _ignoredChildScroll;
  double _paneWidth = 0;
  EdgeInsets? _headerInsets;
  bool? _sidebarVisible;
  (TextScaler, Locale?)? _managementTypography;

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
    if (widget.tabs.isEmpty) {
      _hasTabOverflow = false;
      _canScrollLeft = false;
      _canScrollRight = false;
    }
    if (oldWidget.activeId != widget.activeId ||
        oldWidget.fullscreen != widget.fullscreen ||
        oldWidget.hideTabBar != widget.hideTabBar ||
        oldWidget.connectionsOnly != widget.connectionsOnly ||
        (tabsChanged &&
            !listEquals(
              oldWidget.tabsById.keys.toList(),
              widget.tabsById.keys.toList(),
            ))) {
      _scheduleReveal();
    } else if (tabsChanged) {
      _scheduleScrollSync();
    }
  }

  void _scheduleReveal({bool immediate = false}) {
    _revealImmediate = _revealImmediate || immediate;
    if (_revealScheduled) return;
    _revealScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _revealScheduled = false;
      final snap = _revealImmediate;
      _revealImmediate = false;
      if (mounted) _revealActiveTab(immediate: snap);
    });
  }

  void _scheduleScrollSync() {
    if (_scrollSyncScheduled) return;
    _scrollSyncScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scrollSyncScheduled = false;
      if (mounted) _syncScrollState();
    });
  }

  ScrollPosition? _tabScrollPosition() {
    for (final tab in widget.tabs) {
      final context = _tabKeys[tab.id]?.currentContext;
      if (context == null || !context.mounted) continue;
      final position = Scrollable.maybeOf(
        context,
        axis: Axis.horizontal,
      )?.position;
      if (position != null) return position;
    }
    return null;
  }

  bool _consumeTabListNotification(
    Notification notification,
    ScrollMetrics metrics,
  ) {
    if (identical(notification, _ignoredChildScroll)) {
      _ignoredChildScroll = null;
      return false;
    }
    return metrics.axis == Axis.horizontal;
  }

  void _syncScrollState([ScrollMetrics? metrics]) {
    final source = metrics ?? _tabScrollPosition();
    final bool overflow;
    final bool left;
    final bool right;
    if (source == null || !source.hasContentDimensions) {
      overflow = false;
      left = false;
      right = false;
    } else {
      overflow = source.maxScrollExtent - source.minScrollExtent > 0.5;
      left = overflow && source.pixels > source.minScrollExtent + 0.5;
      right = overflow && source.pixels < source.maxScrollExtent - 0.5;
    }
    if (_hasTabOverflow == overflow &&
        _canScrollLeft == left &&
        _canScrollRight == right) {
      return;
    }
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      _scheduleScrollSync();
      return;
    }
    if (mounted) {
      // TabPane 首次出现横向溢出时，FadeScroll 加入渐隐层并重新挂载列表。
      // 在新 ScrollPosition 上再次定位，避免刚打开的标签停在可视区外。
      if (overflow && !_hasTabOverflow) _scheduleReveal(immediate: true);
      setState(() {
        _hasTabOverflow = overflow;
        _canScrollLeft = left;
        _canScrollRight = right;
      });
    }
  }

  void _scrollTabsBy(int direction) {
    final position = _tabScrollPosition();
    if (position == null || !position.hasContentDimensions) return;
    final step = math.max(
      AppTheme.sessionTabMinWidth,
      position.viewportDimension * 0.65,
    );
    final target = (position.pixels + direction * step).clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    if ((target - position.pixels).abs() <= 0.5) return;
    unawaited(
      position.animateTo(
        target,
        duration: AppTheme.sessionTabScrollDuration,
        curve: Curves.easeOutCubic,
      ),
    );
  }

  Widget _buildScrollControls() => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      WindowDragBlocker(
        child: SizedBox.square(
          dimension: _scrollButtonSize,
          child: AppIconButton(
            key: ValueKey(
              widget.managementOnly
                  ? 'ai-page-scroll-left'
                  : 'session-tab-scroll-left',
            ),
            semanticLabel: '向左滚动标签'.tr,
            tooltip: '向左滚动标签'.tr,
            density: shadcn.ButtonDensity.compact,
            icon: const AppIcon(AppIcons.chevronLeft, size: 14),
            onPressed: _canScrollLeft ? () => _scrollTabsBy(-1) : null,
          ),
        ),
      ),
      WindowDragBlocker(
        child: SizedBox.square(
          dimension: _scrollButtonSize,
          child: AppIconButton(
            key: ValueKey(
              widget.managementOnly
                  ? 'ai-page-scroll-right'
                  : 'session-tab-scroll-right',
            ),
            semanticLabel: '向右滚动标签'.tr,
            tooltip: '向右滚动标签'.tr,
            density: shadcn.ButtonDensity.compact,
            icon: const AppIcon(AppIcons.chevronRight, size: 14),
            onPressed: _canScrollRight ? () => _scrollTabsBy(1) : null,
          ),
        ),
      ),
    ],
  );

  void _revealActiveTab({bool immediate = false}) {
    final activeIndex = widget.tabs.indexWhere(
      (tab) => tab.id == widget.activeId,
    );
    if (activeIndex < 0) {
      _syncScrollState();
      return;
    }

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
    if (tabContext == null) {
      _syncScrollState();
      return;
    }
    final tab = tabContext.findRenderObject();
    final position = Scrollable.maybeOf(
      tabContext,
      axis: Axis.horizontal,
    )?.position;
    if (tab is! RenderBox ||
        !tab.hasSize ||
        position == null ||
        !position.hasContentDimensions) {
      _syncScrollState(position);
      return;
    }
    final viewport = RenderAbstractViewport.maybeOf(tab);
    if (viewport == null) {
      _syncScrollState(position);
      return;
    }

    final theme = shadcn.Theme.of(context);
    final innerPadding = theme.density.baseContentPadding * 0.5 * theme.scaling;
    final start = viewport.getOffsetToReveal(tab, 0).offset;
    if (nearestIndex != activeIndex) {
      // TabPane 懒加载远处的标签，先根据已布局标签靠近，再精确定位。
      final extent =
          tab.size.width +
          innerPadding * 2 +
          theme.density.baseGap * theme.scaling;
      final target = (start + (activeIndex - nearestIndex) * extent).clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      );
      if ((target - position.pixels).abs() > 0.5) {
        position.jumpTo(target);
        _scheduleReveal(immediate: immediate);
      }
      _syncScrollState(position);
      return;
    }

    // 包含内部左右内边距与官方标签两侧伸出的圆角，已经完整可见时保持当前滚动位置。
    final radius = AppTheme.sessionPaneRadius(context);
    final leading = start - innerPadding - radius.bottomLeft.x;
    final trailing =
        viewport.getOffsetToReveal(tab, 1).offset +
        innerPadding +
        radius.bottomRight.x;
    final target =
        (trailing <= leading
                ? position.pixels.clamp(trailing, leading)
                : leading)
            .clamp(position.minScrollExtent, position.maxScrollExtent);
    if ((target - position.pixels).abs() > 0.5) {
      if (immediate) {
        position.jumpTo(target);
      } else {
        unawaited(
          position.animateTo(
            target,
            duration: AppTheme.sessionTabScrollDuration,
            curve: Curves.easeOutCubic,
          ),
        );
      }
    }
    _syncScrollState(position);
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
          // 管理标签按标题内容定宽，字号或语言变化也会移动当前标签。
          final typography = widget.managementOnly
              ? (
                  MediaQuery.textScalerOf(context),
                  Localizations.maybeLocaleOf(context),
                )
              : null;
          if (_paneWidth != constraints.maxWidth ||
              _headerInsets != headerInsets ||
              _sidebarVisible != sidebarVisible ||
              _managementTypography != typography) {
            _paneWidth = constraints.maxWidth;
            _headerInsets = headerInsets;
            _sidebarVisible = sidebarVisible;
            _managementTypography = typography;
            _scheduleReveal(immediate: true);
          }
          if (widget.fullscreen || widget.hideTabBar) return widget.child;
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
    final leading = WorkspaceHeaderActions();
    final trailingActions = WorkspaceHeaderTrailingActions();
    final hasAi = Get.isRegistered<AiSettingsController>();
    final trailingFixedCount = hasAi ? 2 : 1;
    return Stack(
      fit: StackFit.expand,
      children: [
        _buildPane(
          context,
          EdgeInsets.only(
            left: left + leading.width + (sidebarVisible ? 0 : buttonSize),
            right:
                toolbarRight +
                trailingFixedCount * buttonSize +
                trailingActions.width,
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
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (hasAi) const WindowHeaderButton(child: AgentToggleButton()),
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
  }

  Widget _buildPane(BuildContext context, EdgeInsets headerInsets) {
    final tabs = widget.tabs;
    final management = widget.managementOnly;
    final showHome =
        !widget.connectionsOnly && (!management || tabs.isNotEmpty);
    final allSessionsById = widget.sessionsById;
    final activeId = widget.activeId;
    final paneRadius = AppTheme.sessionPaneRadius(context);
    // 侧栏收起时，工具栏会伸入工作区。两段相接的圆角随避让宽度一起展开。
    final leftCurve = Radius.circular(
      math.min(headerInsets.left, paneRadius.bottomLeft.x),
    );
    final workbenchLeft = headerInsets.left + leftCurve.x;
    final theme = shadcn.Theme.of(context);
    final scaling = theme.scaling;
    final densityGap = theme.density.baseGap * scaling;
    final innerPadding = theme.density.baseContentPadding * 0.5 * scaling;
    final menuWidth = math.max(
      AppTheme.windowToolbarButtonSize,
      (16 + theme.density.baseContentPadding) * scaling,
    );
    final rightInset = math.max(paneRadius.bottomRight.x, headerInsets.right);
    final menuSlot = tabs.isEmpty ? 0.0 : menuWidth + densityGap * 0.25;
    // 窄窗配合最宽侧栏时，保留对话与菜单两个独立的命中区。
    final homeWidth = management
        ? (_paneWidth -
                  rightInset -
                  workbenchLeft -
                  menuSlot -
                  AppTheme.workbenchTabGap)
              .clamp(
                AppTheme.windowToolbarButtonSize,
                AppTheme.workbenchTabWidth,
              )
        : AppTheme.workbenchTabWidth;
    final workbenchEnd = showHome
        ? workbenchLeft + homeWidth + AppTheme.workbenchTabGap
        : paneRadius.bottomLeft.x;
    final leftLead = workbenchEnd + menuSlot;
    final usableWidth = math.max(0.0, _paneWidth - leftLead - rightInset);
    final listPadding = paneRadius.bottomLeft.x + paneRadius.bottomRight.x;
    final separators = tabs.length > 1 ? (tabs.length - 1) * densityGap : 0.0;
    final preferredOuterTab = AppTheme.sessionTabMinWidth + innerPadding * 2;
    final preferredTotal =
        tabs.length * preferredOuterTab + listPadding + separators;
    // 优先给固定入口和自适应标签留空间，空间紧张时自动收缩右侧拖窗空白。
    final minDragWidth = headerInsets.right == 0 || management
        ? 0.0
        : AppTheme.windowToolbarButtonSize;
    final dragWidth = tabs.isEmpty
        ? (management ? 0.0 : AppTheme.windowDragWidth)
        : (usableWidth - preferredTotal).clamp(
            minDragWidth,
            AppTheme.windowDragWidth,
          );
    final baseListViewport = math.max(0.0, usableWidth - dragWidth);
    final compactOuterTab =
        AppTheme.sessionTabCompactMinWidth + innerPadding * 2;
    final compactTotal =
        tabs.length * compactOuterTab + listPadding + separators;
    final hasRdpNetworkBadge =
        !management &&
        tabs.any((tab) {
          final s = allSessionsById[tab.selectedSessionId];
          return s != null &&
              s.kind == SessionKind.remoteDesktop &&
              s.phase == SessionPhase.ready &&
              s.desktopSession is RdpNetworkSession;
        });
    final overflowsBase = tabs.length > 1 && compactTotal > baseListViewport;
    const controlsWidth =
        2 * _scrollButtonSize +
        _scrollControlsToolbarGap +
        _scrollControlsListGap;
    final singleTabSpace = baseListViewport - listPadding - innerPadding * 2;
    final menuOnly =
        management &&
        singleTabSpace <
            AppTheme.sessionTabCompactMinWidth -
                AppTheme.windowToolbarButtonSize;
    final showScrollControls =
        tabs.length > 1 &&
        (!management ||
            singleTabSpace >=
                AppTheme.sessionTabCompactMinWidth + controlsWidth) &&
        (overflowsBase ||
            ((management || hasRdpNetworkBadge) && _hasTabOverflow));
    final scrollControlsRight =
        headerInsets.right +
        _scrollControlsDockedRight +
        math.min(
          _scrollControlsToolbarGap - _scrollControlsDockedRight,
          headerInsets.right,
        );

    final double tabMinWidth;
    final double tabMaxWidth;
    if (tabs.isEmpty) {
      tabMinWidth = AppTheme.sessionTabMinWidth;
      tabMaxWidth = AppTheme.sessionTabMaxWidth;
    } else if (management) {
      // 让短标题让出空白，长标题按实际内容扩展。始终为当前标签的关闭按钮留位。
      final available =
          singleTabSpace - (showScrollControls ? controlsWidth : 0);
      tabMaxWidth = available.clamp(0.0, AppTheme.sessionTabMaxWidth);
      tabMinWidth = math.min(
        tabMaxWidth,
        preferredTotal <= baseListViewport
            ? AppTheme.sessionTabMinWidth
            : AppTheme.sessionTabCompactMinWidth,
      );
    } else if (!overflowsBase) {
      final availablePerTab =
          (baseListViewport - listPadding - separators) / tabs.length -
          innerPadding * 2;
      if (tabs.length == 1 &&
          availablePerTab < AppTheme.sessionTabCompactMinWidth) {
        final single = math.max(48.0, availablePerTab);
        tabMinWidth = single;
        tabMaxWidth = single;
      } else {
        tabMinWidth = availablePerTab.clamp(
          AppTheme.sessionTabCompactMinWidth,
          AppTheme.sessionTabMinWidth,
        );
        tabMaxWidth = availablePerTab.clamp(
          tabMinWidth,
          AppTheme.sessionTabMaxWidth,
        );
      }
    } else {
      tabMinWidth = AppTheme.sessionTabCompactMinWidth;
      tabMaxWidth = AppTheme.sessionTabOverflowMaxWidth;
    }

    final controller = Get.find<SessionController>();
    final activeIndex = tabs.indexWhere((tab) => tab.id == activeId);
    return ColoredBox(
      color: AppTheme.shellSidebar(context),
      child: WindowDragRegion(
        height: AppTheme.windowHeaderHeight,
        child: _PaneWithWorkbenchTab(
          showWorkbench: showHome,
          homeWidth: homeWidth,
          onSelectChat: widget.onSelectChat,
          left: workbenchLeft,
          selected: activeId == null,
          radius: paneRadius.copyWith(bottomLeft: leftCurve),
          trailingOverlay: showScrollControls ? _buildScrollControls() : null,
          trailingOverlayRight: scrollControlsRight,
          child: NotificationListener<ScrollMetricsNotification>(
            onNotification: (notification) {
              if (_consumeTabListNotification(
                notification,
                notification.metrics,
              )) {
                _syncScrollState(notification.metrics);
              }
              return false;
            },
            child: NotificationListener<ScrollNotification>(
              onNotification: (notification) {
                if (_consumeTabListNotification(
                  notification,
                  notification.metrics,
                )) {
                  _syncScrollState(notification.metrics);
                }
                return false;
              },
              child: shadcn.TabPane<String>(
                barHeight: AppTheme.sessionTabBarHeight,
                border: BorderSide(
                  color: theme.colorScheme.muted,
                  width: 1 * scaling,
                ),
                borderRadius: activeId == null && showHome
                    ? paneRadius.copyWith(topLeft: leftCurve)
                    : paneRadius,
                items: [
                  if (!menuOnly)
                    for (final tab in tabs)
                      _tabItems.putIfAbsent(
                        tab.id,
                        () => shadcn.TabPaneData(tab.id),
                      ),
                ],
                // 首页固定在列表之外，-1 让所有可滚动标签都保持未选中。
                focused: menuOnly ? -1 : activeIndex,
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
                  final order = items.map((item) => item.data);
                  if (widget.connectionsOnly || management) {
                    // 仅替换当前栏里的标签，另一栏的连接或管理页保持原位。
                    final sorted = order.iterator;
                    controller.reorder([
                      for (final current in controller.tabs)
                        if (widget.tabsById.containsKey(current.id) &&
                            sorted.moveNext())
                          sorted.current
                        else
                          current.id,
                    ]);
                  } else {
                    controller.reorder(order);
                  }
                  _scheduleReveal();
                },
                backgroundColor: activeId == null
                    ? AppTheme.workbenchHeader(context)
                    : AppTheme.shellBackground(context),
                leading: [
                  // TabPane 在 leading 前已保留左下圆角的宽度。
                  SizedBox(width: workbenchEnd - paneRadius.bottomLeft.x),
                  if (tabs.isNotEmpty)
                    WindowDragBlocker(
                      child: AppMenuButton<String>(
                        key: management ? const ValueKey('ai-page-list') : null,
                        icon: const AppIcon(AppIcons.chevronDown, size: 16),
                        semanticLabel: (management ? '已打开的标签页' : '会话列表').tr,
                        tooltip: management ? '已打开的标签页'.tr : null,
                        selectedValue: activeId,
                        icons: {
                          if (management)
                            for (final tab in tabs)
                              tab.id: allSessionsById[tab.selectedSessionId]!
                                  .sessionIcon,
                        },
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
                  if (showScrollControls)
                    SizedBox(
                      width: math.max(
                        0.0,
                        scrollControlsRight +
                            _scrollButtonSize * 2 +
                            _scrollControlsListGap -
                            paneRadius.bottomRight.x,
                      ),
                      child: const WindowDragArea(),
                    )
                  else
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
                  final canTransfer = controller.canOpenFileTransfer(
                    session.id,
                  );
                  final canReconnect = controller.canReconnect(session.id);
                  final hasRightTabs = index < tabs.length - 1;
                  final isGlobalCenterTab = session.isManagementPage;
                  final isLogs = session.kind == SessionKind.containerLogs;
                  final isLocal = session.kind == SessionKind.localTerminal;
                  final hosts = isGlobalCenterTab || session.isFileWorkspace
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
                    if (!isGlobalCenterTab &&
                        !isLogs &&
                        session.address.isNotEmpty)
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
                  List<SessionTab> currentTabs() => management
                      ? controller.managementTabs
                      : widget.connectionsOnly
                      ? controller.connectionTabs
                      : controller.tabs;
                  void onTabAction(String action) {
                    switch (action) {
                      case 'new-session':
                        if (isLocal) {
                          unawaited(controller.openLocalTerminal());
                        } else {
                          unawaited(
                            duplicateSessionConnection(context, session),
                          );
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
                          Clipboard.setData(
                            ClipboardData(text: session.address),
                          ),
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
                        final remaining = currentTabs();
                        final currentIndex = remaining.indexWhere(
                          (item) => item.id == tab.id,
                        );
                        if (currentIndex >= 0 &&
                            currentIndex < remaining.length - 1) {
                          unawaited(
                            requestSessionTabClose(
                              controller,
                              remaining
                                  .sublist(currentIndex + 1)
                                  .map((other) => other.id),
                            ),
                          );
                        }
                      case 'close-others':
                        unawaited(
                          requestSessionTabClose(
                            controller,
                            currentTabs()
                                .where((other) => other.id != tab.id)
                                .map((other) => other.id),
                            keepSessionId: tab.id,
                          ),
                        );
                      case 'close-all':
                        unawaited(
                          requestSessionTabClose(
                            controller,
                            currentTabs().map((tab) => tab.id),
                          ),
                        );
                    }
                  }

                  final tabItem = shadcn.KeyedTabItem<String>(
                    key: tab.id,
                    child: SessionTabLabel(
                      key: management
                          ? ValueKey('ai-page-tab-${session.id}')
                          : null,
                      session: session,
                      tab: tab,
                      tabSessions: tabSessions,
                      active: index == activeIndex,
                      minWidth: tabMinWidth,
                      maxWidth: tabMaxWidth,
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
                          (session.kind.usesGatewayEndpoint ? '编辑网关' : '编辑服务')
                              .tr,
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
                              Scrollable.maybeOf(
                                    context,
                                    axis: Axis.horizontal,
                                  ) ==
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
                child: NotificationListener<ScrollMetricsNotification>(
                  onNotification: (notification) {
                    _ignoredChildScroll = notification;
                    return false;
                  },
                  child: NotificationListener<ScrollNotification>(
                    onNotification: (notification) {
                      _ignoredChildScroll = notification;
                      return false;
                    },
                    child: widget.child,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 将固定图标放在 TabPane 的圆角内边距之外，贴边部分也能点击。
class _PaneWithWorkbenchTab extends StatelessWidget {
  const _PaneWithWorkbenchTab({
    required this.showWorkbench,
    required this.homeWidth,
    required this.onSelectChat,
    required this.left,
    required this.selected,
    required this.radius,
    required this.child,
    this.trailingOverlay,
    this.trailingOverlayRight = 0,
  });

  final bool showWorkbench;
  final double homeWidth;
  final VoidCallback? onSelectChat;
  final double left;
  final bool selected;
  final BorderRadius radius;
  final Widget child;
  final Widget? trailingOverlay;
  final double trailingOverlayRight;

  @override
  Widget build(BuildContext context) {
    final chat = onSelectChat != null;
    return Stack(
      fit: StackFit.expand,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: AppTheme.sessionPaneTopMargin),
          child: child,
        ),
        if (trailingOverlay != null)
          Positioned(
            top: AppTheme.sessionPaneTopMargin,
            right: trailingOverlayRight,
            height: AppTheme.sessionTabBarHeight,
            child: Center(child: trailingOverlay!),
          ),
        if (showWorkbench)
          Positioned(
            top: AppTheme.sessionPaneTopMargin,
            left: left,
            width: homeWidth,
            child: WorkspaceHomeTab(
              buttonKey: ValueKey(chat ? 'ai-chat-tab' : 'open-workbench'),
              surfaceKey: ValueKey(
                chat ? 'ai-chat-tab-surface' : 'workbench-tab-surface',
              ),
              label: (chat ? '对话' : '工作区').tr,
              icon: chat ? AppIcons.bot : AppIcons.workbench,
              selected: selected,
              radius: radius,
              onPressed:
                  onSelectChat ?? Get.find<SessionController>().openWorkbench,
            ),
          ),
      ],
    );
  }
}

/// 工作区和 AI 对话共用的固定入口。左下角半径由侧栏与工具栏的重叠量决定。
class WorkspaceHomeTab extends StatelessWidget {
  const WorkspaceHomeTab({
    required this.buttonKey,
    required this.surfaceKey,
    required this.label,
    required this.icon,
    required this.selected,
    required this.radius,
    required this.onPressed,
    super.key,
  });

  final Key buttonKey;
  final Key surfaceKey;
  final String label;
  final AppIcons icon;
  final bool selected;
  final BorderRadius radius;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final theme = shadcn.Theme.of(context);
    final colors = theme.colorScheme;
    return WindowDragBlocker(
      child: Semantics(
        label: label,
        button: true,
        selected: selected,
        child: shadcn.Clickable(
          key: buttonKey,
          disableHoverEffect: true,
          disableTransition: true,
          mouseCursor: const WidgetStatePropertyAll(SystemMouseCursors.click),
          onPressed: onPressed,
          child: CustomPaint(
            key: surfaceKey,
            painter: selected
                ? WorkspaceTabPainter(
                    background: AppTheme.workbenchHeader(context),
                    border: colors.muted,
                    borderWidth: theme.scaling,
                    radius: radius,
                  )
                : null,
            child: SizedBox(
              width: AppTheme.workbenchTabWidth,
              height: AppTheme.sessionTabBarHeight,
              child: Center(
                child: AppIcon(
                  icon,
                  size: 16,
                  color: selected ? colors.foreground : colors.mutedForeground,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 贴边时左侧描边与内容框共线，右侧沿用 TabPane 的外弧。
class WorkspaceTabPainter extends CustomPainter {
  const WorkspaceTabPainter({
    required this.background,
    required this.border,
    required this.borderWidth,
    required this.radius,
  });

  final Color background;
  final Color border;
  final double borderWidth;
  final BorderRadius radius;

  @override
  void paint(Canvas canvas, Size size) {
    final stroke = borderWidth;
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
  bool shouldRepaint(WorkspaceTabPainter oldDelegate) =>
      background != oldDelegate.background ||
      border != oldDelegate.border ||
      borderWidth != oldDelegate.borderWidth ||
      radius != oldDelegate.radius;
}

/// 两种模式共享标签的状态图标、提示、中键关闭与运行中任务确认。
class SessionTabLabel extends StatefulWidget {
  const SessionTabLabel({
    required this.session,
    required this.tab,
    required this.tabSessions,
    required this.active,
    required this.minWidth,
    required this.maxWidth,
    super.key,
  });

  final Session session;
  final SessionTab tab;
  final List<Session> tabSessions;
  final bool active;
  final double minWidth;
  final double maxWidth;

  @override
  State<SessionTabLabel> createState() => _SessionTabState();
}

class _SessionTabState extends State<SessionTabLabel> {
  final _layerLink = LayerLink();
  OverlayEntry? _tooltipEntry;
  Timer? _tooltipTimer;
  bool _hovered = false;
  int? _middlePointer;

  @override
  void didUpdateWidget(covariant SessionTabLabel oldWidget) {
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
    if (widget.session.isFileWorkspace) return widget.session.fileTransferTitle;
    if (widget.session.kind == SessionKind.settings) return '应用设置'.tr;
    if (widget.session.kind.isToolPage && widget.session.center == null) {
      return widget.session.kindLabel;
    }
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
        '${_displayTitle(session)} · ${session.address} · '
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
        '${_displayTitle(pane)} · ${pane.address} · ${pane.phase.labelFor(pane.kind)}',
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
        builder: (context) => Positioned(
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
                child: AppTheme.tooltip(
                  context,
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
    final theme = shadcn.Theme.of(context);
    final colors = theme.colorScheme;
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
        child: () {
          final desktopSession = session.desktopSession;
          final networkSession =
              session.kind == SessionKind.remoteDesktop &&
                  session.phase == SessionPhase.ready &&
                  desktopSession is RdpNetworkSession
              ? desktopSession
              : null;
          final effectiveMaxWidth = networkSession != null
              ? math.max(widget.maxWidth, AppTheme.sessionTabRdpMinMaxWidth)
              : widget.maxWidth;
          final effectiveMinWidth = math.min(
            widget.minWidth,
            effectiveMaxWidth,
          );
          final displayTitle = _displayTitle(session);
          final label = Text(
            tab.sessionIds.length > 1
                ? '$displayTitle · ${tab.sessionIds.length}'
                : displayTitle,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: widget.active ? colors.foreground : colors.mutedForeground,
            ),
          );
          return ConstrainedBox(
            constraints: BoxConstraints(
              minWidth: effectiveMinWidth,
              maxWidth: effectiveMaxWidth,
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
                      color:
                          session.kind.isToolPage ||
                              (session.isFileWorkspace &&
                                  session.fileEndpoints?.right == null)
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
                  child: networkSession == null
                      ? label
                      : Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Flexible(child: label),
                            RdpTabNetworkIndicator(session: networkSession),
                          ],
                        ),
                ),
              ),
            ),
          );
        }(),
      ),
    );
  }
}
