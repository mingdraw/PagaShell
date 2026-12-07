import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/proxy/clash_extension_script.dart';
import '../../application/proxy/global_dynamic_proxy_controller.dart';
import '../../application/proxy/v2ray_extension_config.dart';
import '../../application/session/session_controller.dart'
    show TunInstallationAction;
import '../../domain/entities/global_dynamic_proxy_config.dart';
import '../../domain/entities/host.dart';
import '../../domain/entities/host_tree_item.dart';
import '../../domain/entities/proxy_config.dart';
import '../../domain/proxy/proxy_rule_preview.dart';
import '../../domain/proxy/proxy_tun.dart';
import '../../domain/proxy/system_proxy.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../components/app_copy_button.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_select_field.dart';
import '../components/app_text_form_field.dart';
import '../navigation/app_navigation.dart';
import '../navigation/app_notice.dart';
import '../shell/widgets/host_tree_drag.dart';
import '../theme/app_theme.dart';
import 'clash_extension_dialog.dart';
import 'proxy_rule_preview_dialog.dart';
import 'proxy_rules_batch_dialog.dart';
import 'v2ray_extension_dialog.dart';

/// 全局「动态代理中心」单例面板：统一管理监听入口、系统代理、虚拟网卡及多网关规则分流。
class DynamicProxyCenterPanel extends StatefulWidget {
  const DynamicProxyCenterPanel({this.active = true, super.key});

  final bool active;

  @override
  State<DynamicProxyCenterPanel> createState() =>
      _DynamicProxyCenterPanelState();
}

class _DynamicProxyCenterPanelState extends State<DynamicProxyCenterPanel> {
  late final GlobalDynamicProxyController _controller;
  final _httpPort = TextEditingController();
  final _socksPort = TextEditingController();
  final _scroll = ScrollController();
  final _expandedGateways = <String>{};
  final _cardKeys = <String, GlobalKey>{};
  final _addGatewayPopover = shadcn.OverlayController();
  Timer? _portSaveTimer;
  Worker? _configWorker;
  Worker? _focusWorker;
  String? _portError;
  String? _draggingGatewayId;

