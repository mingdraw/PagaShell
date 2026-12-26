part of 'agent_workspace.dart';

/// 复用同一份对话和标签树。收起、放大及窄窗口避让都不关闭会话。
class _AiModeWorkspace extends StatefulWidget {
  const _AiModeWorkspace({
    required this.panelKey,
    required this.overHeader,
    required this.windowWidth,
    required this.fullscreen,
    required this.sidebar,
    required this.child,
    required this.onShowStatus,
  });

  final GlobalKey<AgentPanelState> panelKey;
  final ValueNotifier<bool> overHeader;
  final double windowWidth;
  final bool fullscreen;
  final Widget sidebar;
  final Widget child;
  final ValueChanged<String>? onShowStatus;

  @override
  State<_AiModeWorkspace> createState() => _AiModeWorkspaceState();
}

class _AiModeWorkspaceState extends State<_AiModeWorkspace> {
  final _settings = Get.find<SettingsController>();
  final _sessions = Get.find<SessionController>();
  final _agent = Get.find<AgentController>();
  // 远程桌面进出全屏时，保留分栏和对话位置。
  final _bodyKey = GlobalKey();
  late final StreamSubscription<WorkspaceSelection> _requests;
  late final Worker _selection;
  bool _resources = false;
  bool _open = false;
  bool _maximized = false;
  // 管理页覆盖工作区，退出时恢复进入前的会话、分栏和放大状态。
  Session? _page;
  String? _returnSessionId;
  // 已收起时，为拖放临时展开同一个左栏，返回对话后仍使用原偏好。
  bool _revealForDrop = false;

  static const _splitMin =
      AppTheme.aiChatMinWidth + AppTheme.agentMinWorkspaceWidth;
  bool get _compact => widget.windowWidth < _splitMin;
  bool get _exclusive =>
      widget.fullscreen || _page != null || (_open && _maximized);
  bool get _focused => _exclusive || (_open && _compact);
  bool get _noSidebarSpace =>
      widget.fullscreen ||
      (_page == null &&
          _open &&
          (_maximized ||
              widget.windowWidth < _splitMin + AppTheme.sidebarMinWidth));
  bool get _sidebarVisible =>
      !_noSidebarSpace &&
      (_settings.workspacePreferences.value.aiSidebarVisible || _revealForDrop);
  AgentPanelState? get _panel => widget.panelKey.currentState;

