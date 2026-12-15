import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/forward/global_port_forward_controller.dart';
import '../../application/gateways/gateway_controller.dart';
import '../../domain/entities/forward_port.dart';
import '../../domain/entities/host.dart';
import '../../domain/forward/port_forward_conflict.dart';
import '../../domain/gateways/gateway_chain.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../components/app_copy_button.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_select_field.dart';
import '../components/app_text_form_field.dart';
import '../components/connection_tree_select_popup.dart';
import '../localization/app_translations.dart';
import '../navigation/app_notice.dart';
import '../shell/session_presentation.dart';
import '../shell/widgets/reorderable_host_card.dart';
import '../ssh/host_key_confirmation.dart';
import '../theme/app_theme.dart';

/// 全局唯一「端口转发」面板（面向左侧「服务」中的 SSH 服务）。
///
/// 关闭该页签仅关闭视图，后台端口转发继续运行；支持从侧栏拖入或下拉添加 SSH 服务、
/// 跨服务全局搜索与本地端口冲突检测、独立配置持久化以及每张服务卡片独立启停。
class PortForwardCenterPanel extends StatefulWidget {
  const PortForwardCenterPanel({super.key});

  @override
  State<PortForwardCenterPanel> createState() => _PortForwardCenterPanelState();
}

enum _ForwardDirectionFilter { all, local, remote }