  @override
  void initState() {
    super.initState();
    _controller = Get.find<GlobalDynamicProxyController>();
    _syncPortInputs(_controller.config.value);
    _configWorker = ever(_controller.config, _syncPortInputs);
    _focusWorker = ever(_controller.focusedGatewayId, _handleFocusedGateway);
    final initialFocus = _controller.focusedGatewayId.value;
    if (initialFocus != null) {
      _expandedGateways.add(initialFocus);
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _scrollToGateway(initialFocus),
      );
    } else if (_controller.orderedGateways.isNotEmpty) {
      _expandedGateways.add(_controller.orderedGateways.first.id);
    }
    unawaited(_controller.refreshTunInstallation());
  }

  @override
  void didUpdateWidget(covariant DynamicProxyCenterPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !oldWidget.active) {
      unawaited(_controller.refreshTunInstallation());
    }
  }

  @override
  void dispose() {
    _addGatewayPopover.close();
    _portSaveTimer?.cancel();
    _configWorker?.dispose();
    _focusWorker?.dispose();
    _httpPort.dispose();
    _socksPort.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _syncPortInputs(GlobalDynamicProxyConfig cfg) {
    final httpText = '${cfg.httpPort}';
    if (_httpPort.text != httpText) {
      _httpPort.text = httpText;
    }
    final socksText = '${cfg.socks5Port}';
    if (_socksPort.text != socksText) {
      _socksPort.text = socksText;
    }
  }

  void _handleFocusedGateway(String? gatewayId) {
    if (!mounted || gatewayId == null) return;
    setState(() => _expandedGateways.add(gatewayId));
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _scrollToGateway(gatewayId),
    );
  }

  void _scrollToGateway(String gatewayId) {
    final ctx = _cardKeys[gatewayId]?.currentContext;
    if (ctx != null && mounted) {
      unawaited(
        Scrollable.ensureVisible(
          ctx,
          duration: const Duration(milliseconds: 220),
          alignment: 0.1,
        ),
      );
    }
  }

  void _schedulePortSave() {
    _portSaveTimer?.cancel();
    _portSaveTimer = Timer(const Duration(milliseconds: 350), _commitPorts);
  }

  Future<void> _commitPorts() async {
    if (!mounted || _controller.phase.value != GlobalProxyPhase.stopped) return;
    final cfg = _controller.config.value;
    final parsedHttp = int.tryParse(_httpPort.text.trim());
    final parsedSocks = int.tryParse(_socksPort.text.trim());
    if ((cfg.httpEnabled &&
            (parsedHttp == null || parsedHttp < 1 || parsedHttp > 65535)) ||
        (cfg.socks5Enabled &&
            (parsedSocks == null || parsedSocks < 1 || parsedSocks > 65535))) {
      setState(() => _portError = '请填写有效的端口（1-65535）'.tr);
      return;
    }
    setState(() => _portError = null);
    try {
      await _controller.updateListenerSettings(
        httpPort: parsedHttp ?? cfg.httpPort,
        socks5Port: parsedSocks ?? cfg.socks5Port,
      );
    } on Object catch (err) {
      if (mounted) setState(() => _portError = _errorText(err));
    }
  }

  Future<void> _toggleStartStop() async {
    if (_controller.phase.value == GlobalProxyPhase.starting) {
      _controller.cancelStart();
      return;
    }
    if (_controller.isRunning || _controller.needsRestoreCleanup) {
      try {
        await _controller.stop();
      } on Object catch (err) {
        if (mounted) AppNotice.error(_errorText(err));
      }
      return;
    }
    await _commitPorts();
    if (_portError != null) return;
    try {
      await _controller.start();
    } on Object catch (err) {
      if (mounted) AppNotice.error(_errorText(err));
    }
  }

  Future<void> _runAction(Future<void> Function() action) async {
    try {
      await action();
    } on Object catch (err) {
      if (mounted) AppNotice.error(_errorText(err));
    }
  }

  Future<void> _copyShellCommand(GlobalDynamicProxyConfig cfg) async {
    final parts = <String>[];
    if (Platform.isWindows) {
      if (cfg.httpEnabled) {
        parts.add(
          r'$env:HTTP_PROXY="http://127.0.0.1:'
          '${cfg.httpPort}"',
        );
        parts.add(
          r'$env:HTTPS_PROXY="http://127.0.0.1:'
          '${cfg.httpPort}"',
        );
      }
      if (cfg.socks5Enabled) {
        parts.add(
          r'$env:ALL_PROXY="socks5h://127.0.0.1:'
          '${cfg.socks5Port}"',
        );
      }
    } else {
      if (cfg.httpEnabled) {
        parts.add('export http_proxy=http://127.0.0.1:${cfg.httpPort}');
        parts.add('export https_proxy=http://127.0.0.1:${cfg.httpPort}');
      }
      if (cfg.socks5Enabled) {
        parts.add('export all_proxy=socks5h://127.0.0.1:${cfg.socks5Port}');
      }
    }
    if (parts.isEmpty) {
      AppNotice.error('请至少启用一种代理协议'.tr);
      return;
    }
    await Clipboard.setData(ClipboardData(text: parts.join('\n')));
    if (mounted) AppNotice.success('已复制终端代理命令'.tr);
  }

  Future<void> _openClashExport(GlobalDynamicProxyConfig cfg) async {
    try {
      final script = ClashExtensionScript.fromGlobalConfig(
        cfg,
        validGatewayIds: _controller.orderedGateways.map((g) => g.id),
      );
      await AppNavigation.dialog<void>(ClashExtensionDialog(script: script));
    } on Object catch (err) {
      if (mounted) AppNotice.error(_errorText(err));
    }
  }

  Future<void> _openV2rayExport(GlobalDynamicProxyConfig cfg) async {
    try {
      final config = V2RayExtensionConfig.fromGlobalConfig(
        cfg,
        validGatewayIds: _controller.orderedGateways.map((g) => g.id),
      );
      await AppNavigation.dialog<void>(V2RayExtensionDialog(config: config));
    } on Object catch (err) {
      if (mounted) AppNotice.error(_errorText(err));
    }
  }

  Future<void> _openPreview() => AppNavigation.dialog<void>(
    GlobalProxyRulePreviewDialog(controller: _controller),
  );

  void _handleAddGateway(String gatewayId, {int? insertAt}) {
    unawaited(
      _runAction(() async {
        await _controller.addGateway(gatewayId, insertAt: insertAt);
        if (mounted) {
          setState(() => _expandedGateways.add(gatewayId));
          WidgetsBinding.instance.addPostFrameCallback(
            (_) => _scrollToGateway(gatewayId),
          );
        }
      }),
    );
  }

  void _handleRemoveGateway(String gatewayId) {
    unawaited(
      _runAction(() async {
        await _controller.removeGateway(gatewayId);
        if (mounted) {
          setState(() => _expandedGateways.remove(gatewayId));
        }
      }),
    );
  }

  void _toggleAddGatewayMenu(BuildContext anchorContext) {
    if (_addGatewayPopover.hasOpenOverlay) {
      _addGatewayPopover.close();
      return;
    }
    final available = _controller.availableGatewaysToAdd;
    if (available.isEmpty) return;
    unawaited(
      _addGatewayPopover.show<void>(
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
            key: const ValueKey('global-proxy-add-gateway-popover'),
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
                          key: ValueKey('global-proxy-pick-gw-${host.id}'),
                          size: shadcn.ButtonSize.small,
                          alignment: Alignment.centerLeft,
                          onPressed: () {
                            _addGatewayPopover.close();
                            _handleAddGateway(host.id);
                          },
                          child: Row(
                            spacing: 6,
                            children: [
                              const AppIcon(AppIcons.network, size: 13),
                              Expanded(
                                child: Text(
                                  host.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 5,
                                  vertical: 1,
                                ),
                                decoration: BoxDecoration(
                                  color: colors.muted,
                                  borderRadius: BorderRadius.circular(4),
                                ),
                                child: Text(
                                  host.gatewayType.label,
                                  style: TextStyle(
                                    fontSize: 11,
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

  void _moveGateway(String draggedId, String targetId, {required bool after}) {
    if (draggedId == targetId) return;
    final ids = [for (final g in _controller.orderedGateways) g.id];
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
    unawaited(_runAction(() => _controller.reorderGateways(next)));
  }

  String _formatBytes(num bytes) {
    const units = ['B', 'KB', 'MB', 'GB', 'TB'];
    var unit = 0;
    var value = bytes.toDouble();
    while (value >= 1024 && unit < units.length - 1) {
      value /= 1024;
      unit++;
    }
    return '${value.toStringAsFixed(unit == 0 ? 0 : 1)} ${units[unit]}';
  }

  String _errorText(Object err) => switch (err) {
    SystemProxyException e => e.message.tr,
    SshEngineException e => e.message.tr,
    StateError e => e.message.tr,
    _ => '$err',
  };

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    return Obx(() {
      final cfg = _controller.config.value;
      _controller.gatewaysVersion.value;
      final phase = _controller.phase.value;
      final running = phase == GlobalProxyPhase.running;
      final stopped = phase == GlobalProxyPhase.stopped;
      final listenerEditable = stopped && !_controller.needsRestoreCleanup;
      final gateways = _controller.orderedGateways;
      final conflicts = _controller.ruleConflicts;
      final conflictsByGateway = <String, Map<int, ProxyRuleConflict>>{};
      for (final conflict in conflicts) {
        (conflictsByGateway[conflict.gatewayId] ??= {})[conflict.ruleIndex] =
            conflict;
      }

      final (statusLabel, statusColor) = _controller.needsRestoreCleanup
          ? ('待恢复'.tr, StatusColors.failed)
          : switch (phase) {
              GlobalProxyPhase.running => ('运行中'.tr, StatusColors.ready),
              GlobalProxyPhase.starting => ('正在启动'.tr, StatusColors.connecting),
              GlobalProxyPhase.stopping => ('正在停止'.tr, StatusColors.connecting),
              GlobalProxyPhase.stopped => ('未启用'.tr, StatusColors.closed),
            };

      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildHeader(
              context,
              colors: colors,
              cfg: cfg,
              phase: phase,
              statusLabel: statusLabel,
              statusColor: statusColor,
            ),
            const SizedBox(height: 12),
            _buildGlobalCard(
              context,
              colors: colors,
              cfg: cfg,
              gateways: gateways,
              listenerEditable: listenerEditable,
            ),
            const SizedBox(height: 12),
            _buildGatewaysHeader(
              colors: colors,
              cfg: cfg,
              gateways: gateways,
              availableGateways: _controller.availableGatewaysToAdd,
              conflictsCount: conflicts.length,
              running: running,
            ),
            const SizedBox(height: 8),
            Expanded(
              child: DragTarget<HostTreeItem>(
                key: const ValueKey('global-proxy-sidebar-drop-zone'),
                onWillAcceptWithDetails: (details) =>
                    details.data is GatewayProxyDrag,
                onAcceptWithDetails: (details) {
                  if (details.data is GatewayProxyDrag) {
                    _handleAddGateway(details.data.id);
                  }
                },
                builder: (context, candidates, _) {
                  final droppingFromSidebar = candidates.isNotEmpty;
                  if (gateways.isEmpty) {
                    return _buildEmptyGateways(
                      colors,
                      dropping: droppingFromSidebar,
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
                          for (var index = 0; index < gateways.length; index++)
                            () {
                              final host = gateways[index];
                              final cardKey = _cardKeys.putIfAbsent(
                                host.id,
                                GlobalKey.new,
                              );
                              final enabled = cfg.mode == ProxyMode.global
                                  ? cfg.globalGatewayId == host.id
                                  : cfg.enabledGatewayIds.contains(host.id);
                              final upstream = _controller.upstreamChainOf(
                                host,
                              );
                              return _GatewayProxyCard(
                                key: ValueKey('global-proxy-gw-${host.id}'),
                                cardKey: cardKey,
                                host: host,
                                upstreamGatewayLabel: upstream == null
                                    ? null
                                    : upstream.error?.tr ??
                                          '经 @gateway'.trParams({
                                            'gateway': upstream.label,
                                          }),
                                rules: _controller.rulesOf(host.id),
                                index: index,
                                total: gateways.length,
                                mode: cfg.mode,
                                enabled: enabled,
                                proxyRunning: running,
                                runtime: _controller.runtimeOf(host.id),
                                expanded: _expandedGateways.contains(host.id),
                                conflicts:
                                    conflictsByGateway[host.id] ?? const {},
                                onToggleExpand: () => setState(() {
                                  if (!_expandedGateways.remove(host.id)) {
                                    _expandedGateways.add(host.id);
                                  }
                                }),
                                onToggleEnabled: (next) {
                                  if (cfg.mode == ProxyMode.global) {
                                    unawaited(
                                      _runAction(
                                        () => _controller.setRoutingMode(
                                          ProxyMode.global,
                                          globalGatewayId: host.id,
                                        ),
                                      ),
                                    );
                                  } else {
                                    unawaited(
                                      _runAction(
                                        () => _controller.setGatewayEnabled(
                                          host.id,
                                          next,
                                        ),
                                      ),
                                    );
                                  }
                                },
                                onReconnect: () => unawaited(
                                  _runAction(
                                    () => _controller.reconnectGateway(host.id),
                                  ),
                                ),
                                onRemove: () => _handleRemoveGateway(host.id),
                                dragging: _draggingGatewayId == host.id,
                                onDragStarted: () => setState(
                                  () => _draggingGatewayId = host.id,
                                ),
                                onDragEnded: () {
                                  if (mounted &&
                                      _draggingGatewayId == host.id) {
                                    setState(() => _draggingGatewayId = null);
                                  }
                                },
                                onAcceptDrop: (draggedId, {required after}) =>
                                    _moveGateway(
                                      draggedId,
                                      host.id,
                                      after: after,
                                    ),
                                onAcceptSidebarDrop:
                                    (gatewayId, {required after}) =>
                                        _handleAddGateway(
                                          gatewayId,
                                          insertAt: after ? index + 1 : index,
                                        ),
                                onRulesChanged: (rules) => _runAction(
                                  () => _controller.updateGatewayRules(
                                    host.id,
                                    rules,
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
                                '松开以加入动态代理中心'.tr,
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

  Widget _buildHeader(
    BuildContext context, {
    required shadcn.ColorScheme colors,
    required GlobalDynamicProxyConfig cfg,
    required GlobalProxyPhase phase,
    required String statusLabel,
    required Color statusColor,
  }) {
    final running = phase == GlobalProxyPhase.running;
    final starting = phase == GlobalProxyPhase.starting;
    final stopping = phase == GlobalProxyPhase.stopping;
    final needsRestore = _controller.needsRestoreCleanup;

    return Column(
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
                const AppIcon(AppIcons.proxy, size: 18),
                Text(
                  '动态代理中心'.tr,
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
                        key: const ValueKey('global-proxy-status-dot'),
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
                if (running)
                  DefaultTextStyle.merge(
                    style: TextStyle(
                      fontSize: 12,
                      color: colors.mutedForeground,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                    child: Text(
                      '↑ ${_formatBytes(_controller.sendBytesPerSecond.value)}/s '
                      '(${_formatBytes(_controller.totalSentBytes.value)}) · '
                      '↓ ${_formatBytes(_controller.receiveBytesPerSecond.value)}/s '
                      '(${_formatBytes(_controller.totalReceivedBytes.value)})',
                    ),
                  ),
              ],
            ),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                shadcn.OutlineButton(
                  key: const ValueKey('global-proxy-preview-button'),
                  size: shadcn.ButtonSize.small,
                  onPressed: _openPreview,
                  child: Text('测试路由'.tr),
                ),
                if (running || needsRestore)
                  shadcn.DestructiveButton(
                    key: const ValueKey('global-proxy-stop-button'),
                    size: shadcn.ButtonSize.small,
                    onPressed: stopping ? null : _toggleStartStop,
                    leading: const AppIcon(AppIcons.square, size: 14),
                    child: Text((needsRestore ? '重试停止' : '停止代理').tr),
                  )
                else if (starting)
                  shadcn.OutlineButton(
                    key: const ValueKey('global-proxy-cancel-button'),
                    size: shadcn.ButtonSize.small,
                    onPressed: _toggleStartStop,
                    child: Text('取消启动'.tr),
                  )
                else
                  shadcn.PrimaryButton(
                    key: const ValueKey('global-proxy-start-button'),
                    size: shadcn.ButtonSize.small,
                    onPressed: stopping ? null : _toggleStartStop,
                    leading: const AppIcon(AppIcons.play, size: 14),
                    child: Text('启动代理'.tr),
                  ),
              ],
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          '监听地址：127.0.0.1；支持手动配置或自动设置系统网络代理'.tr,
          style: TextStyle(fontSize: 12, color: colors.mutedForeground),
        ),
      ],
    );
  }

  Widget _buildGlobalCard(
    BuildContext context, {
    required shadcn.ColorScheme colors,
    required GlobalDynamicProxyConfig cfg,
    required List<Host> gateways,
    required bool listenerEditable,
  }) {
    final installation = _controller.tunInstallation.value;
    final installationAction = _controller.tunInstallationAction.value;
    final changingInstall = installationAction != null;
    final installed = installation == ProxyTunInstallation.installed;
    final canChangeInstall =
        !changingInstall &&
        !_controller.virtualAdapterInUse &&
        installation != null &&
        installation != ProxyTunInstallation.unavailable;
    final (installLabel, installIcon) = switch (installation) {
      ProxyTunInstallation.installed => ('卸载虚拟网卡'.tr, AppIcons.trash2),
      ProxyTunInstallation.updateRequired => ('更新虚拟网卡'.tr, AppIcons.rotateCw),
      _ => ('安装虚拟网卡'.tr, AppIcons.download),
    };
    final tunStatusText = (switch (installationAction) {
      TunInstallationAction.install => '正在安装虚拟网卡',
      TunInstallationAction.update => '正在更新虚拟网卡',
      TunInstallationAction.uninstall => '正在卸载虚拟网卡',
      null => switch (installation) {
        null => '正在检查虚拟网卡',
        ProxyTunInstallation.unavailable => '当前构建缺少虚拟网卡组件',
        ProxyTunInstallation.notInstalled => '虚拟网卡未安装',
        ProxyTunInstallation.updateRequired => '虚拟网卡组件待更新',
        ProxyTunInstallation.installed => '虚拟网卡已安装',
      },
    }).tr;

    final errors = <String>[
      ?_portError,
      ?_controller.error.value,
      ?_controller.systemProxyError.value,
      ?_controller.tunError.value,
    ];
    const optionTextStyle = TextStyle(
      fontSize: 13,
      fontWeight: FontWeight.w500,
    );

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: colors.card,
        border: Border.all(color: colors.border),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10,
        children: [
          Wrap(
            spacing: 14,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              _protocolField(
                label: 'HTTP(S)',
                enabled: cfg.httpEnabled,
                controller: _httpPort,
                editable: listenerEditable,
                copyText: 'http://127.0.0.1:${cfg.httpPort}',
                checkboxKey: const ValueKey('global-proxy-http-toggle'),
                fieldKey: const ValueKey('global-proxy-http-port'),
                onToggle: (checked) => unawaited(
                  _runAction(
                    () => _controller.updateListenerSettings(
                      httpEnabled: checked,
                    ),
                  ),
                ),
              ),
              _protocolField(
                label: 'SOCKS5',
                enabled: cfg.socks5Enabled,
                controller: _socksPort,
                editable: listenerEditable,
                copyText: 'socks5://127.0.0.1:${cfg.socks5Port}',
                checkboxKey: const ValueKey('global-proxy-socks-toggle'),
                fieldKey: const ValueKey('global-proxy-socks-port'),
                onToggle: (checked) => unawaited(
                  _runAction(
                    () => _controller.updateListenerSettings(
                      socks5Enabled: checked,
                    ),
                  ),
                ),
              ),
              _buildModeSelector(colors, cfg, gateways),
            ],
          ),
          Container(height: 1, color: colors.border),
          Wrap(
            spacing: 16,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 6,
                children: [
                  shadcn.Checkbox(
                    key: const ValueKey('global-proxy-system-toggle'),
                    state: cfg.autoSystemProxy
                        ? shadcn.CheckboxState.checked
                        : shadcn.CheckboxState.unchecked,
                    onChanged:
                        !_controller.hasSystemProxySupport ||
                            _controller.systemProxyBusy
                        ? null
                        : (state) => unawaited(
                            _runAction(
                              () => _controller.setSystemProxyEnabled(
                                state == shadcn.CheckboxState.checked,
                              ),
                            ),
                          ),
                    trailing: Text('系统代理'.tr, style: optionTextStyle),
                  ),
                  if (_controller.systemProxyBusy)
                    const SizedBox.square(
                      dimension: 13,
                      child: shadcn.CircularProgressIndicator(strokeWidth: 1.8),
                    ),
                ],
              ),
              if (cfg.autoSystemProxy)
                shadcn.Checkbox(
                  key: const ValueKey('global-proxy-chain-toggle'),
                  state: cfg.chainSystemProxy
                      ? shadcn.CheckboxState.checked
                      : shadcn.CheckboxState.unchecked,
                  onChanged: _controller.systemProxyBusy
                      ? null
                      : (state) => unawaited(
                          _runAction(
                            () => _controller.setChainSystemProxy(
                              state == shadcn.CheckboxState.checked,
                            ),
                          ),
                        ),
                  trailing: Text('串联已有系统代理'.tr, style: optionTextStyle),
                ),
              if (_controller.chainedUpstream.value case final upstream?)
                Text(
                  '已串联 @upstream'.trParams({
                    'upstream': upstream.displaySummary,
                  }),
                  style: TextStyle(fontSize: 12, color: colors.mutedForeground),
                ),
              Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 6,
                children: [
                  shadcn.Checkbox(
                    key: const ValueKey('global-proxy-tun-toggle'),
                    state: cfg.tunEnabled
                        ? shadcn.CheckboxState.checked
                        : shadcn.CheckboxState.unchecked,
                    onChanged:
                        !_controller.hasTunSupport ||
                            _controller.tunBusy ||
                            changingInstall ||
                            (!cfg.tunEnabled &&
                                (!installed || !cfg.httpEnabled))
                        ? null
                        : (state) => unawaited(
                            _runAction(
                              () => _controller.setTunEnabled(
                                state == shadcn.CheckboxState.checked,
                              ),
                            ),
                          ),
                    trailing: Text('虚拟网卡模式'.tr, style: optionTextStyle),
                  ),
                  if (_controller.tunBusy)
                    const SizedBox.square(
                      dimension: 13,
                      child: shadcn.CircularProgressIndicator(strokeWidth: 1.8),
                    ),
                  shadcn.Tooltip(
                    tooltip: (_) => shadcn.TooltipContainer(
                      child: Text('虚拟网卡模式将接替系统全部流量'.tr),
                    ),
                    child: const AppIcon(AppIcons.circleHelp, size: 14),
                  ),
                ],
              ),
              if (_controller.hasTunSupport)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 4,
                  children: [
                    if (changingInstall ||
                        (installation != null &&
                            installation != ProxyTunInstallation.unavailable))
                      AppIconButton(
                        key: ValueKey(
                          installed
                              ? 'global-proxy-tun-uninstall'
                              : 'global-proxy-tun-install',
                        ),
                        density: shadcn.ButtonDensity.compact,
                        icon: changingInstall
                            ? const SizedBox.square(
                                dimension: 14,
                                child: shadcn.CircularProgressIndicator(
                                  strokeWidth: 1.8,
                                ),
                              )
                            : AppIcon(installIcon, size: 14),
                        semanticLabel: changingInstall
                            ? tunStatusText
                            : installLabel,
                        tooltip: changingInstall ? null : installLabel,
                        onPressed: canChangeInstall
                            ? () => unawaited(
                                _runAction(
                                  () => _controller.changeTunInstallation(
                                    install: !installed,
                                  ),
                                ),
                              )
                            : null,
                      ),
                    Text(
                      tunStatusText,
                      style: TextStyle(
                        fontSize: 12,
                        color: colors.mutedForeground,
                      ),
                    ),
                  ],
                ),
            ],
          ),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              shadcn.OutlineButton(
                key: const ValueKey('global-proxy-copy-env'),
                size: shadcn.ButtonSize.small,
                onPressed: () => unawaited(_copyShellCommand(cfg)),
                leading: const AppIcon(AppIcons.copy, size: 13),
                child: Text('复制终端代理命令'.tr),
              ),
              if (!cfg.autoSystemProxy) ...[
                shadcn.OutlineButton(
                  key: const ValueKey('global-proxy-clash-export'),
                  size: shadcn.ButtonSize.small,
                  onPressed: () => unawaited(_openClashExport(cfg)),
                  leading: const AppIcon(AppIcons.code, size: 13),
                  child: Text('Clash 扩展脚本'.tr),
                ),
                shadcn.OutlineButton(
                  key: const ValueKey('global-proxy-v2ray-export'),
                  size: shadcn.ButtonSize.small,
                  onPressed: () => unawaited(_openV2rayExport(cfg)),
                  leading: const AppIcon(AppIcons.code, size: 13),
                  child: Text('v2rayN 扩展配置'.tr),
                ),
              ],
            ],
          ),
          for (final message in errors)
            Text(
              message,
              style: TextStyle(fontSize: 12, color: colors.destructive),
            ),
        ],
      ),
    );
  }

  Widget _protocolField({
    required String label,
    required bool enabled,
    required TextEditingController controller,
    required bool editable,
    required String copyText,
    required Key checkboxKey,
    required Key fieldKey,
    required ValueChanged<bool> onToggle,
  }) => Row(
    mainAxisSize: MainAxisSize.min,
    spacing: 6,
    children: [
      shadcn.Checkbox(
        key: checkboxKey,
        state: enabled
            ? shadcn.CheckboxState.checked
            : shadcn.CheckboxState.unchecked,
        onChanged: editable
            ? (state) => onToggle(state == shadcn.CheckboxState.checked)
            : null,
        trailing: Text(
          label,
          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
        ),
      ),
      SizedBox(
        width: 72,
        height: AppTheme.inputCompactMinHeight,
        child: shadcn.TextField(
          key: fieldKey,
          controller: controller,
          enabled: editable && enabled,
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
          style: const TextStyle(
            fontSize: 12,
            fontFeatures: [FontFeature.tabularFigures()],
          ),
          placeholder: Text(
            '端口'.tr,
            style: const TextStyle(fontSize: AppTheme.inputCompactFontSize),
          ),
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          onChanged: (_) => _schedulePortSave(),
        ),
      ),
      if (enabled)
        AppCopyButton(text: copyText, size: 13, semanticLabel: '复制代理地址'.tr),
    ],
  );

  Widget _buildModeSelector(
    shadcn.ColorScheme colors,
    GlobalDynamicProxyConfig cfg,
    List<Host> gateways,
  ) {
    final isRule = cfg.mode == ProxyMode.rule;
    return Wrap(
      spacing: 8,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Container(
          height: AppTheme.inputCompactMinHeight,
          padding: const EdgeInsets.all(2),
          decoration: BoxDecoration(
            color: colors.muted,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _modeSegment(
                key: const ValueKey('global-proxy-mode-rule'),
                label: '规则分流'.tr,
                selected: isRule,
                colors: colors,
                onTap: () => unawaited(
                  _runAction(() => _controller.setRoutingMode(ProxyMode.rule)),
                ),
              ),
              _modeSegment(
                key: const ValueKey('global-proxy-mode-global'),
                label: '全局出口'.tr,
                selected: !isRule,
                colors: colors,
                onTap: gateways.isEmpty
                    ? null
                    : () => unawaited(
                        _runAction(
                          () => _controller.setRoutingMode(
                            ProxyMode.global,
                            globalGatewayId:
                                cfg.globalGatewayId ?? gateways.first.id,
                          ),
                        ),
                      ),
              ),
            ],
          ),
        ),
        if (!isRule && gateways.isNotEmpty)
          SizedBox(
            width: 190,
            child: AppSelectField<String>(
              key: const ValueKey('global-proxy-global-gateway-select'),
              label: '全局出口'.tr,
              showLabel: false,
              compact: true,
              initialValue: gateways.any((g) => g.id == cfg.globalGatewayId)
                  ? cfg.globalGatewayId
                  : gateways.first.id,
              items: [
                for (final host in gateways)
                  AppSelectOption(value: host.id, child: Text(host.name)),
              ],
              onChanged: (value) {
                if (value == null) return;
                unawaited(
                  _runAction(
                    () => _controller.setRoutingMode(
                      ProxyMode.global,
                      globalGatewayId: value,
                    ),
                  ),
                );
              },
            ),
          ),
      ],
    );
  }

  Widget _modeSegment({
    required Key key,
    required String label,
    required bool selected,
    required shadcn.ColorScheme colors,
    required VoidCallback? onTap,
  }) => GestureDetector(
    key: key,
    onTap: onTap,
    child: Container(
      alignment: Alignment.center,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: selected ? colors.background : null,
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 12,
          fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
          color: selected ? colors.foreground : colors.mutedForeground,
        ),
      ),
    ),
  );

  Widget _buildGatewaysHeader({
    required shadcn.ColorScheme colors,
    required GlobalDynamicProxyConfig cfg,
    required List<Host> gateways,
    required List<Host> availableGateways,
    required int conflictsCount,
    required bool running,
  }) => Wrap(
    spacing: 10,
    runSpacing: 6,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      Text(
        '网关与规则'.tr,
        style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
      ),
      if (availableGateways.isNotEmpty)
        Builder(
          builder: (anchorContext) => shadcn.OutlineButton(
            key: const ValueKey('global-proxy-add-gateway'),
            size: shadcn.ButtonSize.small,
            onPressed: () => _toggleAddGatewayMenu(anchorContext),
            leading: const AppIcon(AppIcons.plus, size: 13),
            child: Text('添加网关'.tr),
          ),
        ),
      if (cfg.mode == ProxyMode.rule && gateways.isNotEmpty)
        Text(
          running
              ? '已连接 @connected / @enabled'.trParams({
                  'connected': '${_controller.connectedGatewayCount}',
                  'enabled': '${_controller.activeRuleGateways.length}',
                })
              : '已勾选 @count 个网关'.trParams({
                  'count': '${_controller.activeRuleGateways.length}',
                }),
          style: TextStyle(fontSize: 12, color: colors.mutedForeground),
        ),
      if (cfg.mode == ProxyMode.rule && gateways.length > 1)
        Text(
          '按从上到下优先级匹配，可拖拽调整顺序'.tr,
          style: TextStyle(fontSize: 12, color: colors.mutedForeground),
        ),
      if (conflictsCount > 0)
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
          decoration: BoxDecoration(
            color: StatusColors.connecting.withValues(alpha: 0.16),
            borderRadius: BorderRadius.circular(999),
          ),
          child: Text(
            '@count 条规则被更高优先级网关覆盖'.trParams({'count': '$conflictsCount'}),
            style: const TextStyle(
              fontSize: 12,
              color: StatusColors.connecting,
              fontWeight: FontWeight.w500,
            ),
          ),
        ),
    ],
  );

  Widget _buildEmptyGateways(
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
            AppIcons.network,
            size: 24,
            color: dropping ? colors.primary : colors.mutedForeground,
          ),
          Text(
            (dropping ? '松开以加入动态代理中心' : '从左侧「网关」栏拖拽网关到此处').tr,
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 14,
              fontWeight: FontWeight.w600,
              color: dropping ? colors.primary : colors.foreground,
            ),
          ),
          Text(
            '也可点击上方「添加网关」选择已保存网关；代理规则统一保存在动态代理中心'.tr,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12, color: colors.mutedForeground),
          ),
        ],
      ),
    ),
  );
}

