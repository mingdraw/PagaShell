import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/hosts/host_controller.dart';
import '../../application/session/session.dart';
import '../../application/session/session_controller.dart';
import '../../application/session/session_layout.dart';
import '../../application/settings/settings_controller.dart';
import '../../domain/entities/host.dart';
import '../../domain/entities/host_tree_item.dart';
import '../../domain/entities/terminal_appearance.dart';
import '../../domain/ssh/crontab.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_menu.dart';
import '../navigation/app_notice.dart';
import '../settings/shortcut_bindings.dart';
import '../shell/connect_flow.dart';
import '../shell/widgets/host_tree_drag.dart';
import '../theme/app_theme.dart';
import 'crontab_panel.dart';
import 'docker_manager_panel.dart';
import 'firewall_panel.dart';
import 'network_ports_panel.dart';
import 'operations_details_scaffold.dart';
import 'process_manager_panel.dart';
import 'quick_commands_panel.dart';
import 'server_status_panel.dart';
import 'terminal_appearance_style.dart';
import 'terminal_bottom_panel.dart';
import 'terminal_history_panel.dart';
import 'terminal_pane_zoom_intent.dart';
import 'terminal_recording.dart';
import 'terminal_side_panel.dart';

typedef _InspectorSelection = ({
  String hostId,
  TerminalSidePanelKind panel,
  Object source,
  OperationsDetailsBuilder build,
});

/// 终端标签内的工具栏、窗格树与页签独立的侧面板。
class TerminalTabWorkspace extends StatefulWidget {
  const TerminalTabWorkspace({
    required this.tab,
    required this.sessions,
    required this.active,
    required this.paneBuilder,
    this.onFocusSession,
    super.key,
  });

  final SessionTab tab;
  final List<Session> sessions;
  final bool active;
  final Widget Function(Session session, bool selected, bool zoomed)
  paneBuilder;
  final ValueChanged<String>? onFocusSession;

  @override
  State<TerminalTabWorkspace> createState() => _TerminalTabWorkspaceState();
}

class _TerminalTabWorkspaceState extends State<TerminalTabWorkspace> {
  final _splitKeys = <String, GlobalKey>{};
  final _mountedPanels = <(String, TerminalSidePanelKind)>{};
  final _sidePanelKey = GlobalKey<TerminalSidePanelState>();
  final _historySearchFocus = FocusNode(debugLabel: 'Terminal history search');
  bool _historyMounted = false;
  String? _zoomed;
  bool _quickCommandsExpanded = false;
  _InspectorSelection? _inspector;

  @override
  void dispose() {
    _historySearchFocus.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(TerminalTabWorkspace oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_zoomed != null &&
        (widget.sessions.length < 2 ||
            widget.tab.selectedSessionId != _zoomed)) {
      _zoomed = null;
    }
    final live = <String>{};
    void visit(SessionLayout layout) {
      if (layout is SessionSplit) {
        live.add(layout.id);
        visit(layout.first);
        visit(layout.second);
      }
    }

    visit(widget.tab.layout);
    _splitKeys.removeWhere((id, _) => !live.contains(id));
    final hostIds = {for (final session in widget.sessions) session.host.id};
    _mountedPanels.removeWhere((entry) => !hostIds.contains(entry.$1));
    if (_inspector case final details?) {
      final selected = widget.sessions.firstWhere(
        (session) => session.id == widget.tab.selectedSessionId,
      );
      if (selected.host.id != details.hostId ||
          !identical(
            details.source,
            _detailsSource(Get.find<SessionController>(), details),
          )) {
        _inspector = null;
      }
    }
  }

  Object? _detailsSource(
    SessionController controller,
    _InspectorSelection details,
  ) => switch (details.panel) {
    TerminalSidePanelKind.docker => controller.dockerManagerSource(
      widget.tab.id,
      hostId: details.hostId,
    ),
    TerminalSidePanelKind.processes => controller.processManagerSource(
      widget.tab.id,
      hostId: details.hostId,
    ),
    TerminalSidePanelKind.networkPorts => controller.networkPortsSource(
      widget.tab.id,
      hostId: details.hostId,
    ),
    _ => null,
  };

  void _showDetails(
    String hostId,
    TerminalSidePanelKind panel,
    Object source,
    OperationsDetailsBuilder build,
  ) {
    if (!mounted || !widget.active) return;
    setState(
      () => _inspector = (
        hostId: hostId,
        panel: panel,
        source: source,
        build: build,
      ),
    );
  }

  Widget? _buildInspector() {
    final details = _inspector;
    if (details == null) return null;
    return KeyedSubtree(
      key: ObjectKey(details.build),
      child: ExcludeFocus(
        excluding: !widget.active,
        child: details.build(_closeInspector),
      ),
    );
  }

  void _closeInspector() {
    if (_inspector != null) setState(() => _inspector = null);
  }

  bool _toggleZoom(String id) {
    if (!widget.active || widget.sessions.length < 2) return false;
    final controller = Get.find<SessionController>();
    if (_zoomed != id) controller.stopInputSync(widget.tab.id);
    controller.activate(id);
    setState(() => _zoomed = _zoomed == id ? null : id);
    return true;
  }

  void _cyclePane(int direction) {
    final ids = widget.tab.sessionIds.toList();
    if (!widget.active || ids.length < 2) return;
    final index = ids.indexOf(widget.tab.selectedSessionId);
    Get.find<SessionController>().activate(
      ids[(index + direction) % ids.length],
    );
  }