  @override
  void initState() {
    super.initState();
    _requests = _sessions.workspaceRequests.listen(_onSelection);
    _selection = ever(_agent.currentConversationId, _rememberConversation);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final id = _agent.currentConversationId.value;
      if (id != null) {
        _rememberConversation(id);
        return;
      }
      unawaited(
        _agent.restoreLastConversation(
          _settings.workspacePreferences.value.lastConversationId,
          canApply: () => mounted && _panel?.canRestoreConversation == true,
        ),
      );
    });
  }

  void _rememberConversation(String? id) {
    if (mounted && id != null) {
      _save(_settings.setWorkspacePreferences(lastConversationId: id));
    }
  }

  // 控制器按完整标签顺序选邻项。若选到了另一栏，继续向右找同栏标签，
  // 右侧没有时回退到左侧最近的一项。
  String? _adjacentAfterClose(String? selectedId, {required bool management}) {
    if (selectedId == null ||
        _sessions.sessionById(selectedId)?.isManagementPage == management) {
      return selectedId;
    }
    String? left;
    var onRight = false;
    for (final tab in _sessions.tabs) {
      final id = tab.selectedSessionId;
      if (id == selectedId) {
        onRight = true;
      } else if (_sessions.sessionById(id)?.isManagementPage == management) {
        if (onRight) return id;
        left = id;
      }
    }
    return left;
  }

  void _onSelection(WorkspaceSelection event) {
    if (!mounted) return;
    if (event.fromClose) {
      final inTools = _page != null;
      final next = _adjacentAfterClose(event.id, management: inTools);
      if (inTools && next == null) {
        _backFromPage();
        return;
      }
      if (next != event.id) _sessions.restoreWorkspaceSelection(next);
      if (!inTools) return;
    }
    if (widget.fullscreen) return;
    final target = _sessions.activeSession;
    if (target != null && target.isManagementPage) {
      setState(() {
        if (_page == null) _returnSessionId = event.previousId;
        _page = target;
        // 只在激活工具时切换，之后仍可手动查看对话或切换到其他工具。
        if (target.center
            case WorkspaceCenter.forward ||
                WorkspaceCenter.x11 ||
                WorkspaceCenter.proxy) {
          _resources = true;
          _revealForDrop =
              !_settings.workspacePreferences.value.aiSidebarVisible;
        }
      });
      return;
    }
    if (_page == null &&
        target != null &&
        target.phase == SessionPhase.connecting &&
        _panel?.attachingHost(target.host.id) == true) {
      return;
    }
    if (_open && _page == null) return;
    setState(() {
      _page = null;
      _returnSessionId = null;
      _revealForDrop = false;
      _open = true;
    });
  }

  void _restoreConnection(String? id) {
    final previous = id == null ? null : _sessions.sessionById(id);
    _sessions.restoreWorkspaceSelection(
      previous != null && !previous.isManagementPage
          ? previous.id
          : _sessions.connectionTabs.lastOrNull?.selectedSessionId,
    );
  }

  void _leavePage() {
    if (_page == null) return;
    _page = null;
    _revealForDrop = false;
    _restoreConnection(_returnSessionId);
    _returnSessionId = null;
  }

  void _backFromPage() {
    setState(() {
      _leavePage();
      // 放大或窄窗覆盖时返回的是连接工作区，保留左栏原来的选择。
      if (!_focused) _resources = false;
    });
    if (!_open) _panel?.focusInput();
  }

  void _selectChatTab() {
    setState(() {
      _leavePage();
      _resources = false;
      _maximized = false;
      if (_compact) _open = false;
    });
    _panel?.focusInput();
  }

  void _onConversationOpened() {
    if (_focused) _selectChatTab();
    _panel?.resetDraft();
  }

  Future<void> _startChat() async {
    if (!await confirmAgentChatSwitch(_agent) || !mounted) return;
    _agent.clear();
    _onConversationOpened();
  }

  @override
  void dispose() {
    _selection.dispose();
    unawaited(_requests.cancel());
    super.dispose();
  }

  void _showChat() {
    if (!mounted) return;
    setState(() {
      _leavePage();
      _open = false;
      _maximized = false;
    });
    _panel?.focusInput();
  }

  void _showWorkspace() {
    if (!mounted) return;
    setState(() {
      _leavePage();
      // 从标准模式的设置页切入 AI 后，首次展开应恢复连接而非打开设置。
      if (_sessions.activeSession?.isManagementPage == true) {
        _restoreConnection(null);
      }
      _open = true;
    });
  }

  Future<void> _showSidebar({bool? resources}) async {
    if (!mounted) return;
    setState(() {
      if (resources != null) _resources = resources;
      if (_noSidebarSpace) {
        _maximized = false;
        _open = false;
      }
    });
    // 在临时展开的资源树内搜索或定位服务，不改变用户的收起偏好。
    if (!_revealForDrop) {
      await _settings.setWorkspacePreferences(aiSidebarVisible: true);
    }
  }

  Future<void> _toggleSidebar() async {
    if (!_sidebarVisible) {
      await _showSidebar();
    } else if (_revealForDrop) {
      setState(() => _revealForDrop = false);
    } else {
      await _settings.setWorkspacePreferences(aiSidebarVisible: false);
    }
  }

  void _save(Future<void> operation) {
    unawaited(
      operation.catchError((Object _) {
        if (!mounted) return;
        setState(() {});
        AppNotice.error('保存失败，请重试');
      }),
    );
  }

  void _quote(String text) {
    if (_focused) _showChat();
    _panel?.quoteTerminalSelection(text);
    _panel?.focusInput();
  }

  void _reference(Session target) {
    if (!_agent.canReferenceSession(target)) return;
    if (_focused) _showChat();
    _panel?.attachSession(target);
    _panel?.focusInput();
  }

  void _showStatus(Session target) {
    if (!_agent.canReferenceSession(target)) return;
    _sessions.activate(target.id);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          !_open ||
          _sessions.activeSessionId.value != target.id ||
          !_agent.canReferenceSession(target)) {
        return;
      }
      widget.onShowStatus?.call(target.id);
    });
  }

  @override
  Widget build(BuildContext context) => Obx(() {
    final prefs = _settings.workspacePreferences.value;
    final visible = _sidebarVisible;
    final focused = _focused;
    // 窄窗口仍由同一条分隔线控制工作区的进出。只有独占页面需要移出分栏。
    final exclusive = _exclusive;
    final shown = _open || _page != null || widget.fullscreen;
    final pages = _sessions.managementTabs;
    final floatingTitle =
        pages.isNotEmpty && _agent.currentConversationId.value != null;
    final space =
        widget.windowWidth -
        (widget.fullscreen ? 0 : 2 * shadcn.Theme.of(context).scaling);
    const sideMin = AppTheme.sidebarMinWidth;
    const workMin = AppTheme.agentMinWorkspaceWidth;
    final contentMin = _page != null
        ? workMin
        : _open
        ? _splitMin
        : AppTheme.aiChatMinWidth;
    final sideLimit = (space - contentMin).clamp(
      sideMin,
      AppTheme.sidebarMaxWidth,
    );
    final side = prefs.aiSidebarWidth.clamp(sideMin, sideLimit);
    final remaining = space - (visible ? side : 0);
    final workMax = math.max(workMin, remaining - AppTheme.aiChatMinWidth);
    // 默认宽度按固定的侧栏基准计算。收起左栏只给对话腾出空间，避免右栏
    // 的列表重新排版或终端在动画中反复改变列数。
    final defaultWork =
        (space - AppTheme.sidebarWidth) * AppTheme.aiWorkspaceFraction;
    final work = (prefs.aiWorkspaceWidth ?? defaultWork).clamp(
      workMin,
      workMax,
    );
    // 拖动左栏时，右栏保持原宽，中央对话不能被挤到最小宽度以下。
    final sideMax = _open && !focused
        ? (space - work - AppTheme.aiChatMinWidth).clamp(side, sideLimit)
        : sideLimit;
    final window = context
        .dependOnInheritedWidgetOfExactType<WorkspaceVisibility>();
    // 收起时暂停采样，展开后仍遵守托盘和最小化状态。两种状态共用同一棵子树。
    final right = WorkspaceVisibility(
      notifier: shown
          ? window?.notifier ?? const AlwaysStoppedAnimation(true)
          : const AlwaysStoppedAnimation(false),
      child: WorkspaceHeaderInsets(
        insets: EdgeInsets.zero,
        child: widget.child,
      ),
    );
    final header = _header(context, visible);
    final body = Stack(
      key: _bodyKey,
      fit: StackFit.expand,
      children: [
        ExcludeFocus(
          excluding: exclusive,
          child: Offstage(
            offstage: exclusive,
            child: TickerMode(
              enabled: !exclusive,
              child: WorkspaceSideSplit(
                leading: false,
                overHeader: const AlwaysStoppedAnimation(false),
                visible: _open && !exclusive,
                fullscreen: widget.fullscreen,
                animate: !exclusive,
                slide: true,
                oppositeVisible: visible,
                overlay: _compact,
                minWidth: _compact ? space : workMin,
                width: _compact ? space : work,
                maxWidth: _compact ? space : workMax,
                onResizeEnd: (width) => _save(
                  _settings.setWorkspacePreferences(aiWorkspaceWidth: width),
                ),
                side: exclusive ? const SizedBox.shrink() : right,
                child: _ConversationSurface(
                  key: const ValueKey('ai-conversation'),
                  split: _open && !_compact,
                  welcome:
                      _agent.currentConversationId.value == null &&
                      _agent.project == null,
                  // 标签列表关闭了默认滚动条，不让它改变对话的滚动行为和阅读位置。
                  child: ScrollConfiguration(
                    behavior: ScrollConfiguration.of(context),
                    child: AgentPanel(
                      key: widget.panelKey,
                      floatingTitle: floatingTitle
                          ? _conversationTitle(floating: true)
                          : null,
                      onShowHistory: () =>
                          _save(_showSidebar(resources: false)),
                      onShowStatus: _showStatus,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        if (exclusive) right,
      ],
    );
    return AgentSidebarScope(
      sidebarHiddenForSpace: _noSidebarSpace,
      showSidebar: () => _showSidebar(resources: true),
      toggleSidebar: _toggleSidebar,
      showAgent: _showChat,
      showWorkspace: _showWorkspace,
      workspaceVisible: shown,
      onQuoteTerminalSelection: _quote,
      child: Stack(
        fit: StackFit.expand,
        children: [
          WorkspaceSideSplit(
            leading: true,
            overHeader: widget.overHeader,
            visible: visible,
            fullscreen: widget.fullscreen,
            animate: !exclusive || _page != null,
            slide: true,
            oppositeVisible: _open,
            minWidth: sideMin,
            width: side,
            maxWidth: sideMax,
            onResizeEnd: (width) =>
                _save(_settings.setWorkspacePreferences(aiSidebarWidth: width)),
            side: _navigation(context),
            child: widget.fullscreen
                ? body
                : _AiModeTabs(
                    pages: pages,
                    selectedId: _page?.id,
                    windowWidth: widget.windowWidth,
                    leadingWidth: header.leadingWidth,
                    trailingWidth: header.trailingWidth,
                    title: _conversationTitle(floating: false),
                    onChat: _selectChatTab,
                    child: body,
                  ),
          ),
          _HeaderMouseRegion(widget.overHeader),
          if (!widget.fullscreen) ...[
            Positioned(
              left: 0,
              top: 0,
              height: AppTheme.windowHeaderHeight,
              child: header.leading,
            ),
            Positioned(
              right: 0,
              top: 0,
              height: AppTheme.windowHeaderHeight,
              child: header.trailing,
            ),
          ],
        ],
      ),
    );
  });

  Widget _conversationTitle({required bool floating}) => _AiConversationTitle(
    agent: _agent,
    floating: floating,
    onNewChat: _startChat,
  );

  ({Widget leading, Widget trailing, double leadingWidth, double trailingWidth})
  _header(BuildContext context, bool visible) {
    final mac = shadcn.Theme.of(context).platform == TargetPlatform.macOS;
    final leading = WorkspaceHeaderActions();
    final trailing = WorkspaceHeaderTrailingActions();
    final page = _page;
    const button = AppTheme.windowToolbarButtonSize;
    final target = _open && page == null ? _sessions.activeSession : null;
    final reference = target != null && _agent.canReferenceSession(target);
    final zoom = _open && !_compact && page == null;
    final busy = _focused && _agent.busy.value;
    final busyWidth = widget.windowWidth < 950 ? button : 100.0;
    final workspaceLabel =
        (!_open
                ? '展开工作区'
                : _focused
                ? '返回对话'
                : '收起工作区')
            .tr;
    final sidebarLabel = (visible ? '隐藏侧边栏' : '显示侧边栏').tr;
    final resizeLabel = (_maximized ? '还原工作区' : '放大工作区').tr;
    return (
      leadingWidth:
          leading.width + button + (mac ? AppTheme.macWindowControlsWidth : 0),
      trailingWidth:
          trailing.width +
          button * (2 + (zoom ? 1 : 0) + (reference ? 1 : 0)) +
          (busy ? busyWidth : 0) +
          (mac
              ? AppTheme.macWindowToolbarRightInset
              : AppTheme.captionButtonWidth(context) * 3),
      leading: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (mac) const SizedBox(width: AppTheme.macWindowControlsWidth),
          WindowHeaderButton(
            child: AppIconButton(
              key: const ValueKey('sidebar-toggle'),
              semanticLabel: sidebarLabel,
              tooltip: sidebarLabel,
              onPressed: () => _save(_toggleSidebar()),
              icon: SidebarToggleIcon(visible: visible),
            ),
          ),
          leading,
        ],
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (reference)
            WindowHeaderButton(
              child: AppIconButton(
                key: const ValueKey('ai-reference-session'),
                semanticLabel: '引用到对话'.tr,
                tooltip: '引用到对话'.tr,
                icon: const AppIcon(AppIcons.link, size: 16),
                onPressed: () => _reference(target),
              ),
            ),
          if (busy)
            WindowDragBlocker(
              child: SizedBox(
                width: busyWidth,
                child: Obx(() {
                  final status = _agent.effectiveActivityPhase.label.tr;
                  return busyWidth == button
                      ? AppIconButton(
                          semanticLabel: status,
                          tooltip: status,
                          onPressed: _showChat,
                          icon: const AppIcon(AppIcons.bot, size: 16),
                        )
                      : shadcn.GhostButton(
                          size: shadcn.ButtonSize.small,
                          onPressed: _showChat,
                          child: Text(
                            status,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 12),
                          ),
                        );
                }),
              ),
            ),
          if (zoom)
            WindowHeaderButton(
              child: AppIconButton(
                key: const ValueKey('ai-workspace-maximize'),
                semanticLabel: resizeLabel,
                tooltip: resizeLabel,
                onPressed: () => setState(() => _maximized = !_maximized),
                icon: AppIcon(
                  _maximized ? AppIcons.minimize : AppIcons.maximize,
                  size: 16,
                ),
              ),
            ),
          trailing,
          const WindowHeaderButton(child: SettingsMenuButton()),
          if (page == null)
            WindowHeaderButton(
              child: AppIconButton(
                key: const ValueKey('ai-workspace-toggle'),
                semanticLabel: workspaceLabel,
                tooltip: workspaceLabel,
                onPressed: _open ? _showChat : _showWorkspace,
                icon: SidebarToggleIcon(visible: _open, right: true),
              ),
            )
          else
            const SizedBox(
              width: AppTheme.windowToolbarButtonSize,
              child: WindowDragArea(),
            ),
          if (mac)
            const SizedBox(width: AppTheme.macWindowToolbarRightInset)
          else
            const WindowDragBlocker(child: WindowButtons()),
        ],
      ),
    );
  }

  Widget _navigation(BuildContext context) {
    Widget section(bool resources, bool showIcon) {
      final selected = resources == _resources;
      final color = selected
          ? AppTheme.workbenchAccent(context)
          : AppTheme.workbenchSecondary(context);
      return Expanded(
        child: WorkbenchSectionTab(
          selected: selected,
          tabKey: ValueKey(resources ? 'ai-resources' : 'ai-conversations'),
          onPressed: () => setState(() => _resources = resources),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            spacing: 6,
            children: [
              if (showIcon)
                AppIcon(
                  resources ? AppIcons.server : AppIcons.bot,
                  size: AppTheme.sidebarIconSize,
                  color: color,
                ),
              Flexible(
                child: Text(
                  (resources ? '资源' : '对话').tr,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 13,
                    color: color,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }

    return ColoredBox(
      color: AppTheme.shellSidebar(context),
      child: Column(
        children: [
          const SizedBox(
            height: AppTheme.windowHeaderHeight,
            child: WindowDragArea(),
          ),
          Container(
            height: AppTheme.workbenchSectionHeight,
            margin: const EdgeInsets.symmetric(horizontal: 10),
            padding: const EdgeInsets.only(top: 4),
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(
                  color: AppTheme.workbenchSubtleBorder(context),
                ),
              ),
            ),
            child: LayoutBuilder(
              builder: (context, size) {
                final scale = MediaQuery.textScalerOf(context).scale(13) / 13;
                final showIcon = size.maxWidth >= 180 * scale;
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [section(false, showIcon), section(true, showIcon)],
                );
              },
            ),
          ),
          Expanded(
            key: const ValueKey('ai-sidebar-content'),
            child: IndexedStack(
              sizing: StackFit.expand,
              index: _resources ? 1 : 0,
              children: [
                ExcludeFocus(
                  excluding: _resources,
                  child: Obx(
                    () => _agent.project != null
                        ? Padding(
                            padding: const EdgeInsets.all(16),
                            child: Text('当前为临时项目对话，仅使用此项目已获准的工具。退出后清空对话。'.tr),
                          )
                        : AgentHistoryView(
                            agent: _agent,
                            pinned: true,
                            onBack: _selectChatTab,
                            onOpened: _onConversationOpened,
                            onCurrentDeleted: () => _panel?.resetDraft(),
                            onNewChat: _startChat,
                          ),
                  ),
                ),
                ExcludeFocus(excluding: !_resources, child: widget.sidebar),
              ],
            ),
          ),
          Obx(() {
            final count = _agent.selectableSessions.length;
            final secondary = AppTheme.workbenchSecondary(context);
            return Container(
              padding: const EdgeInsets.symmetric(vertical: 6),
              margin: const EdgeInsets.symmetric(horizontal: 10),
              decoration: BoxDecoration(
                border: Border(
                  top: BorderSide(
                    color: AppTheme.workbenchSubtleBorder(context),
                  ),
                ),
              ),
              child: AppListRow(
                key: const ValueKey('ai-connected'),
                minHeight: AppTheme.sidebarItemHeight,
                contentPadding: const EdgeInsets.symmetric(horizontal: 8),
                borderRadius: BorderRadius.circular(6),
                leading: AppIcon(
                  AppIcons.server,
                  size: AppTheme.sidebarIconSize,
                  color: count > 0
                      ? AppTheme.workbenchAccent(context)
                      : secondary,
                ),
                onTap: () => setState(() => _resources = true),
                title: Text(
                  '@count 个已连接会话'.trParams({'count': '$count'}),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                    color: count > 0 ? null : secondary,
                  ),
                ),
                trailing: AppIcon(
                  AppIcons.chevronRight,
                  size: 14,
                  color: secondary,
                ),
              ),
            );
          }),
        ],
      ),
    );
  }
}

/// 与工作台使用相同的页头渐变。进入对话后收起装饰线，避免在正文下叠图。
class _ConversationSurface extends StatelessWidget {
  const _ConversationSurface({
    required this.split,
    required this.welcome,
    required this.child,
    super.key,
  });

  final bool split;
  final bool welcome;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = shadcn.Theme.of(context);
    return DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        border: split
            ? Border(
                right: BorderSide(
                  color: theme.colorScheme.muted,
                  width: theme.scaling,
                ),
              )
            : null,
      ),
      child: CustomPaint(
        painter: WorkbenchBackground(context, showLines: welcome),
        child: child,
      ),
    );
  }
}