class _PortForwardCenterPanelState extends State<PortForwardCenterPanel> {
  late final GlobalPortForwardController _controller;
  final _scroll = ScrollController();
  final _search = TextEditingController();
  final _addServicePopover = shadcn.OverlayController();
  final _expandedServices = <String>{};
  final _cardKeys = <String, GlobalKey>{};
  String _query = '';
  _ForwardDirectionFilter _directionFilter = _ForwardDirectionFilter.all;
  String? _revealedHostId;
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
      _revealService(id);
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
    final query = _search.text.trim();
    if (!mounted || query == _query) return;
    setState(() {
      _query = query;
      _revealedHostId = null;
    });
  }

  void _revealService(String id) {
    setState(() {
      _revealedHostId = id;
      _expandedServices.add(id);
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => _scrollToService(id));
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

  Future<bool> _runAction(Future<void> Function() action) async {
    try {
      await action();
      return true;
    } on Object catch (err) {
      AppNotice.error(_errorText(err));
      return false;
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
        if (mounted) _revealService(hostId);
      }),
    );
  }

  Future<void> _handleRemoveService(Host host) async {
    if (!await confirmHostCardRemoval(host, gateway: false) || !mounted) return;
    await _runAction(() async {
      await _controller.removeService(host.id);
      if (!mounted) return;
      setState(() {
        _expandedServices.remove(host.id);
        if (_revealedHostId == host.id) _revealedHostId = null;
      });
    });
  }

  void _moveService(String draggedId, String targetId, {required bool after}) {
    final next = reorderedHostIds(
      _controller.orderedServices,
      draggedId,
      targetId,
      after: after,
    );
    if (next != null) {
      unawaited(_runAction(() => _controller.reorderServices(next)));
    }
  }

  Future<void> _toggleAddServiceMenu(BuildContext anchorContext) async {
    final id = await toggleConnectionTreeMenu(
      anchorContext,
      controller: _addServicePopover,
      popupKey: const ValueKey('global-forward-add-service-popover'),
      popup: ConnectionTreeSelectPopup.sshServices(
        keyPrefix: 'global-forward-add-service',
        optionKeyPrefix: 'global-forward-pick-svc',
        candidates: () => _controller.availableServicesToAdd,
      ),
    );
    if (mounted && id != null) _handleAddService(id);
  }

  String? _jumpGatewayLabel(Host host) {
    final gatewayId = host.gatewayId;
    if (gatewayId == null || !Get.isRegistered<GatewayController>()) {
      return null;
    }
    final chain = describeGatewayChainById(
      gatewayId,
      Get.find<GatewayController>().entriesById,
    );
    return chain.error?.tr ?? '经 @gateway'.trParams({'gateway': chain.label});
  }

  bool _matchesDirectionFilter(ForwardPortDirection direction) =>
      switch (_directionFilter) {
        _ForwardDirectionFilter.all => true,
        _ForwardDirectionFilter.local => direction.isLocal,
        _ForwardDirectionFilter.remote => direction.isRemote,
      };

  bool _matchesPorts(List<ForwardPort> ports, String lowerQuery) =>
      (_directionFilter == _ForwardDirectionFilter.all && lowerQuery.isEmpty) ||
      ports.any(
        (port) =>
            _matchesDirectionFilter(port.direction) &&
            _portMatchesQuery(port, lowerQuery),
      );

  static bool _matchesDirectionKeyword(
    ForwardPortDirection direction,
    String lowerQuery,
  ) {
    if (direction.isLocal) {
      return '本地'.contains(lowerQuery) ||
          '-l'.contains(lowerQuery) ||
          'local'.contains(lowerQuery);
    }
    return '远程'.contains(lowerQuery) ||
        '-r'.contains(lowerQuery) ||
        'remote'.contains(lowerQuery);
  }

  static bool _portMatchesQuery(ForwardPort port, String lowerQuery) {
    if (lowerQuery.isEmpty) return true;
    return port.listenPort.toString().contains(lowerQuery) ||
        port.bindHost.toLowerCase().contains(lowerQuery) ||
        port.targetHost.toLowerCase().contains(lowerQuery) ||
        port.targetPort.toString().contains(lowerQuery) ||
        port.note.toLowerCase().contains(lowerQuery) ||
        _matchesDirectionKeyword(port.direction, lowerQuery);
  }

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    return Obx(() {
      final services = _controller.configuredServices;
      final availableServices = _controller.availableServicesToAdd;
      final conflicts = _controller.portConflicts;
      final conflictingPortCount = countConflictingLocalPorts(conflicts);
      final conflictsByHost = <String, Map<int, PortForwardConflict>>{};
      for (final conflict in conflicts) {
        (conflictsByHost[conflict.hostId] ??= {})[conflict.portIndex] =
            conflict;
      }

      final summary = _controller.summary;
      final (statusLabel, statusColor) = summary.running > 0
          ? (
              '运行中 · @count 服务'.trParams({'count': '${summary.running}'}),
              summary.withErrors > 0
                  ? StatusColors.connecting
                  : StatusColors.ready,
            )
          : summary.busy > 0
          ? ('连接中'.tr, StatusColors.connecting)
          : summary.failed > 0
          ? ('连接异常'.tr, StatusColors.failed)
          : ('未启用'.tr, StatusColors.closed);

      final query = _query;
      final lowerQuery = query.toLowerCase();
      final cards = <Widget>[];
      for (final (realIndex, item) in services.indexed) {
        final host = item.host;
        final ports = item.entry.ports;
        final hostMatchedName =
            lowerQuery.isNotEmpty &&
            (host.name.toLowerCase().contains(lowerQuery) ||
                host.hostname.toLowerCase().contains(lowerQuery) ||
                host.address.toLowerCase().contains(lowerQuery));
        if (host.id != _revealedHostId &&
            !_matchesPorts(ports, hostMatchedName ? '' : lowerQuery)) {
          continue;
        }
        final cardKey = _cardKeys.putIfAbsent(host.id, GlobalKey.new);
        final expanded =
            _expandedServices.contains(host.id) ||
            _directionFilter != _ForwardDirectionFilter.all ||
            (lowerQuery.isNotEmpty && !hostMatchedName);
        cards.add(
          _ServiceForwardCard(
            key: ValueKey(host.id),
            cardKey: cardKey,
            host: host,
            jumpGatewayLabel: _jumpGatewayLabel(host),
            ports: ports,
            runtime: _controller.runtimeOf(host.id),
            conflicts: conflictsByHost[host.id] ?? const {},
            filterQuery: host.id == _revealedHostId || hostMatchedName
                ? ''
                : lowerQuery,
            directionFilter: _directionFilter,
            expanded: expanded,
            dragging: _draggingHostId == host.id,
            canReorder: lowerQuery.isEmpty,
            canAcceptSidebarService: _controller.canAddService,
            onToggleExpand: () => setState(() {
              if (!_expandedServices.remove(host.id)) {
                _expandedServices.add(host.id);
              }
            }),
            onStart: () => _runAction(() => _controller.startService(host.id)),
            onStop: () => _runAction(() => _controller.stopService(host.id)),
            onConfirmHostKey: (trust) =>
                _controller.confirmHostKey(host.id, trust: trust),
            onClearHostKeyAndRetry: () =>
                _runAction(() => _controller.clearHostKeyAndRetry(host.id)),
            onRemove: () => unawaited(_handleRemoveService(host)),
            onDragStarted: () => setState(() => _draggingHostId = host.id),
            onDragEnded: () {
              if (mounted && _draggingHostId == host.id) {
                setState(() => _draggingHostId = null);
              }
            },
            onAcceptDrop: (draggedId, {required after}) =>
                _moveService(draggedId, host.id, after: after),
            onAcceptSidebarDrop: (hostId, {required after}) =>
                _handleAddService(
                  hostId,
                  insertAt: after ? realIndex + 1 : realIndex,
                ),
            onPortsChanged: (updatedPorts) => _runAction(
              () => _controller.updateServicePorts(host.id, updatedPorts),
            ),
          ),
        );
      }

      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildHeader(
              colors: colors,
              statusLabel: statusLabel,
              statusColor: statusColor,
              runningMappings: summary.mappings,
              hasActive: summary.running + summary.busy > 0,
            ),
            const SizedBox(height: 12),
            _buildToolbar(
              colors: colors,
              serviceCount: services.length,
              availableServices: availableServices,
              conflictingPortCount: conflictingPortCount,
              query: query,
            ),
            const SizedBox(height: 8),
            Expanded(
              child: HostCardList(
                controller: _scroll,
                canAcceptService: _controller.canAddService,
                onDrop: _handleAddService,
                filteredEmpty: services.isNotEmpty && cards.isEmpty,
                cards: cards,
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
          WorkspaceCenter.forward.panelHeading(
            statusLabel,
            statusColor,
            dotKey: const ValueKey('global-forward-status-dot'),
            trailing: runningMappings > 0
                ? Text(
                    '@count 条映射运行中'.trParams({'count': '$runningMappings'}),
                    style: TextStyle(
                      fontSize: 12,
                      color: colors.mutedForeground,
                    ),
                  )
                : null,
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
        '支持本地转发（本地访问远端）与远程转发（远端访问本地），关闭此页签保持后台运行'.tr,
        style: TextStyle(fontSize: 12, color: colors.mutedForeground),
      ),
    ],
  );

  Widget _buildToolbar({
    required shadcn.ColorScheme colors,
    required int serviceCount,
    required List<Host> availableServices,
    required int conflictingPortCount,
    required String query,
  }) => Wrap(
    spacing: 8,
    runSpacing: 6,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      if (serviceCount > 0) ...[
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
        SizedBox(
          width: 176,
          child: shadcn.RadioGroup<_ForwardDirectionFilter>(
            value: _directionFilter,
            onChanged: (value) => setState(() {
              _directionFilter = value;
              _revealedHostId = null;
            }),
            child: Row(
              children: [
                for (final item in _ForwardDirectionFilter.values) ...[
                  if (item != _ForwardDirectionFilter.all)
                    const SizedBox(width: 4),
                  Expanded(
                    child: shadcn.RadioCard<_ForwardDirectionFilter>(
                      key: ValueKey('global-forward-filter-${item.name}'),
                      value: item,
                      theme: const shadcn.RadioCardTheme(
                        padding: EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 4,
                        ),
                      ),
                      child: Center(
                        child: Text(
                          switch (item) {
                            _ForwardDirectionFilter.all => '全部'.tr,
                            _ForwardDirectionFilter.local => '本地'.tr,
                            _ForwardDirectionFilter.remote => '远程'.tr,
                          },
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 11),
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ],
      if (availableServices.isNotEmpty)
        Builder(
          builder: (anchorContext) => shadcn.OutlineButton(
            key: const ValueKey('global-forward-add-service'),
            size: shadcn.ButtonSize.small,
            onPressed: () => unawaited(_toggleAddServiceMenu(anchorContext)),
            leading: const AppIcon(AppIcons.plus, size: 13),
            child: Text('添加服务'.tr),
          ),
        ),
      if (serviceCount > 0)
        Text(
          '已加入 @count 个服务'.trParams({'count': '$serviceCount'}),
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
              fontSize: 12,
              color: StatusColors.connecting,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
    ],
  );
}

class _ServiceForwardCard extends StatefulWidget {
  const _ServiceForwardCard({
    required this.cardKey,
    required this.host,
    required this.jumpGatewayLabel,
    required this.ports,
    required this.runtime,
    required this.conflicts,
    required this.filterQuery,
    required this.directionFilter,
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
  final String? jumpGatewayLabel;
  final List<ForwardPort> ports;
  final PortForwardServiceRuntime runtime;
  final Map<int, PortForwardConflict> conflicts;
  final String filterQuery;
  final _ForwardDirectionFilter directionFilter;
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
  final Future<bool> Function(List<ForwardPort> ports) onPortsChanged;

  @override
  State<_ServiceForwardCard> createState() => _ServiceForwardCardState();
}

class _EditablePortRow {
  _EditablePortRow(ForwardPort? port, {ForwardPortDirection? direction})
    : direction = port?.direction ?? direction ?? ForwardPortDirection.local,
      listen = TextEditingValue(text: port?.listenPort.toString() ?? ''),
      host = TextEditingValue(text: port?.targetHost ?? '127.0.0.1'),
      target = TextEditingValue(text: port?.targetPort.toString() ?? ''),
      note = TextEditingValue(text: port?.note ?? ''),
      bindHost = port?.bindHost ?? ForwardPort.loopbackBindHost,
      enabled = port?.enabled ?? true;

  final key = UniqueKey();
  final ForwardPortDirection direction;
  TextEditingValue listen;
  TextEditingValue host;
  TextEditingValue target;
  TextEditingValue note;
  String bindHost;
  bool enabled;

  bool get isBlank => listen.text.trim().isEmpty && target.text.trim().isEmpty;
}

typedef _PortRowView = ({
  int index,
  bool wide,
  bool editable,
  bool enabled,
  String bindHost,
  String hostname,
  bool showErrors,
  bool duplicate,
  PortForwardConflict? conflict,
  bool hasRuntimeError,
  shadcn.ColorScheme colors,
  Locale? locale,
});

/// 草稿随卡片保留，控制器和输入框的监听只在该行挂载期间存在。
class _PortFields extends StatefulWidget {
  const _PortFields(this.row, this.view, this.builder);

  final _EditablePortRow row;
  final _PortRowView view;
  final Widget Function(_PortFieldsState) builder;

  @override
  State<_PortFields> createState() => _PortFieldsState();
}

class _PortFieldsState extends State<_PortFields> {
  late final TextEditingController listen = TextEditingController.fromValue(
    widget.row.listen,
  )..addListener(() => widget.row.listen = listen.value);
  late final TextEditingController host = TextEditingController.fromValue(
    widget.row.host,
  )..addListener(() => widget.row.host = host.value);
  late final TextEditingController target = TextEditingController.fromValue(
    widget.row.target,
  )..addListener(() => widget.row.target = target.value);
  late final TextEditingController note = TextEditingController.fromValue(
    widget.row.note,
  )..addListener(() => widget.row.note = note.value);

  _PortRowView? _view;
  late Widget _fields;

  @override
  Widget build(BuildContext context) {
    // 文本由控制器更新。保存回写不会改变行的其余内容，复用已挂载的控件。
    if (_view != widget.view) {
      _view = widget.view;
      _fields = widget.builder(this);
    }
    return _fields;
  }

  @override
  void dispose() {
    listen.dispose();
    host.dispose();
    target.dispose();
    note.dispose();
    super.dispose();
  }
}

class _PortSection {
  final visible = <(int, _EditablePortRow)>[];
  final duplicates = <int>{};
  late final seen = <int>{};
  bool hasRows = false;
  bool hasWildcard = false;
  int total = 0;
  int enabled = 0;
}

class _ServiceForwardCardState extends State<_ServiceForwardCard> {
  List<_EditablePortRow>? _draft;
  List<_EditablePortRow> get _rows =>
      _draft ??= [for (final port in widget.ports) _EditablePortRow(port)];
  Timer? _saveTimer;
  Object? _pendingEdit;
  ({Object? edit, Future<bool> done})? _saving;
  List<ForwardPort>? _submitted;
  bool _showFieldErrors = false;
  String? _localError;

  @override
  void didUpdateWidget(covariant _ServiceForwardCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (listEquals(oldWidget.ports, widget.ports)) return;
    if (_pendingEdit == null && !listEquals(_submitted, widget.ports)) {
      _draft = null;
      _localError = null;
      _showFieldErrors = false;
    }
    _submitted = null;
  }

  @override
  void dispose() {
    _saveTimer?.cancel();
    if (_pendingEdit != null &&
        _pendingEdit != _saving?.edit &&
        !widget.runtime.isAlive) {
      try {
        final ports = _readPorts();
        if (_saving != null || !listEquals(widget.ports, ports)) {
          unawaited(widget.onPortsChanged(ports));
        }
      } on StateError {
        // Incomplete draft should not overwrite saved configuration.
      }
    }
    super.dispose();
  }

  List<ForwardPort> _readPorts({bool allowEmpty = true}) {
    final ports = <ForwardPort>[];
    for (final row in _rows) {
      if (row.isBlank) continue;
      final listen = int.tryParse(row.listen.text.trim());
      final target = int.tryParse(row.target.text.trim());
      if (listen == null || target == null) {
        throw StateError('请填写有效的端口（1-65535）');
      }
      ports.add(
        ForwardPort(
          direction: row.direction,
          listenPort: listen,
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

  void _scheduleSave({bool refresh = false}) {
    if (widget.runtime.isAlive) return;
    _pendingEdit = Object();
    if (refresh ||
        _localError != null ||
        _showFieldErrors ||
        widget.filterQuery.isNotEmpty) {
      setState(() => _localError = null);
    }
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 400), () {
      unawaited(_flushSave());
    });
  }

  Future<bool> _flushSave({bool allowEmpty = true}) async {
    _saveTimer?.cancel();
    if (widget.runtime.isAlive) return true;
    final edit = _pendingEdit;
    final List<ForwardPort> ports;
    try {
      ports = _readPorts(allowEmpty: allowEmpty);
    } on StateError catch (err) {
      if (mounted) {
        setState(() {
          _localError = err.message;
          if (!allowEmpty) _showFieldErrors = true;
        });
      }
      return false;
    }
    // 配置通知早于落盘。点击启动时复用这次写入，失败时保留草稿。
    final saving = _saving;
    if (saving != null && saving.edit == edit) return saving.done;
    if (saving != null || !listEquals(widget.ports, ports)) {
      _submitted = ports;
      final done = widget.onPortsChanged(ports).then((saved) {
        if (_saving?.edit == edit) _saving = null;
        return saved && _finishSave(edit);
      });
      _saving = (edit: edit, done: done);
      return done;
    }
    return _finishSave(edit);
  }

  bool _finishSave(Object? edit) {
    if (!mounted || edit != _pendingEdit) return false;
    _pendingEdit = null;
    if (_localError != null || _showFieldErrors) {
      setState(() {
        _localError = null;
        _showFieldErrors = false;
      });
    }
    return true;
  }

  Future<void> _handleStart() async {
    // 所有草稿都必须通过领域校验，包括被筛选或滚出视口的映射。
    final saved = await _flushSave(allowEmpty: false);
    if (!saved || !mounted) return;
    await widget.onStart();
  }

  void _addMapping(ForwardPortDirection direction) {
    if (widget.runtime.isAlive) return;
    setState(() {
      _rows.add(_EditablePortRow(null, direction: direction));
      _localError = null;
    });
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
    return row.listen.text.toLowerCase().contains(query) ||
        row.bindHost.toLowerCase().contains(query) ||
        row.host.text.toLowerCase().contains(query) ||
        row.target.text.toLowerCase().contains(query) ||
        row.note.text.toLowerCase().contains(query) ||
        _PortForwardCenterPanelState._matchesDirectionKeyword(
          row.direction,
          query,
        );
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
      dragAnchorStrategy: (_, _, _) => ReorderableHostCard.dragAnchor,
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
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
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
    final errors = [
      if (_localError case final error?)
        error.tr
      else if (runtime.error case final error?)
        AppTranslations.error(error),
      ...runtime.portErrors.values.map(AppTranslations.error),
    ];

    final (statusLabel, statusColor) = switch (phase) {
      PortForwardServicePhase.ready => (
        runtime.hasPortLevelError ? '部分异常'.tr : '运行中'.tr,
        runtime.hasPortLevelError
            ? StatusColors.connecting
            : StatusColors.ready,
      ),
      PortForwardServicePhase.connecting => ('连接中'.tr, StatusColors.connecting),
      PortForwardServicePhase.stopping => ('停止中'.tr, StatusColors.connecting),
      PortForwardServicePhase.failed => ('失败'.tr, StatusColors.failed),
      PortForwardServicePhase.stopped => ('未启用'.tr, StatusColors.closed),
    };

    final local = _PortSection();
    final remote = _PortSection();
    if (!widget.expanded && _draft == null) {
      local.total = widget.ports.where((port) => port.isLocal).length;
      remote.total = widget.ports.length - local.total;
    } else {
      for (final (index, row) in _rows.indexed) {
        final section = row.direction.isLocal ? local : remote;
        section.hasRows = true;
        if (widget.expanded && _rowMatchesFilter(row)) {
          section.visible.add((index, row));
        }
        if (row.isBlank) continue;
        if (_showFieldErrors) {
          final port = int.tryParse(row.listen.text.trim());
          if (port != null && !section.seen.add(port)) {
            section.duplicates.add(port);
          }
        }
        section.total++;
        if (row.enabled) {
          section.enabled++;
          if (row.bindHost == ForwardPort.anyBindHost) {
            section.hasWildcard = true;
          }
        }
      }
    }
    final localAccent = AppTheme.localForwardAccent(context);
    final remoteAccent = AppTheme.remoteForwardAccent(context);

    return ReorderableHostCard(
      cardKey: widget.cardKey,
      hostId: widget.host.id,
      dragging: widget.dragging,
      onReorder: widget.canReorder ? widget.onAcceptDrop : null,
      canAcceptService: widget.canAcceptSidebarService,
      onSidebarDrop: widget.onAcceptSidebarDrop,
      bodyBuilder: !widget.expanded
          ? null
          : (dropArea) => SliverPadding(
              padding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
              sliver: SliverMainAxisGroup(
                slivers: [
                  if (widget.directionFilter !=
                          _ForwardDirectionFilter.remote &&
                      (widget.filterQuery.isEmpty ||
                          local.visible.isNotEmpty ||
                          remote.visible.isEmpty))
                    _buildDirectionSection(
                      direction: ForwardPortDirection.local,
                      accent: localAccent,
                      colors: colors,
                      editable: editable,
                      section: local,
                      dropArea: dropArea,
                    ),
                  if (widget.directionFilter != _ForwardDirectionFilter.local &&
                      (widget.filterQuery.isEmpty || remote.visible.isNotEmpty))
                    _buildDirectionSection(
                      direction: ForwardPortDirection.remote,
                      accent: remoteAccent,
                      colors: colors,
                      editable: editable,
                      section: remote,
                      dropArea: dropArea,
                    ),
                ],
              ),
            ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Row(
              children: [
                if (widget.canReorder) _buildDragHandle(colors),
                hostCardSummary(
                  colors: colors,
                  host: widget.host,
                  upstream: widget.jumpGatewayLabel,
                  statusLabel: statusLabel,
                  statusColor: statusColor,
                  conflicts: widget.conflicts.length,
                  onToggle: widget.onToggleExpand,
                  counts: [
                    if (local.total > 0)
                      _DirectionCountPill(
                        label: '本地 @count'.trParams({
                          'count': '${local.total}',
                        }),
                        accent: localAccent,
                      ),
                    if (remote.total > 0)
                      _DirectionCountPill(
                        label: '远程 @count'.trParams({
                          'count': '${remote.total}',
                        }),
                        accent: remoteAccent,
                      ),
                    if (local.total + remote.total == 0)
                      Text(
                        '@count 条映射'.trParams({'count': '0'}),
                        style: TextStyle(
                          fontSize: 12,
                          color: colors.mutedForeground,
                        ),
                      ),
                  ],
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
                      leading: const AppIcon(AppIcons.trash2, size: 13),
                      onPressed: () =>
                          unawaited(widget.onClearHostKeyAndRetry()),
                      child: Text('清除指纹并重试'.tr),
                    ),
                  ),
                if (running || stopping)
                  shadcn.OutlineButton(
                    key: ValueKey('global-forward-svc-stop-${widget.host.id}'),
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
                    key: ValueKey('global-forward-svc-start-${widget.host.id}'),
                    size: shadcn.ButtonSize.small,
                    leading: const AppIcon(AppIcons.play, size: 12),
                    onPressed: () => unawaited(_handleStart()),
                    child: Text('启动转发'.tr),
                  ),
                const SizedBox(width: 4),
                if (editable)
                  AppIconButton(
                    key: ValueKey(
                      'global-forward-svc-remove-${widget.host.id}',
                    ),
                    icon: const AppIcon(AppIcons.x, size: 14),
                    tooltip: '移出端口转发'.tr,
                    onPressed: widget.onRemove,
                  ),
                AppIconButton(
                  key: ValueKey('global-forward-svc-expand-${widget.host.id}'),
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
          if (errors.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 2,
                children: [
                  for (final error in errors)
                    Text(
                      error,
                      style: TextStyle(fontSize: 12, color: colors.destructive),
                    ),
                ],
              ),
            ),
          if (widget.expanded) ...[
            Container(height: 1, color: colors.border),
            if (!editable)
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 10, 10, 0),
                child: Text(
                  '运行中配置已锁定，停止转发后可修改'.tr,
                  style: TextStyle(fontSize: 12, color: colors.mutedForeground),
                ),
              ),
            if (showHostKey)
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 10, 10, 0),
                child: HostKeyConfirmation(
                  review: runtime.hostKeyReview!,
                  onDecision: widget.onConfirmHostKey,
                ),
              ),
          ],
        ],
      ),
    );
  }

  Widget _buildDirectionSection({
    required ForwardPortDirection direction,
    required Color accent,
    required shadcn.ColorScheme colors,
    required bool editable,
    required _PortSection section,
    required HostCardDropArea dropArea,
  }) {
    final isRemote = direction.isRemote;
    final hostId = widget.host.id;
    final rows = section.visible;
    final header = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8,
      children: [
        Row(
          spacing: 8,
          children: [
            Expanded(
              child: Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  _DirectionCountPill(
                    label: (isRemote ? '远程转发' : '本地转发').tr,
                    accent: accent,
                    bold: true,
                  ),
                  Text(
                    (isRemote
                            ? '远端监听 → 本机访问（将本地服务暴露给 SSH 服务器）'
                            : '本机监听 → 远端访问（将远端服务映射到本机）')
                        .tr,
                    style: TextStyle(
                      fontSize: 12,
                      color: colors.mutedForeground,
                    ),
                  ),
                  if (section.total > 0)
                    Text(
                      '已启用 @enabled / @total'.trParams({
                        'enabled': '${section.enabled}',
                        'total': '${section.total}',
                      }),
                      style: TextStyle(
                        fontSize: 11,
                        color: colors.mutedForeground,
                      ),
                    ),
                ],
              ),
            ),
            shadcn.OutlineButton(
              key: ValueKey(
                isRemote
                    ? 'global-forward-add-remote-$hostId'
                    : 'global-forward-add-local-$hostId',
              ),
              size: shadcn.ButtonSize.small,
              leading: const AppIcon(AppIcons.plus, size: 13),
              onPressed: editable ? () => _addMapping(direction) : null,
              child: Text((isRemote ? '添加远程转发' : '添加本地转发').tr),
            ),
          ],
        ),
        if (section.hasRows)
          Text(
            (isRemote
                    ? '本地目标由当前本机访问，127.0.0.1 指运行 PagaShell 的本机'
                    : '远端目标由该 SSH 服务器访问，127.0.0.1 指该 SSH 服务器本机')
                .tr,
            style: TextStyle(fontSize: 11, color: colors.mutedForeground),
          ),
        if (isRemote && section.hasRows)
          Text(
            '远端监听地址是请求值，实际范围由 SSH 服务端决定。选择「仅远端本机」时，只转发来自远端回环地址的连接。'.tr,
            style: TextStyle(fontSize: 11, color: colors.mutedForeground),
          ),
        if (section.hasWildcard)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            decoration: BoxDecoration(
              color: StatusColors.connecting.withValues(alpha: 0.1),
              border: Border.all(
                color: StatusColors.connecting.withValues(alpha: 0.35),
              ),
              borderRadius: BorderRadius.circular(6),
            ),
            child: Text(
              (isRemote
                      ? '已请求远端所有网卡（0.0.0.0）。外部访问需远端 sshd 允许通配监听（如 GatewayPorts yes/clientspecified）。'
                      : '已选择本机所有网卡（0.0.0.0），同一网络中的其他设备可能访问这些本地端口')
                  .tr,
              style: TextStyle(fontSize: 12, color: colors.foreground),
            ),
          ),
        if (section.visible.isEmpty)
          Text(
            (!section.hasRows
                    ? (isRemote ? '尚未配置远程端口映射' : '尚未配置本地端口映射')
                    : '没有匹配的端口转发映射')
                .tr,
            style: TextStyle(fontSize: 12, color: colors.mutedForeground),
          ),
      ],
    );
    const fontSize = AppTheme.inputCompactFontSize;
    final fixed =
        !_showFieldErrors &&
        (isRemote || widget.conflicts.isEmpty) &&
        widget.runtime.portErrors.isEmpty &&
        shadcn.Theme.of(context).scaling == 1 &&
        MediaQuery.textScalerOf(context).scale(fontSize) <= fontSize;
    late final indices = {
      for (final (i, entry) in rows.indexed) entry.$2.key: i,
    };
    Widget buildRows(bool wide) {
      // 普通行上下各留 2，行距为 6。窄窗多一行输入框和 5 的间隔。
      const field = AppTheme.inputCompactMinHeight;
      return SliverMainAxisGroup(
        slivers: [
          if (wide)
            SliverToBoxAdapter(
              child: dropArea(
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: _buildColumnHeaders(
                    colors: colors,
                    isRemote: isRemote,
                  ),
                ),
              ),
            ),
          HostCardRows(
            count: rows.length,
            // 行位置变化时，图标需要按新的全局坐标重新对齐物理像素。
            addRepaintBoundaries: false,
            extent: fixed ? (wide ? field + 10 : 2 * field + 15) : null,
            findIndex: (key) => indices[key],
            dropArea: dropArea,
            buildRow: (i) {
              final (index, row) = rows[i];
              final port = int.tryParse(row.listen.text.trim());
              final conflict = isRemote ? null : widget.conflicts[index];
              final blank = row.isBlank;
              return Padding(
                key: row.key,
                padding: const EdgeInsets.only(bottom: 6),
                child: Form(
                  // 校验或冲突提示使列表切换行高策略时，保留焦点和输入法状态。
                  key: GlobalObjectKey<FormState>(row),
                  onChanged: () => _scheduleSave(
                    refresh: blank != row.isBlank || conflict != null,
                  ),
                  child: _PortFields(row, (
                    colors: colors,
                    index: index,
                    enabled: row.enabled,
                    bindHost: row.bindHost,
                    hostname: widget.host.hostname,
                    locale: Get.locale,
                    editable: editable,
                    wide: wide,
                    showErrors: _showFieldErrors,
                    duplicate: section.duplicates.contains(port),
                    conflict: conflict?.localPort == port ? conflict : null,
                    hasRuntimeError:
                        port != null &&
                        widget.runtime.hasPortError(direction, port),
                  ), _buildMappingRow),
                ),
              );
            },
          ),
        ],
      );
    }

    // 滚动也会触发 SliverLayoutBuilder，只在跨过分栏宽度时更换布局。
    late final wide = buildRows(true);
    late final narrow = buildRows(false);
    final border = BoxDecoration(
      color: accent.withValues(alpha: 0.04),
      border: Border.all(color: accent.withValues(alpha: 0.28)),
      borderRadius: BorderRadius.circular(8),
    );
    return SliverPadding(
      key: ValueKey('global-forward-section-${direction.wireName}-$hostId'),
      padding: const EdgeInsets.only(top: 10),
      sliver: DecoratedSliver(
        decoration: border,
        sliver: SliverPadding(
          padding: border.padding.add(
            EdgeInsets.fromLTRB(10, 10, 10, rows.isEmpty ? 10 : 4),
          ),
          sliver: SliverMainAxisGroup(
            slivers: [
              SliverToBoxAdapter(child: dropArea(header)),
              if (rows.isNotEmpty)
                SliverPadding(
                  padding: const EdgeInsets.only(top: 8),
                  sliver: SliverLayoutBuilder(
                    builder: (_, constraints) =>
                        constraints.crossAxisExtent >= 720 ? wide : narrow,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildColumnHeaders({
    required shadcn.ColorScheme colors,
    required bool isRemote,
  }) {
    final style = TextStyle(
      fontSize: 11,
      fontWeight: FontWeight.w500,
      color: colors.mutedForeground,
    );
    Text label(String text) => Text(
      text.tr,
      style: style,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
    return Row(
      children: [
        const SizedBox(width: 24),
        Expanded(
          child: Row(
            children: [
              SizedBox(
                width: 152,
                child: label(isRemote ? '请求的远端监听地址' : '本机监听地址'),
              ),
              const SizedBox(width: 6),
              SizedBox(width: 78, child: label(isRemote ? '远程端口' : '本地端口')),
              const SizedBox(width: 21),
              Expanded(flex: 3, child: label(isRemote ? '本地目标地址' : '远端目标地址')),
              const SizedBox(width: 6),
              SizedBox(width: 78, child: label(isRemote ? '本地端口' : '远端端口')),
              const SizedBox(width: 6),
              Expanded(flex: 3, child: label('备注')),
            ],
          ),
        ),
        const SizedBox(width: 58),
      ],
    );
  }

  Widget _buildMappingRow(_PortFieldsState fields) {
    final row = fields.widget.row;
    final (
      :colors,
      :index,
      :wide,
      :editable,
      :enabled,
      :bindHost,
      :hostname,
      :showErrors,
      :duplicate,
      :conflict,
      :hasRuntimeError,
      locale: _,
    ) = fields.widget.view;
    final hostId = widget.host.id;
    final isRemote = row.direction.isRemote;
    final checkbox = shadcn.Checkbox(
      key: ValueKey('global-forward-enable-$hostId-$index'),
      state: enabled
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
    final bindField = AppSelectField<String>(
      key: ValueKey('global-forward-bind-$hostId-$index'),
      initialValue: bindHost,
      label: (isRemote ? '请求的远端监听地址' : '本机监听地址').tr,
      showLabel: false,
      compact: true,
      items: [
        AppSelectOption(
          value: ForwardPort.loopbackBindHost,
          child: Text((isRemote ? '仅远端本机 (127.0.0.1)' : '仅本机 (127.0.0.1)').tr),
        ),
        AppSelectOption(
          value: ForwardPort.anyBindHost,
          child: Text((isRemote ? '远端所有网卡 (0.0.0.0)' : '所有网卡 (0.0.0.0)').tr),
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
    AppTextFormField input(
      String id,
      TextEditingController controller,
      String hint,
      String? Function(String) validate,
    ) => AppTextFormField(
      key: ValueKey('global-forward-$id-$hostId-$index'),
      controller: controller,
      enabled: editable,
      compact: true,
      decoration: AppInputDecoration(hintText: hint),
      autovalidateMode: AutovalidateMode.always,
      validator: (value) =>
          !showErrors || row.isBlank ? null : validate(value?.trim() ?? ''),
    );
    final listenField = input(
      'local',
      fields.listen,
      (isRemote ? '远程端口' : '本地端口').tr,
      (value) =>
          _validatePort(value) ??
          (duplicate ? (isRemote ? '远程监听端口不能重复' : '本地端口不能重复').tr : null),
    );
    final hostField = input(
      'host',
      fields.host,
      '127.0.0.1',
      (value) => value.isEmpty ? '请填写有效的目标地址'.tr : null,
    );
    final target = input(
      'target',
      fields.target,
      (isRemote ? '本地端口' : '远端端口').tr,
      _validatePort,
    );
    final note = input(
      'note',
      fields.note,
      '备注'.tr,
      (value) =>
          value.length > 200 || value.contains('\n') || value.contains('\r')
          ? '备注长度不能超过 200 个字符'.tr
          : null,
    );
    final actions = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        ValueListenableBuilder<TextEditingValue>(
          valueListenable: fields.listen,
          builder: (context, value, _) {
            final port = int.tryParse(value.text.trim());
            if (port == null || port < 1 || port > 65535) {
              return const SizedBox(width: 26);
            }
            final host = isRemote && bindHost == ForwardPort.anyBindHost
                ? hostname
                : ForwardPort.loopbackBindHost;
            final address = host.contains(':') && !host.startsWith('[')
                ? '[$host]'
                : host;
            return SizedBox(
              width: 26,
              height: 28,
              child: AppCopyButton(
                key: ValueKey(
                  isRemote
                      ? 'global-forward-copy-remote-$hostId-$port'
                      : 'global-forward-copy-$hostId-$port',
                ),
                text: '$address:$port',
                size: 13,
                semanticLabel: (isRemote ? '复制远端监听地址' : '复制本地地址').tr,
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
                    setState(() => _rows.remove(row));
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

    Widget inputs(List<Widget> children) => Opacity(
      opacity: enabled ? 1 : 0.6,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: children,
      ),
    );
    final bind = SizedBox(width: 152, child: bindField);
    const gap = SizedBox(width: 6);
    final portWidth = wide ? 78.0 : 76.0;
    final main = Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(padding: const EdgeInsets.only(top: 5), child: checkbox),
        gap,
        Expanded(
          child: inputs([
            if (wide) ...[bind, gap],
            SizedBox(width: portWidth, child: listenField),
            arrow,
            Expanded(child: hostField),
            gap,
            SizedBox(width: portWidth, child: target),
            if (wide) ...[gap, Expanded(child: note)],
          ]),
        ),
        const SizedBox(width: 4),
        actions,
      ],
    );

    final borderColor = hasRuntimeError
        ? colors.destructive.withValues(alpha: 0.55)
        : conflict != null
        ? StatusColors.connecting.withValues(alpha: 0.55)
        : null;

    return Container(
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
          main,
          if (!wide)
            Padding(
              padding: const EdgeInsets.only(left: 26, top: 1),
              child: inputs([bind, gap, Expanded(child: note)]),
            ),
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

class _DirectionCountPill extends StatelessWidget {
  const _DirectionCountPill({
    required this.label,
    required this.accent,
    this.bold = false,
  });

  final String label;
  final Color accent;
  final bool bold;

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
    decoration: BoxDecoration(
      color: accent.withValues(alpha: 0.14),
      border: Border.all(color: accent.withValues(alpha: 0.35)),
      borderRadius: BorderRadius.circular(4),
    ),
    child: Text(
      label,
      style: TextStyle(
        fontSize: 11,
        fontWeight: bold ? FontWeight.w600 : FontWeight.w500,
        color: accent,
      ),
    ),
  );
}
