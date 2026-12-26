import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/proxy/clash_extension_script.dart';
import '../../application/proxy/global_dynamic_proxy_controller.dart';
import '../../application/proxy/terminal_proxy_command.dart';
import '../../application/proxy/v2ray_extension_config.dart';
import '../../domain/entities/global_dynamic_proxy_config.dart';
import '../../domain/entities/host.dart';
import '../../domain/entities/proxy_config.dart';
import '../../domain/proxy/proxy_rule_preview.dart';
import '../../domain/proxy/system_proxy.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../components/app_copy_button.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_select_field.dart';
import '../components/connection_tree_select_popup.dart';
import '../navigation/app_navigation.dart';
import '../navigation/app_notice.dart';
import '../shell/session_presentation.dart';
import '../shell/widgets/reorderable_host_card.dart';
import '../shell/workspace_visibility.dart';
import '../theme/app_theme.dart';
import 'clash_extension_dialog.dart';
import 'proxy_options.dart';
import 'proxy_rule_editor.dart';
import 'proxy_rule_preview_dialog.dart';
import 'proxy_traffic_status.dart';
import 'v2ray_extension_dialog.dart';

/// 全局「动态代理」单例面板：统一管理监听入口、系统代理、虚拟网卡及多网关规则分流。
class DynamicProxyCenterPanel extends StatefulWidget {
  const DynamicProxyCenterPanel({this.active = true, super.key});

  final bool active;

  @override
  State<DynamicProxyCenterPanel> createState() =>
      _DynamicProxyCenterPanelState();
}

