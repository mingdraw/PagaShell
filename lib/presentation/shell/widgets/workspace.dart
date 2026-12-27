import 'dart:async';

import 'package:flutter/rendering.dart' show RenderOffstage;
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../../application/projects/code_projects_controller.dart';
import '../../../application/session/recording_library.dart';
import '../../../application/session/session.dart';
import '../../../application/session/session_controller.dart';
import '../../../application/session/session_layout.dart';
import '../../../application/settings/app_shortcuts.dart';
import '../../../domain/repositories/local_file_repository.dart';
import '../../components/app_copy_button.dart';
import '../../components/app_icon.dart';
import '../../components/app_icon_button.dart';
import '../../forward/port_forward_center_panel.dart';
import '../../forward/x11_forward_center_panel.dart';
import '../../hosts/host_edit_dialog.dart';
import '../../identities/public_key_deploy_center_panel.dart';
import '../../localization/app_translations.dart';
import '../../projects/project_center.dart';
import '../../proxy/dynamic_proxy_center_panel.dart';
import '../../proxy/dynamic_proxy_panel.dart';
import '../../rdp/rdp_certificate_prompt.dart';
import '../../rdp/rdp_desktop_panel.dart';
import '../../rdp/rdp_fullscreen_scope.dart';
import '../../settings/settings_page.dart';
import '../../sftp/sftp_panel.dart';
import '../../ssh/host_key_confirmation.dart';
import '../../terminal/app_terminal_view.dart';
import '../../terminal/docker_logs_panel.dart';
import '../../terminal/terminal_pane_zoom_intent.dart';
import '../../terminal/terminal_recording.dart';
import '../../terminal/terminal_tab_workspace.dart';
import '../../theme/app_theme.dart';
import '../../workbench/workbench_page.dart';
import '../agent_sidebar_scope.dart';
import '../connect_flow.dart';
import '../session_close_confirmation.dart';
import '../session_presentation.dart';
import 'session_tab_pane.dart';
import 'workspace_side_split.dart';

/// 主工作区：会话标签与内容。
///
/// 会话视图按 ID 常驻挂载，切换和排序均保留终端、目录与滚动状态。
class const Workspace({
  super.key,
  final void Function(String id, bool gateway)? onLocateService,
}) extends StatefulWidget {
  @override
  State<Workspace> createState() => WorkspaceState();
}

typedef _TerminalPlacement = ({String tabId, bool split, bool zoomed});

class WorkspaceState extends State<Workspace> {
  // Move the same content subtree out of TabPane in full screen. Native
  // sessions, frame subscriptions and decoded surfaces keep their lifetime.
  final _contentKey = GlobalKey();

  // 按会话缓存视图实例。外层 Obx 订阅整个会话列表，任一标签变化都会重跑；
  // 会话快照与激活状态都没变时返回同一个 widget 实例，Flutter 会跳过该子树，
  // 避免后台终端、SFTP 目录与代理面板随别的标签一起重建。
  final _views = <String, ({_SessionView content, TickerMode pane})>{};
  final _tabViews = <String, _WorkspaceOffstage>{};

  void _focusTerminal(String sessionId, {bool reveal = false}) =>
      _views[sessionId]?.content.terminalHostKey.currentState?.focusTerminal(
        reveal: reveal,
      );

  void showServerStatus(String sessionId) {
    final target = _views[sessionId]?.content.terminalHostKey.currentContext;
    if (target != null) {
      Actions.maybeInvoke(
        target,
        const TerminalToolIntent(AppShortcut.serverStatus, ensureOpen: true),
      );
    }
  }