  Widget _panes(Map<String, Session> sessions) => Stack(
    fit: StackFit.expand,
    children: [
      Offstage(
        offstage: _zoomed != null,
        child: _layout(widget.tab.layout, sessions),
      ),
      if (_zoomed case final id?) _pane(sessions[id]!, split: true),
    ],
  );

  Widget _layout(SessionLayout layout, Map<String, Session> sessions) {
    if (layout is SessionSplit) {
      return _ResizableTerminalSplit(
        key: _splitKeys.putIfAbsent(layout.id, GlobalKey.new),
        axis: layout.axis,
        first: _layout(layout.first, sessions),
        second: _layout(layout.second, sessions),
      );
    }
    final id = (layout as SessionPane).sessionId;
    // Keep the resize controllers and hidden siblings mounted while the
    // selected terminal moves to the full-size layer using its existing key.
    if (id == _zoomed) return const SizedBox.expand();
    return ExcludeFocus(
      excluding: _zoomed != null,
      child: _pane(sessions[id]!, split: sessions.length > 1),
    );
  }

  Widget _pane(Session session, {required bool split}) {
    final id = session.id;
    final selected = widget.tab.selectedSessionId == id;
    final child = widget.paneBuilder(session, selected, _zoomed == id);
    if (!split) return _dropZones(session, child);
    final contents = Stack(
      fit: StackFit.expand,
      children: [
        child,
        Positioned(
          top: AppTheme.terminalPaneControlsInset,
          right: AppTheme.terminalPaneControlsInset,
          child: _paneControls(id),
        ),
      ],
    );
    final controller = Get.find<SessionController>();
    return Listener(
      onPointerDown: (_) => controller.activate(id),
      child: _dropZones(
        session,
        Obx(
          () => Container(
            key: ValueKey('terminal-pane-$id'),
            decoration: BoxDecoration(
              border: Border.all(
                color: controller.isInputSyncEnabled(widget.tab.id)
                    ? StatusColors.connecting
                    : selected && widget.active
                    ? AppTheme.terminalSelectedBorder
                    : AppTheme.terminalBorder,
              ),
            ),
            child: contents,
          ),
        ),
      ),
    );
  }