class _GatewayProxyCard extends StatefulWidget {
  const _GatewayProxyCard({
    required this.cardKey,
    required this.host,
    required this.rules,
    required this.index,
    required this.total,
    required this.mode,
    required this.enabled,
    required this.proxyRunning,
    required this.runtime,
    required this.expanded,
    required this.conflicts,
    required this.dragging,
    required this.onToggleExpand,
    required this.onToggleEnabled,
    required this.onReconnect,
    required this.onRemove,
    required this.onDragStarted,
    required this.onDragEnded,
    required this.onAcceptDrop,
    required this.onAcceptSidebarDrop,
    required this.onRulesChanged,
    this.upstreamGatewayLabel,
    super.key,
  });

  final GlobalKey cardKey;
  final Host host;
  final String? upstreamGatewayLabel;
  final List<ProxyRule> rules;
  final int index;
  final int total;
  final ProxyMode mode;
  final bool enabled;
  final bool proxyRunning;
  final ProxyGatewayRuntime runtime;
  final bool expanded;
  final Map<int, ProxyRuleConflict> conflicts;
  final bool dragging;
  final VoidCallback onToggleExpand;
  final ValueChanged<bool> onToggleEnabled;
  final VoidCallback onReconnect;
  final VoidCallback onRemove;
  final VoidCallback onDragStarted;
  final VoidCallback onDragEnded;
  final void Function(String draggedId, {required bool after}) onAcceptDrop;
  final void Function(String gatewayId, {required bool after})
  onAcceptSidebarDrop;
  final Future<void> Function(List<ProxyRule> rules) onRulesChanged;

