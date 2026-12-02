import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/forward/global_port_forward_controller.dart';
import '../../application/gateways/gateway_controller.dart';
import '../../domain/entities/forward_port.dart';
import '../../domain/entities/host.dart';
import '../../domain/entities/host_tree_item.dart';
import '../../domain/forward/port_forward_conflict.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../components/app_copy_button.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_select_field.dart';
import '../components/app_text_form_field.dart';
import '../localization/app_translations.dart';
import '../navigation/app_notice.dart';
import '../shell/widgets/host_tree_drag.dart';
import '../ssh/host_key_confirmation.dart';
import '../theme/app_theme.dart';

/// 全局唯一「端口转发中心」面板（面向左侧「服务」中的 SSH 服务）。
///
/// 关闭该页签仅关闭视图，后台端口转发继续运行；支持从侧栏拖入或下拉添加 SSH 服务、
/// 跨服务全局搜索与本地端口冲突检测、独立配置持久化以及每张服务卡片独立启停。
class PortForwardCenterPanel extends StatefulWidget {
  const PortForwardCenterPanel({super.key});

  @override
  State<PortForwardCenterPanel> createState() => _PortForwardCenterPanelState();
}

class _PortForwardCenterPanelState extends State<PortForwardCenterPanel> {
  late final GlobalPortForwardController _controller;
  final _scroll = ScrollController();
  final _search = TextEditingController();
  final _addServicePopover = shadcn.OverlayController();
  final _expandedServices = <String>{};
  final _cardKeys = <String, GlobalKey>{};
  String? _draggingHostId;
  Worker? _focusWorker;