  Widget _paneControls(String id) {
    final controller = Get.find<SessionController>();
    final zoomed = _zoomed == id;
    Widget button(
      String action,
      String label,
      AppIcons icon,
      VoidCallback run,
    ) => SizedBox.square(
      dimension: AppTheme.terminalPaneControlSize,
      child: AppIconButton(
        key: ValueKey('terminal-pane-$action-$id'),
        semanticLabel: label.tr,
        tooltip: label.tr,
        density: shadcn.ButtonDensity.compact,
        onPressed: run,
        icon: AppIcon(icon, size: 14),
      ),
    );

    return DecoratedBox(
      decoration: BoxDecoration(
        color: AppTheme.terminalControlBackground.withValues(alpha: .9),
        borderRadius: BorderRadius.circular(5),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          button(
            'detach',
            '移到新标签',
            AppIcons.externalLink,
            () => controller.movePaneToNewTab(id),
          ),
          button(
            'zoom',
            zoomed ? '还原分屏' : '最大化窗格',
            zoomed ? AppIcons.minimize : AppIcons.maximize,
            () => _toggleZoom(id),
          ),
          button(
            'close',
            '关闭窗格',
            AppIcons.x,
            () => unawaited(controller.close(id)),
          ),
        ],
      ),
    );
  }

  Widget _dropZones(Session session, Widget child) {
    final controller = Get.find<SessionController>();
    if (!widget.active ||
        session.kind != SessionKind.terminal ||
        !session.host.isSsh ||
        !controller.canSplitTerminal(session.id)) {
      return child;
    }
    Host? sourceOf(HostTreeItem item) {
      if (item is! ServiceTerminalDrag || !Get.isRegistered<HostController>()) {
        return null;
      }
      return Get.find<HostController>().byId(item.id);
    }

    Widget zone(SessionSplitEdge edge) => DragTarget<HostTreeItem>(
      key: ValueKey('terminal-drop-${session.id}-${edge.name}'),
      onWillAcceptWithDetails: (details) {
        final host = sourceOf(details.data);
        return host != null && controller.canSplitToHost(session.id, host);
      },
      onAcceptWithDetails: (details) {
        final host = sourceOf(details.data);
        if (host == null) return;
        unawaited(
          connectToHost(
            context,
            host,
            splitTarget: (sessionId: session.id, edge: edge),
          ),
        );
      },
      builder: (context, candidate, _) => IgnorePointer(
        child: candidate.isEmpty
            ? const SizedBox.expand()
            : DecoratedBox(
                decoration: BoxDecoration(
                  color: AppTheme.terminalSelectedBorder.withValues(alpha: .25),
                  border: Border.all(color: AppTheme.terminalSelectedBorder),
                ),
                child: const SizedBox.expand(),
              ),
      ),
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth * .24;
        final height = constraints.maxHeight * .23;
        return Stack(
          fit: StackFit.expand,
          children: [
            child,
            Positioned(
              left: 0,
              top: height,
              bottom: height,
              width: width,
              child: zone(SessionSplitEdge.left),
            ),
            Positioned(
              right: 0,
              top: height,
              bottom: height,
              width: width,
              child: zone(SessionSplitEdge.right),
            ),
            Positioned(
              left: 0,
              right: 0,
              top: 0,
              height: height,
              child: zone(SessionSplitEdge.top),
            ),
            Positioned(
              left: 0,
              right: 0,
              bottom: 0,
              height: height,
              child: zone(SessionSplitEdge.bottom),
            ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!Get.isRegistered<SettingsController>()) {
      return _buildSurface(context, TerminalColorSchemeId.pagaDark);
    }
    final settings = Get.find<SettingsController>();
    return Obx(
      () => _buildSurface(
        context,
        settings.terminalAppearance.value.colorSchemeId,
        sideWidth: settings.terminalSidePanelWidth.value,
        bottomHeight: settings.terminalBottomPanelHeight.value,
      ),
    );
  }

  Widget _buildSurface(
    BuildContext context,
    TerminalColorSchemeId palette, {
    double? sideWidth,
    double? bottomHeight,
  }) => Actions(
    actions: {
      TerminalPaneZoomIntent: CallbackAction<TerminalPaneZoomIntent>(
        onInvoke: (_) => _toggleZoom(widget.tab.selectedSessionId),
      ),
      TerminalPaneCycleIntent: CallbackAction<TerminalPaneCycleIntent>(
        onInvoke: (intent) => _cyclePane(intent.direction),
      ),
      TerminalHistoryToggleIntent: CallbackAction<TerminalHistoryToggleIntent>(
        onInvoke: (_) => _toggleHistoryShortcut(),
      ),
    },
    child: shadcn.Theme(
      data: AppTheme.terminalTheme(context),
      child: DefaultTextStyle.merge(
        style: const TextStyle(color: AppTheme.terminalForeground),
        child: IconTheme.merge(
          data: const IconThemeData(color: AppTheme.terminalForeground),
          child: ColoredBox(
            key: const ValueKey('terminal-surface'),
            color: palette.theme.background,
            child: Builder(
              builder: (context) =>
                  _buildWorkspace(context, palette, sideWidth, bottomHeight),
            ),
          ),
        ),
      ),
    ),
  );

  void _toggleQuickCommands(String selectedSessionId) {
    final next = !_quickCommandsExpanded;
    setState(() => _quickCommandsExpanded = next);
    if (!next) widget.onFocusSession?.call(selectedSessionId);
  }

  void _insertTerminalText(
    SessionController controller,
    Session selected,
    String text, {
    bool syncInput = false,
    bool execute = false,
  }) {
    final syncing = syncInput && controller.isInputSyncEnabled(widget.tab.id);
    final result = controller.insertTextToSession(
      selected.id,
      text,
      allowLocal: true,
      syncInput: syncInput,
      execute: execute,
    );
    switch (result) {
      case TerminalInsertResult.inserted:
        widget.onFocusSession?.call(selected.id);
      case TerminalInsertResult.unavailable:
        AppNotice.error(syncing ? '同步窗格不可用，请检查后重试' : '当前终端未就绪，无法填入指令');
      case TerminalInsertResult.requiresBracketedPaste:
        AppNotice.error(
          syncing
              ? '所有同步窗格都需启用括号粘贴，才能填入多行或含 Tab 的命令'
              : '当前终端未启用括号粘贴，请复制后分行检查并粘贴',
        );
      case TerminalInsertResult.invalidText:
        AppNotice.error('文本为空或包含终端控制字符，无法填入');
    }
  }

  bool _toggleHistoryShortcut() {
    if (!widget.active) return false;
    final selected = widget.sessions.firstWhereOrNull(
      (session) => session.id == widget.tab.selectedSessionId,
    );
    if (selected == null || selected.kind == SessionKind.containerTerminal) {
      return false;
    }
    final sidePanel = _sidePanelKey.currentState;
    if (sidePanel == null) return false;
    final controller = Get.find<SessionController>();
    final visible = sidePanel.visiblePanel == TerminalSidePanelKind.history;
    if (!visible && controller.terminalHistorySource(selected.id) == null) {
      return false;
    }
    return _toggleHistoryPanel(selected);
  }

  bool _toggleHistoryPanel(Session selected) {
    final sidePanel = _sidePanelKey.currentState;
    if (sidePanel == null) return false;
    final opened = sidePanel.toggle(TerminalSidePanelKind.history);
    if (opened) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.active) {
          _historySearchFocus.requestFocus();
        }
      });
    } else {
      widget.onFocusSession?.call(selected.id);
    }
    return true;
  }

  Widget _historyButton(
    SessionController controller,
    Session selected, {
    required bool visible,
    required bool canExpand,
  }) => ShortcutBindingBuilder(
    builder: (bindings) {
      final keys = bindings.label(AppShortcut.terminalHistory);
      final tooltip = keys.isEmpty
          ? '命令历史'.tr
          : '命令历史 (@keys)'.trParams({'keys': keys});
      return _toolbarButton(
        name: 'toolbar-history',
        label: (visible ? '折叠命令历史' : '展开命令历史').tr,
        tooltip: tooltip,
        icon: AppIcons.history,
        selected: visible,
        onPressed:
            canExpand &&
                (visible ||
                    controller.terminalHistorySource(selected.id) != null)
            ? () => _toggleHistoryPanel(selected)
            : null,
      );
    },
  );

  Widget _terminalHistoryPanel(
    SessionController controller,
    Session selected, {
    required bool visible,
  }) {
    final source = controller.terminalHistorySource(selected.id);
    final paneLabel = widget.sessions.length < 2
        ? null
        : '窗格 @index/@total'.trParams({
            'index': '${widget.sessions.indexOf(selected) + 1}',
            'total': '${widget.sessions.length}',
          });
    bool canActOnSelected() {
      final active = controller.activeSession;
      return widget.active &&
          visible &&
          active?.id == selected.id &&
          identical(active?.terminal, selected.terminal) &&
          identical(controller.terminalHistorySource(selected.id), source);
    }

    return Obx(
      () => TerminalHistoryPanel(
        source: source,
        active: widget.active && visible,
        inputSyncEnabled: controller.isInputSyncEnabled(widget.tab.id),
        searchFocusNode: _historySearchFocus,
        targetLabel: paneLabel == null
            ? null
            : '${_displayTitle(selected)} · $paneLabel',
        onSelectCommand: (command) {
          if (canActOnSelected()) {
            _insertTerminalText(controller, selected, command, syncInput: true);
          }
        },
        onExecuteCommand: (command) {
          if (canActOnSelected()) {
            _insertTerminalText(
              controller,
              selected,
              command,
              syncInput: false,
              execute: true,
            );
          }
        },
        onFocusTerminal: () => widget.onFocusSession?.call(selected.id),
        onTogglePanel: () => _toggleHistoryPanel(selected),
      ),
    );
  }

  Widget _quickCommandsButton({
    required bool canExpand,
    required String selectedSessionId,
  }) {
    final visible = _quickCommandsExpanded && canExpand;
    return _toolbarButton(
      name: 'toolbar-quick-commands',
      label: (visible ? '收起常用指令' : '展开常用指令').tr,
      tooltip: '常用指令'.tr,
      selected: visible,
      onPressed: canExpand
          ? () => _toggleQuickCommands(selectedSessionId)
          : null,
      icon: AppIcons.quickCommands,
    );
  }

  Widget _terminalWithBottomPanel(
    SessionController controller,
    Session selected,
    Map<String, Session> sessions,
    double availableHeight,
    double? preferredHeight,
  ) => TerminalBottomPanel(
    availableHeight: availableHeight,
    preferredHeight: preferredHeight,
    onResizeEnd: (height) => _savePanelSize(height, bottom: true),
    expanded: _quickCommandsExpanded,
    terminal: _panes(sessions),
    panelBuilder: (context, visible) => QuickCommandsPanel(
      targetLabel: widget.sessions.length > 1 ? _displayTitle(selected) : null,
      onSelectCommand: (command) =>
          _insertTerminalText(controller, selected, command.command),
      onClose: () {
        if (_quickCommandsExpanded) {
          setState(() => _quickCommandsExpanded = false);
        }
        widget.onFocusSession?.call(selected.id);
      },
    ),
  );

  void _savePanelSize(double size, {required bool bottom}) {
    if (!Get.isRegistered<SettingsController>()) return;
    final settings = Get.find<SettingsController>();
    final save = bottom
        ? settings.setTerminalBottomPanelHeight(size)
        : settings.setTerminalSidePanelWidth(size);
    unawaited(
      save.catchError((Object _) {
        if (mounted) AppNotice.error('保存失败，请重试');
      }),
    );
  }

  // A crontab belongs to the authenticated user. Bind to this exact pane's
  // connection even when a sibling on the same host is still connected.
  CrontabSource? _crontabSource(Session session) {
    if (session.kind != SessionKind.terminal ||
        !session.host.isSsh ||
        session.phase != SessionPhase.ready) {
      return null;
    }
    final engine = session.engineSession;
    return engine is CrontabSource ? engine as CrontabSource : null;
  }

  Widget _buildWorkspace(
    BuildContext context,
    TerminalColorSchemeId palette,
    double? sideWidth,
    double? bottomHeight,
  ) {
    final sessions = {
      for (final session in widget.sessions) session.id: session,
    };
    final selected = sessions[widget.tab.selectedSessionId]!;
    final controller = Get.find<SessionController>();
    if (selected.kind == SessionKind.containerTerminal) {
      return LayoutBuilder(
        builder: (context, constraints) {
          final contentHeight = math.max(
            0.0,
            constraints.maxHeight - AppTheme.terminalToolbarHeight,
          );
          final canExpandBottom = TerminalBottomPanel.canExpandForHeight(
            contentHeight,
          );
          return Column(
            children: [
              _toolbar(selected, palette, [
                ..._splitButtons(controller, selected),
                ..._recordingButtons(controller, selected),
                _toolbarDivider(palette),
                _quickCommandsButton(
                  canExpand: canExpandBottom,
                  selectedSessionId: selected.id,
                ),
              ]),
              Expanded(
                child: _terminalWithBottomPanel(
                  controller,
                  selected,
                  sessions,
                  contentHeight,
                  bottomHeight,
                ),
              ),
            ],
          );
        },
      );
    }
    final ssh = selected.kind == SessionKind.terminal && selected.host.isSsh;
    final tabId = widget.tab.id;
    final statusSource = ssh ? controller.serverStatusSource(tabId) : null;
    final processSource = ssh ? controller.processManagerSource(tabId) : null;
    final dockerSource = ssh ? controller.dockerManagerSource(tabId) : null;
    final portsSource = ssh ? controller.networkPortsSource(tabId) : null;
    final firewallSource = ssh ? controller.firewallSource(tabId) : null;
    return LayoutBuilder(
      builder: (context, constraints) {
        final contentHeight = math.max(
          0.0,
          constraints.maxHeight - AppTheme.terminalToolbarHeight,
        );
        final canExpandBottom = TerminalBottomPanel.canExpandForHeight(
          contentHeight,
        );
        return TerminalSidePanel(
          key: _sidePanelKey,
          availableWidth: constraints.maxWidth,
          availableHeight: contentHeight,
          preferredWidth: sideWidth,
          details: _buildInspector(),
          onPanelChanged: _closeInspector,
          onResizeEnd: (width) => _savePanelSize(width, bottom: false),
          panelBuilder: (context, panel, visible) =>
              _sidePanelContents(controller, selected, panel, visible),
          toolbarBuilder: (context, panel, canExpand, toggle) => _toolbar(
            selected,
            palette,
            [
              ..._splitButtons(controller, selected),
              ..._recordingButtons(controller, selected),
              _toolbarDivider(palette),
              if (ssh) ...[
                _toolbarButton(
                  name: 'open-sftp',
                  label: '文件传输'.tr,
                  onPressed: controller.canOpenFileTransfer(selected.id)
                      ? () =>
                            unawaited(controller.openFileTransfer(selected.id))
                      : null,
                  icon: AppIcons.folderOpen,
                ),
                const SizedBox(width: 4),
              ],
              _quickCommandsButton(
                canExpand: canExpandBottom,
                selectedSessionId: selected.id,
              ),
              const SizedBox(width: 4),
              if (!selected.isTelnet)
                _historyButton(
                  controller,
                  selected,
                  visible: panel == TerminalSidePanelKind.history,
                  canExpand: canExpand,
                ),
              if (ssh) ...[
                _toolbarDivider(palette),
                _toolbarButton(
                  name: 'toolbar-docker',
                  label:
                      (panel == TerminalSidePanelKind.docker
                              ? '折叠 Docker 管理'
                              : '展开 Docker 管理')
                          .tr,
                  tooltip: 'Docker 管理'.tr,
                  selected: panel == TerminalSidePanelKind.docker,
                  onPressed:
                      canExpand &&
                          (dockerSource != null ||
                              panel == TerminalSidePanelKind.docker)
                      ? () => toggle(TerminalSidePanelKind.docker)
                      : null,
                  icon: AppIcons.container,
                ),
                const SizedBox(width: 4),
                _toolbarButton(
                  name: 'toolbar-processes',
                  label:
                      (panel == TerminalSidePanelKind.processes
                              ? '折叠进程管理'
                              : '展开进程管理')
                          .tr,
                  tooltip: '进程管理'.tr,
                  selected: panel == TerminalSidePanelKind.processes,
                  onPressed:
                      canExpand &&
                          (processSource != null ||
                              panel == TerminalSidePanelKind.processes)
                      ? () => toggle(TerminalSidePanelKind.processes)
                      : null,
                  icon: AppIcons.processes,
                ),
                const SizedBox(width: 4),
                _toolbarButton(
                  name: 'toolbar-network-ports',
                  label:
                      (panel == TerminalSidePanelKind.networkPorts
                              ? '折叠网络端口'
                              : '展开网络端口')
                          .tr,
                  tooltip: '网络端口'.tr,
                  selected: panel == TerminalSidePanelKind.networkPorts,
                  onPressed:
                      canExpand &&
                          (portsSource != null ||
                              panel == TerminalSidePanelKind.networkPorts)
                      ? () => toggle(TerminalSidePanelKind.networkPorts)
                      : null,
                  icon: AppIcons.networkPorts,
                ),
                const SizedBox(width: 4),
                _toolbarButton(
                  name: 'toolbar-firewall',
                  label:
                      (panel == TerminalSidePanelKind.firewall
                              ? '折叠防火墙'
                              : '展开防火墙')
                          .tr,
                  tooltip: '防火墙'.tr,
                  selected: panel == TerminalSidePanelKind.firewall,
                  onPressed:
                      canExpand &&
                          (firewallSource != null ||
                              panel == TerminalSidePanelKind.firewall)
                      ? () => toggle(TerminalSidePanelKind.firewall)
                      : null,
                  icon: AppIcons.firewall,
                ),
                const SizedBox(width: 4),
                _toolbarButton(
                  name: 'toolbar-crontab',
                  label:
                      (panel == TerminalSidePanelKind.crontab
                              ? '折叠定时任务'
                              : '展开定时任务')
                          .tr,
                  tooltip: '定时任务'.tr,
                  selected: panel == TerminalSidePanelKind.crontab,
                  onPressed:
                      canExpand &&
                          (_crontabSource(selected) != null ||
                              panel == TerminalSidePanelKind.crontab)
                      ? () => toggle(TerminalSidePanelKind.crontab)
                      : null,
                  icon: AppIcons.calendarClock,
                ),
                const SizedBox(width: 4),
                _toolbarButton(
                  name: 'toolbar-status',
                  label:
                      (panel == TerminalSidePanelKind.status
                              ? '折叠服务状态'
                              : '展开服务状态')
                          .tr,
                  tooltip: '服务状态'.tr,
                  selected: panel == TerminalSidePanelKind.status,
                  onPressed:
                      canExpand &&
                          (statusSource != null ||
                              panel == TerminalSidePanelKind.status)
                      ? () => toggle(TerminalSidePanelKind.status)
                      : null,
                  icon: AppIcons.statusOverview,
                ),
              ],
            ],
          ),
          terminal: _terminalWithBottomPanel(
            controller,
            selected,
            sessions,
            contentHeight,
            bottomHeight,
          ),
        );
      },
    );
  }

  Widget _sidePanelContents(
    SessionController controller,
    Session selected,
    TerminalSidePanelKind panel,
    bool visible,
  ) {
    final historySelected = panel == TerminalSidePanelKind.history;
    if (historySelected) _historyMounted = true;
    final history = _historyMounted
        ? ExcludeFocus(
            excluding: !(widget.active && visible && historySelected),
            child: _terminalHistoryPanel(
              controller,
              selected,
              visible: visible && historySelected,
            ),
          )
        : const SizedBox.shrink();
    if (selected.usesLocalEngine) {
      return history;
    }
    return IndexedStack(
      index: historySelected ? 1 : 0,
      sizing: StackFit.expand,
      children: [
        _monitoringPanels(
          controller,
          selected,
          historySelected ? null : panel,
          visible && !historySelected,
        ),
        history,
      ],
    );
  }

  Widget _monitoringPanels(
    SessionController controller,
    Session selected,
    TerminalSidePanelKind? panel,
    bool visible,
  ) {
    final byHost = <String, Session>{
      for (final session in widget.sessions) session.host.id: session,
    }..[selected.host.id] = selected;
    return IndexedStack(
      index: byHost.keys.toList().indexOf(selected.host.id),
      sizing: StackFit.expand,
      children: [
        for (final host in byHost.values)
          _hostPanel(
            controller,
            host,
            panel,
            visible: visible && host.id == selected.id,
            selectedHost: host.host.id == selected.host.id,
            showTarget: byHost.length > 1,
          ),
      ],
    );
  }

  Widget _hostPanel(
    SessionController controller,
    Session session,
    TerminalSidePanelKind? panel, {
    required bool visible,
    required bool selectedHost,
    required bool showTarget,
  }) {
    final tabId = widget.tab.id;
    final hostId = session.host.id;
    final active = widget.active && visible;
    if (visible && panel != null) _mountedPanels.add((hostId, panel));
    bool mounted(TerminalSidePanelKind kind) =>
        _mountedPanels.contains((hostId, kind));
    return ExcludeFocus(
      key: ValueKey(hostId),
      excluding: !active,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (showTarget)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 7, 12, 0),
              child: shadcn.Tooltip(
                tooltip: (_) =>
                    shadcn.TooltipContainer(child: Text(session.address)),
                child: Text(
                  '运维目标：@name'.trParams({'name': session.host.name}),
                  key: const ValueKey('terminal-monitoring-target'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 11,
                    color: AppTheme.terminalMutedForeground,
                  ),
                ),
              ),
            ),
          Expanded(
            child: IndexedStack(
              index: panel?.index,
              sizing: StackFit.expand,
              children: [
                mounted(TerminalSidePanelKind.status)
                    ? ServerStatusPanel(
                        source: controller.serverStatusSource(
                          tabId,
                          hostId: hostId,
                        ),
                        sourceUnavailableMessage:
                            session.phase == SessionPhase.ready
                            ? null
                            : (session.phase.isBusy
                                      ? '连接建立后将显示服务状态'
                                      : '连接未就绪，暂无服务状态')
                                  .tr,
                        active: active && panel == TerminalSidePanelKind.status,
                      )
                    : const SizedBox.shrink(),
                mounted(TerminalSidePanelKind.processes)
                    ? ProcessManagerPanel(
                        selectedHost: selectedHost,
                        onShowDetails: (source, build) => _showDetails(
                          hostId,
                          TerminalSidePanelKind.processes,
                          source,
                          build,
                        ),
                        source: controller.processManagerSource(
                          tabId,
                          hostId: hostId,
                        ),
                        active:
                            active && panel == TerminalSidePanelKind.processes,
                      )
                    : const SizedBox.shrink(),
                mounted(TerminalSidePanelKind.docker)
                    ? DockerManagerPanel(
                        selectedHost: selectedHost,
                        onShowDetails: (source, build) => _showDetails(
                          hostId,
                          TerminalSidePanelKind.docker,
                          source,
                          build,
                        ),
                        source: controller.dockerManagerSource(
                          tabId,
                          hostId: hostId,
                        ),
                        // The retained details view can build before this list
                        // updates when its main tab becomes active again.
                        onOpenLogs: controller.canOpenDockerLogs(session.id)
                            ? (resource) async {
                                await controller.openDockerLogs(
                                  session.id,
                                  resource,
                                );
                              }
                            : null,
                        onOpenTerminal:
                            controller.canOpenDockerTerminal(session.id)
                            ? (resource) async {
                                await controller.openDockerTerminal(
                                  session.id,
                                  resource,
                                );
                              }
                            : null,
                        active: active && panel == TerminalSidePanelKind.docker,
                      )
                    : const SizedBox.shrink(),
                mounted(TerminalSidePanelKind.networkPorts)
                    ? NetworkPortsPanel(
                        selectedHost: selectedHost,
                        onShowDetails: (source, build) => _showDetails(
                          hostId,
                          TerminalSidePanelKind.networkPorts,
                          source,
                          build,
                        ),
                        source: controller.networkPortsSource(
                          tabId,
                          hostId: hostId,
                        ),
                        hostname: session.host.hostname,
                        active:
                            active &&
                            panel == TerminalSidePanelKind.networkPorts,
                      )
                    : const SizedBox.shrink(),
                mounted(TerminalSidePanelKind.firewall)
                    ? FirewallPanel(
                        source: controller.firewallSource(
                          tabId,
                          hostId: hostId,
                        ),
                        active:
                            active && panel == TerminalSidePanelKind.firewall,
                      )
                    : const SizedBox.shrink(),
                mounted(TerminalSidePanelKind.crontab)
                    ? CrontabPanel(
                        key: ObjectKey(session.engineSession),
                        source: _crontabSource(session),
                        hostname: session.host.copyWith(username: '').address,
                        active:
                            active && panel == TerminalSidePanelKind.crontab,
                        isCurrent: () =>
                            controller.boundSession(session) != null &&
                            controller.activeSessionId.value == session.id,
                      )
                    : const SizedBox.shrink(),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _toolbar(
    Session selected,
    TerminalColorSchemeId palette,
    List<Widget> actions,
  ) {
    final split = widget.sessions.length > 1;
    return Container(
      key: const ValueKey('terminal-toolbar'),
      height: AppTheme.terminalToolbarHeight,
      padding: const EdgeInsets.symmetric(horizontal: 6),
      decoration: BoxDecoration(
        color: palette.toolbarBackground,
        border: Border(bottom: BorderSide(color: palette.toolbarBorder)),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final actionBar = SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            reverse: true,
            child: Row(mainAxisSize: MainAxisSize.min, children: actions),
          );
          if (!split && constraints.maxWidth < 260) {
            return Align(alignment: Alignment.centerRight, child: actionBar);
          }
          final contextWidth = split
              ? math.min(200.0, constraints.maxWidth * .7)
              : 0.0;
          return Row(
            children: [
              Expanded(child: _toolbarContext(selected, split: split)),
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: constraints.maxWidth - contextWidth,
                ),
                child: actionBar,
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _toolbarContext(Session selected, {required bool split}) {
    final statusColor = switch (selected.phase) {
      SessionPhase.ready => StatusColors.ready,
      SessionPhase.failed => StatusColors.failed,
      SessionPhase.closed => StatusColors.closed,
      _ => StatusColors.connecting,
    };
    final otherServices = {
      for (final pane in widget.sessions)
        if (pane.host.id != selected.host.id) pane.host.id: pane.host.name,
    };
    final showFullTitle =
        otherServices.isNotEmpty || selected.dockerTarget != null;
    final title = [
      _displayTitle(selected),
      ...otherServices.values,
    ].join(' / ');
    final address = selected.address;
    final titleText = Text(
      title,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: const TextStyle(
        fontSize: 12,
        fontWeight: FontWeight.w500,
        color: AppTheme.terminalForeground,
      ),
    );
    const secondary = TextStyle(
      fontSize: 11,
      color: AppTheme.terminalMutedForeground,
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        if (width < 72) return const SizedBox.shrink();
        return Padding(
          padding: const EdgeInsets.only(left: 6, right: 8),
          child: Row(
            key: const ValueKey('terminal-toolbar-context'),
            children: [
              Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: statusColor,
                ),
              ),
              const SizedBox(width: 8),
              Flexible(
                child: showFullTitle
                    ? shadcn.Tooltip(
                        tooltip: (_) =>
                            shadcn.TooltipContainer(child: Text(title)),
                        child: titleText,
                      )
                    : titleText,
              ),
              if (split) ...[
                if (width >= 180 && address.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  Flexible(
                    child: shadcn.Tooltip(
                      tooltip: (_) =>
                          shadcn.TooltipContainer(child: Text(address)),
                      child: Text(
                        address,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: secondary,
                      ),
                    ),
                  ),
                ],
                const SizedBox(width: 8),
                _panePicker(selected, compact: width < 140),
              ],
            ],
          ),
        );
      },
    );
  }

  static String _displayTitle(Session session) =>
      session.isLocalShell ? '本地终端'.tr : session.title;

  Widget _panePicker(Session selected, {required bool compact}) {
    final panes = widget.sessions;
    final index = panes.indexWhere((pane) => pane.id == selected.id) + 1;
    final label = '窗格 @index/@total'.trParams({
      'index': '$index',
      'total': '${panes.length}',
    });
    final description = '${'切换窗格'.tr} · ${selected.address}';
    return DecoratedBox(
      decoration: BoxDecoration(
        color: AppTheme.terminalControlBackground,
        border: Border.all(color: AppTheme.terminalBorder),
        borderRadius: BorderRadius.circular(4),
      ),
      child: AppMenuButton<String>(
        key: const ValueKey('terminal-pane-picker'),
        density: shadcn.ButtonDensity.compact,
        tooltip: description,
        semanticLabel: '$description · $label',
        selectedValue: selected.id,
        items: [
          for (final (i, pane) in panes.indexed)
            (pane.id, '${i + 1}. ${pane.title}'),
        ],
        onSelected: Get.find<SessionController>().activate,
        icon: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              compact ? '$index/${panes.length}' : label,
              style: const TextStyle(
                fontSize: 10,
                color: AppTheme.terminalForeground,
              ),
            ),
            const SizedBox(width: 3),
            const AppIcon(AppIcons.chevronDown, size: 12),
          ],
        ),
      ),
    );
  }

  Widget _toolbarDivider(TerminalColorSchemeId palette) => Container(
    width: 1,
    height: 14,
    margin: const EdgeInsets.symmetric(horizontal: 4),
    color: palette.toolbarBorder,
  );

  List<Widget> _recordingButtons(
    SessionController controller,
    Session selected,
  ) => [
    if (controller.canRecord(selected)) ...[
      const SizedBox(width: 4),
      Obx(() {
        final recording = controller.isRecording(selected.id);
        return _toolbarButton(
          name: 'record',
          label: (recording ? '停止录制' : '录制当前窗格').tr,
          icon: recording ? AppIcons.square : AppIcons.record,
          selected: recording,
          accent: recording ? StatusColors.failed : null,
          onPressed: controller.changingRecording(selected.id)
              ? null
              : () => unawaited(toggleRecording(controller, selected)),
        );
      }),
    ],
  ];

  List<Widget> _splitButtons(SessionController controller, Session selected) {
    final canSplit = controller.canSplitTerminal(selected.id);
    final canSync =
        widget.sessions.length > 1 &&
        _zoomed == null &&
        controller.canSyncInput(widget.tab.id);
    return [
      _toolbarButton(
        name: 'split-horizontal',
        label: '左右分屏'.tr,
        onPressed: canSplit
            ? () => unawaited(
                controller.splitTerminal(
                  selected.id,
                  SessionSplitAxis.horizontal,
                ),
              )
            : null,
        icon: AppIcons.columns2,
      ),
      const SizedBox(width: 4),
      _toolbarButton(
        name: 'split-vertical',
        label: '上下分屏'.tr,
        onPressed: canSplit
            ? () => unawaited(
                controller.splitTerminal(
                  selected.id,
                  SessionSplitAxis.vertical,
                ),
              )
            : null,
        icon: AppIcons.rows2,
      ),
      if (widget.sessions.length > 1) ...[
        const SizedBox(width: 4),
        Obx(() {
          final synced = controller.isInputSyncEnabled(widget.tab.id);
          return _toolbarButton(
            name: 'input-sync',
            label:
                (_zoomed != null
                        ? '还原分屏后可同步输入'
                        : synced
                        ? '同步输入中（点击关闭）'
                        : '同步输入到此页签的所有窗格')
                    .tr,
            onPressed: _zoomed == null && (synced || canSync)
                ? () => controller.toggleInputSync(widget.tab.id)
                : null,
            icon: AppIcons.arrowLeftRight,
            selected: synced,
            accent: synced ? StatusColors.connecting : null,
          );
        }),
      ],
    ];
  }

  Widget _toolbarButton({
    required String name,
    required String label,
    required AppIcons icon,
    required VoidCallback? onPressed,
    String? tooltip,
    bool selected = false,
    Color? accent,
  }) => Container(
    width: AppTheme.terminalToolbarButtonSize,
    height: AppTheme.terminalToolbarButtonSize,
    decoration: selected
        ? BoxDecoration(
            color: AppTheme.terminalControlBackground,
            border: Border.all(
              color: accent ?? AppTheme.terminalSelectedBorder,
            ),
            borderRadius: BorderRadius.circular(6),
          )
        : null,
    child: AppIconButton(
      key: ValueKey('terminal-$name'),
      semanticLabel: label,
      tooltip: tooltip ?? label,
      onPressed: onPressed,
      icon: AppIcon(
        icon,
        size: 16,
        color: accent ?? (selected ? AppTheme.terminalForeground : null),
      ),
    ),
  );
}