  Widget _viewFor(
    Session session, {
    required bool visible,
    required bool active,
    _TerminalPlacement? placement,
  }) {
    final cached = _views[session.id];
    // 后台连接失败时等窗格可见再创建错误页，已展示的错误页保留滚动位置。
    if (!visible &&
        session.phase == SessionPhase.failed &&
        session.kind.isInteractiveTerminal &&
        session.terminal == null &&
        (cached == null || cached.content.session.phase.isBusy)) {
      _views.remove(session.id);
      return const SizedBox.shrink();
    }
    final previous = cached?.content;
    if (cached != null &&
        identical(cached.content.session, session) &&
        cached.pane.enabled == visible &&
        cached.content.active == active &&
        cached.content.placement == placement) {
      return cached.pane;
    }
    final content = _SessionView(
      session: session,
      active: active,
      placement: placement,
      terminalHostKey:
          previous?.terminalHostKey ?? GlobalKey<_TerminalHostState>(),
    );
    // 当前标签内所有可见窗格都要同步 PTY 尺寸，仅选中窗格接收输入。
    final pane = TickerMode(
      key: cached?.pane.key ?? GlobalKey(),
      enabled: visible,
      child: ExcludeFocus(excluding: !active, child: content),
    );
    _views[session.id] = (content: content, pane: pane);
    return pane;
  }

  Widget _tabView(SessionTab tab, Map<String, Session> byId, bool active) {
    final cached = _tabViews[tab.id];
    if (cached != null &&
        cached.offstage == !active &&
        cached.tab.layout == tab.layout &&
        cached.tab.selectedSessionId == tab.selectedSessionId &&
        cached.sessions.every((s) => identical(s, byId[s.id]))) {
      return cached;
    }
    final sessions = [for (final id in tab.sessionIds) byId[id]!];
    return _tabViews[tab.id] = _WorkspaceOffstage(
      tab: tab,
      sessions: sessions,
      offstage: !active,
      child: sessions.first.kind.isInteractiveTerminal
          ? TerminalTabWorkspace(
              tab: tab,
              sessions: sessions,
              active: active,
              onFocusSession: _focusTerminal,
              paneBuilder: (session, selected, zoomed) => _viewFor(
                session,
                visible: active,
                active: active && selected,
                placement: (
                  tabId: tab.id,
                  split: sessions.length > 1,
                  zoomed: zoomed,
                ),
              ),
            )
          : _viewFor(sessions.single, visible: active, active: active),
    );
  }

  @override
  Widget build(BuildContext context) {
    final controller = Get.find<SessionController>();
    final fullscreen = RdpFullscreenScope.maybeOf(context)?.fullscreen ?? false;
    final scope = AgentSidebarScope.maybeOf(context);
    final visible =
        (scope?.workspaceVisible ?? true) ||
        WorkspaceSideSplit.isClosing(context);
    final ai = scope?.isAiMode ?? false;
    return ColoredBox(
      color: AppTheme.shellBackground(context),
      child: Obx(() {
        final sessions = controller.sessions.toList(growable: false);
        final tabs = controller.tabs;
        final activeId = controller.activeTabId;

        final sessionsById = {
          for (final session in sessions) session.id: session,
        };
        // 会话数量不变时也可能发生替换，始终按 ID 清理已关闭会话的缓存。
        _views.removeWhere((id, _) => !sessionsById.containsKey(id));
        final tabsById = {for (final tab in tabs) tab.id: tab};
        _tabViews.removeWhere((id, _) => !tabsById.containsKey(id));

        // 只过滤标签栏。所有页面仍在同一个内容容器里保活，切换时不重建连接。
        final shownTabs = ai ? controller.connectionTabs : tabs;
        final management =
            ai && controller.activeSession?.isManagementPage == true;
        return RdpCertificatePrompts(
          sessions: sessions,
          controller: controller,
          child: SessionTabPane(
            sessionsById: sessionsById,
            tabs: shownTabs,
            tabsById: ai
                ? {for (final tab in shownTabs) tab.id: tab}
                : tabsById,
            connectionsOnly: ai,
            hideTabBar: management || (ai && shownTabs.isEmpty),
            activeId: activeId,
            fullscreen: fullscreen,
            onLocateService: widget.onLocateService,
            child: KeyedSubtree(
              key: _contentKey,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  WorkbenchPage(active: !ai && visible && activeId == null),
                  if (ai && visible && activeId == null)
                    const ConnectionStart(),
                  for (final tab in tabs)
                    _tabView(tab, sessionsById, visible && tab.id == activeId),
                ],
              ),
            ),
          ),
        );
      }),
    );
  }
}