  @override
  void initState() {
    super.initState();
    _controller = Get.find<GlobalPortForwardController>();
    _search.addListener(_onSearchChanged);
    final initialFocus = _controller.focusedHostId.value;
    if (initialFocus != null) {
      _expandedServices.add(initialFocus);
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _scrollToService(initialFocus),
      );
    } else if (_controller.orderedServices.length == 1) {
      _expandedServices.add(_controller.orderedServices.first.id);
    }
    _focusWorker = ever(_controller.focusedHostId, (String? id) {
      if (id == null || !mounted) return;
      setState(() => _expandedServices.add(id));
      WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToService(id));
    });
  }

  @override
  void dispose() {
    _focusWorker?.dispose();
    _addServicePopover.close();
    _search.removeListener(_onSearchChanged);
    _search.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _onSearchChanged() {
    if (mounted) setState(() {});
  }

  void _scrollToService(String id) {
    final targetContext = _cardKeys[id]?.currentContext;
    if (targetContext == null) return;
    unawaited(
      Scrollable.ensureVisible(
        targetContext,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOut,
        alignment: 0.1,
      ),
    );
  }

  Future<void> _runAction(Future<void> Function() action) async {
    try {
      await action();
    } on Object catch (err) {
      AppNotice.error(_errorText(err));
    }
  }

  String _errorText(Object err) => switch (err) {
    SshEngineException e => AppTranslations.error(e.message),
    StateError e => e.message.tr,
    _ => '$err',
  };

  void _handleAddService(String hostId, {int? insertAt}) {
    unawaited(
      _runAction(() async {
        await _controller.addService(hostId, insertAt: insertAt);
        if (mounted) {
          setState(() => _expandedServices.add(hostId));
          WidgetsBinding.instance.addPostFrameCallback(
            (_) => _scrollToService(hostId),
          );
        }
      }),
    );
  }

  void _handleRemoveService(String hostId) {
    unawaited(
      _runAction(() async {
        await _controller.removeService(hostId);
        if (mounted) {
          setState(() => _expandedServices.remove(hostId));
        }
      }),
    );
  }

  void _moveService(String draggedId, String targetId, {required bool after}) {
    if (draggedId == targetId) return;
    final ids = [for (final s in _controller.orderedServices) s.id];
    final from = ids.indexOf(draggedId);
    if (from < 0 || !ids.contains(targetId)) return;
    final next = List<String>.of(ids);
    final moved = next.removeAt(from);
    final targetIndex = next.indexOf(targetId);
    next.insert(after ? targetIndex + 1 : targetIndex, moved);
    var changed = false;
    for (var i = 0; i < ids.length; i++) {
      if (ids[i] != next[i]) {
        changed = true;
        break;
      }
    }
    if (!changed) return;
    unawaited(_runAction(() => _controller.reorderServices(next)));
  }

  void _toggleAddServiceMenu(BuildContext anchorContext) {
    if (_addServicePopover.hasOpenOverlay) {
      _addServicePopover.close();
      return;
    }
    final available = _controller.availableServicesToAdd;
    if (available.isEmpty) return;
    unawaited(
      _addServicePopover.show<void>(
        anchorContext,
        const shadcn.PopoverConfiguration(
          widthConstraint: shadcn.PopoverConstraint.flexible,
          anchorAlignment: Alignment.bottomLeft,
          alignment: Alignment.topLeft,
          offset: Offset(0, 4),
        ),
        adaptive: false,
        builder: (context) {
          final colors = shadcn.Theme.of(context).colorScheme;
          return shadcn.SurfaceCard(
            key: const ValueKey('global-forward-add-service-popover'),
            padding: const EdgeInsets.all(6),
            child: SizedBox(
              width: 240,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 260),
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 2,
                    children: [
                      for (final host in available)
                        shadcn.GhostButton(
                          key: ValueKey('global-forward-pick-svc-${host.id}'),
                          size: shadcn.ButtonSize.small,
                          alignment: Alignment.centerLeft,
                          onPressed: () {
                            _addServicePopover.close();
                            _handleAddService(host.id);
                          },
                          child: Row(
                            spacing: 6,
                            children: [
                              const AppIcon(AppIcons.terminal, size: 13),
                              Expanded(
                                child: Text(
                                  host.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 12.5,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ),
                              ConstrainedBox(
                                constraints: const BoxConstraints(maxWidth: 96),
                                child: Text(
                                  host.hostname,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 10.5,
                                    color: colors.mutedForeground,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  String? _jumpGatewayName(Host host) {
    final gatewayId = host.gatewayId;
    if (gatewayId == null || !Get.isRegistered<GatewayController>()) {
      return null;
    }
    return Get.find<GatewayController>().hosts
        .firstWhereOrNull((g) => g.id == gatewayId)
        ?.name;
  }

  bool _serviceMatchesQuery(Host host, List<ForwardPort> ports, String query) {
    if (query.isEmpty) return true;
    final lower = query.toLowerCase();
    if (host.name.toLowerCase().contains(lower) ||
        host.hostname.toLowerCase().contains(lower) ||
        host.address.toLowerCase().contains(lower)) {
      return true;
    }
    return ports.any((port) => _portMatchesQuery(port, lower));
  }

  static bool _portMatchesQuery(ForwardPort port, String lowerQuery) {
    if (lowerQuery.isEmpty) return true;
    return port.localPort.toString().contains(lowerQuery) ||
        port.bindHost.toLowerCase().contains(lowerQuery) ||
        port.targetHost.toLowerCase().contains(lowerQuery) ||
        port.targetPort.toString().contains(lowerQuery) ||
        port.note.toLowerCase().contains(lowerQuery);
  }

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    return Obx(() {
      _controller.config.value;
      _controller.servicesVersion.value;
      _controller.serviceRuntimes.length;
      for (final runtime in _controller.serviceRuntimes.values) {
        runtime.phase;
        runtime.error;
        runtime.errorLocalPort;
        runtime.hostKeyReview;
        runtime.hostKeyFailure;
      }

      final services = _controller.orderedServices;
      final availableServices = _controller.availableServicesToAdd;
      final conflicts = _controller.portConflicts;
      final conflictingPortCount = _controller.conflictingLocalPortCount;
      final conflictsByHost = <String, Map<int, PortForwardConflict>>{};
      for (final conflict in conflicts) {
        (conflictsByHost[conflict.hostId] ??= {})[conflict.portIndex] =
            conflict;
      }

      final runningServices = _controller.runningServiceCount;
      final busyServices = _controller.busyServiceCount;
      final failedServices = _controller.failedServiceCount;
      final runningMappings = _controller.runningMappingCount;
      final hasActive = _controller.activeServices.isNotEmpty;

      final (statusLabel, statusColor) = runningServices > 0
          ? (
              '运行中 · @count 服务'.trParams({'count': '$runningServices'}),
              _controller.errorPortServiceCount > 0
                  ? StatusColors.connecting
                  : StatusColors.ready,
            )
          : busyServices > 0
          ? ('连接中'.tr, StatusColors.connecting)
          : failedServices > 0
          ? ('连接异常'.tr, StatusColors.failed)
          : ('未启用'.tr, StatusColors.closed);

      final query = _search.text.trim();
      final lowerQuery = query.toLowerCase();
      final visibleServices = [
        for (final host in services)
          if (_serviceMatchesQuery(host, _controller.portsOf(host.id), query))
            host,
      ];

      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildHeader(
              colors: colors,
              statusLabel: statusLabel,
              statusColor: statusColor,
              runningMappings: runningMappings,
              hasActive: hasActive,
            ),
            const SizedBox(height: 12),
            _buildToolbar(
              colors: colors,
              services: services,
              availableServices: availableServices,
              conflictingPortCount: conflictingPortCount,
              query: query,
            ),
            const SizedBox(height: 8),
            Expanded(
              child: DragTarget<HostTreeItem>(
                key: const ValueKey('global-forward-sidebar-drop-zone'),
                onWillAcceptWithDetails: (details) =>
                    details.data is ServiceTerminalDrag &&
                    _controller.canAddService(details.data.id),
                onAcceptWithDetails: (details) {
                  if (details.data is ServiceTerminalDrag &&
                      _controller.canAddService(details.data.id)) {
                    _handleAddService(details.data.id);
                  }
                },
                builder: (context, candidates, _) {
                  final droppingFromSidebar = candidates.isNotEmpty;
                  if (services.isEmpty) {
                    return _buildEmptyServices(
                      colors,
                      dropping: droppingFromSidebar,
                    );
                  }
                  if (visibleServices.isEmpty) {
                    return Center(
                      child: Text(
                        '没有匹配的端口转发映射'.tr,
                        style: TextStyle(
                          fontSize: 13,
                          color: colors.mutedForeground,
                        ),
                      ),
                    );
                  }
                  return Container(
                    decoration: droppingFromSidebar
                        ? BoxDecoration(
                            border: Border.all(
                              color: colors.primary,
                              width: 1.5,
                            ),
                            borderRadius: BorderRadius.circular(8),
                          )
                        : null,
                    child: SingleChildScrollView(
                      controller: _scroll,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        spacing: 8,
                        children: [
                          for (
                            var index = 0;
                            index < visibleServices.length;
                            index++
                          )
                            () {
                              final host = visibleServices[index];
                              final realIndex = services.indexOf(host);
                              final cardKey = _cardKeys.putIfAbsent(
                                host.id,
                                GlobalKey.new,
                              );
                              final ports = _controller.portsOf(host.id);
                              final hostMatchedName =
                                  lowerQuery.isNotEmpty &&
                                  (host.name.toLowerCase().contains(
                                        lowerQuery,
                                      ) ||
                                      host.hostname.toLowerCase().contains(
                                        lowerQuery,
                                      ) ||
                                      host.address.toLowerCase().contains(
                                        lowerQuery,
                                      ));
                              final expanded =
                                  _expandedServices.contains(host.id) ||
                                  (lowerQuery.isNotEmpty && !hostMatchedName);
                              return _ServiceForwardCard(
                                key: ValueKey('global-forward-svc-${host.id}'),
                                cardKey: cardKey,
                                host: host,
                                jumpGatewayName: _jumpGatewayName(host),
                                ports: ports,
                                runtime: _controller.runtimeOf(host.id),
                                conflicts: conflictsByHost[host.id] ?? const {},
                                filterQuery: hostMatchedName ? '' : lowerQuery,
                                expanded: expanded,
                                dragging: _draggingHostId == host.id,
                                canReorder: lowerQuery.isEmpty,
                                canAcceptSidebarService:
                                    _controller.canAddService,
                                onToggleExpand: () => setState(() {
                                  if (!_expandedServices.remove(host.id)) {
                                    _expandedServices.add(host.id);
                                  }
                                }),
                                onStart: () => _runAction(
                                  () => _controller.startService(host.id),
                                ),
                                onStop: () => _runAction(
                                  () => _controller.stopService(host.id),
                                ),
                                onConfirmHostKey: (trust) => _controller
                                    .confirmHostKey(host.id, trust: trust),
                                onClearHostKeyAndRetry: () => _runAction(
                                  () =>
                                      _controller.clearHostKeyAndRetry(host.id),
                                ),
                                onRemove: () => _handleRemoveService(host.id),
                                onDragStarted: () =>
                                    setState(() => _draggingHostId = host.id),
                                onDragEnded: () {
                                  if (mounted && _draggingHostId == host.id) {
                                    setState(() => _draggingHostId = null);
                                  }
                                },
                                onAcceptDrop: (draggedId, {required after}) =>
                                    _moveService(
                                      draggedId,
                                      host.id,
                                      after: after,
                                    ),
                                onAcceptSidebarDrop:
                                    (hostId, {required after}) =>
                                        _handleAddService(
                                          hostId,
                                          insertAt: after
                                              ? realIndex + 1
                                              : realIndex,
                                        ),
                                onPortsChanged: (updatedPorts) => _runAction(
                                  () => _controller.updateServicePorts(
                                    host.id,
                                    updatedPorts,
                                  ),
                                ),
                              );
                            }(),
                          if (droppingFromSidebar)
                            Container(
                              padding: const EdgeInsets.symmetric(vertical: 10),
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                color: colors.primary.withValues(alpha: 0.06),
                                border: Border.all(color: colors.primary),
                                borderRadius: BorderRadius.circular(8),
                              ),
                              child: Text(
                                '松开以加入端口转发中心'.tr,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: colors.primary,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      );
    });
  }

  Widget _buildHeader({
    required shadcn.ColorScheme colors,
    required String statusLabel,
    required Color statusColor,
    required int runningMappings,
    required bool hasActive,
  }) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Wrap(
        spacing: 12,
        runSpacing: 8,
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              const AppIcon(AppIcons.arrowLeftRight, size: 18),
              Text(
                '端口转发中心'.tr,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
              shadcn.OutlineBadge(
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Container(
                      key: const ValueKey('global-forward-status-dot'),
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(
                        color: statusColor,
                        shape: BoxShape.circle,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Text(statusLabel),
                  ],
                ),
              ),
              if (runningMappings > 0)
                Text(
                  '@count 条映射运行中'.trParams({'count': '$runningMappings'}),
                  style: TextStyle(fontSize: 12, color: colors.mutedForeground),
                ),
            ],
          ),
          if (hasActive)
            shadcn.DestructiveButton(
              key: const ValueKey('global-forward-stop-all'),
              size: shadcn.ButtonSize.small,
              leading: const AppIcon(AppIcons.square, size: 14),
              onPressed: () => unawaited(_runAction(_controller.stopAll)),
              child: Text('全部停止'.tr),
            ),
        ],
      ),
      const SizedBox(height: 4),
      Text(
        '将 SSH 服务器上的远程端口映射到本地监听地址，关闭此页签保持后台运行'.tr,
        style: TextStyle(fontSize: 11.5, color: colors.mutedForeground),
      ),
    ],
  );

  Widget _buildToolbar({
    required shadcn.ColorScheme colors,
    required List<Host> services,
    required List<Host> availableServices,
    required int conflictingPortCount,
    required String query,
  }) => Wrap(
    spacing: 8,
    runSpacing: 6,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      if (services.isNotEmpty)
        SizedBox(
          width: 224,
          height: AppTheme.inputCompactMinHeight,
          child: shadcn.TextField(
            key: const ValueKey('global-forward-search'),
            controller: _search,
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
            placeholder: Text(
              '搜索端口、目标、备注或服务'.tr,
              style: const TextStyle(fontSize: AppTheme.inputCompactFontSize),
            ),
            style: const TextStyle(fontSize: AppTheme.inputCompactFontSize),
            features: [
              const shadcn.InputFeature.leading(
                AppIcon(AppIcons.search, size: 13),
              ),
              if (query.isNotEmpty)
                shadcn.InputFeature.trailing(
                  AppIconButton(
                    icon: const AppIcon(AppIcons.x, size: 12),
                    semanticLabel: '清空搜索'.tr,
                    density: shadcn.ButtonDensity.compact,
                    onPressed: _search.clear,
                  ),
                ),
            ],
          ),
        ),
      if (availableServices.isNotEmpty)
        Builder(
          builder: (anchorContext) => shadcn.OutlineButton(
            key: const ValueKey('global-forward-add-service'),
            size: shadcn.ButtonSize.small,
            onPressed: () => _toggleAddServiceMenu(anchorContext),
            leading: const AppIcon(AppIcons.plus, size: 13),
            child: Text('添加服务'.tr),
          ),
        ),
      if (services.isNotEmpty)
        Text(
          '已加入 @count 个服务'.trParams({'count': '${services.length}'}),
          style: TextStyle(fontSize: 12, color: colors.mutedForeground),
        ),
      if (conflictingPortCount > 0)
        Container(
          key: const ValueKey('global-forward-conflict-summary'),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
          decoration: BoxDecoration(
            color: StatusColors.connecting.withValues(alpha: 0.16),
            borderRadius: BorderRadius.circular(999),
          ),
          child: Text(
            '@count 处跨服务端口冲突'.trParams({'count': '$conflictingPortCount'}),
            style: const TextStyle(
              fontSize: 11.5,
              color: StatusColors.connecting,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
    ],
  );

  Widget _buildEmptyServices(
    shadcn.ColorScheme colors, {
    bool dropping = false,
  }) => Center(
    child: Container(
      constraints: const BoxConstraints(maxWidth: 460),
      padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 28),
      decoration: BoxDecoration(
        color: dropping
            ? colors.primary.withValues(alpha: 0.06)
            : AppTheme.surface(context),
        border: Border.all(
          color: dropping ? colors.primary : colors.border,
          width: dropping ? 1.5 : 1,
        ),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        spacing: 8,
        children: [
          AppIcon(
            AppIcons.arrowLeftRight,
            size: 24,
            color: dropping ? colors.primary : colors.mutedForeground,
          ),
          Text(
            (dropping ? '松开以加入端口转发中心' : '从左侧「服务」栏拖拽 SSH 服务到此处').tr,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 13.5,
              fontWeight: FontWeight.w600,
              color: dropping ? colors.primary : colors.foreground,
            ),
          ),
          Text(
            '也可点击上方「添加服务」或在侧栏 SSH 服务点击「端口转发」；映射配置统一保存在端口转发中心'.tr,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12, color: colors.mutedForeground),
          ),
        ],
      ),
    ),
  );
}

class _ServiceForwardCard extends StatefulWidget {
  const _ServiceForwardCard({
    required this.cardKey,
    required this.host,
    required this.jumpGatewayName,
    required this.ports,
    required this.runtime,
    required this.conflicts,
    required this.filterQuery,
    required this.expanded,
    required this.dragging,
    required this.canReorder,
    required this.canAcceptSidebarService,
    required this.onToggleExpand,
    required this.onStart,
    required this.onStop,
    required this.onConfirmHostKey,
    required this.onClearHostKeyAndRetry,
    required this.onRemove,
    required this.onDragStarted,
    required this.onDragEnded,
    required this.onAcceptDrop,
    required this.onAcceptSidebarDrop,
    required this.onPortsChanged,
    super.key,
  });

  final GlobalKey cardKey;
  final Host host;
  final String? jumpGatewayName;
  final List<ForwardPort> ports;
  final PortForwardServiceRuntime runtime;
  final Map<int, PortForwardConflict> conflicts;
  final String filterQuery;
  final bool expanded;
  final bool dragging;
  final bool canReorder;
  final bool Function(String hostId) canAcceptSidebarService;
  final VoidCallback onToggleExpand;
  final Future<void> Function() onStart;
  final Future<void> Function() onStop;
  final ValueChanged<bool> onConfirmHostKey;
  final Future<void> Function() onClearHostKeyAndRetry;
  final VoidCallback onRemove;
  final VoidCallback onDragStarted;
  final VoidCallback onDragEnded;
  final void Function(String draggedId, {required bool after}) onAcceptDrop;
  final void Function(String hostId, {required bool after}) onAcceptSidebarDrop;
  final Future<void> Function(List<ForwardPort> ports) onPortsChanged;

  @override
  State<_ServiceForwardCard> createState() => _ServiceForwardCardState();
}

class _EditablePortRow {
  _EditablePortRow(ForwardPort? port)
    : local = TextEditingController(text: port?.localPort.toString() ?? ''),
      host = TextEditingController(text: port?.targetHost ?? '127.0.0.1'),
      target = TextEditingController(text: port?.targetPort.toString() ?? ''),
      note = TextEditingController(text: port?.note ?? ''),
      bindHost = port?.bindHost ?? ForwardPort.loopbackBindHost,
      enabled = port?.enabled ?? true;

  final key = UniqueKey();
  final TextEditingController local;
  final TextEditingController host;
  final TextEditingController target;
  final TextEditingController note;
  String bindHost;
  bool enabled;

  bool get isBlank => local.text.trim().isEmpty && target.text.trim().isEmpty;

  void dispose() {
    local.dispose();
    host.dispose();
    target.dispose();
    note.dispose();
  }
}

class _ServiceForwardCardState extends State<_ServiceForwardCard> {
  static const _dragFeedbackAnchor = Offset(16, 16);

  final _form = GlobalKey<FormState>();
  List<_EditablePortRow> _rows = [];
  final _retired = <_EditablePortRow>[];
  Timer? _saveTimer;
  Future<void>? _pendingSave;
  bool _dirty = false;
  String? _localError;
  bool? _dropAfter;

  @override
  void initState() {
    super.initState();
    _loadRows(widget.ports);
  }

  @override
  void didUpdateWidget(covariant _ServiceForwardCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_dirty &&
        _pendingSave == null &&
        !listEquals(oldWidget.ports, widget.ports)) {
      _loadRows(widget.ports);
    }
  }

  @override
  void dispose() {
    _saveTimer?.cancel();
    if (_dirty && !widget.runtime.isAlive) {
      try {
        final ports = _readPorts();
        if (!listEquals(widget.ports, ports)) {
          unawaited(widget.onPortsChanged(ports));
        }
      } on StateError {
        // Incomplete draft should not overwrite saved configuration.
      }
    }
    for (final row in [..._rows, ..._retired]) {
      row.dispose();
    }
    super.dispose();
  }

  void _loadRows(List<ForwardPort> ports) {
    _retired.addAll(_rows);
    _rows = [for (final port in ports) _EditablePortRow(port)];
    _localError = null;
  }

  List<ForwardPort> _readPorts({bool allowEmpty = true}) {
    final ports = <ForwardPort>[];
    for (final row in _rows) {
      if (row.isBlank) continue;
      final local = int.tryParse(row.local.text.trim());
      final target = int.tryParse(row.target.text.trim());
      if (local == null || target == null) {
        throw StateError('请填写有效的端口（1-65535）');
      }
      ports.add(
        ForwardPort(
          localPort: local,
          bindHost: row.bindHost,
          targetHost: row.host.text.trim(),
          targetPort: target,
          enabled: row.enabled,
          note: row.note.text.trim(),
        ),
      );
    }
    ForwardPort.validateAll(ports, allowEmpty: allowEmpty);
    return ports;
  }

  void _scheduleSave() {
    if (widget.runtime.isAlive) return;
    _dirty = true;
    setState(() => _localError = null);
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 400), () {
      unawaited(_flushSave());
    });
  }

  Future<bool> _flushSave({bool allowEmpty = true}) async {
    _saveTimer?.cancel();
    if (widget.runtime.isAlive) return true;
    final List<ForwardPort> ports;
    try {
      ports = _readPorts(allowEmpty: allowEmpty);
    } on StateError catch (err) {
      if (mounted) setState(() => _localError = err.message);
      return false;
    }
    if (!listEquals(widget.ports, ports)) {
      final saving = widget.onPortsChanged(ports);
      _pendingSave = saving;
      try {
        await saving;
      } finally {
        if (identical(_pendingSave, saving)) _pendingSave = null;
      }
    }
    _dirty = false;
    if (mounted) setState(() => _localError = null);
    return true;
  }

  Future<void> _handleStart() async {
    final form = _form.currentState;
    if (form != null && !form.validate()) return;
    final saved = await _flushSave(allowEmpty: false);
    if (!saved || !mounted) return;
    await widget.onStart();
  }

  void _addMapping() {
    if (widget.runtime.isAlive) return;
    setState(() {
      _rows.add(_EditablePortRow(null));
      _localError = null;
    });
  }

  bool _isDropAfterOffset(Offset globalOffset) {
    final renderBox =
        widget.cardKey.currentContext?.findRenderObject() as RenderBox?;
    if (renderBox == null || !renderBox.hasSize) return false;
    final local = renderBox.globalToLocal(globalOffset);
    return local.dy >= renderBox.size.height / 2;
  }

  void _updateDropPosition(DragTargetDetails<String> details) {
    final next = _isDropAfterOffset(details.offset + _dragFeedbackAnchor);
    if (_dropAfter != next) setState(() => _dropAfter = next);
  }

  String? _validatePort(String? value) {
    final number = int.tryParse(value?.trim() ?? '');
    if (number == null || number < 1 || number > 65535) {
      return '请填写有效的端口（1-65535）'.tr;
    }
    return null;
  }

  bool _rowMatchesFilter(_EditablePortRow row) {
    final query = widget.filterQuery;
    if (query.isEmpty) return true;
    return row.local.text.toLowerCase().contains(query) ||
        row.bindHost.toLowerCase().contains(query) ||
        row.host.text.toLowerCase().contains(query) ||
        row.target.text.toLowerCase().contains(query) ||
        row.note.text.toLowerCase().contains(query);
  }

  Widget _buildDragHandle(shadcn.ColorScheme colors) {
    final handle = MouseRegion(
      cursor: SystemMouseCursors.grab,
      child: Padding(
        padding: const EdgeInsets.only(right: 6),
        child: AppIcon(
          AppIcons.dragVertical,
          size: 14,
          color: colors.mutedForeground,
        ),
      ),
    );
    return Draggable<String>(
      key: ValueKey('global-forward-svc-drag-${widget.host.id}'),
      data: widget.host.id,
      dragAnchorStrategy: (_, _, _) => _dragFeedbackAnchor,
      onDragStarted: widget.onDragStarted,
      onDragEnd: (_) => widget.onDragEnded(),
      onDraggableCanceled: (_, _) => widget.onDragEnded(),
      feedback: shadcn.SurfaceCard(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 6,
          children: [
            const AppIcon(AppIcons.dragVertical, size: 13),
            Text(
              widget.host.name,
              style: const TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
      ),
      child: shadcn.Tooltip(
        tooltip: (_) => shadcn.TooltipContainer(child: Text('拖拽调整顺序'.tr)),
        child: handle,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final runtime = widget.runtime;
    final phase = runtime.phase;
    final running = phase == PortForwardServicePhase.ready;
    final connecting = phase == PortForwardServicePhase.connecting;
    final stopping = phase == PortForwardServicePhase.stopping;
    final editable = !runtime.isAlive;
    final showHostKey = runtime.hostKeyReview != null && connecting;

    final (statusLabel, statusColor) = switch (phase) {
      PortForwardServicePhase.ready => (
        runtime.errorLocalPort != null ? '部分异常'.tr : '运行中'.tr,
        runtime.errorLocalPort != null
            ? StatusColors.connecting
            : StatusColors.ready,
      ),
      PortForwardServicePhase.connecting => ('连接中'.tr, StatusColors.connecting),
      PortForwardServicePhase.stopping => ('停止中'.tr, StatusColors.connecting),
      PortForwardServicePhase.failed => ('失败'.tr, StatusColors.failed),
      PortForwardServicePhase.stopped => ('未启用'.tr, StatusColors.closed),
    };

    final enabledCount = _rows.where((r) => !r.isBlank && r.enabled).length;
    final totalCount = _rows.where((r) => !r.isBlank).length;
    final hasWildcard = _rows.any(
      (r) => !r.isBlank && r.enabled && r.bindHost == ForwardPort.anyBindHost,
    );
    final visibleRows = [
      for (var i = 0; i < _rows.length; i++)
        if (_rowMatchesFilter(_rows[i])) (i, _rows[i]),
    ];

    return DragTarget<HostTreeItem>(
      onWillAcceptWithDetails: (details) {
        final allowed =
            details.data is ServiceTerminalDrag &&
            widget.canAcceptSidebarService(details.data.id);
        if (allowed) {
          final next = _isDropAfterOffset(details.offset);
          if (_dropAfter != next) setState(() => _dropAfter = next);
        }
        return allowed;
      },
      onMove: (details) {
        if (details.data is ServiceTerminalDrag &&
            widget.canAcceptSidebarService(details.data.id)) {
          final next = _isDropAfterOffset(details.offset);
          if (_dropAfter != next) setState(() => _dropAfter = next);
        }
      },
      onLeave: (_) {
        if (_dropAfter != null) setState(() => _dropAfter = null);
      },
      onAcceptWithDetails: (details) {
        final after = _isDropAfterOffset(details.offset);
        setState(() => _dropAfter = null);
        if (details.data is ServiceTerminalDrag &&
            widget.canAcceptSidebarService(details.data.id)) {
          widget.onAcceptSidebarDrop(details.data.id, after: after);
        }
      },
      builder: (context, _, _) => DragTarget<String>(
        onWillAcceptWithDetails: (details) {
          final allowed = widget.canReorder && details.data != widget.host.id;
          if (allowed) _updateDropPosition(details);
          return allowed;
        },
        onMove: _updateDropPosition,
        onLeave: (_) {
          if (_dropAfter != null) setState(() => _dropAfter = null);
        },
        onAcceptWithDetails: (details) {
          final after = _isDropAfterOffset(
            details.offset + _dragFeedbackAnchor,
          );
          setState(() => _dropAfter = null);
          if (widget.canReorder && details.data != widget.host.id) {
            widget.onAcceptDrop(details.data, after: after);
          }
        },
        builder: (context, _, _) => Stack(
          clipBehavior: Clip.none,
          children: [
            Opacity(
              opacity: widget.dragging ? 0.45 : 1,
              child: Container(
                key: widget.cardKey,
                decoration: BoxDecoration(
                  color: colors.card,
                  border: Border.all(color: colors.border),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                      child: Row(
                        children: [
                          if (widget.canReorder) _buildDragHandle(colors),
                          Expanded(
                            child: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: widget.onToggleExpand,
                              child: Wrap(
                                spacing: 8,
                                runSpacing: 4,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  Text(
                                    widget.host.name,
                                    style: const TextStyle(
                                      fontSize: 13,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 6,
                                      vertical: 1,
                                    ),
                                    decoration: BoxDecoration(
                                      color: colors.muted,
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                    child: Text(
                                      widget.host.serviceType.label,
                                      style: TextStyle(
                                        fontSize: 11,
                                        color: colors.mutedForeground,
                                      ),
                                    ),
                                  ),
                                  if (widget.jumpGatewayName case final gwName?)
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 6,
                                        vertical: 1,
                                      ),
                                      decoration: BoxDecoration(
                                        color: colors.muted,
                                        borderRadius: BorderRadius.circular(4),
                                      ),
                                      child: Text(
                                        '经 @gateway'.trParams({
                                          'gateway': gwName,
                                        }),
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: colors.mutedForeground,
                                        ),
                                      ),
                                    ),
                                  Text(
                                    widget.host.address,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: colors.mutedForeground,
                                    ),
                                  ),
                                  Row(
                                    mainAxisSize: MainAxisSize.min,
                                    spacing: 4,
                                    children: [
                                      Container(
                                        width: 6.5,
                                        height: 6.5,
                                        decoration: BoxDecoration(
                                          color: statusColor,
                                          shape: BoxShape.circle,
                                        ),
                                      ),
                                      Text(
                                        statusLabel,
                                        style: TextStyle(
                                          fontSize: 11.5,
                                          color: statusColor,
                                        ),
                                      ),
                                    ],
                                  ),
                                  Text(
                                    '@count 条映射'.trParams({
                                      'count': '$totalCount',
                                    }),
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: colors.mutedForeground,
                                    ),
                                  ),
                                  if (widget.conflicts.isNotEmpty)
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 6,
                                        vertical: 1,
                                      ),
                                      decoration: BoxDecoration(
                                        color: StatusColors.connecting
                                            .withValues(alpha: 0.16),
                                        borderRadius: BorderRadius.circular(4),
                                      ),
                                      child: Text(
                                        '@count 冲突'.trParams({
                                          'count': '${widget.conflicts.length}',
                                        }),
                                        style: const TextStyle(
                                          fontSize: 11,
                                          color: StatusColors.connecting,
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          if (phase == PortForwardServicePhase.failed &&
                              runtime.hostKeyFailure?.hasChanged == true)
                            Padding(
                              padding: const EdgeInsets.only(right: 6),
                              child: shadcn.OutlineButton(
                                key: ValueKey(
                                  'global-forward-svc-clear-host-key-${widget.host.id}',
                                ),
                                size: shadcn.ButtonSize.small,
                                leading: const AppIcon(
                                  AppIcons.trash2,
                                  size: 13,
                                ),
                                onPressed: () =>
                                    unawaited(widget.onClearHostKeyAndRetry()),
                                child: Text('清除指纹并重试'.tr),
                              ),
                            ),
                          if (running || stopping)
                            shadcn.OutlineButton(
                              key: ValueKey(
                                'global-forward-svc-stop-${widget.host.id}',
                              ),
                              size: shadcn.ButtonSize.small,
                              onPressed: stopping
                                  ? null
                                  : () => unawaited(widget.onStop()),
                              leading: stopping
                                  ? const SizedBox.square(
                                      dimension: 12,
                                      child: shadcn.CircularProgressIndicator(
                                        strokeWidth: 1.8,
                                      ),
                                    )
                                  : const AppIcon(AppIcons.square, size: 12),
                              child: Text('停止转发'.tr),
                            )
                          else if (connecting)
                            shadcn.OutlineButton(
                              key: ValueKey(
                                'global-forward-svc-cancel-${widget.host.id}',
                              ),
                              size: shadcn.ButtonSize.small,
                              onPressed: () => unawaited(widget.onStop()),
                              child: Text('取消连接'.tr),
                            )
                          else
                            shadcn.PrimaryButton(
                              key: ValueKey(
                                'global-forward-svc-start-${widget.host.id}',
                              ),
                              size: shadcn.ButtonSize.small,
                              leading: const AppIcon(AppIcons.play, size: 12),
                              onPressed: () => unawaited(_handleStart()),
                              child: Text('启动转发'.tr),
                            ),
                          const SizedBox(width: 4),
                          AppIconButton(
                            key: ValueKey(
                              'global-forward-svc-remove-${widget.host.id}',
                            ),
                            icon: const AppIcon(AppIcons.x, size: 14),
                            tooltip:
                                (editable ? '移出端口转发' : '请先停止端口转发后再移出服务').tr,
                            onPressed: editable ? widget.onRemove : null,
                          ),
                          AppIconButton(
                            key: ValueKey(
                              'global-forward-svc-expand-${widget.host.id}',
                            ),
                            icon: AppIcon(
                              widget.expanded
                                  ? AppIcons.chevronDown
                                  : AppIcons.chevronRight,
                              size: 15,
                            ),
                            tooltip: (widget.expanded ? '折叠映射' : '展开映射').tr,
                            onPressed: widget.onToggleExpand,
                          ),
                        ],
                      ),
                    ),
                    if (_localError != null || runtime.error != null)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                        child: Text(
                          _localError?.tr ??
                              AppTranslations.error(runtime.error!),
                          style: TextStyle(
                            fontSize: 11.5,
                            color: colors.destructive,
                          ),
                        ),
                      ),
                    if (widget.expanded) ...[
                      Container(height: 1, color: colors.border),
                      Padding(
                        padding: const EdgeInsets.all(10),
                        child: Form(
                          key: _form,
                          onChanged: _scheduleSave,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            spacing: 8,
                            children: [
                              Wrap(
                                spacing: 10,
                                runSpacing: 4,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  Text(
                                    '目标地址由该 SSH 服务所在主机访问，127.0.0.1 指该 SSH 服务器本机'
                                        .tr,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: colors.mutedForeground,
                                    ),
                                  ),
                                  if (!editable)
                                    Text(
                                      '运行中配置已锁定，停止转发后可修改'.tr,
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        color: colors.mutedForeground,
                                      ),
                                    ),
                                ],
                              ),
                              if (showHostKey)
                                HostKeyConfirmation(
                                  review: runtime.hostKeyReview!,
                                  onDecision: widget.onConfirmHostKey,
                                ),
                              if (hasWildcard)
                                Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 6,
                                  ),
                                  decoration: BoxDecoration(
                                    color: StatusColors.connecting.withValues(
                                      alpha: 0.1,
                                    ),
                                    border: Border.all(
                                      color: StatusColors.connecting.withValues(
                                        alpha: 0.35,
                                      ),
                                    ),
                                    borderRadius: BorderRadius.circular(6),
                                  ),
                                  child: Text(
                                    '已选择监听所有网卡（0.0.0.0），同一网络中的其他设备可能访问这些本地端口'
                                        .tr,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: colors.foreground,
                                    ),
                                  ),
                                ),
                              if (visibleRows.isEmpty)
                                Padding(
                                  padding: const EdgeInsets.symmetric(
                                    vertical: 6,
                                  ),
                                  child: Text(
                                    (_rows.isEmpty ? '尚未配置端口映射' : '没有匹配的端口转发映射')
                                        .tr,
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: colors.mutedForeground,
                                    ),
                                  ),
                                )
                              else
                                LayoutBuilder(
                                  builder: (context, constraints) {
                                    final wide = constraints.maxWidth >= 700;
                                    return Column(
                                      crossAxisAlignment:
                                          CrossAxisAlignment.stretch,
                                      spacing: 6,
                                      children: [
                                        for (final (rowIndex, row)
                                            in visibleRows)
                                          _buildMappingRow(
                                            colors: colors,
                                            index: rowIndex,
                                            row: row,
                                            editable: editable,
                                            wide: wide,
                                            conflict:
                                                widget.conflicts[rowIndex],
                                            hasRuntimeError:
                                                runtime.errorLocalPort !=
                                                    null &&
                                                int.tryParse(
                                                      row.local.text.trim(),
                                                    ) ==
                                                    runtime.errorLocalPort,
                                          ),
                                      ],
                                    );
                                  },
                                ),
                              Row(
                                spacing: 10,
                                children: [
                                  shadcn.OutlineButton(
                                    key: ValueKey(
                                      'global-forward-add-mapping-${widget.host.id}',
                                    ),
                                    size: shadcn.ButtonSize.small,
                                    leading: const AppIcon(
                                      AppIcons.plus,
                                      size: 13,
                                    ),
                                    onPressed: editable ? _addMapping : null,
                                    child: Text('添加映射'.tr),
                                  ),
                                  Text(
                                    '已启用 @enabled / @total'.trParams({
                                      'enabled': '$enabledCount',
                                      'total': '$totalCount',
                                    }),
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: colors.mutedForeground,
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            if (_dropAfter != null)
              Positioned(
                left: 0,
                right: 0,
                top: _dropAfter! ? null : -4,
                bottom: _dropAfter! ? -4 : null,
                child: IgnorePointer(
                  child: Container(
                    height: 2.5,
                    decoration: BoxDecoration(
                      color: colors.primary,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildMappingRow({
    required shadcn.ColorScheme colors,
    required int index,
    required _EditablePortRow row,
    required bool editable,
    required bool wide,
    required PortForwardConflict? conflict,
    required bool hasRuntimeError,
  }) {
    final hostId = widget.host.id;
    final checkbox = shadcn.Checkbox(
      key: ValueKey('global-forward-enable-$hostId-$index'),
      state: row.enabled
          ? shadcn.CheckboxState.checked
          : shadcn.CheckboxState.unchecked,
      onChanged: editable
          ? (state) {
              setState(
                () => row.enabled = state == shadcn.CheckboxState.checked,
              );
              _scheduleSave();
            }
          : null,
    );
    final bindHost = AppSelectField<String>(
      key: ValueKey('global-forward-bind-$hostId-$index'),
      initialValue: row.bindHost,
      label: '监听地址'.tr,
      showLabel: false,
      compact: true,
      items: [
        AppSelectOption(
          value: ForwardPort.loopbackBindHost,
          child: Text('仅本机 (127.0.0.1)'.tr),
        ),
        AppSelectOption(
          value: ForwardPort.anyBindHost,
          child: Text('所有网卡 (0.0.0.0)'.tr),
        ),
      ],
      onChanged: editable
          ? (value) {
              if (value == null) return;
              setState(() => row.bindHost = value);
              _scheduleSave();
            }
          : null,
    );
    final local = AppTextFormField(
      key: ValueKey('global-forward-local-$hostId-$index'),
      controller: row.local,
      enabled: editable,
      compact: true,
      decoration: AppInputDecoration(hintText: '本地端口'.tr),
      validator: (value) {
        if (row.isBlank) return null;
        final err = _validatePort(value);
        if (err != null) return err;
        final number = int.parse(value!.trim());
        return _rows
                    .where((p) => int.tryParse(p.local.text.trim()) == number)
                    .length >
                1
            ? '本地端口不能重复'.tr
            : null;
      },
    );
    final hostField = AppTextFormField(
      key: ValueKey('global-forward-host-$hostId-$index'),
      controller: row.host,
      enabled: editable,
      compact: true,
      decoration: const AppInputDecoration(hintText: '127.0.0.1'),
      validator: (value) => row.isBlank || (value?.trim().isNotEmpty ?? false)
          ? null
          : '请填写有效的目标地址'.tr,
    );
    final target = AppTextFormField(
      key: ValueKey('global-forward-target-$hostId-$index'),
      controller: row.target,
      enabled: editable,
      compact: true,
      decoration: AppInputDecoration(hintText: '目标端口'.tr),
      validator: (value) => row.isBlank ? null : _validatePort(value),
    );
    final note = AppTextFormField(
      key: ValueKey('global-forward-note-$hostId-$index'),
      controller: row.note,
      enabled: editable,
      compact: true,
      decoration: AppInputDecoration(hintText: '备注'.tr),
      validator: (value) {
        if (row.isBlank || value == null) return null;
        final trimmed = value.trim();
        if (trimmed.length > 200 ||
            trimmed.contains('\n') ||
            trimmed.contains('\r')) {
          return '备注长度不能超过 200 个字符'.tr;
        }
        return null;
      },
    );
    final actions = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        ValueListenableBuilder<TextEditingValue>(
          valueListenable: row.local,
          builder: (context, value, _) {
            final port = int.tryParse(value.text.trim());
            if (port == null || port < 1 || port > 65535) {
              return const SizedBox(width: 26);
            }
            return SizedBox(
              width: 26,
              height: 28,
              child: AppCopyButton(
                key: ValueKey('global-forward-copy-$hostId-$port'),
                text: '127.0.0.1:$port',
                size: 13,
                semanticLabel: '复制本地地址'.tr,
              ),
            );
          },
        ),
        SizedBox(
          width: 28,
          height: 28,
          child: AppIconButton(
            key: ValueKey('global-forward-delete-$hostId-$index'),
            icon: const AppIcon(AppIcons.trash2, size: 14),
            semanticLabel: '移除映射'.tr,
            tooltip: '移除映射'.tr,
            onPressed: editable
                ? () {
                    setState(() {
                      _rows.remove(row);
                      _retired.add(row);
                    });
                    _scheduleSave();
                  }
                : null,
          ),
        ),
      ],
    );
    final arrow = Padding(
      padding: const EdgeInsets.fromLTRB(4, 7, 4, 0),
      child: AppIcon(
        AppIcons.arrowRight,
        size: 13,
        color: colors.mutedForeground,
      ),
    );

    final rowContent = wide
        ? Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(padding: const EdgeInsets.only(top: 5), child: checkbox),
              const SizedBox(width: 6),
              Expanded(
                child: Opacity(
                  opacity: row.enabled ? 1 : 0.6,
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(width: 142, child: bindHost),
                      const SizedBox(width: 6),
                      SizedBox(width: 78, child: local),
                      arrow,
                      Expanded(flex: 3, child: hostField),
                      const SizedBox(width: 6),
                      SizedBox(width: 78, child: target),
                      const SizedBox(width: 6),
                      Expanded(flex: 3, child: note),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 4),
              actions,
            ],
          )
        : Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 5,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 5),
                    child: checkbox,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Opacity(
                      opacity: row.enabled ? 1 : 0.6,
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          SizedBox(width: 76, child: local),
                          arrow,
                          Expanded(child: hostField),
                          const SizedBox(width: 6),
                          SizedBox(width: 76, child: target),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  actions,
                ],
              ),
              Padding(
                padding: const EdgeInsets.only(left: 26),
                child: Opacity(
                  opacity: row.enabled ? 1 : 0.6,
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(width: 144, child: bindHost),
                      const SizedBox(width: 6),
                      Expanded(child: note),
                    ],
                  ),
                ),
              ),
            ],
          );

    final borderColor = hasRuntimeError
        ? colors.destructive.withValues(alpha: 0.55)
        : conflict != null
        ? StatusColors.connecting.withValues(alpha: 0.55)
        : null;

    return Container(
      key: row.key,
      padding: borderColor != null
          ? const EdgeInsets.fromLTRB(6, 5, 6, 5)
          : const EdgeInsets.symmetric(vertical: 2),
      decoration: borderColor != null
          ? BoxDecoration(
              color:
                  (hasRuntimeError
                          ? colors.destructive
                          : StatusColors.connecting)
                      .withValues(alpha: 0.06),
              border: Border.all(color: borderColor),
              borderRadius: BorderRadius.circular(6),
            )
          : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 4,
        children: [
          rowContent,
          if (conflict != null)
            Padding(
              padding: const EdgeInsets.only(left: 26),
              child: Text(
                '本地端口 @port 与服务「@services」冲突'.trParams({
                  'port': '${conflict.localPort}',
                  'services': conflict.conflictingHostNames.join('、'),
                }),
                style: const TextStyle(
                  fontSize: 11,
                  color: StatusColors.connecting,
                ),
              ),
            ),
        ],
      ),
    );
  }
}