class _ResizableTerminalSplit extends StatefulWidget {
  const _ResizableTerminalSplit({
    required this.axis,
    required this.first,
    required this.second,
    super.key,
  });
  final SessionSplitAxis axis;
  final Widget first;
  final Widget second;

  @override
  State<_ResizableTerminalSplit> createState() =>
      _ResizableTerminalSplitState();
}

class _ResizableTerminalSplitState extends State<_ResizableTerminalSplit> {
  double _firstShare = .5;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final horizontal = widget.axis == SessionSplitAxis.horizontal;
      final extent = horizontal ? constraints.maxWidth : constraints.maxHeight;
      final scaling = shadcn.Theme.of(context).scaling;
      final divider = math.min(
        extent,
        AppTheme.terminalPaneDividerSize * scaling,
      );
      final available = extent - divider;
      final minimum = math.min(
        horizontal
            ? AppTheme.terminalPaneMinWidth
            : AppTheme.terminalPaneMinHeight,
        available / 2,
      );
      final maximum = available - minimum;
      double firstExtent() => (available * _firstShare).clamp(minimum, maximum);
      final first = firstExtent();
      final hitSize = math.min(
        extent,
        AppTheme.terminalPaneDividerHitSize * scaling,
      );
      final hitStart = (first + (divider - hitSize) / 2).clamp(
        0.0,
        extent - hitSize,
      );