/// Keep mounted tabs at their previous viewport size while hidden. A window or
/// sidebar resize only has to lay out the visible tab's subtree.
class _WorkspaceOffstage extends Offstage {
  _WorkspaceOffstage({
    required this.tab,
    required this.sessions,
    required super.offstage,
    super.child,
  }) : super(key: ValueKey(tab.id));

  final SessionTab tab;
  final List<Session> sessions;

  @override
  RenderOffstage createRenderObject(BuildContext context) =>
      _RenderWorkspaceOffstage(offstage: offstage);
}

class _RenderWorkspaceOffstage extends RenderOffstage {
  _RenderWorkspaceOffstage({required super.offstage});

  BoxConstraints? _lastChildConstraints;

  @override
  void performLayout() {
    if (offstage) {
      child?.layout(_lastChildConstraints ??= constraints);
    } else {
      _lastChildConstraints = constraints;
      super.performLayout();
    }
  }
}

class const _SessionView({
  required final Session session,
  required final bool active,
  required final _TerminalPlacement? placement,
  required final GlobalKey<_TerminalHostState> terminalHostKey,
}) extends StatelessWidget {
  Widget _confirmKey([SessionController? controller]) => HostKeyConfirmation(
    review: session.hostKeyReview!,
    onDecision: (trust) => (controller ?? Get.find<SessionController>())
        .confirmHostKey(session.id, trust: trust),
  );

  // 日志可在不中断原会话的情况下再次校验指纹。SFTP 只在相应阶段覆盖浏览器。
  Widget _withHostKeyOverlay(
    BuildContext context,
    Widget panel, {
    SessionController? controller,
  }) {
    final logs = session.kind == SessionKind.containerLogs;
    Widget? overlay;
    if (session.hostKeyReview != null &&
        (logs || session.phase == SessionPhase.hostKeyPending)) {
      overlay = _confirmKey(controller);
    } else if (session.hostKeyFailure != null &&
        (logs || session.phase == SessionPhase.failed)) {
      overlay = _FailedView(session: session);
    }
    return Stack(
      fit: StackFit.expand,
      children: [
        panel,
        if (overlay != null)
          ColoredBox(color: AppTheme.background(context), child: overlay),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => switch (session.kind) {
    SessionKind.settings => const SettingsPage(),
    SessionKind.remoteCode => ProjectCenter(Get.find<CodeProjectsController>()),
    SessionKind.recordings => RecordingPage(
      library: Get.find<RecordingLibrary>(),
      active: active,
    ),
    SessionKind.portForward => const PortForwardCenterPanel(),
    SessionKind.x11Forward => const X11ForwardCenterPanel(),
    SessionKind.publicKeyDeploy => const PublicKeyDeployCenterPanel(),
    SessionKind.containerLogs => _logs(context),
    SessionKind.dynamicProxy =>
      session.id == SessionController.globalDynamicProxySessionId
          ? DynamicProxyCenterPanel(active: active)
          : DynamicProxyPanel(session: session, active: active),
    SessionKind.fileTransfer
        when session.isFileWorkspace || session.engineSession != null =>
      _withHostKeyOverlay(
        context,
        SftpPanel(
          key: ValueKey('sftp-${session.id}'),
          session: session,
          active: active && !session.phase.isBusy,
          localFiles: Get.find<LocalFileRepository>(),
          onReconnect: session.isFileWorkspace
              ? null
              : () => Get.find<SessionController>().reconnectFileTransfer(
                  session.id,
                ),
        ),
      ),
    _ => switch (session.phase) {
      SessionPhase.failed => _FailedView(session: session),
      SessionPhase.hostKeyPending when session.hostKeyReview != null =>
        _confirmKey(),
      SessionPhase.ready
          when session.kind == SessionKind.remoteDesktop &&
              session.desktopSession != null =>
        _desktop(context),
      SessionPhase.ready ||
      SessionPhase.closed when session.terminal != null => _TerminalHost(
        key: terminalHostKey,
        session: session,
        active: active,
        placement: placement,
      ),
      _ => _ConnectingView(session: session),
    },
  };

  Widget _logs(BuildContext context) {
    final controller = Get.find<SessionController>();
    final id = session.id;
    return _withHostKeyOverlay(
      context,
      DockerLogsPanel(
        session: session,
        active: active,
        output: controller.dockerLogOutput(id),
        onEnded: (output, error) =>
            controller.dockerLogEnded(id, output, error: error),
        onReconnect: controller.canReconnect(id)
            ? () => unawaited(controller.reconnect(id))
            : null,
      ),
      controller: controller,
    );
  }

  Widget _desktop(BuildContext context) {
    final fullscreen = RdpFullscreenScope.maybeOf(context);
    final source = session.desktopSession!;
    return RdpDesktopPanel(
      key: ObjectKey(source),
      session: source,
      protocolLabel: session.host.serviceType.label,
      active: active,
      fullscreen: fullscreen?.sessionId == session.id,
      fullscreenBusy: fullscreen?.busy ?? false,
      onToggleFullscreen: fullscreen == null
          ? null
          : () => unawaited(
              fullscreen.fullscreen
                  ? fullscreen.exit()
                  : fullscreen.enter(session.id),
            ),
      onCloseFullscreenTab: fullscreen == null
          ? null
          : () => unawaited(fullscreen.closeTab(session.id)),
      onReconnectAudio:
          session.host.isRdp &&
              Get.find<SessionController>().canReconnect(session.id)
          ? (enabled) => Get.find<SessionController>().reconnectDesktopAudio(
              session.id,
              source: source,
              enabled: enabled,
            )
          : null,
      onError: (message) => Get.find<SessionController>().desktopFailed(
        session.id,
        message,
        source: source,
      ),
    );
  }
}

class const _ConnectingView({required final Session session})
    extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final controller = Get.find<SessionController>();
    final colors = shadcn.Theme.of(context).colorScheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const shadcn.CircularProgressIndicator(),
            const SizedBox(height: 16),
            Text(
              session.isLocalShell
                  ? '正在启动本地终端…'.tr
                  : '正在连接到 @address…'.trParams({'address': session.address}),
              key: const ValueKey('connecting-status-text'),
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 13, color: colors.mutedForeground),
            ),
            const SizedBox(height: 16),
            shadcn.OutlineButton(
              key: const ValueKey('connecting-cancel'),
              onPressed: () => session.kind.isInteractiveTerminal
                  ? controller.close(session.id)
                  : requestSessionTabClose(controller, [session.id]),
              child: Text(
                (session.kind == SessionKind.localTerminal ? '取消' : '取消连接').tr,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 终端宿主：常驻于工作区中，成为激活标签时把焦点交还终端。
class const _TerminalHost({
  required final Session session,
  required final bool active,
  required final _TerminalPlacement? placement,
  super.key,
}) extends StatefulWidget {
  @override
  State<_TerminalHost> createState() => _TerminalHostState();
}

class _TerminalHostState extends State<_TerminalHost> {
  final _focusNode = FocusNode();
  final _terminalViewKey = GlobalKey<AppTerminalViewState>();

  void focusTerminal({required bool reveal}) {
    if (!mounted || !widget.active) return;
    if (reveal) _terminalViewKey.currentState?.scrollToBottom();
    _focusNode.requestFocus();
  }

  @override
  void initState() {
    super.initState();
    _focusWhenActive();
  }

  @override
  void didUpdateWidget(_TerminalHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active &&
        (!oldWidget.active ||
            widget.placement?.zoomed != oldWidget.placement?.zoomed ||
            widget.placement?.tabId != oldWidget.placement?.tabId)) {
      _focusWhenActive();
    }
  }

  void _focusWhenActive() {
    // autofocus 不会替换搜索框等控件已有的焦点。等终端挂载后明确接管，
    // 同时让 xterm 建立文本输入连接，保留 Windows 输入法支持。
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.active) _focusNode.requestFocus();
    });
  }

  @override
  void dispose() {
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final controller = Get.find<SessionController>();
    final session = widget.session;
    final canSplit = controller.canSplitTerminal(session.id);
    final canTransfer = controller.canOpenFileTransfer(session.id);
    final canReconnect = controller.canReconnect(session.id);
    final local = session.usesStandaloneTerminal;
    final zoomed = widget.placement?.zoomed == true;
    final terminalView = AppTerminalView(
      session.terminal!,
      key: _terminalViewKey,
      focusNode: _focusNode,
      active: widget.active,
      canInput: session.phase == SessionPhase.ready,
      hasPaneControls: widget.placement?.split == true,
      onUserInput: zoomed
          ? null
          : (send) => controller.syncUserInput(session.id, send),
      inputSyncPanes: zoomed
          ? null
          : () => controller.inputSyncPaneNames(session.id),
      onSplitHorizontal: canSplit
          ? () => unawaited(
              controller.splitTerminal(session.id, SessionSplitAxis.horizontal),
            )
          : null,
      onSplitVertical: canSplit
          ? () => unawaited(
              controller.splitTerminal(session.id, SessionSplitAxis.vertical),
            )
          : null,
      onOpenFileTransfer: canTransfer
          ? () => unawaited(controller.openFileTransfer(session.id))
          : null,
      onReconnect: canReconnect
          ? () => unawaited(controller.reconnect(session.id))
          : null,
      reconnectLabel: session.isLocalShell ? '重新启动' : '重新连接',
      onQuoteSelection: local
          ? null
          : AgentSidebarScope.maybeOf(context)?.onQuoteTerminalSelection,
    );
    return Stack(
      fit: StackFit.expand,
      children: [
        terminalView,
        if (session.moshInterrupted)
          Positioned(
            top: 10,
            left: 10,
            right: 10,
            child: IgnorePointer(
              child: Align(
                alignment: Alignment.topCenter,
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: AppTheme.terminalControlBackground,
                    border: Border.all(color: AppTheme.terminalSelectedBorder),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    'Mosh 暂时失去连接，正在自动恢复…'.tr,
                    style: const TextStyle(
                      fontSize: 12,
                      color: AppTheme.terminalForeground,
                    ),
                  ),
                ),
              ),
            ),
          ),
        if (session.phase == SessionPhase.closed)
          Positioned(
            left: 12,
            right: 12,
            bottom: 12,
            child: Align(
              alignment: Alignment.bottomCenter,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 540),
                child: Container(
                  key: const ValueKey('terminal-disconnected-banner'),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: AppTheme.terminalControlBackground.withValues(
                      alpha: 0.96,
                    ),
                    border: Border.all(color: AppTheme.terminalSelectedBorder),
                    borderRadius: BorderRadius.circular(8),
                    boxShadow: const [
                      BoxShadow(color: Color(0x50000000), blurRadius: 12),
                    ],
                  ),
                  child: _DisconnectedTerminalActions(
                    local: session.isLocalShell,
                    onClose: () => unawaited(controller.close(session.id)),
                    onReconnect: canReconnect
                        ? () => unawaited(controller.retry(session.id))
                        : null,
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class const _DisconnectedTerminalActions({
  required final VoidCallback onClose,
  final VoidCallback? onReconnect,
  required final bool local,
}) extends StatelessWidget {
  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final compact =
          constraints.maxWidth < AppTheme.terminalDisconnectCompactWidth;
      const closeKey = ValueKey('terminal-disconnected-close');
      const reconnectKey = ValueKey('terminal-disconnected-reconnect');
      final reconnectLabel = (local ? '重新启动' : '重新连接').tr;
      Widget iconButton(
        Key key,
        String label,
        AppIcons icon,
        VoidCallback action,
      ) => AppIconButton(
        key: key,
        semanticLabel: label,
        tooltip: label,
        onPressed: action,
        icon: AppIcon(icon, size: 13, color: AppTheme.terminalForeground),
      );

      return Row(
        children: [
          if (!compact) ...[
            const AppIcon(
              AppIcons.unplug,
              size: 15,
              color: StatusColors.closed,
            ),
            const SizedBox(width: 8),
          ],
          Expanded(
            child: Text(
              (local
                      ? '本地终端已退出'
                      : compact
                      ? '连接已断开'
                      : '连接已断开，已保留历史输出')
                  .tr,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: 12,
                color: AppTheme.terminalForeground,
              ),
            ),
          ),
          if (compact) ...[
            iconButton(closeKey, '关闭'.tr, AppIcons.x, onClose),
            if (onReconnect case final reconnect?)
              iconButton(
                reconnectKey,
                reconnectLabel,
                AppIcons.rotateCw,
                reconnect,
              ),
          ] else ...[
            const SizedBox(width: 8),
            shadcn.OutlineButton(
              key: closeKey,
              size: shadcn.ButtonSize.small,
              onPressed: onClose,
              child: Text('关闭'.tr),
            ),
            if (onReconnect != null) ...[
              const SizedBox(width: 8),
              shadcn.PrimaryButton(
                key: reconnectKey,
                size: shadcn.ButtonSize.small,
                onPressed: onReconnect,
                leading: const AppIcon(AppIcons.rotateCw, size: 13),
                child: Text(reconnectLabel),
              ),
            ],
          ],
        ],
      );
    },
  );
}

class const _FailedView({required final Session session})
    extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final controller = Get.find<SessionController>();
    final colors = shadcn.Theme.of(context).colorScheme;
    final errorMessage = AppTranslations.error(session.error ?? '未知错误');
    final hosts = savedHostControllerForSession(session);
    final container = session.dockerTarget;

    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const AppIcon(
              AppIcons.unplug,
              size: 44,
              color: StatusColors.failed,
            ),
            const SizedBox(height: 16),
            Text(
              session.isLocalShell
                  ? '本地终端'.tr
                  : container == null
                  ? '无法连接到 @address'.trParams({'address': session.address})
                  : '无法打开容器 @name 的终端'.trParams({'name': container.name}),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 8),
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Text(
                    errorMessage,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 12,
                      color: colors.mutedForeground,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                AppCopyButton(
                  key: const ValueKey('failed-copy-error'),
                  text: errorMessage,
                  size: 13,
                  semanticLabel: '复制错误信息'.tr,
                ),
              ],
            ),
            const SizedBox(height: 20),
            Wrap(
              alignment: WrapAlignment.center,
              spacing: 12,
              runSpacing: 8,
              children: [
                shadcn.OutlineButton(
                  onPressed: () => session.kind.isInteractiveTerminal
                      ? controller.close(session.id)
                      : requestSessionTabClose(controller, [session.id]),
                  child: Text('关闭'.tr),
                ),
                if (hosts != null)
                  Obx(
                    () => hosts.byId(session.host.id) != null
                        ? shadcn.OutlineButton(
                            key: const ValueKey('failed-edit-host'),
                            onPressed: () => showSessionHostEditDialog(
                              context,
                              session,
                              retryOnSave: true,
                            ),
                            leading: const AppIcon(AppIcons.pencil, size: 15),
                            child: Text('编辑服务'.tr),
                          )
                        : const SizedBox.shrink(),
                  ),
                if (session.hostKeyFailure?.hasChanged == true)
                  shadcn.OutlineButton(
                    key: const ValueKey('clear-host-key-and-retry'),
                    onPressed: () =>
                        controller.clearHostKeyAndRetry(session.id),
                    leading: const AppIcon(AppIcons.trash2, size: 16),
                    child: Text('清除指纹并重试'.tr),
                  ),
                shadcn.PrimaryButton(
                  onPressed: () => retryFailedSession(context, session),
                  leading: const AppIcon(AppIcons.rotateCw, size: 16),
                  child: Text('重试'.tr),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