class _DynamicProxyCenterPanelState extends State<DynamicProxyCenterPanel>
    with WorkspaceVisibilityObserver<DynamicProxyCenterPanel> {
  late final GlobalDynamicProxyController _controller;
  bool _observingTraffic = false;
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
    _syncTrafficObserver();
  }

  void _syncTrafficObserver() {
    final shouldObserve = widget.active && workspaceVisible;
    if (shouldObserve == _observingTraffic) return;
    _observingTraffic = shouldObserve;
    if (shouldObserve) {
      _controller.attachTrafficObserver();
    } else {
      _controller.detachTrafficObserver();
    }
  }

  @override
  void onWorkspaceVisibilityChanged() {
    _syncTrafficObserver();
  }

  @override
  void didUpdateWidget(covariant DynamicProxyCenterPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    _syncTrafficObserver();
    if (widget.active && !oldWidget.active) {
      unawaited(_controller.refreshTunInstallation());
    }
  }

  @override
  void dispose() {
    if (_observingTraffic) {
      _observingTraffic = false;
      _controller.detachTrafficObserver();
    }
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
    final command = terminalProxyCommand(
      windows: Platform.isWindows,
      httpPort: cfg.httpEnabled ? cfg.httpPort : null,
      socksPort: cfg.socks5Enabled ? cfg.socks5Port : null,
      multiline: true,
    );
    if (command == null) {
      AppNotice.error('请至少启用一种代理协议'.tr);
      return;
    }
    await Clipboard.setData(ClipboardData(text: command));
    if (mounted) AppNotice.success('已复制终端代理命令'.tr);
  }

  Future<void> _openExport(
    GlobalDynamicProxyConfig cfg, {
    required bool clash,
  }) => _runAction(() {
    final ids = _controller.orderedGateways.map((g) => g.id);
    return AppNavigation.dialog<void>(
      clash
          ? ClashExtensionDialog(
              script: ClashExtensionScript.fromGlobalConfig(
                cfg,
                validGatewayIds: ids,
              ),
            )
          : V2RayExtensionDialog(
              config: V2RayExtensionConfig.fromGlobalConfig(
                cfg,
                validGatewayIds: ids,
              ),
            ),
    );
  });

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

  Future<void> _handleRemoveGateway(Host host) async {
    if (!await confirmHostCardRemoval(host, HostCardGroup.proxy) || !mounted) {
      return;
    }
    await _runAction(() async {
      await _controller.removeGateway(host.id);
      if (mounted) setState(() => _expandedGateways.remove(host.id));
    });
  }

  Future<void> _toggleAddGatewayMenu(BuildContext anchorContext) async {
    final id = await toggleConnectionTreeMenu(
      anchorContext,
      controller: _addGatewayPopover,
      popupKey: const ValueKey('global-proxy-add-gateway-popover'),
      popup: ConnectionTreeSelectPopup.gateways(
        keyPrefix: 'global-proxy-add-gateway',
        optionKeyPrefix: 'global-proxy-pick-gw',
        candidates: () => _controller.availableGatewaysToAdd,
      ),
    );
    if (mounted && id != null) _handleAddGateway(id);
  }

  void _moveGateway(String draggedId, String targetId, {required bool after}) {
    final next = reorderedHostIds(
      _controller.orderedGateways,
      draggedId,
      targetId,
      after: after,
    );
    if (next != null) {
      unawaited(_runAction(() => _controller.reorderGateways(next)));
    }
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
      final configured = _controller.configuredGateways;
      final gateways = [for (final item in configured) item.host];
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

      final cards = <Widget>[];
      for (final (index, item) in configured.indexed) {
        final host = item.host;
        final cardKey = _cardKeys.putIfAbsent(host.id, GlobalKey.new);
        final enabled = cfg.mode == ProxyMode.global
            ? cfg.globalGatewayId == host.id
            : item.entry.enabled;
        final upstream = _controller.upstreamChainOf(host);
        cards.add(
          _GatewayProxyCard(
            key: ValueKey(host.id),
            cardKey: cardKey,
            host: host,
            upstreamGatewayLabel: upstream == null
                ? null
                : upstream.error?.tr ??
                      '经 @gateway'.trParams({'gateway': upstream.label}),
            rules: item.entry.rules,
            index: index,
            total: gateways.length,
            mode: cfg.mode,
            enabled: enabled,
            proxyRunning: running,
            runtime: _controller.runtimeOf(
              host.id,
              includeTrafficUpdates: false,
            ),
            expanded: _expandedGateways.contains(host.id),
            conflicts: conflictsByGateway[host.id] ?? const {},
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
                    () => _controller.setGatewayEnabled(host.id, next),
                  ),
                );
              }
            },
            onReconnect: () => unawaited(
              _runAction(() => _controller.reconnectGateway(host.id)),
            ),
            onRemove: enabled && !listenerEditable
                ? null
                : () => unawaited(_handleRemoveGateway(host)),
            dragging: _draggingGatewayId == host.id,
            onDragStarted: () => setState(() => _draggingGatewayId = host.id),
            onDragEnded: () {
              if (mounted && _draggingGatewayId == host.id) {
                setState(() => _draggingGatewayId = null);
              }
            },
            onAcceptDrop: (draggedId, {required after}) =>
                _moveGateway(draggedId, host.id, after: after),
            onAcceptSidebarDrop: (gatewayId, {required after}) =>
                _handleAddGateway(
                  gatewayId,
                  insertAt: after ? index + 1 : index,
                ),
            onRulesChanged: (rules) => _runAction(
              () => _controller.updateGatewayRules(host.id, rules),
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
              child: HostCardList(
                controller: _scroll,
                group: HostCardGroup.proxy,
                onDrop: _handleAddGateway,
                cards: cards,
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
            WorkspaceCenter.proxy.panelHeading(
              statusLabel,
              statusColor,
              dotKey: const ValueKey('global-proxy-status-dot'),
              trailing: running
                  ? DefaultTextStyle.merge(
                      style: TextStyle(
                        fontSize: 12,
                        color: colors.mutedForeground,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                      child: Obx(
                        () => Text(
                          '↑ ${proxyBytes(_controller.sendBytesPerSecond.value)}/s '
                          '(${proxyBytes(_controller.totalSentBytes.value)}) · '
                          '↓ ${proxyBytes(_controller.receiveBytesPerSecond.value)}/s '
                          '(${proxyBytes(_controller.totalReceivedBytes.value)})',
                        ),
                      ),
                    )
                  : null,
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
                if (running || stopping || needsRestore)
                  shadcn.DestructiveButton(
                    key: const ValueKey('global-proxy-stop-button'),
                    size: shadcn.ButtonSize.small,
                    onPressed: stopping ? null : _toggleStartStop,
                    leading: const AppIcon(AppIcons.square, size: 14),
                    child: Text(
                      (stopping
                              ? '正在停止'
                              : needsRestore
                              ? '重试停止'
                              : '停止代理')
                          .tr,
                    ),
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
    final errors = <String>[
      ?_portError,
      ?_controller.error.value,
      ?_controller.systemProxyError.value,
      ?_controller.tunError.value,
    ];
    ValueChanged<bool> action(Future<void> Function(bool) apply) =>
        (value) => unawaited(_runAction(() => apply(value)));

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: AppTheme.cardSurface(context),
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
          proxyOptions(
            context,
            global: true,
            system: cfg.autoSystemProxy,
            chain: cfg.chainSystemProxy,
            tun: cfg.tunEnabled,
            http: cfg.httpEnabled,
            upstream: _controller.chainedUpstream.value?.displaySummary,
            installation: _controller.tunInstallation.value,
            installationAction: _controller.tunInstallationAction.value,
            inUse: _controller.networkHelperInUse,
            sharedHelper: _controller.hasSharedNetworkHelper,
            systemBusy: _controller.systemProxyBusy,
            tunBusy: _controller.tunBusy,
            hasTunSupport: _controller.hasTunSupport,
            onSystem: _controller.hasSystemProxySupport
                ? action(_controller.setSystemProxyEnabled)
                : null,
            onChain: action(_controller.setChainSystemProxy),
            onTun: action(_controller.setTunEnabled),
            onInstall: action(
              (install) => _controller.changeTunInstallation(install: install),
            ),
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
                  onPressed: () => unawaited(_openExport(cfg, clash: true)),
                  leading: const AppIcon(AppIcons.code, size: 13),
                  child: Text('Clash 扩展脚本'.tr),
                ),
                shadcn.OutlineButton(
                  key: const ValueKey('global-proxy-v2ray-export'),
                  size: shadcn.ButtonSize.small,
                  onPressed: () => unawaited(_openExport(cfg, clash: false)),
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
      proxyCheckbox(
        enabled,
        Text(
          label,
          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
        ),
        editable ? onToggle : null,
        key: checkboxKey,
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
        color: selected
            ? (AppTheme.isGlass(context) ? colors.accent : colors.background)
            : null,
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

  String _gatewayStatusLabel(bool running) {
    final counts = _controller.gatewayCounts;
    return running
        ? '已连接 @connected / @enabled'.trParams({
            'connected': '${counts.connected}',
            'enabled': '${counts.total}',
          })
        : '已勾选 @count 个网关'.trParams({'count': '${counts.total}'});
  }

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
            onPressed: () => unawaited(_toggleAddGatewayMenu(anchorContext)),
            leading: const AppIcon(AppIcons.plus, size: 13),
            child: Text('添加网关'.tr),
          ),
        ),
      if (cfg.mode == ProxyMode.rule && gateways.isNotEmpty)
        Text(
          _gatewayStatusLabel(running),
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
  final VoidCallback? onRemove;
  final VoidCallback onDragStarted;
  final VoidCallback onDragEnded;
  final void Function(String draggedId, {required bool after}) onAcceptDrop;
  final void Function(String gatewayId, {required bool after})
  onAcceptSidebarDrop;
  final Future<void> Function(List<ProxyRule> rules) onRulesChanged;

  @override
  State<_GatewayProxyCard> createState() => _GatewayProxyCardState();
}

class _GatewayProxyCardState extends State<_GatewayProxyCard> {
  final _filter = TextEditingController();
  List<ProxyRuleEditor>? _draft;
  List<ProxyRuleEditor> get _rows =>
      _draft ??= widget.rules.map(ProxyRuleEditor.new).toList();
  Timer? _saveTimer;
  String? _ruleError;
  Object? _pendingEdit;
  bool get _rulesInUse =>
      widget.mode == ProxyMode.rule && widget.onRemove == null;

  @override
  void initState() {
    super.initState();
    _filter.addListener(_onFilterChanged);
  }

  @override
  void didUpdateWidget(covariant _GatewayProxyCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_draft != null &&
        _pendingEdit == null &&
        !ProxyRule.sameList(oldWidget.rules, widget.rules) &&
        (_rows.length != widget.rules.length ||
            !ProxyRule.sameList(_rows.draft, widget.rules))) {
      _discardRows();
    }
  }

  @override
  void dispose() {
    _saveTimer?.cancel();
    _filter.removeListener(_onFilterChanged);
    _filter.dispose();
    for (final row in _draft ?? const <ProxyRuleEditor>[]) {
      row.dispose();
    }
    super.dispose();
  }

  void _onFilterChanged() {
    if (mounted) setState(() {});
  }

  void _discardRows() {
    _draft?.retire();
    _draft = null;
    _ruleError = null;
  }

  void _scheduleSave() {
    _saveTimer?.cancel();
    _pendingEdit = Object();
    // 普通输入由当前文本框刷新。只有匹配结果或错误提示可能变化时才刷新卡片。
    if (_ruleError != null || _filter.text.trim().isNotEmpty) {
      setState(() => _ruleError = null);
    }
    _saveTimer = Timer(const Duration(milliseconds: 400), _commitRules);
  }

  Future<void> _commitRules() async {
    final pending = _pendingEdit;
    final draft = _rows.draft;
    try {
      if (_rulesInUse) ProxyRule.checkRemoval(widget.rules, draft);
      for (final rule in draft) {
        rule.validate();
      }
      await widget.onRulesChanged(draft);
      if (mounted && pending == _pendingEdit) _pendingEdit = null;
    } on StateError catch (err) {
      if (mounted && pending == _pendingEdit) {
        setState(() => _ruleError = err.message.tr);
      }
    }
  }

  void _addRow() {
    setState(() {
      _rows.add(ProxyRuleEditor());
      _pendingEdit = Object();
    });
  }

  void _removeRow(int index) {
    setState(() => [_rows.removeAt(index)].retire());
    _scheduleSave();
  }

  Future<void> _openBatchEdit() async {
    final edited = await _rows.editBatch(
      active: _rulesInUse ? widget.rules : const [],
    );
    if (edited == null || !mounted) return;
    _saveTimer?.cancel();
    setState(() {
      _discardRows();
      _draft = edited.map(ProxyRuleEditor.new).toList();
      _pendingEdit = Object();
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
      tooltip: (context) =>
          AppTheme.tooltip(context, child: Text('拖拽调整优先级'.tr)),
      child: Draggable<String>(
        key: ValueKey('global-proxy-gw-drag-${widget.host.id}'),
        data: widget.host.id,
        dragAnchorStrategy: (_, _, _) => ReorderableHostCard.dragAnchor,
        onDragStarted: widget.onDragStarted,
        onDragEnd: (_) => widget.onDragEnded(),
        feedback: Opacity(
          opacity: 0.92,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 320),
            child: shadcn.SurfaceCard(
              surfaceBlur: 0,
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
    late final ruleTypes = ProxyRuleEditor.options();
    late final visible = _rows.filtered(_filter.text);
    final lazy = widget.expanded && _rows.length > 24;
    const fontSize = AppTheme.inputCompactFontSize;
    final fixedHeight =
        lazy &&
        shadcn.Theme.of(context).scaling == 1 &&
        MediaQuery.textScalerOf(context).scale(fontSize) <= fontSize;
    Widget buildRow(int position) {
      final (rowIndex, row) = visible[position];
      return Row(
        key: row.key,
        spacing: 8,
        children: [
          SizedBox(
            width: 132,
            child: row.typeField(ruleTypes, (nextType) {
              setState(() => row.type = nextType);
              _scheduleSave();
            }),
          ),
          Expanded(child: ProxyRuleValue(row, onChanged: _scheduleSave)),
          if (widget.conflicts[rowIndex] case final conflict?)
            shadcn.Tooltip(
              tooltip: (context) => AppTheme.tooltip(
                context,
                child: Text(
                  '已被高优先级网关「@gateway」的规则 @rule 覆盖'.trParams({
                    'gateway': conflict.shadowedByGatewayName,
                    'rule': conflict.shadowedByRule.value,
                  }),
                ),
              ),
              child: const AppIcon(
                AppIcons.triangleAlert,
                size: 15,
                color: StatusColors.connecting,
              ),
            ),
          if (!_rulesInUse || rowIndex >= widget.rules.length)
            AppIconButton(
              key: ValueKey(
                'global-proxy-rule-remove-${widget.host.id}-$rowIndex',
              ),
              icon: const AppIcon(AppIcons.trash2, size: 15),
              tooltip: '删除规则'.tr,
              onPressed: () => _removeRow(rowIndex),
            ),
        ],
      );
    }

    return ReorderableHostCard(
      cardKey: widget.cardKey,
      hostId: widget.host.id,
      group: HostCardGroup.proxy,
      dragging: widget.dragging,
      onReorder: widget.mode == ProxyMode.rule ? widget.onAcceptDrop : null,
      onSidebarDrop: widget.onAcceptSidebarDrop,
      bodyBuilder: !lazy
          ? null
          : (dropArea) => HostCardRows(
              count: visible.length,
              extent: fixedHeight ? AppTheme.inputCompactMinHeight + 8 : null,
              findIndex: proxyRowLookup(visible),
              dropArea: dropArea,
              buildRow: (i) => Padding(
                key: visible[i].$2.key,
                padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
                child: buildRow(i),
              ),
            ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Row(
              children: [
                if (widget.mode == ProxyMode.rule) _buildDragHandle(colors),
                shadcn.Checkbox(
                  key: ValueKey('global-proxy-gw-toggle-${widget.host.id}'),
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
                hostCardSummary(
                  colors: colors,
                  host: widget.host,
                  gateway: true,
                  upstream: widget.upstreamGatewayLabel,
                  statusLabel: statusLabel,
                  statusColor: statusColor,
                  conflicts: widget.conflicts.length,
                  onToggle: widget.onToggleExpand,
                  counts: [
                    Text(
                      '@count 条规则'.trParams({
                        'count': '${widget.rules.length}',
                      }),
                      style: TextStyle(
                        fontSize: 12,
                        color: colors.mutedForeground,
                      ),
                    ),
                  ],
                ),
                if (widget.proxyRunning &&
                    widget.enabled &&
                    widget.runtime.phase == ProxyGatewayPhase.failed)
                  Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: shadcn.OutlineButton(
                      key: ValueKey(
                        'global-proxy-gw-reconnect-${widget.host.id}',
                      ),
                      size: shadcn.ButtonSize.small,
                      onPressed: widget.onReconnect,
                      leading: const AppIcon(AppIcons.rotateCw, size: 12),
                      child: Text('重连'.tr),
                    ),
                  ),
                if (widget.onRemove != null)
                  AppIconButton(
                    key: ValueKey('global-proxy-gw-remove-${widget.host.id}'),
                    icon: const AppIcon(AppIcons.x, size: 14),
                    tooltip: '移出动态代理'.tr,
                    onPressed: widget.onRemove,
                  ),
                AppIconButton(
                  key: ValueKey('global-proxy-gw-expand-${widget.host.id}'),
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
                style: TextStyle(fontSize: 12, color: colors.destructive),
              ),
            ),
          if (widget.expanded) ...[
            Container(height: 1, color: colors.border),
            Padding(
              padding: EdgeInsets.fromLTRB(
                10,
                10,
                10,
                lazy && visible.isNotEmpty ? 8 : 10,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 8,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: proxyRuleActions(
                      gatewayId: widget.host.id,
                      filter: _filter,
                      iconColor: colors.mutedForeground,
                      onAdd: _addRow,
                      onBatch: _openBatchEdit,
                    ),
                  ),
                  if (_ruleError != null)
                    Text(
                      _ruleError!,
                      style: TextStyle(fontSize: 12, color: colors.destructive),
                    ),
                  if (visible.isEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Text(
                        (_rows.isEmpty ? '尚未配置规则' : '没有匹配的规则').tr,
                        style: TextStyle(
                          fontSize: 12,
                          color: colors.mutedForeground,
                        ),
                      ),
                    )
                  else if (!lazy)
                    for (var i = 0; i < visible.length; i++) buildRow(i),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}