      void resize(DragUpdateDetails details) {
        if (available <= 0) return;
        final next = (firstExtent() + details.primaryDelta!).clamp(
          minimum,
          maximum,
        );
        setState(() => _firstShare = next / available);
      }

      const theme = shadcn.ResizableDraggerTheme(
        color: AppTheme.terminalSelectedBorder,
        iconColor: AppTheme.terminalForeground,
      );
      return Stack(
        fit: StackFit.expand,
        children: [
          Flex(
            direction: horizontal ? Axis.horizontal : Axis.vertical,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                width: horizontal ? first : null,
                height: horizontal ? null : first,
                child: widget.first,
              ),
              SizedBox.square(
                dimension: divider,
                child: const ColoredBox(color: AppTheme.terminalBorder),
              ),
              Expanded(child: widget.second),
            ],
          ),
          // Share one hit target so a double-click does not cancel a separate
          // resize widget's drag before it has started.
          Positioned(
            left: horizontal ? hitStart : 0,
            width: horizontal ? hitSize : null,
            right: horizontal ? null : 0,
            top: horizontal ? 0 : hitStart,
            height: horizontal ? null : hitSize,
            bottom: horizontal ? 0 : null,
            child: MouseRegion(
              cursor: horizontal
                  ? SystemMouseCursors.resizeColumn
                  : SystemMouseCursors.resizeRow,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                dragStartBehavior: DragStartBehavior.down,
                onHorizontalDragUpdate: horizontal ? resize : null,
                onVerticalDragUpdate: horizontal ? null : resize,
                onDoubleTap: () => setState(() => _firstShare = .5),
                child: horizontal
                    ? const shadcn.HorizontalResizableDragger(theme: theme)
                    : const shadcn.VerticalResizableDragger(theme: theme),
              ),
            ),
          ),
        ],
      );
    },
  );
}
