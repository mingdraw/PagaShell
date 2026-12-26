import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/forward/x11_forwarding_controller.dart';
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
import '../forward/x11_status.dart';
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
import 'terminal_tool_header.dart';
import 'terminal_tool_strip.dart';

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
  final void Function(String sessionId, {bool reveal})? onFocusSession;

  @override
  State<TerminalTabWorkspace> createState() => _TerminalTabWorkspaceState();
}

class _TerminalTabWorkspaceState extends State<TerminalTabWorkspace> {
  final _splitKeys = <String, GlobalKey>{};
  final _mountedPanels = <(String, TerminalSidePanelKind), FocusNode>{};
  final _sidePanelKey = GlobalKey<TerminalSidePanelState>();
  final _historySearchFocus = FocusNode(debugLabel: 'Terminal history search');
  final _quickSearchFocus = FocusNode(debugLabel: 'Quick commands search');
  bool _historyMounted = false;
  String? _zoomed;
  bool _quickCommandsExpanded = false;
  _InspectorSelection? _inspector;

  @override
  void dispose() {
    _historySearchFocus.dispose();
    _quickSearchFocus.dispose();
    for (final node in _mountedPanels.values) {
      node.dispose();
    }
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
    _mountedPanels.removeWhere((entry, focus) {
      if (hostIds.contains(entry.$1)) return false;
      focus.dispose();
      return true;
    });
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

  void _toggleQuickCommands(String selectedSessionId, {bool keyboard = false}) {
    final next = !_quickCommandsExpanded;
    setState(() => _quickCommandsExpanded = next);
    if (!next) widget.onFocusSession?.call(selectedSessionId);
    if (next && keyboard) _focusSearch(selectedSessionId);
  }

  void _focusSearch(String sessionId, [TerminalSidePanelKind? kind]) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          !widget.active ||
          widget.tab.selectedSessionId != sessionId) {
        return;
      }
      final selected = widget.sessions.firstWhere((s) => s.id == sessionId);
      if (kind == null
          ? !_quickCommandsExpanded
          : _sidePanelKey.currentState?.visiblePanel != kind) {
        return;
      }
      final node = switch (kind) {
        null => _quickSearchFocus,
        TerminalSidePanelKind.history => _historySearchFocus,
        _ => _mountedPanels[(selected.host.id, kind)],
      };
      if (node?.context != null && node!.canRequestFocus) {
        node.requestFocus();
      } else {
        widget.onFocusSession?.call(sessionId);
      }
    });
  }

  void _togglePanel(
    Session selected,
    TerminalSidePanelKind kind, {
    bool keyboard = false,
  }) {
    final side = _sidePanelKey.currentState;
    if (side == null || !side.canExpand) return;
    final opened = side.toggle(kind);
    if (!opened || kind == TerminalSidePanelKind.status) {
      widget.onFocusSession?.call(selected.id);
    } else if (keyboard || kind == TerminalSidePanelKind.history) {
      _focusSearch(selected.id, kind);
    }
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
        widget.onFocusSession?.call(selected.id, reveal: true);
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
        onTogglePanel: () =>
            _togglePanel(selected, TerminalSidePanelKind.history),
      ),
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
    panelBuilder: (context, visible) => TerminalToolScope(
      searchFocus: _quickSearchFocus,
      onFocusTerminal: () => widget.onFocusSession?.call(selected.id),
      onClose: () => _toggleQuickCommands(selected.id),
      child: QuickCommandsPanel(
        targetLabel: widget.sessions.length > 1
            ? _displayTitle(selected)
            : null,
        onSelectCommand: (command) =>
            _insertTerminalText(controller, selected, command.command),
        onClose: () => _toggleQuickCommands(selected.id),
      ),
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
        !session.host.supportsSshChannels ||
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
    return LayoutBuilder(
      builder: (context, constraints) {
        final height = math.max(
          0.0,
          constraints.maxHeight - AppTheme.terminalToolbarHeight,
        );
        final canExpandBottom = TerminalBottomPanel.canExpandForHeight(height);
        final terminal = _terminalWithBottomPanel(
          controller,
          selected,
          sessions,
          height,
          bottomHeight,
        );
        Widget toolbar(TerminalSidePanelKind? panel, bool canExpand) => Obx(
          () => _toolbar(
            selected,
            palette,
            _tools(controller, selected, panel, canExpand, canExpandBottom),
          ),
        );
        return Actions(
          actions: {
            TerminalToolIntent: CallbackAction<TerminalToolIntent>(
              onInvoke: (intent) {
                if (!widget.active ||
                    controller.activeSessionId.value != selected.id) {
                  return false;
                }
                final side = _sidePanelKey.currentState;
                final tool = _tools(
                  controller,
                  selected,
                  side?.visiblePanel,
                  side?.canExpand ?? false,
                  canExpandBottom,
                  keyboard: true,
                ).firstWhereOrNull((item) => item.command == intent.command);
                if (tool == null) return false;
                if (intent.ensureOpen && tool.selected) return true;
                // A disabled button still owns its shortcut while connecting.
                tool.onPressed?.call();
                return true;
              },
            ),
          },
          child: selected.kind == SessionKind.containerTerminal
              ? Column(
                  children: [
                    toolbar(null, false),
                    Expanded(child: terminal),
                  ],
                )
              : TerminalSidePanel(
                  key: _sidePanelKey,
                  availableWidth: constraints.maxWidth,
                  availableHeight: height,
                  preferredWidth: sideWidth,
                  details: _buildInspector(),
                  onPanelChanged: _closeInspector,
                  onResizeEnd: (width) => _savePanelSize(width, bottom: false),
                  panelBuilder: (_, panel, visible) =>
                      _sidePanelContents(controller, selected, panel, visible),
                  toolbarBuilder: (_, panel, canExpand, _) =>
                      toolbar(panel, canExpand),
                  terminal: terminal,
                ),
        );
      },
    );
  }

  List<TerminalTool> _tools(
    SessionController controller,
    Session selected,
    TerminalSidePanelKind? panel,
    bool canExpand,
    bool canExpandBottom, {
    bool keyboard = false,
  }) {
    final tabId = widget.tab.id;
    final ssh =
        selected.kind == SessionKind.terminal &&
        selected.host.supportsSshChannels;
    final synced = controller.isInputSyncEnabled(tabId);
    final canSplit = controller.canSplitTerminal(selected.id);
    final recording = controller.isRecording(selected.id);
    final quick = _quickCommandsExpanded && canExpandBottom;
    TerminalTool side(
      TerminalSidePanelKind kind,
      AppShortcut command,
      String name,
      AppIcons icon,
      String expand,
      String collapse,
      Object? source, {
      bool divider = false,
    }) {
      final visible = panel == kind;
      return TerminalTool(
        command,
        'toolbar-$name',
        icon,
        canExpand && (visible || source != null)
            ? () => _togglePanel(selected, kind, keyboard: keyboard)
            : null,
        label: (visible ? collapse : expand).tr,
        tooltip: kind == TerminalSidePanelKind.history
            ? '命令历史'.tr
            : command.label.tr,
        selected: visible,
        divider: divider,
      );
    }

    return [
      TerminalTool(
        AppShortcut.splitHorizontal,
        'split-horizontal',
        AppIcons.columns2,
        canSplit
            ? () => unawaited(
                controller.splitTerminal(
                  selected.id,
                  SessionSplitAxis.horizontal,
                ),
              )
            : null,
      ),
      TerminalTool(
        AppShortcut.splitVertical,
        'split-vertical',
        AppIcons.rows2,
        canSplit
            ? () => unawaited(
                controller.splitTerminal(
                  selected.id,
                  SessionSplitAxis.vertical,
                ),
              )
            : null,
      ),
      if (widget.sessions.length > 1)
        TerminalTool(
          AppShortcut.inputSync,
          'input-sync',
          AppIcons.arrowLeftRight,
          _zoomed == null && (synced || controller.canSyncInput(tabId))
              ? () => controller.toggleInputSync(tabId)
              : null,
          label:
              (_zoomed != null
                      ? '还原分屏后可同步输入'
                      : synced
                      ? '同步输入中（点击关闭）'
                      : '同步输入到此页签的所有窗格')
                  .tr,
          selected: synced,
          accent: synced ? StatusColors.connecting : null,
        ),
      if (controller.canRecord(selected))
        TerminalTool(
          AppShortcut.recording,
          'record',
          recording ? AppIcons.square : AppIcons.record,
          controller.changingRecording(selected.id)
              ? null
              : () => unawaited(toggleRecording(controller, selected)),
          label: (recording ? '停止录制' : '录制当前窗格').tr,
          selected: recording,
          accent: recording ? StatusColors.failed : null,
        ),
      if (ssh)
        TerminalTool(
          AppShortcut.fileTransfer,
          'open-sftp',
          AppIcons.folderOpen,
          controller.canOpenFileTransfer(selected.id)
              ? () => unawaited(controller.openFileTransfer(selected.id))
              : null,
          label: '文件传输'.tr,
          divider: true,
        ),
      TerminalTool(
        AppShortcut.quickCommands,
        'toolbar-quick-commands',
        AppIcons.quickCommands,
        canExpandBottom
            ? () => _toggleQuickCommands(selected.id, keyboard: keyboard)
            : null,
        label: (quick ? '收起常用指令' : '展开常用指令').tr,
        tooltip: '常用指令'.tr,
        selected: quick,
        divider: !ssh,
      ),
      if (selected.isLocalShell || ssh)
        side(
          TerminalSidePanelKind.history,
          AppShortcut.terminalHistory,
          'history',
          AppIcons.history,
          '展开命令历史',
          '折叠命令历史',
          controller.terminalHistorySource(selected.id),
        ),
      if (ssh) ...[
        side(
          TerminalSidePanelKind.docker,
          AppShortcut.docker,
          'docker',
          AppIcons.container,
          '展开 Docker 管理',
          '折叠 Docker 管理',
          controller.dockerManagerSource(tabId),
          divider: true,
        ),
        side(
          TerminalSidePanelKind.processes,
          AppShortcut.processes,
          'processes',
          AppIcons.processes,
          '展开进程管理',
          '折叠进程管理',
          controller.processManagerSource(tabId),
        ),
        side(
          TerminalSidePanelKind.networkPorts,
          AppShortcut.networkPorts,
          'network-ports',
          AppIcons.networkPorts,
          '展开网络端口',
          '折叠网络端口',
          controller.networkPortsSource(tabId),
        ),
        side(
          TerminalSidePanelKind.firewall,
          AppShortcut.firewall,
          'firewall',
          AppIcons.firewall,
          '展开防火墙',
          '折叠防火墙',
          controller.firewallSource(tabId),
        ),
        side(
          TerminalSidePanelKind.crontab,
          AppShortcut.crontab,
          'crontab',
          AppIcons.calendarClock,
          '展开定时任务',
          '折叠定时任务',
          _crontabSource(selected),
        ),
        side(
          TerminalSidePanelKind.status,
          AppShortcut.serverStatus,
          'status',
          AppIcons.statusOverview,
          '展开服务状态',
          '折叠服务状态',
          controller.serverStatusSource(tabId),
        ),
      ],
    ];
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
    if (selected.usesStandaloneTerminal) {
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
    if (visible && panel != null) {
      _mountedPanels.putIfAbsent((
        hostId,
        panel,
      ), () => FocusNode(debugLabel: panel.name));
    }
    Widget buildPanel(TerminalSidePanelKind kind) {
      final focus = _mountedPanels[(hostId, kind)];
      if (focus == null) return const SizedBox.shrink();
      final enabled = active && panel == kind;
      void inspect(Object source, OperationsDetailsBuilder build) =>
          _showDetails(hostId, kind, source, build);

      final child = switch (kind) {
        TerminalSidePanelKind.status => ServerStatusPanel(
          source: controller.serverStatusSource(tabId, hostId: hostId),
          sourceUnavailableMessage: session.phase == SessionPhase.ready
              ? null
              : (session.phase.isBusy ? '连接建立后将显示服务状态' : '连接未就绪，暂无服务状态').tr,
          active: enabled,
        ),
        TerminalSidePanelKind.processes => ProcessManagerPanel(
          selectedHost: selectedHost,
          onShowDetails: inspect,
          source: controller.processManagerSource(tabId, hostId: hostId),
          active: enabled,
        ),
        TerminalSidePanelKind.docker => DockerManagerPanel(
          selectedHost: selectedHost,
          onShowDetails: inspect,
          source: controller.dockerManagerSource(tabId, hostId: hostId),
          // A retained inspector may build before this list on reactivation.
          onOpenLogs: controller.canOpenDockerLogs(session.id)
              ? (resource) async {
                  await controller.openDockerLogs(session.id, resource);
                }
              : null,
          onOpenTerminal: controller.canOpenDockerTerminal(session.id)
              ? (resource) async {
                  await controller.openDockerTerminal(session.id, resource);
                }
              : null,
          active: enabled,
        ),
        TerminalSidePanelKind.networkPorts => NetworkPortsPanel(
          selectedHost: selectedHost,
          onShowDetails: inspect,
          source: controller.networkPortsSource(tabId, hostId: hostId),
          hostname: session.host.hostname,
          active: enabled,
        ),
        TerminalSidePanelKind.firewall => FirewallPanel(
          source: controller.firewallSource(tabId, hostId: hostId),
          active: enabled,
        ),
        TerminalSidePanelKind.crontab => CrontabPanel(
          key: ObjectKey(session.engineSession),
          source: _crontabSource(session),
          hostname: session.host.copyWith(username: '').address,
          active: enabled,
          isCurrent: () =>
              controller.boundSession(session) != null &&
              controller.activeSessionId.value == session.id,
        ),
        // History is per login session, outside this per-host stack.
        TerminalSidePanelKind.history => const SizedBox.shrink(),
      };
      return TerminalToolScope(
        searchFocus: focus,
        onClose: () => _togglePanel(session, kind),
        onFocusTerminal: () => widget.onFocusSession?.call(session.id),
        child: ExcludeFocus(excluding: !enabled, child: child),
      );
    }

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
                tooltip: (context) =>
                    AppTheme.tooltip(context, child: Text(session.address)),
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
                for (final kind in TerminalSidePanelKind.values)
                  buildPanel(kind),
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
    List<TerminalTool> actions,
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
          final actionBar = TerminalToolStrip(
            tools: actions,
            border: palette.toolbarBorder,
          );
          if (!split && constraints.maxWidth < 260) {
            return Align(alignment: Alignment.centerRight, child: actionBar);
          }
          final contextWidth = split
              ? math.min(200.0, constraints.maxWidth * .55)
              : math.min(110.0, constraints.maxWidth * .22);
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
                        tooltip: (context) =>
                            AppTheme.tooltip(context, child: Text(title)),
                        child: titleText,
                      )
                    : titleText,
              ),
              if (selected.x11Status case final x11?
                  when selected.phase == SessionPhase.ready &&
                      width >= (split ? 216 : 110)) ...[
                const SizedBox(width: 6),
                AppIconButton(
                  key: ValueKey('terminal-x11-${selected.id}'),
                  semanticLabel: 'X11 · ${x11.label}',
                  tooltip: 'X11 · ${x11.label}\n${x11.hint}',
                  density: shadcn.ButtonDensity.compact,
                  icon: Text(
                    'X11',
                    style: secondary.copyWith(
                      color: x11.color,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  onPressed: () {
                    final center = Get.find<X11ForwardingController>();
                    center.openCenter();
                    center.focusService(selected.host.id);
                  },
                ),
              ],
              if (split) ...[
                if (width >= 180 && address.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  Flexible(
                    child: shadcn.Tooltip(
                      tooltip: (context) =>
                          AppTheme.tooltip(context, child: Text(address)),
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