  @override
  State<_GatewayProxyCard> createState() => _GatewayProxyCardState();
}

class _EditableRuleRow {
  _EditableRuleRow(ProxyRule rule)
    : type = rule.type,
      controller = TextEditingController(text: rule.value);

  final key = UniqueKey();
  ProxyRuleType type;
  final TextEditingController controller;

  void dispose() => controller.dispose();
}

class _GatewayProxyCardState extends State<_GatewayProxyCard> {
  static const _dragFeedbackAnchor = Offset(16, 16);

  final _filter = TextEditingController();
  List<_EditableRuleRow> _rows = [];
  Timer? _saveTimer;
  String? _ruleError;
  bool _dirty = false;
  bool? _dropAfter;

  @override
  void initState() {
    super.initState();
    _loadRows(widget.rules);
    _filter.addListener(_onFilterChanged);
  }

  @override
  void didUpdateWidget(covariant _GatewayProxyCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_dirty && !_sameRules(oldWidget.rules, widget.rules)) {
      _loadRows(widget.rules);
    }
  }

  @override
  void dispose() {
    _saveTimer?.cancel();
    _filter.removeListener(_onFilterChanged);
    _filter.dispose();
    for (final row in _rows) {
      row.dispose();
    }
    super.dispose();
  }

  void _onFilterChanged() {
    if (mounted) setState(() {});
  }

  bool _sameRules(List<ProxyRule> a, List<ProxyRule> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i].type != b[i].type || a[i].value != b[i].value) return false;
    }
    return true;
  }

  void _loadRows(List<ProxyRule> rules) {
    for (final row in _rows) {
      row.dispose();
    }
    _rows = [for (final rule in rules) _EditableRuleRow(rule)];
    _ruleError = null;
  }

  List<ProxyRule> _draftRules() => [
    for (final row in _rows)
      if (row.controller.text.trim().isNotEmpty)
        ProxyRule(type: row.type, value: row.controller.text.trim()),
  ];

  void _scheduleSave() {
    _saveTimer?.cancel();
    setState(() {
      _dirty = true;
      _ruleError = null;
    });
    _saveTimer = Timer(const Duration(milliseconds: 400), _commitRules);
  }

  Future<void> _commitRules() async {
    final draft = _draftRules();
    try {
      for (final rule in draft) {
        rule.validate();
      }
      await widget.onRulesChanged(draft);
      if (mounted) {
        setState(() {
          _dirty = false;
          _ruleError = null;
        });
      }
    } on StateError catch (err) {
      if (mounted) setState(() => _ruleError = err.message.tr);
    }
  }

  void _addRow() {
    setState(() {
      _rows.add(
        _EditableRuleRow(
          const ProxyRule(type: ProxyRuleType.domainSuffix, value: ''),
        ),
      );
      _dirty = true;
    });
  }

  void _removeRow(int index) {
    final removed = _rows.removeAt(index);
    removed.dispose();
    _scheduleSave();
  }

  Future<void> _openBatchEdit() async {
    final edited = await AppNavigation.dialog<List<ProxyRule>>(
      ProxyRulesBatchDialog(rules: _draftRules()),
    );
    if (edited == null || !mounted) return;
    setState(() {
      _loadRows(edited);
      _dirty = true;
    });
    await _commitRules();
  }

  (String, Color) _statusInfo() {
    if (!widget.enabled) {
      return ('未启用'.tr, StatusColors.closed);
    }
    if (!widget.proxyRunning) {
      return ('待启动'.tr, StatusColors.closed);
    }
    return switch (widget.runtime.phase) {
      ProxyGatewayPhase.connected => ('已连接'.tr, StatusColors.ready),
      ProxyGatewayPhase.connecting ||
      ProxyGatewayPhase.authenticating ||
      ProxyGatewayPhase.hostKeyPending => ('连接中'.tr, StatusColors.connecting),
      ProxyGatewayPhase.failed => ('已断线'.tr, StatusColors.failed),
      ProxyGatewayPhase.idle => ('待启动'.tr, StatusColors.closed),
    };
  }

  bool _isDropAfterOffset(Offset globalOffset) {
    final render = context.findRenderObject();
    if (render is! RenderBox || !render.hasSize) return true;
    final local = render.globalToLocal(globalOffset + _dragFeedbackAnchor);
    return local.dy >= render.size.height / 2;
  }

  bool _isDropAfter(DragTargetDetails<String> details) =>
      _isDropAfterOffset(details.offset);

  void _updateDropPosition(DragTargetDetails<String> details) {
    if (widget.mode != ProxyMode.rule || details.data == widget.host.id) {
      if (_dropAfter != null) setState(() => _dropAfter = null);
      return;
    }
    final next = _isDropAfter(details);
    if (_dropAfter != next) setState(() => _dropAfter = next);
  }

  Widget _buildDragHandle(shadcn.ColorScheme colors) {
    final badge = Text(
      '#${widget.index + 1}',
      style: TextStyle(
        fontSize: 12,
        fontWeight: FontWeight.w600,
        color: colors.mutedForeground,
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
    );
    if (widget.total <= 1) {
      return Padding(padding: const EdgeInsets.only(right: 8), child: badge);
    }
    return shadcn.Tooltip(
      tooltip: (_) => shadcn.TooltipContainer(child: Text('拖拽调整优先级'.tr)),
      child: Draggable<String>(
        key: ValueKey('global-proxy-gw-drag-${widget.host.id}'),
        data: widget.host.id,
        dragAnchorStrategy: (_, _, _) => _dragFeedbackAnchor,
        onDragStarted: widget.onDragStarted,
        onDragEnd: (_) => widget.onDragEnded(),
        feedback: Opacity(
          opacity: 0.92,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 320),
            child: shadcn.SurfaceCard(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 8,
                children: [
                  AppIcon(
                    AppIcons.dragVertical,
                    size: 14,
                    color: colors.mutedForeground,
                  ),
                  badge,
                  Flexible(
                    child: Text(
                      widget.host.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        child: MouseRegion(
          cursor: SystemMouseCursors.grab,
          child: Padding(
            padding: const EdgeInsets.only(right: 8, top: 2, bottom: 2),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 2,
              children: [
                AppIcon(
                  AppIcons.dragVertical,
                  size: 15,
                  color: colors.mutedForeground,
                ),
                badge,
              ],
            ),
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final (statusLabel, statusColor) = _statusInfo();
    final query = _filter.text.trim().toLowerCase();
    final visible = <(int, _EditableRuleRow)>[
      for (var i = 0; i < _rows.length; i++)
        if (query.isEmpty ||
            _rows[i].controller.text.toLowerCase().contains(query) ||
            proxyRuleTypeLabel(_rows[i].type).tr.toLowerCase().contains(query))
          (i, _rows[i]),
    ];

    final dropAfter = _dropAfter;
    return DragTarget<HostTreeItem>(
      onWillAcceptWithDetails: (details) {
        final allowed = details.data is GatewayProxyDrag;
        if (allowed) {
          final next = _isDropAfterOffset(details.offset);
          if (_dropAfter != next) setState(() => _dropAfter = next);
        }
        return allowed;
      },
      onMove: (details) {
        if (details.data is! GatewayProxyDrag) return;
        final next = _isDropAfterOffset(details.offset);
        if (_dropAfter != next) setState(() => _dropAfter = next);
      },
      onLeave: (_) {
        if (_dropAfter != null) setState(() => _dropAfter = null);
      },
      onAcceptWithDetails: (details) {
        final after = _isDropAfterOffset(details.offset);
        setState(() => _dropAfter = null);
        if (details.data is GatewayProxyDrag) {
          widget.onAcceptSidebarDrop(details.data.id, after: after);
        }
      },
      builder: (context, _, _) => DragTarget<String>(
        onWillAcceptWithDetails: (details) {
          final allowed =
              widget.mode == ProxyMode.rule && details.data != widget.host.id;
          if (allowed) _updateDropPosition(details);
          return allowed;
        },
        onMove: _updateDropPosition,
        onLeave: (_) {
          if (_dropAfter != null) setState(() => _dropAfter = null);
        },
        onAcceptWithDetails: (details) {
          final after = _isDropAfter(details);
          setState(() => _dropAfter = null);
          if (widget.mode == ProxyMode.rule && details.data != widget.host.id) {
            widget.onAcceptDrop(details.data, after: after);
          }
        },
        builder: (context, _, _) {
          return Stack(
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
                            if (widget.mode == ProxyMode.rule)
                              _buildDragHandle(colors),
                            shadcn.Checkbox(
                              key: ValueKey(
                                'global-proxy-gw-toggle-${widget.host.id}',
                              ),
                              state: widget.enabled
                                  ? shadcn.CheckboxState.checked
                                  : shadcn.CheckboxState.unchecked,
                              onChanged: widget.runtime.isBusy
                                  ? null
                                  : (state) => widget.onToggleEnabled(
                                      state == shadcn.CheckboxState.checked,
                                    ),
                            ),
                            const SizedBox(width: 8),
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
                                        widget.host.gatewayType.label,
                                        style: TextStyle(
                                          fontSize: 11,
                                          color: colors.mutedForeground,
                                        ),
                                      ),
                                    ),
                                    if (widget.upstreamGatewayLabel
                                        case final upstream?)
                                      Container(
                                        key: ValueKey(
                                          'global-proxy-gw-upstream-${widget.host.id}',
                                        ),
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 6,
                                          vertical: 1,
                                        ),
                                        decoration: BoxDecoration(
                                          color: colors.muted,
                                          borderRadius: BorderRadius.circular(
                                            4,
                                          ),
                                        ),
                                        child: Text(
                                          upstream,
                                          style: TextStyle(
                                            fontSize: 11,
                                            color: colors.mutedForeground,
                                          ),
                                        ),
                                      ),
                                    Text(
                                      widget.host.hostname,
                                      style: TextStyle(
                                        fontSize: 12,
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
                                            fontSize: 12,
                                            color: statusColor,
                                          ),
                                        ),
                                      ],
                                    ),
                                    Text(
                                      '@count 条规则'.trParams({
                                        'count': '${widget.rules.length}',
                                      }),
                                      style: TextStyle(
                                        fontSize: 12,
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
                                          borderRadius: BorderRadius.circular(
                                            4,
                                          ),
                                        ),
                                        child: Text(
                                          '@count 冲突'.trParams({
                                            'count':
                                                '${widget.conflicts.length}',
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
                            if (widget.proxyRunning &&
                                widget.enabled &&
                                widget.runtime.phase ==
                                    ProxyGatewayPhase.failed)
                              Padding(
                                padding: const EdgeInsets.only(right: 4),
                                child: shadcn.OutlineButton(
                                  key: ValueKey(
                                    'global-proxy-gw-reconnect-${widget.host.id}',
                                  ),
                                  size: shadcn.ButtonSize.small,
                                  onPressed: widget.onReconnect,
                                  leading: const AppIcon(
                                    AppIcons.rotateCw,
                                    size: 12,
                                  ),
                                  child: Text('重连'.tr),
                                ),
                              ),
                            AppIconButton(
                              key: ValueKey(
                                'global-proxy-gw-remove-${widget.host.id}',
                              ),
                              icon: const AppIcon(AppIcons.x, size: 14),
                              tooltip: '移出动态代理'.tr,
                              onPressed: widget.onRemove,
                            ),
                            AppIconButton(
                              key: ValueKey(
                                'global-proxy-gw-expand-${widget.host.id}',
                              ),
                              icon: AppIcon(
                                widget.expanded
                                    ? AppIcons.chevronDown
                                    : AppIcons.chevronRight,
                                size: 15,
                              ),
                              tooltip: (widget.expanded ? '折叠规则' : '展开规则').tr,
                              onPressed: widget.onToggleExpand,
                            ),
                          ],
                        ),
                      ),
                      if (widget.runtime.phase == ProxyGatewayPhase.failed &&
                          widget.runtime.error != null)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                          child: Text(
                            '连接异常（失败封闭，不回退直连）：@error'.trParams({
                              'error': widget.runtime.error!,
                            }),
                            style: TextStyle(
                              fontSize: 12,
                              color: colors.destructive,
                            ),
                          ),
                        ),
                      if (widget.expanded) ...[
                        Container(height: 1, color: colors.border),
                        Padding(
                          padding: const EdgeInsets.all(10),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            spacing: 8,
                            children: [
                              Wrap(
                                spacing: 8,
                                runSpacing: 6,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  SizedBox(
                                    width: 156,
                                    height: AppTheme.inputCompactMinHeight,
                                    child: shadcn.TextField(
                                      key: ValueKey(
                                        'global-proxy-filter-rule-${widget.host.id}',
                                      ),
                                      controller: _filter,
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 6,
                                        vertical: 3,
                                      ),
                                      placeholder: Text(
                                        '筛选规则'.tr,
                                        style: const TextStyle(
                                          fontSize:
                                              AppTheme.inputCompactFontSize,
                                        ),
                                      ),
                                      style: const TextStyle(
                                        fontSize: AppTheme.inputCompactFontSize,
                                      ),
                                      features: [
                                        shadcn.InputFeature.leading(
                                          AppIcon(
                                            AppIcons.search,
                                            size: 13,
                                            color: colors.mutedForeground,
                                          ),
                                        ),
                                        if (_filter.text.isNotEmpty)
                                          shadcn.InputFeature.trailing(
                                            shadcn
                                                .WidgetStatesProvider.boundary(
                                              child: AppIconButton(
                                                semanticLabel: '清除筛选'.tr,
                                                density: shadcn
                                                    .ButtonDensity
                                                    .compact,
                                                icon: const AppIcon(
                                                  AppIcons.x,
                                                  size: 12,
                                                ),
                                                onPressed: _filter.clear,
                                              ),
                                            ),
                                          ),
                                      ],
                                    ),
                                  ),
                                  shadcn.OutlineButton(
                                    key: ValueKey(
                                      'global-proxy-add-rule-${widget.host.id}',
                                    ),
                                    size: shadcn.ButtonSize.small,
                                    onPressed: _addRow,
                                    leading: const AppIcon(
                                      AppIcons.plus,
                                      size: 13,
                                    ),
                                    child: Text('添加规则'.tr),
                                  ),
                                  shadcn.OutlineButton(
                                    key: ValueKey(
                                      'global-proxy-batch-rule-${widget.host.id}',
                                    ),
                                    size: shadcn.ButtonSize.small,
                                    onPressed: () =>
                                        unawaited(_openBatchEdit()),
                                    leading: const AppIcon(
                                      AppIcons.squarePen,
                                      size: 13,
                                    ),
                                    child: Text('批量编辑'.tr),
                                  ),
                                ],
                              ),
                              if (_ruleError != null)
                                Text(
                                  _ruleError!,
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: colors.destructive,
                                  ),
                                ),
                              if (visible.isEmpty)
                                Padding(
                                  padding: const EdgeInsets.symmetric(
                                    vertical: 8,
                                  ),
                                  child: Text(
                                    (_rows.isEmpty ? '尚未配置规则' : '没有匹配的规则').tr,
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: colors.mutedForeground,
                                    ),
                                  ),
                                )
                              else
                                for (final (rowIndex, row) in visible)
                                  Row(
                                    key: row.key,
                                    spacing: 8,
                                    children: [
                                      SizedBox(
                                        width: 132,
                                        child: AppSelectField<ProxyRuleType>(
                                          label: '匹配方式'.tr,
                                          showLabel: false,
                                          compact: true,
                                          initialValue: row.type,
                                          items: [
                                            for (final type
                                                in ProxyRuleType.values)
                                              AppSelectOption(
                                                value: type,
                                                child: Text(
                                                  proxyRuleTypeLabel(type).tr,
                                                ),
                                              ),
                                          ],
                                          onChanged: (nextType) {
                                            if (nextType == null) return;
                                            setState(() => row.type = nextType);
                                            _scheduleSave();
                                          },
                                        ),
                                      ),
                                      Expanded(
                                        child: AppTextFormField(
                                          controller: row.controller,
                                          compact: true,
                                          smartPunctuation: false,
                                          decoration: AppInputDecoration(
                                            hintText:
                                                row.type == ProxyRuleType.ip
                                                ? '10.0.0.0/16'
                                                : 'example.com',
                                          ),
                                          onChanged: (_) => _scheduleSave(),
                                        ),
                                      ),
                                      if (widget.conflicts[rowIndex]
                                          case final conflict?)
                                        shadcn.Tooltip(
                                          tooltip: (_) => shadcn.TooltipContainer(
                                            child: Text(
                                              '已被高优先级网关「@gateway」的规则 @rule 覆盖'
                                                  .trParams({
                                                    'gateway': conflict
                                                        .shadowedByGatewayName,
                                                    'rule': conflict
                                                        .shadowedByRule
                                                        .value,
                                                  }),
                                            ),
                                          ),
                                          child: const AppIcon(
                                            AppIcons.triangleAlert,
                                            size: 15,
                                            color: StatusColors.connecting,
                                          ),
                                        ),
                                      AppIconButton(
                                        icon: const AppIcon(
                                          AppIcons.trash2,
                                          size: 15,
                                        ),
                                        tooltip: '删除规则'.tr,
                                        onPressed: () => _removeRow(rowIndex),
                                      ),
                                    ],
                                  ),
                            ],
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              if (dropAfter != null)
                Positioned(
                  left: 4,
                  right: 4,
                  top: dropAfter ? null : -1,
                  bottom: dropAfter ? -1 : null,
                  height: AppTheme.treeDropGuideHeight,
                  child: IgnorePointer(
                    child: ColoredBox(color: colors.primary),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}
