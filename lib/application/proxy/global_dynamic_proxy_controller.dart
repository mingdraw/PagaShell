import 'dart:async';
import 'dart:io' show Platform;

import 'package:get/get.dart';

import '../../domain/daemon/daemon_client.dart';
import '../../domain/entities/global_dynamic_proxy_config.dart';
import '../../domain/entities/host.dart';
import '../../domain/entities/identity.dart';
import '../../domain/entities/proxy_config.dart';
import '../../domain/gateways/gateway_chain.dart';
import '../../domain/proxy/dynamic_proxy_engine.dart';
import '../../domain/proxy/proxy_rule_preview.dart';
import '../../domain/proxy/proxy_tun.dart';
import '../../domain/proxy/system_proxy.dart';
import '../../domain/proxy/upstream_proxy_decoder.dart';
import '../../domain/repositories/known_host_repository.dart';
import '../../domain/repositories/settings_repository.dart';
import '../../domain/ssh/host_key.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../../src/serial_queue.dart';
import '../daemon/daemon_connect_override.dart';
import '../daemon/daemon_host_key.dart';
import '../gateways/gateway_controller.dart';
import '../identities/identity_controller.dart';

enum GlobalProxyPhase { stopped, starting, running, stopping }

typedef GatewayCounts = ({int connected, int failed, int total});

enum GlobalTakeoverPhase { off, enabling, active, disabling, restoreFailed }

enum ProxyGatewayPhase {
  idle,
  connecting,
  hostKeyPending,
  authenticating,
  connected,
  failed,
}

/// 单个逻辑网关在全局动态代理中的实时运行快照（不可变）。
class const ProxyGatewayRuntime({
  required final String gatewayId,
  final ProxyGatewayPhase phase = ProxyGatewayPhase.idle,
  final String? error,
  final HostKeyReview? hostKeyReview,
  final HostKeyReview? hostKeyFailure,
  final int sentBytes = 0,
  final int receivedBytes = 0,
}) {
  bool get isBusy =>
      phase == ProxyGatewayPhase.connecting ||
      phase == ProxyGatewayPhase.hostKeyPending ||
      phase == ProxyGatewayPhase.authenticating;

  ProxyGatewayRuntime copyWith({
    ProxyGatewayPhase? phase,
    String? error,
    bool clearError = false,
    HostKeyReview? hostKeyReview,
    bool clearHostKeyReview = false,
    HostKeyReview? hostKeyFailure,
    bool clearHostKeyFailure = false,
    int? sentBytes,
    int? receivedBytes,
  }) => ProxyGatewayRuntime(
    gatewayId: gatewayId,
    phase: phase ?? this.phase,
    error: clearError ? null : (error ?? this.error),
    hostKeyReview: clearHostKeyReview
        ? null
        : (hostKeyReview ?? this.hostKeyReview),
    hostKeyFailure: clearHostKeyFailure
        ? null
        : (hostKeyFailure ?? this.hostKeyFailure),
    sentBytes: sentBytes ?? this.sentBytes,
    receivedBytes: receivedBytes ?? this.receivedBytes,
  );
}

typedef GatewayCredentialResolver = Future<SshGateway?> Function(Host endpoint);
typedef GatewayHostKeyReviewer = Future<bool> Function(
  Host gateway,
  HostKeyReview review,
);

/// 全应用统一的动态代理控制器。
///
/// 负责管理单一本地代理入口、全局系统代理与虚拟网卡接管、以及多网关的独立连接与
/// 优先级规则热更新；其生命周期与「动态代理中心」标签页解耦（关闭标签保持后台运行）。
class GlobalDynamicProxyController({
  required final GlobalDynamicProxyEngine _engine,
  required final SettingsRepository _settingsRepository,
  required final GatewayController _gateways,
  final IdentityController? _identities,
  final KnownHostRepository? _knownHosts,
  final SystemProxy? _systemProxy,
  final ProxyTun? _proxyTun,
  final DaemonClient? _daemon,
  final Future<void> Function(String gatewayId)? _syncGatewaySecrets,
}) extends GetxController {
  final config = const GlobalDynamicProxyConfig().obs;
  final isLoaded = false.obs;
  final phase = GlobalProxyPhase.stopped.obs;
  final error = RxnString();

  final systemProxyPhase = GlobalTakeoverPhase.off.obs;
  final systemProxyError = RxnString();
  final chainedUpstream = Rxn<UpstreamProxyConfig>();

  final tunPhase = GlobalTakeoverPhase.off.obs;
  final tunError = RxnString();
  final tunInstallation = Rxn<ProxyTunInstallation>();
  final tunInstallationAction = Rxn<TunInstallationAction>();

  final _gatewayRuntimes = <String, ProxyGatewayRuntime>{};
  final _gatewayTrafficVersion = 0.obs;
  final totalSentBytes = 0.obs;
  final totalReceivedBytes = 0.obs;
  final sendBytesPerSecond = 0.obs;
  final receiveBytesPerSecond = 0.obs;

  /// 供动态代理中心自动展开并定位到刚加入或关注的网关。
  final focusedGatewayId = RxnString();

  /// 网关列表和连接状态发生变化时通知界面与托盘。单纯的流量变化另行通知。
  final gatewaysVersion = 0.obs;

  /// 由主窗口壳层注册的交互回调（凭据准备、主机指纹确认与打开代理中心标签）。
  GatewayCredentialResolver? onResolveGatewayCredentials;
  GatewayHostKeyReviewer? onReviewHostKey;
  Future<void> Function({String? gatewayId})? onOpenProxyCenter;

  GlobalDynamicProxySession? _proxySession;
  SystemProxyLease? _systemProxyLease;
  ProxyTunLease? _tunLease;
  Map<String, List<String>> _tunControlAddresses = const {};
  final _sshConnections =
      <String, ({ProxyGatewaySession session, String controlHostname})>{};
  final _pageGateways = <String, SshGateway>{};
  // 连接在操作队列里逐个建立。取消可从队列外发起。
  Completer<void>? _gatewayCancel;
  Completer<void>? _startCancellation;
  Timer? _trafficTimer;
  ({int sent, int received, DateTime at})? _lastSample;

  final _opQueue = SerialQueue();
  final _saveQueue = SerialQueue();
  Future<void>? _pendingStop;
  Completer<void>? _cancelRouteUpdate;
  bool _hasPersistedConfig = false;
  bool _disposed = false;
  Worker? _gatewayWorker;
  StreamSubscription<DaemonEvent>? _daemonEventsSub;
  StreamSubscription<DaemonCallback>? _daemonCallbacksSub;
  GatewayHostKeyReviewer? _activeHostKeyReviewer;
  final _daemonSystemProxySupported =
      (Platform.isMacOS || Platform.isWindows || Platform.isLinux).obs;
  final _daemonTunSupported =
      (Platform.isMacOS || Platform.isWindows || Platform.isLinux).obs;
  final _daemonSharedNetworkHelper = Platform.isMacOS.obs;
  late final Future<void> ready = _initialize();

  bool get isRunning => phase.value == GlobalProxyPhase.running;
  bool get isBusy =>
      phase.value == GlobalProxyPhase.starting ||
      phase.value == GlobalProxyPhase.stopping;
  bool get isActiveOrCleaningUp =>
      phase.value != GlobalProxyPhase.stopped ||
      systemProxyNeedsRestore ||
      tunNeedsRestore;

  bool get systemProxyActive =>
      systemProxyPhase.value == GlobalTakeoverPhase.active;
  bool get systemProxyBusy =>
      systemProxyPhase.value == GlobalTakeoverPhase.enabling ||
      systemProxyPhase.value == GlobalTakeoverPhase.disabling;
  bool get systemProxyNeedsRestore =>
      systemProxyPhase.value == GlobalTakeoverPhase.restoreFailed;

  bool get tunActive => tunPhase.value == GlobalTakeoverPhase.active;
  bool get tunBusy =>
      tunPhase.value == GlobalTakeoverPhase.enabling ||
      tunPhase.value == GlobalTakeoverPhase.disabling;
  bool get tunNeedsRestore =>
      tunPhase.value == GlobalTakeoverPhase.restoreFailed;
  bool get virtualAdapterInUse =>
      tunPhase.value != GlobalTakeoverPhase.off || _tunLease != null;
  bool get hasTunSupport =>
      _daemon != null ? _daemonTunSupported.value : _proxyTun != null;
  bool get hasSharedNetworkHelper => _daemon != null
      ? _daemonSharedNetworkHelper.value
      : _proxyTun is SharedNetworkHelper;
  bool get networkHelperInUse =>
      virtualAdapterInUse ||
      (hasSharedNetworkHelper &&
          systemProxyPhase.value != GlobalTakeoverPhase.off);
  bool get hasSystemProxySupport => _daemon != null
      ? _daemonSystemProxySupported.value
      : _systemProxy != null;

  bool get needsRestoreCleanup => systemProxyNeedsRestore || tunNeedsRestore;

  String? get restoreError => tunNeedsRestore
      ? (tunError.value ?? '恢复虚拟网卡路由或 DNS 失败，请重试停止代理')
      : systemProxyNeedsRestore
      ? (systemProxyError.value ?? '恢复系统代理失败，请重试停止代理')
      : null;

  /// 已加入动态代理中心且仍存在的网关（按优先级排序，含独立规则与启用状态）。
  List<({GlobalProxyGatewayEntry entry, Host host})> get configuredGateways {
    final hostsById = _gateways.entriesById;
    return [
      for (final entry in config.value.gateways)
        if (hostsById[entry.gatewayId] case final host?)
          (entry: entry, host: host),
    ];
  }

  /// 按优先级排序的已加入动态代理中心的网关列表。
  List<Host> get orderedGateways => [
    for (final item in configuredGateways) item.host,
  ];

  /// 左侧「网关」栏中尚未加入动态代理中心的可添加网关。
  List<Host> get availableGatewaysToAdd {
    final added = {for (final entry in config.value.gateways) entry.gatewayId};
    return [
      for (final host in _gateways.hosts)
        if (!added.contains(host.id)) host,
    ];
  }

  /// 读取单个网关在动态代理中心中保存的规则列表。
  List<ProxyRule> rulesOf(String gatewayId) => config.value.rulesFor(gatewayId);

  /// 返回该网关的上级链路（最外层优先）或无效原因。
  GatewayChainDescription? upstreamChainOf(Host host) => host.gatewayId == null
      ? null
      : describeGatewayChainById(
          host.id,
          _gateways.entriesById,
          upstreamOnly: true,
        );

  /// 当前参与全局代理的目标网关（规则模式取已勾选网关；全局模式取指定出口网关）。
  List<Host> get activeRuleGateways => _targetsForConfig(config.value);

  GatewayCounts get gatewayCounts {
    gatewaysVersion.value;
    final targets = activeRuleGateways;
    var connected = 0, failed = 0;
    for (final host in targets) {
      final phase = _gatewayRuntimes[host.id]?.phase;
      if (phase == ProxyGatewayPhase.connected) connected++;
      if (phase == ProxyGatewayPhase.failed) failed++;
    }
    return (connected: connected, failed: failed, total: targets.length);
  }

  int get connectedGatewayCount => gatewayCounts.connected;

  ProxyGatewayRuntime runtimeOf(
    String gatewayId, {
    bool includeTrafficUpdates = true,
  }) {
    gatewaysVersion.value;
    if (includeTrafficUpdates) _gatewayTrafficVersion.value;
    return _gatewayRuntimes[gatewayId] ??
        ProxyGatewayRuntime(gatewayId: gatewayId);
  }

  List<ProxyRuleConflict> get ruleConflicts {
    final current = config.value;
    if (current.mode == ProxyMode.global) return const [];
    return detectGlobalProxyRuleConflicts([
      for (final item in configuredGateways)
        if (item.entry.enabled)
          GlobalProxyGatewayRules(
            gatewayId: item.host.id,
            gatewayName: item.host.name,
            rules: item.entry.rules,
          ),
    ]);
  }

  GlobalProxyRulePreview previewTarget(
    String target, {
    Iterable<String> dnsAddresses = const [],
  }) {
    final current = config.value;
    return previewGlobalProxyRules(
      mode: current.mode,
      globalGatewayId: current.globalGatewayId,
      gateways: [
        for (final host in activeRuleGateways)
          GlobalProxyGatewayRules(
            gatewayId: host.id,
            gatewayName: host.name,
            rules: current.rulesFor(host.id),
            available:
                !isRunning ||
                runtimeOf(host.id).phase == ProxyGatewayPhase.connected,
          ),
      ],
      target: target,
      dnsAddresses: dnsAddresses,
    );
  }

  @override
  void onInit() {
    super.onInit();
    if (_daemon case final daemon?) {
      _daemonEventsSub = daemon.events.listen(_handleDaemonEvent);
      _daemonCallbacksSub = daemon.callbacks.listen(
        (cb) => unawaited(_handleDaemonCallback(daemon, cb)),
      );
    }
    unawaited(ready);
    _gatewayWorker = ever(_gateways.hosts, (_) => _onGatewaysChanged());
  }

  @override
  void onClose() {
    _disposed = true;
    _gatewayWorker?.dispose();
    _stopTrafficTimer();
    unawaited(_daemonEventsSub?.cancel());
    unawaited(_daemonCallbacksSub?.cancel());
    _daemonEventsSub = null;
    _daemonCallbacksSub = null;
    _activeHostKeyReviewer = null;
    super.onClose();
  }

  Future<void> _initialize() async {
    try {
      final saved = await _settingsRepository.readGlobalDynamicProxyConfig();
      if (_disposed) return;
      final savedHosts = _gateways.hosts.isNotEmpty
          ? _gateways.hosts.toList(growable: false)
          : await _gateways.loadAll();
      if (_disposed) return;
      if (saved != null) _hasPersistedConfig = true;
      if (savedHosts.isNotEmpty &&
          (saved == null || saved.needsLegacyRuleMigration)) {
        _migrateGateways(savedHosts, saved);
      } else if (saved != null) {
        config.value = saved;
      }
      if (_daemon case final daemon?) {
        try {
          final status = await daemon.request('proxy.status');
          if (_disposed) return;
          final rawPhase = status['phase'] as String? ?? 'stopped';
          final rawSp = status['systemProxyPhase'] as String? ?? 'off';
          final rawTun = status['tunPhase'] as String? ?? 'off';
          final daemonActive =
              rawPhase != 'stopped' ||
              rawSp == 'restoreFailed' ||
              rawTun == 'restoreFailed';
          if (daemonActive) {
            _applyDaemonState(status, applyDaemonConfig: true);
          } else {
            _applyDaemonState(
              await daemon.request('proxy.sync_config', {
                'config': config.value.toJson(),
              }),
            );
          }
          if (!_disposed &&
              (tunInstallation.value == null ||
                  tunInstallation.value == ProxyTunInstallation.unavailable)) {
            await refreshTunInstallation();
          }
        } on Object {
          // Daemon may not be attached in standalone mode or during early startup.
        }
      }
    } on Object {
      // Fall back to defaults so startup is never blocked.
    } finally {
      if (!_disposed) {
        isLoaded.value = true;
        if (_daemon == null && config.value.tunEnabled) {
          unawaited(refreshTunInstallation());
        }
      }
    }
  }

  void _migrateGateways(List<Host> hosts, GlobalDynamicProxyConfig? saved) {
    final migrated =
        saved?.upgradeLegacySchema(hosts) ??
        GlobalDynamicProxyConfig.migrateFromGateways(hosts);
    config.value = migrated;
    _hasPersistedConfig = true;
    unawaited(_persistConfig(migrated));
  }

  void _onGatewaysChanged() {
    if (_disposed) return;
    gatewaysVersion.value++;
    final hosts = _gateways.hosts.toList(growable: false);
    // RxList.assignAll 会先 clear() 再 addAll()，瞬态空列表绝不可裁切已保存的代理中心配置；
    // 网关删除由 GatewayController.remove -> handleGatewayRemoving 显式清理。
    if (hosts.isEmpty) return;
    if (isLoaded.value &&
        (config.value.needsLegacyRuleMigration || !_hasPersistedConfig)) {
      _migrateGateways(
        hosts,
        config.value.needsLegacyRuleMigration ? config.value : null,
      );
    } else if (isRunning) {
      unawaited(_opQueue.run(_syncRunningStateAfterMetadataChange));
    }
  }

  Future<void> _syncRunningStateAfterMetadataChange() async {
    if (!isRunning || _proxySession == null) return;
    // Update PageGateway metadata snapshots if host settings changed.
    final hostsById = _gateways.entriesById;
    for (final id in _pageGateways.keys.toList()) {
      final host = hostsById[id];
      if (host == null) {
        _pageGateways.remove(id);
      } else {
        final existing = _pageGateways[id]!;
        _pageGateways[id] = SshGateway(
          host: host,
          credentials: existing.credentials,
        );
      }
    }
    try {
      if (tunActive && _tunLease != null) {
        await _reconfigureTunLocked();
      }
      await _syncRustRoutesLocked();
    } on Object catch (err) {
      error.value = _messageOf(err);
    }
  }

  Future<void> _persistConfig(GlobalDynamicProxyConfig next) =>
      _saveQueue.run(() async {
        if (_disposed) return;
        await _settingsRepository.saveGlobalDynamicProxyConfig(next);
      });

  /// 等待已排队的配置写入落盘（用于测试或退出）。
  Future<void> get configSaved => _saveQueue.done;

  Future<void> openProxyCenter({String? gatewayId}) async {
    if (gatewayId != null) {
      focusedGatewayId.value = gatewayId;
    }
    await onOpenProxyCenter?.call(gatewayId: gatewayId);
  }

  Future<void> refreshTunInstallation() async {
    if (tunInstallationAction.value != null || _disposed) return;
    if (_daemon case final daemon?) {
      try {
        _applyDaemonState(await daemon.request('proxy.tun_inspect'));
      } on Object {
        // Ignore transient daemon error during status inspection.
      }
      return;
    }
    final backend = _proxyTun;
    if (backend == null) return;
    final state = await backend.inspectInstallation();
    if (!_disposed) {
      tunInstallation.value = state;
    }
  }

  Future<void> changeTunInstallation({required bool install}) async {
    final backend = _daemon == null ? _proxyTun : null;
    if (backend == null && _daemon == null) return;
    if (tunInstallationAction.value != null || _disposed) return;
    if (virtualAdapterInUse) {
      throw const SystemProxyException('请先关闭虚拟网卡模式后再修改组件');
    }
    if (networkHelperInUse) {
      throw const SystemProxyException('请先关闭系统代理和虚拟网卡后再修改网络助手');
    }
    tunInstallationAction.value = switch (install) {
      false => TunInstallationAction.uninstall,
      true when tunInstallation.value == ProxyTunInstallation.updateRequired =>
        TunInstallationAction.update,
      true => TunInstallationAction.install,
    };
    try {
      if (backend == null) {
        try {
          final res = await _daemon!.request('proxy.tun_install', {
            'install': install,
          });
          _applyDaemonState(res, persistConfigChanges: true);
        } on DaemonException catch (err) {
          throw SystemProxyException(err.message);
        }
      } else if (install) {
        await backend.install();
      } else {
        await backend.uninstall();
        if (config.value.tunEnabled) {
          await _setConfigPreference(config.value.copyWith(tunEnabled: false));
        }
      }
    } finally {
      if (!_disposed) {
        if (backend != null) {
          tunInstallation.value = await backend.inspectInstallation();
        }
        tunInstallationAction.value = null;
      }
    }
  }

  Future<void> _setConfigPreference(
    GlobalDynamicProxyConfig next, {
    bool publish = true,
  }) async {
    next.validate();
    _hasPersistedConfig = true;
    if (publish) config.value = next;
    await _persistConfig(next);
  }

  Future<void> _restoreConfigPreference(
    GlobalDynamicProxyConfig previous,
  ) async {
    try {
      await _setConfigPreference(previous);
    } on Object catch (err) {
      // Keep restoring the live listener and TUN even if storage is unavailable.
      error.value = _messageOf(err);
    }
  }

  // 代理命令由 _opQueue 串行执行，只有正在处理的请求能临时接管指纹确认。
  Future<void> _daemonCommand(
    DaemonClient daemon,
    String method, {
    Map<String, Object?> params = const {},
    GlobalDynamicProxyConfig? previous,
    GatewayHostKeyReviewer? reviewer,
    bool adoptConfig = false,
  }) async {
    _activeHostKeyReviewer = reviewer;
    try {
      _applyDaemonState(
        await daemon.request(method, params),
        applyDaemonConfig: adoptConfig,
      );
    } on DaemonException catch (err) {
      if (previous != null) await _setConfigPreference(previous);
      // 仅修改配置时回退本地偏好即可。切换网关还可能已影响运行中的连接。
      if (previous == null || method == 'proxy.set_gateway_enabled') {
        await _refreshDaemonStatusSafely(daemon);
      }
      if (method == 'proxy.start' && !_disposed) error.value = err.message;
      throw _mapDaemonException(err);
    } finally {
      _activeHostKeyReviewer = null;
    }
  }

  /// 更新本地监听协议与端口（仅在代理未运行时可修改）。
  Future<void> updateListenerSettings({
    bool? httpEnabled,
    int? httpPort,
    bool? socks5Enabled,
    int? socks5Port,
  }) => _opQueue.run(() async {
    if (phase.value != GlobalProxyPhase.stopped) {
      throw const SshEngineException('运行中无法修改监听端口，请先停止代理');
    }
    final previous = config.value;
    final next = previous.copyWith(
      httpEnabled: httpEnabled,
      httpPort: httpPort,
      socks5Enabled: socks5Enabled,
      socks5Port: socks5Port,
      tunEnabled: httpEnabled == false ? false : null,
    );
    await _setConfigPreference(next);
    if (_daemon case final daemon?) {
      await _daemonCommand(
        daemon,
        'proxy.sync_config',
        previous: previous,
        params: {'config': next.toJson()},
      );
    }
    error.value = null;
  });

  /// 将侧栏已保存的网关加入动态代理中心（默认启用；若已存在则按需调整插入位置）。
  Future<bool> addGateway(
    String gatewayId, {
    int? insertAt,
    bool enabled = true,
    List<ProxyRule> rules = const [],
    GatewayCredentialResolver? resolveCredentials,
    GatewayHostKeyReviewer? reviewHostKey,
  }) => _opQueue.run(() async {
    final host = _gateways.byId(gatewayId);
    if (host == null) {
      throw const SshEngineException('所选网关已不存在');
    }
    for (final rule in rules) {
      rule.validate();
    }
    final current = config.value;
    final existingIndex = current.gateways.indexWhere(
      (entry) => entry.gatewayId == gatewayId,
    );
    if (existingIndex >= 0) {
      focusedGatewayId.value = gatewayId;
      if (insertAt != null) {
        final entries = current.gateways.toList();
        final moved = entries.removeAt(existingIndex);
        final target = insertAt.clamp(0, entries.length);
        if (target != existingIndex) {
          entries.insert(target, moved);
          final next = current.copyWith(gateways: entries);
          await _setConfigPreference(next);
          if (_daemon case final daemon?) {
            await _daemonCommand(
              daemon,
              'proxy.add_gateway',
              previous: current,
              params: {
                'gatewayId': gatewayId,
                'insertAt': insertAt,
                'enabled': moved.enabled,
                'rules': [for (final r in moved.rules) r.toJson()],
              },
            );
          } else if (isRunning && _proxySession != null) {
            await _syncRustRoutesLocked(configOverride: next);
          }
        }
      }
      return false;
    }

    final entries = current.gateways.toList();
    final targetIndex = insertAt == null
        ? entries.length
        : insertAt.clamp(0, entries.length);
    entries.insert(
      targetIndex,
      GlobalProxyGatewayEntry(
        gatewayId: gatewayId,
        enabled: enabled,
        rules: List.unmodifiable(rules),
      ),
    );
    final nextGlobal = current.globalGatewayId ?? gatewayId;
    final next = current.copyWith(
      gateways: entries,
      globalGatewayId: nextGlobal,
      needsLegacyRuleMigration: false,
    );
    await _setConfigPreference(next);
    focusedGatewayId.value = gatewayId;

    if (_daemon case final daemon?) {
      Map<String, Object?>? overrideChain;
      if (isRunning && enabled && next.mode == ProxyMode.rule) {
        overrideChain = await _prepareSingleDaemonOverride(
          host,
          resolveCredentials: resolveCredentials,
        );
      }
      await _daemonCommand(
        daemon,
        'proxy.add_gateway',
        previous: current,
        reviewer: reviewHostKey ?? onReviewHostKey,
        params: {
          'gatewayId': gatewayId,
          'insertAt': ?insertAt,
          'enabled': enabled,
          'rules': [for (final r in rules) r.toJson()],
          'allowHostKeyPrompt': true,
          'overrideChain': ?overrideChain,
        },
      );
      return true;
    }

    if (isRunning &&
        _proxySession != null &&
        enabled &&
        next.mode == ProxyMode.rule) {
      await _activateGatewayLocked(
        host,
        previous: current,
        resolveCredentials: resolveCredentials ?? onResolveGatewayCredentials,
        reviewHostKey: reviewHostKey ?? onReviewHostKey,
      );
    }
    return true;
  });

  bool gatewayInUse(String gatewayId) {
    if (!isActiveOrCleaningUp) return false;
    final cfg = config.value;
    return cfg.mode == ProxyMode.global
        ? cfg.globalGatewayId == gatewayId
        : cfg.entryFor(gatewayId)?.enabled == true;
  }

  void checkGatewayRemoval(String gatewayId) {
    if (gatewayInUse(gatewayId)) {
      throw StateError('网关正在用于动态代理，请先停用该网关或停止代理');
    }
  }

  /// 在提交请求和执行时分别检查，防止排队期间网关状态变化。
  Future<void> removeGateway(String gatewayId) async {
    checkGatewayRemoval(gatewayId);
    await _opQueue.run(() => _removeGatewayLocked(gatewayId));
  }

  /// 拖拽调整网关匹配优先级顺序，运行中即时热更新 Rust 路由表。
  Future<void> reorderGateways(List<String> newOrder) => _opQueue.run(() async {
    final current = config.value;
    final byId = {for (final entry in current.gateways) entry.gatewayId: entry};
    final reordered = <GlobalProxyGatewayEntry>[
      for (final id in newOrder) ?byId.remove(id),
      ...byId.values,
    ];
    final next = current.copyWith(gateways: reordered);
    await _setConfigPreference(next);
    if (_daemon case final daemon?) {
      return _daemonCommand(
        daemon,
        'proxy.sync_config',
        previous: current,
        params: {'config': next.toJson()},
      );
    }
    if (isRunning && _proxySession != null) {
      await _syncRustRoutesLocked(configOverride: next);
    }
  });

  /// 更新动态代理中心内单个网关的规则列表，运行中自动热更新 Rust 路由表与虚拟网卡。
  Future<void> updateGatewayRules(String gatewayId, List<ProxyRule> rules) =>
      _opQueue.run(() async {
        for (final rule in rules) {
          rule.validate();
        }
        final current = config.value;
        final index = current.gateways.indexWhere(
          (entry) => entry.gatewayId == gatewayId,
        );
        if (index < 0) return;
        if (current.mode == ProxyMode.rule && gatewayInUse(gatewayId)) {
          ProxyRule.checkRemoval(current.gateways[index].rules, rules);
        }
        final updatedEntries = current.gateways.toList();
        updatedEntries[index] = updatedEntries[index].copyWith(
          rules: List.unmodifiable(rules),
        );
        final next = current.copyWith(gateways: updatedEntries);
        await _setConfigPreference(next);
        if (_daemon case final daemon?) {
          try {
            final res = await daemon.request('proxy.sync_config', {
              'config': next.toJson(),
            });
            _applyDaemonState(res);
          } on Object catch (err) {
            await _restoreConfigPreference(current);
            if (current.tunEnabled) {
              await _refreshDaemonStatusSafely(daemon, applyDaemonConfig: true);
            }
            if (err is DaemonException) throw _mapDaemonException(err);
            rethrow;
          }
          return;
        }
        if (isRunning &&
            _proxySession != null &&
            _targetsForConfig(next).any((g) => g.id == gatewayId)) {
          final withTun = tunActive && _tunLease != null;
          final reuse = withTun && _controlsArePinned(next);
          var publishedTun = false;
          var publishedListener = false;
          try {
            if (withTun && !reuse) {
              await _reconfigureTunLocked(configOverride: next);
              publishedTun = true;
            }
            // 仅编辑规则时先绑定监听器，保留已认证连接的控制地址。
            await _syncRustRoutesLocked(configOverride: next);
            publishedListener = true;
            if (isRunning && reuse) {
              await _reconfigureTunLocked(
                configOverride: next,
                keepControlAddresses: true,
              );
            }
          } on Object {
            await _restoreConfigPreference(current);
            if (publishedTun) {
              await _restoreTunRoutesLocked(current, published: true);
            }
            if (publishedTun || publishedListener) {
              await _restoreProxyRoutesLocked(current);
            }
            rethrow;
          }
        }
      });

  /// 切换路由模式（多网关规则分流 / 单出口全局模式）。
  Future<void> setRoutingMode(
    ProxyMode mode, {
    String? globalGatewayId,
    GatewayCredentialResolver? resolveCredentials,
    GatewayHostKeyReviewer? reviewHostKey,
  }) => _opQueue.run(() async {
    final targetGlobal =
        globalGatewayId ??
        config.value.globalGatewayId ??
        (orderedGateways.isEmpty ? null : orderedGateways.first.id);
    if (mode == ProxyMode.global &&
        (targetGlobal == null || targetGlobal.isEmpty)) {
      throw const SshEngineException('请先添加至少一个网关');
    }
    final previous = config.value;
    final next = previous.copyWith(
      mode: mode,
      globalGatewayId: targetGlobal,
      clearGlobalGatewayId: targetGlobal == null,
    );
    // Keep the effective mode visible while authentication and kernel
    // route verification are pending.
    final pending = isRunning && tunActive;
    await _setConfigPreference(next, publish: !pending);
    error.value = null;
    if (_daemon case final daemon?) {
      try {
        final overrideChains = <String, Object?>{};
        if (isRunning) {
          for (final host in _targetsForConfig(next)) {
            if (runtimeOf(host.id).phase != ProxyGatewayPhase.connected) {
              final ov = await _prepareSingleDaemonOverride(
                host,
                resolveCredentials: resolveCredentials,
              );
              if (ov != null) overrideChains[host.id] = ov;
            }
          }
        }
        _activeHostKeyReviewer = reviewHostKey ?? onReviewHostKey;
        final res = await daemon.request('proxy.set_routing_mode', {
          'mode': mode.name,
          'globalGatewayId': ?targetGlobal,
          'allowHostKeyPrompt': true,
          if (overrideChains.isNotEmpty) 'overrideChains': overrideChains,
        });
        if (!_disposed) {
          if (pending) config.value = next;
          _applyDaemonState(res, applyDaemonConfig: pending);
        }
      } on Object catch (err) {
        await _restoreConfigPreference(previous);
        if (pending) {
          await _refreshDaemonStatusSafely(daemon, applyDaemonConfig: true);
        }
        if (err is DaemonException) throw _mapDaemonException(err);
        rethrow;
      } finally {
        _activeHostKeyReviewer = null;
      }
      return;
    }
    if (!isRunning || _proxySession == null) {
      if (pending) await _restoreConfigPreference(previous);
      return;
    }

    final resolver = resolveCredentials ?? onResolveGatewayCredentials;
    final reviewer = reviewHostKey ?? onReviewHostKey;
    final withTun = tunActive && _tunLease != null;
    final targetHosts = _targetsForConfig(next);
    final attempted = <String>[];
    var publishedTun = false;
    try {
      if (withTun && mode == ProxyMode.global && targetHosts.isEmpty) {
        throw const SshEngineException('所选网关已不存在');
      }
      for (final host in targetHosts) {
        if (runtimeOf(host.id).phase == ProxyGatewayPhase.connected) continue;
        // 认证期间只放行控制连接，尤其不能提前接管默认流量。
        attempted.add(host.id);
        final ready = await _connectGatewayLocked(
          host,
          resolveCredentials: resolver,
          reviewHostKey: reviewer,
          beforeActivation: withTun ? previous : null,
        );
        if (!isRunning) {
          if (pending) await _restoreConfigPreference(previous);
          return;
        }
        if (!ready && withTun && mode == ProxyMode.global) {
          throw SshEngineException(runtimeOf(host.id).error ?? '无法连接所选网关');
        }
      }
      if (withTun) {
        await _reconfigureTunLocked(
          configOverride: next,
          keepControlAddresses: _controlsArePinned(next),
        );
        publishedTun = true;
      }
      await _syncRustRoutesLocked(configOverride: next);
      if (pending) {
        if (!isRunning) {
          await _restoreConfigPreference(previous);
          return;
        }
        config.value = next;
      }
      if (withTun && isRunning) {
        for (final id in attempted) {
          if (runtimeOf(id).phase != ProxyGatewayPhase.connecting) continue;
          _setGatewayRuntime(
            id,
            runtimeOf(id).copyWith(phase: ProxyGatewayPhase.connected),
          );
        }
      }
    } on Object catch (err) {
      await _rollbackGatewayChangeLocked(
        attempted,
        previous,
        err,
        publishedTun: publishedTun,
      );
      rethrow;
    }
  });

  /// 启动全局动态代理（单一入口 + 已勾选网关 + 偏好接管）。
  Future<void> start({
    GatewayCredentialResolver? resolveCredentials,
    GatewayHostKeyReviewer? reviewHostKey,
  }) => _opQueue.run(() async {
    await ready;
    if (phase.value != GlobalProxyPhase.stopped) return;
    if (needsRestoreCleanup) {
      throw SystemProxyException(restoreError ?? '请先完成系统代理或虚拟网卡恢复');
    }
    final current = config.value;
    try {
      current.validate(forStart: true);
    } on StateError catch (err) {
      error.value = err.message;
      throw SshEngineException(err.message);
    }

    final targets = activeRuleGateways;
    if (current.mode == ProxyMode.global && targets.isEmpty) {
      const msg = '全局模式所选网关不存在';
      error.value = msg;
      throw const SshEngineException(msg);
    }

    if (_daemon case final daemon?) {
      final resolver = resolveCredentials ?? onResolveGatewayCredentials;
      final overrideChains = <String, Object?>{};
      final failedGateways = <String>[];
      for (final host in targets) {
        if (resolver != null) {
          final resolved = await resolver(host);
          if (resolved != null) {
            overrideChains[host.id] = encodeDaemonGatewayOverride(resolved);
          } else if (current.mode == ProxyMode.global) {
            error.value = '未完成网关认证或凭据缺失';
            throw const SshEngineException('未完成网关认证或凭据缺失');
          } else {
            failedGateways.add(host.id);
          }
        } else {
          await _syncGatewaySecrets?.call(host.id);
        }
      }
      phase.value = GlobalProxyPhase.starting;
      error.value = null;
      return _daemonCommand(
        daemon,
        'proxy.start',
        reviewer: reviewHostKey ?? onReviewHostKey,
        params: {
          'config': current.toJson(),
          'allowHostKeyPrompt': true,
          if (overrideChains.isNotEmpty) 'overrideChains': overrideChains,
          if (failedGateways.isNotEmpty) 'failedGateways': failedGateways,
        },
      );
    }

    phase.value = GlobalProxyPhase.starting;
    error.value = null;
    systemProxyError.value = null;
    tunError.value = null;
    totalSentBytes.value = 0;
    totalReceivedBytes.value = 0;
    sendBytesPerSecond.value = 0;
    receiveBytesPerSecond.value = 0;
    _lastSample = null;
    _clearGatewayRuntimes();

    final cancel = _startCancellation = Completer<void>();
    final resolver = resolveCredentials ?? onResolveGatewayCredentials;
    final reviewer = reviewHostKey ?? onReviewHostKey;

    ProxyTunLease? preparedTun;
    UpstreamProxyConfig? previewUpstream;

    try {
      if (current.autoSystemProxy) {
        final backend = _systemProxy;
        if (backend == null) {
          throw const SystemProxyException('当前平台不支持自动设置系统代理');
        }
        systemProxyPhase.value = GlobalTakeoverPhase.enabling;
        previewUpstream = await backend.inspectUpstream(
          current.toListenerProxyConfig(),
        );
      }
      _checkCancelled(cancel);

      if (current.tunEnabled) {
        final backend = _proxyTun;
        if (backend == null) {
          throw const SystemProxyException('当前平台暂不支持虚拟网卡模式');
        }
        if (tunInstallationAction.value != null) {
          throw const SystemProxyException('正在变更虚拟网卡组件，请稍后再试');
        }
        tunPhase.value = GlobalTakeoverPhase.enabling;
        final spec = _buildTunSpec(current, targets);
        preparedTun = await backend.prepareGlobal(spec);
        final controlHosts = _collectControlHosts(targets, previewUpstream);
        _tunControlAddresses = await preparedTun.prepareControlHosts(
          controlHosts,
        );
      }
      _checkCancelled(cancel);

      for (final host in targets) {
        _checkCancelled(cancel);
        final ok = await _connectGatewayLocked(
          host,
          resolveCredentials: resolver,
          reviewHostKey: reviewer,
          cancelled: cancel.future,
        );
        if (!ok && current.mode == ProxyMode.global) {
          final reason = runtimeOf(host.id).error ?? '无法连接所选网关';
          throw SshEngineException(reason);
        }
      }
      _checkCancelled(cancel);

      // The parent chain may have changed while credentials were being collected.
      // Pin the first hop actually used by every live SSH connection before enabling TUN.
      if (preparedTun != null &&
          _sshConnections.values.any(
            (connection) => !_tunControlAddresses.containsKey(
              normalizeTunControlHostname(connection.controlHostname),
            ),
          )) {
        _tunControlAddresses = await preparedTun.prepareControlHosts(
          _collectControlHosts(targets, previewUpstream),
        );
        _checkCancelled(cancel);
      }

      final startedProxy = await _engine.startGlobalProxy(
        current,
        gateways: _buildRustGatewayRoutes(current, targets),
        upstream: previewUpstream,
        tunActive: preparedTun != null,
        tunControlAddresses: _tunControlAddresses,
      );
      _proxySession = startedProxy;
      _checkCancelled(cancel);

      if (current.autoSystemProxy) {
        final backend = _systemProxy!;
        final createdSystemProxy = backend.createLease(
          current.toListenerProxyConfig(),
        );
        _systemProxyLease = createdSystemProxy;
        await createdSystemProxy.enableBeforeTun(preparedTun);
        final appliedUpstream = createdSystemProxy.chainedUpstream;
        chainedUpstream.value = appliedUpstream;
        if (appliedUpstream != previewUpstream) {
          if (preparedTun != null && appliedUpstream != null) {
            final controlHosts = _collectControlHosts(targets, appliedUpstream);
            _tunControlAddresses = await preparedTun.prepareControlHosts(
              controlHosts,
            );
          }
          await startedProxy.updateRoutes(
            current,
            gateways: _buildRustGatewayRoutes(current, targets),
            upstream: appliedUpstream,
            tunActive: preparedTun != null,
            tunControlAddresses: _tunControlAddresses,
          );
        }
      }
      _checkCancelled(cancel);

      if (preparedTun != null) {
        _tunLease = preparedTun;
        await preparedTun.enable(cancelled: cancel.future);
        _checkCancelled(cancel);
        tunPhase.value = GlobalTakeoverPhase.active;
        _watchTunLease(preparedTun);
      }
      // The macOS combined lease publishes the proxy only after TUN is ready.
      if (_systemProxyLease != null) {
        systemProxyPhase.value = GlobalTakeoverPhase.active;
      }

      _watchProxySession(startedProxy);
      phase.value = GlobalProxyPhase.running;
      if (_trafficObservers > 0) _startTrafficTimer();
    } on Object catch (err) {
      await _releaseListener(rollback: true, preparedTun: preparedTun);
      error.value = _messageOf(err);
      rethrow;
    } finally {
      if (identical(_startCancellation, cancel)) {
        _startCancellation = null;
      }
    }
  });

  /// 取消正在启动的全局代理。
  void cancelStart() {
    if (_daemon case final daemon?) {
      unawaited(
        daemon
            .request('proxy.cancel_start')
            .catchError((Object _) => const <String, dynamic>{}),
      );
      return;
    }
    for (final cancel in [_startCancellation, _gatewayCancel]) {
      if (cancel != null && !cancel.isCompleted) cancel.complete();
    }
  }

  /// 停止全局动态代理：依次恢复虚拟网卡 → 恢复系统代理 → 释放监听 → 关闭网关会话。
  Future<void> stop() {
    if (_pendingStop case final stopping?) return stopping;
    final stopping = _pendingStop = _opQueue.run(_stopLocked).whenComplete(() {
      _pendingStop = null;
    });
    if (isRunning) {
      phase.value = GlobalProxyPhase.stopping;
      cancelStart();
      _cancelRouteUpdate?.complete();
    }
    return stopping;
  }

  /// 应用退出清理入口：返回未恢复时的错误描述，供壳层展示确认风险弹窗。
  Future<String?> shutdownForExit() async {
    cancelStart();
    try {
      await stop();
      return null;
    } on Object catch (err) {
      return restoreError ?? _messageOf(err);
    }
  }

  Future<void> _stopLocked() async {
    if (phase.value == GlobalProxyPhase.stopped && !needsRestoreCleanup) {
      return;
    }
    phase.value = GlobalProxyPhase.stopping;
    if (_daemon case final daemon?) {
      return _daemonCommand(daemon, 'proxy.stop');
    }
    await _releaseListener(rollback: false);
  }

  // 停止在首个恢复错误处返回。启动回滚仍尝试恢复另一项。
  // 任一租约未恢复时，监听器与网关都要留给下一次停止。
  Future<void> _releaseListener({
    required bool rollback,
    ProxyTunLease? preparedTun,
  }) async {
    _stopTrafficTimer();
    void restoreFailed(String message) {
      phase.value = _proxySession == null ? .stopped : .running;
      throw SystemProxyException(message);
    }

    final tun = preparedTun ?? _tunLease;
    if (tun != null || rollback) {
      if (!rollback) tunPhase.value = .disabling;
      try {
        if (tun != null) await tun.restore();
        _tunLease = null;
        _tunControlAddresses = const {};
        tunPhase.value = .off;
        if (!rollback) tunError.value = null;
      } on Object catch (err) {
        _tunLease = tun;
        final message = _messageOf(err);
        tunPhase.value = .restoreFailed;
        tunError.value = message;
        if (!rollback) restoreFailed(message);
      }
    }

    final system = _systemProxyLease;
    if (system != null || rollback) {
      if (!rollback) systemProxyPhase.value = .disabling;
      try {
        if (system != null) await system.restore();
        _systemProxyLease = null;
        chainedUpstream.value = null;
        systemProxyPhase.value = .off;
        if (!rollback) systemProxyError.value = null;
      } on Object catch (err) {
        final message = _messageOf(err);
        systemProxyPhase.value = .restoreFailed;
        systemProxyError.value = message;
        if (!rollback) restoreFailed(message);
      }
    }

    if (_tunLease != null || _systemProxyLease != null) {
      phase.value = _proxySession == null ? .stopped : .running;
      return;
    }
    final proxy = _proxySession;
    _proxySession = null;
    if (proxy != null) await proxy.close();
    await _closeAllGatewaysLocked();
    if (!rollback) {
      _clearGatewayRuntimes();
      sendBytesPerSecond.value = 0;
      receiveBytesPerSecond.value = 0;
    }
    phase.value = .stopped;
    if (!rollback) error.value = null;
  }

  /// 运行中或停止时均可切换「系统代理」开关。
  Future<void> setSystemProxyEnabled(bool enabled) => _opQueue.run(() async {
    if (_daemon case final daemon?) {
      return _daemonCommand(
        daemon,
        'proxy.set_system_proxy',
        params: {'enabled': enabled},
        adoptConfig: true,
      );
    }
    final current = config.value;
    if (!isRunning || _proxySession == null) {
      await _setConfigPreference(current.copyWith(autoSystemProxy: enabled));
      systemProxyError.value = null;
      return;
    }
    if (enabled) {
      if (systemProxyActive) return;
      final backend = _systemProxy;
      if (backend == null) {
        const msg = '当前平台不支持自动设置系统代理';
        systemProxyError.value = msg;
        throw const SystemProxyException(msg);
      }
      return _applySystemProxyLocked(backend, current, replaceChain: false);
    }
    final next = current.copyWith(autoSystemProxy: false);
    systemProxyPhase.value = GlobalTakeoverPhase.disabling;
    systemProxyError.value = null;
    await _resumeWithoutSystemProxy(_systemProxyLease, next);
  });

  Future<void> _resumeWithoutSystemProxy(
    SystemProxyLease? lease,
    GlobalDynamicProxyConfig next, {
    Object? error,
  }) async {
    try {
      await lease?.restore();
    } on Object catch (restoreError) {
      _systemProxyLease = lease;
      systemProxyPhase.value = GlobalTakeoverPhase.restoreFailed;
      systemProxyError.value = _messageOf(restoreError);
      rethrow;
    }
    _systemProxyLease = null;
    chainedUpstream.value = null;
    systemProxyPhase.value = GlobalTakeoverPhase.off;
    systemProxyError.value = error == null ? null : _messageOf(error);
    if (!identical(next, config.value)) await _setConfigPreference(next);
    try {
      if (tunActive) {
        await _reconfigureTunLocked(configOverride: next, clearUpstream: true);
        tunError.value = null;
      }
    } on Object catch (tunFailure) {
      tunError.value = _messageOf(tunFailure);
      rethrow;
    } finally {
      // 即使系统例外被其他程序锁定，已撤销的上游也不能继续参与分流。
      await _syncRustRoutesLocked(configOverride: next, clearUpstream: true);
    }
  }

  /// 切换「串联已有系统代理」，若系统代理正在运行则无缝重应用。
  Future<void> setChainSystemProxy(bool chain) => _opQueue.run(() async {
    if (_daemon case final daemon?) {
      return _daemonCommand(
        daemon,
        'proxy.set_chain_system_proxy',
        params: {'enabled': chain},
        adoptConfig: true,
      );
    }
    final next = config.value.copyWith(chainSystemProxy: chain);
    await _setConfigPreference(next);
    if (!isRunning || !systemProxyActive || _systemProxyLease == null) return;
    final backend = _systemProxy;
    if (backend == null) return;
    systemProxyPhase.value = GlobalTakeoverPhase.disabling;
    try {
      await _systemProxyLease!.restore();
      _systemProxyLease = null;
      chainedUpstream.value = null;
    } on Object catch (err) {
      systemProxyPhase.value = GlobalTakeoverPhase.restoreFailed;
      systemProxyError.value = _messageOf(err);
      rethrow;
    }
    return _applySystemProxyLocked(backend, next, replaceChain: true);
  });

  Future<void> _applySystemProxyLocked(
    SystemProxy backend,
    GlobalDynamicProxyConfig current, {
    required bool replaceChain,
  }) async {
    // 切换串联时新配置已经保存，旧租约已恢复。首次接管要等启用成功后再保存。
    final next = replaceChain
        ? current
        : current.copyWith(autoSystemProxy: true);
    systemProxyPhase.value = GlobalTakeoverPhase.enabling;
    if (!replaceChain) systemProxyError.value = null;
    SystemProxyLease? lease;
    try {
      // 先退出网卡独立分流。macOS 还会撤回临时例外，避免写入上游快照。
      if (!replaceChain && tunActive && current.mode == ProxyMode.rule) {
        await _reconfigureTunLocked(
          configOverride: next,
          keepControlAddresses: true,
        );
        if (!isRunning) return;
      }
      final listenerConfig = next.toListenerProxyConfig();
      final preview = await backend.inspectUpstream(listenerConfig);
      if (!isRunning) return;
      if (replaceChain || preview != null) {
        await _syncRustRoutesLocked(
          configOverride: next,
          upstreamOverride: preview,
          clearUpstream: preview == null,
        );
      }
      if (!isRunning) return;
      lease = backend.createLease(listenerConfig);
      await lease.enable();
      final applied = lease.chainedUpstream;
      _systemProxyLease = lease;
      chainedUpstream.value = applied;
      if (!replaceChain) await _setConfigPreference(next);
      final clear = replaceChain && applied == null;
      if (tunActive && _tunLease != null) {
        await _reconfigureTunLocked(
          configOverride: next,
          upstreamOverride: applied,
          clearUpstream: clear,
        );
      }
      await _syncRustRoutesLocked(
        configOverride: next,
        upstreamOverride: applied,
        clearUpstream: clear,
      );
      systemProxyPhase.value = GlobalTakeoverPhase.active;
      if (replaceChain) systemProxyError.value = null;
    } on Object catch (err) {
      final restored = replaceChain
          ? next.copyWith(autoSystemProxy: false)
          : current;
      await _resumeWithoutSystemProxy(lease, restored, error: err);
      rethrow;
    }
  }

  /// 运行中或停止时均可切换「虚拟网卡模式」。
  Future<void> setTunEnabled(bool enabled) => _opQueue.run(() async {
    final current = config.value;
    if (enabled && !current.httpEnabled) {
      const msg = '虚拟网卡模式需要启用 HTTP(S)';
      tunError.value = msg;
      throw const SystemProxyException(msg);
    }
    if (_daemon case final daemon?) {
      return _daemonCommand(
        daemon,
        'proxy.set_tun_enabled',
        params: {'enabled': enabled},
        adoptConfig: true,
      );
    }
    if (!isRunning || _proxySession == null) {
      await _setConfigPreference(current.copyWith(tunEnabled: enabled));
      tunError.value = null;
      return;
    }
    if (enabled) {
      if (tunActive) return;
      final backend = _proxyTun;
      if (backend == null) {
        const msg = '当前平台暂不支持虚拟网卡模式';
        tunError.value = msg;
        throw const SystemProxyException(msg);
      }
      if (tunInstallationAction.value != null) {
        const msg = '正在变更虚拟网卡组件，请稍后再试';
        tunError.value = msg;
        throw const SystemProxyException(msg);
      }
      final next = current.copyWith(tunEnabled: true);
      tunPhase.value = GlobalTakeoverPhase.enabling;
      tunError.value = null;
      ProxyTunLease? lease;
      final cancel = _startCancellation = Completer<void>();
      try {
        final targets = activeRuleGateways;
        final spec = _buildTunSpec(next, targets);
        lease = await backend.prepareGlobal(spec);
        final pinned = await lease.prepareControlHosts(
          _collectControlHosts(targets, chainedUpstream.value),
        );
        _tunControlAddresses = pinned;
        await _syncRustRoutesLocked(
          configOverride: next,
          tunActiveOverride: true,
        );
        _checkCancelled(cancel);
        await lease.enable(cancelled: cancel.future);
        _checkCancelled(cancel);
        _tunLease = lease;
        tunPhase.value = GlobalTakeoverPhase.active;
        await _setConfigPreference(next);
        _watchTunLease(lease);
      } on Object catch (err) {
        if (cancel.isCompleted && phase.value == GlobalProxyPhase.stopping) {
          // 由已经排队的停止操作统一恢复，避免重复停止或提前释放系统代理。
          _tunLease = lease;
          if (lease == null) tunPhase.value = GlobalTakeoverPhase.off;
          return;
        }
        if (lease != null) {
          try {
            await lease.restore();
          } on Object {
            _tunLease = lease;
            tunPhase.value = GlobalTakeoverPhase.restoreFailed;
            tunError.value = _messageOf(err);
            rethrow;
          }
        }
        _tunControlAddresses = const {};
        tunPhase.value = GlobalTakeoverPhase.off;
        tunError.value = _messageOf(err);
        await _syncRustRoutesLocked(tunActiveOverride: false);
        rethrow;
      } finally {
        _startCancellation = null;
      }
    } else {
      final next = current.copyWith(tunEnabled: false);
      if (_tunLease == null) {
        await _setConfigPreference(next);
        tunPhase.value = GlobalTakeoverPhase.off;
        tunError.value = null;
        _tunControlAddresses = const {};
        return;
      }
      tunPhase.value = GlobalTakeoverPhase.disabling;
      tunError.value = null;
      try {
        await _tunLease!.restore();
        _tunLease = null;
        _tunControlAddresses = const {};
        tunPhase.value = GlobalTakeoverPhase.off;
        await _setConfigPreference(next);
        await _syncRustRoutesLocked(
          configOverride: next,
          tunActiveOverride: false,
        );
      } on Object catch (err) {
        tunPhase.value = GlobalTakeoverPhase.restoreFailed;
        tunError.value = _messageOf(err);
        rethrow;
      }
    }
  });

  /// 勾选或取消勾选单个已加入网关参与全局动态代理；运行中即时建立/断开隧道并热更新路由与 TUN。
  Future<void> setGatewayEnabled(
    String gatewayId,
    bool enabled, {
    GatewayCredentialResolver? resolveCredentials,
    GatewayHostKeyReviewer? reviewHostKey,
  }) => _opQueue.run(() async {
    final current = config.value;
    final index = current.gateways.indexWhere(
      (entry) => entry.gatewayId == gatewayId,
    );
    if (index < 0) return;
    if (current.gateways[index].enabled == enabled) return;
    final updatedEntries = current.gateways.toList();
    updatedEntries[index] = updatedEntries[index].copyWith(enabled: enabled);
    final next = current.copyWith(gateways: updatedEntries);
    await _setConfigPreference(next);

    if (_daemon case final daemon?) {
      final host = _gateways.byId(gatewayId);
      Map<String, Object?>? overrideChain;
      final needsConnect =
          enabled &&
          isRunning &&
          !(next.mode == ProxyMode.global &&
              next.globalGatewayId != gatewayId) &&
          host != null;
      if (needsConnect) {
        overrideChain = await _prepareSingleDaemonOverride(
          host,
          resolveCredentials: resolveCredentials,
        );
      }
      return _daemonCommand(
        daemon,
        'proxy.set_gateway_enabled',
        previous: current,
        reviewer: reviewHostKey ?? onReviewHostKey,
        params: {
          'gatewayId': gatewayId,
          'enabled': enabled,
          'allowHostKeyPrompt': true,
          'overrideChain': ?overrideChain,
        },
      );
    }

    if (!isRunning || _proxySession == null) return;
    if (next.mode == ProxyMode.global && next.globalGatewayId != gatewayId) {
      return;
    }

    if (enabled) {
      final host = _gateways.byId(gatewayId);
      if (host == null) return;
      await _activateGatewayLocked(
        host,
        previous: current,
        resolveCredentials: resolveCredentials ?? onResolveGatewayCredentials,
        reviewHostKey: reviewHostKey ?? onReviewHostKey,
      );
    } else {
      await _disconnectGatewayLocked(gatewayId);
      _setGatewayRuntime(gatewayId, null);
      try {
        if (tunActive && _tunLease != null) {
          // DNS 撤销前保留规则但移除绑定，避免虚拟地址被当成直连目标再次解析。
          await _syncRustRoutesLocked(configOverride: current);
          await _reconfigureTunLocked(configOverride: next);
        }
        await _syncRustRoutesLocked(configOverride: next);
      } on Object catch (err) {
        await _rollbackGatewayChangeLocked([gatewayId], current, err);
        rethrow;
      }
    }
  });

  /// 重连已断线/失败的网关（运行中不断开其他网关、系统代理或虚拟网卡）。
  Future<void> reconnectGateway(
    String gatewayId, {
    GatewayCredentialResolver? resolveCredentials,
    GatewayHostKeyReviewer? reviewHostKey,
  }) => _opQueue.run(() async {
    if (!isRunning || (_daemon == null && _proxySession == null)) return;
    final host = _gateways.byId(gatewayId);
    if (host == null) return;
    if (!_targetsForConfig(config.value).any((h) => h.id == gatewayId)) return;
    if (_daemon case final daemon?) {
      final overrideChain = await _prepareSingleDaemonOverride(
        host,
        resolveCredentials: resolveCredentials,
      );
      return _daemonCommand(
        daemon,
        'proxy.reconnect_gateway',
        reviewer: reviewHostKey ?? onReviewHostKey,
        params: {
          'gatewayId': gatewayId,
          'allowHostKeyPrompt': true,
          'overrideChain': ?overrideChain,
        },
      );
    }
    await _activateGatewayLocked(
      host,
      previous: config.value,
      resolveCredentials: resolveCredentials ?? onResolveGatewayCredentials,
      reviewHostKey: reviewHostKey ?? onReviewHostKey,
    );
  });

  Future<void> _activateGatewayLocked(
    Host host, {
    required GlobalDynamicProxyConfig previous,
    GatewayCredentialResolver? resolveCredentials,
    GatewayHostKeyReviewer? reviewHostKey,
  }) async {
    final next = config.value;
    try {
      final ready = await _connectGatewayLocked(
        host,
        resolveCredentials: resolveCredentials,
        reviewHostKey: reviewHostKey,
        beforeActivation: previous,
      );
      if (!isRunning) return;
      // 认证失败也要先安装无绑定的规则，保证命中目标不会回落到直连。
      await _syncRustRoutesLocked(configOverride: next);
      if (tunActive && _tunLease != null && !identical(next, previous)) {
        await _reconfigureTunLocked(
          configOverride: next,
          keepControlAddresses: true,
        );
      }
      if (ready && isRunning) {
        _setGatewayRuntime(
          host.id,
          runtimeOf(host.id).copyWith(phase: ProxyGatewayPhase.connected),
        );
      }
    } on Object catch (err) {
      await _rollbackGatewayChangeLocked([host.id], previous, err);
      rethrow;
    }
  }

  Future<void> _rollbackGatewayChangeLocked(
    Iterable<String> attempted,
    GlobalDynamicProxyConfig previous,
    Object cause, {
    bool publishedTun = false,
  }) async {
    if (!isRunning) return;
    final priorIds = _targetsForConfig(previous).map((h) => h.id).toSet();
    for (final id in attempted) {
      await _disconnectGatewayLocked(id);
      _setGatewayRuntime(
        id,
        priorIds.contains(id)
            ? ProxyGatewayRuntime(
                gatewayId: id,
                phase: ProxyGatewayPhase.failed,
                error: _messageOf(cause),
              )
            : null,
      );
    }
    await _restoreConfigPreference(previous);
    await _restoreTunRoutesLocked(previous, published: publishedTun);
    await _restoreProxyRoutesLocked(previous);
  }

  Future<void> _restoreTunRoutesLocked(
    GlobalDynamicProxyConfig previous, {
    required bool published,
  }) async {
    try {
      await _reconfigureTunLocked(
        configOverride: previous,
        keepControlAddresses: _controlsArePinned(previous),
      );
    } on Object catch (err) {
      tunError.value = _messageOf(err);
      final lease = _tunLease;
      if (published && lease != null) {
        // 监听器拒绝新模式且网卡回滚失败，撤销本次接管，避免遗留全局路由。
        tunPhase.value = GlobalTakeoverPhase.disabling;
        try {
          await lease.restore();
          _tunLease = null;
          _tunControlAddresses = const {};
          tunPhase.value = GlobalTakeoverPhase.off;
          await _restoreConfigPreference(previous.copyWith(tunEnabled: false));
        } on Object catch (restoreError) {
          tunPhase.value = GlobalTakeoverPhase.restoreFailed;
          tunError.value = _messageOf(restoreError);
        }
      }
    }
  }

  Future<void> _restoreProxyRoutesLocked(
    GlobalDynamicProxyConfig previous,
  ) async {
    try {
      await _syncRustRoutesLocked(configOverride: previous);
    } on Object catch (err) {
      error.value = _messageOf(err);
    }
  }

  /// 侧栏删除同样不能绕过运行中的网关保护。
  Future<void> handleGatewayRemoving(String gatewayId) =>
      removeGateway(gatewayId);

  Future<void> _removeGatewayLocked(String gatewayId) async {
    checkGatewayRemoval(gatewayId);
    final current = config.value;
    final remainingEntries = [
      for (final entry in current.gateways)
        if (entry.gatewayId != gatewayId) entry,
    ];
    final nextGlobal = current.globalGatewayId == gatewayId
        ? (remainingEntries.isEmpty ? null : remainingEntries.first.gatewayId)
        : current.globalGatewayId;
    final next = current.copyWith(
      gateways: remainingEntries,
      globalGatewayId: nextGlobal,
      clearGlobalGatewayId: nextGlobal == null,
    );
    if (focusedGatewayId.value == gatewayId) {
      focusedGatewayId.value = null;
    }

    // 切换全局出口后可能仍缓存旧网关的连接。仅在释放此类连接时更新防回环地址。
    final hadConnection =
        _sshConnections.containsKey(gatewayId) ||
        _pageGateways.containsKey(gatewayId);
    if (_daemon case final daemon?) {
      await _setConfigPreference(next);
      return _daemonCommand(
        daemon,
        'proxy.remove_gateway',
        previous: current,
        params: {'gatewayId': gatewayId},
      );
    }
    if (isRunning && current.hasGateway(gatewayId)) {
      await _disconnectGatewayLocked(gatewayId);
      _setGatewayRuntime(gatewayId, null);
    }
    if (remainingEntries.length != current.gateways.length ||
        nextGlobal != current.globalGatewayId) {
      await _setConfigPreference(next);
      if (isRunning && hadConnection && tunActive) {
        await _reconfigureTunLocked(configOverride: next);
        await _syncRustRoutesLocked(configOverride: next);
      }
    }
  }

  Future<bool> _connectGatewayLocked(
    Host host, {
    GatewayCredentialResolver? resolveCredentials,
    GatewayHostKeyReviewer? reviewHostKey,
    Future<void>? cancelled,
    GlobalDynamicProxyConfig? beforeActivation,
  }) async {
    await _disconnectGatewayLocked(host.id);
    if (phase.value == GlobalProxyPhase.stopping) return false;
    _setGatewayRuntime(
      host.id,
      ProxyGatewayRuntime(
        gatewayId: host.id,
        phase: ProxyGatewayPhase.connecting,
      ),
    );
    if (beforeActivation != null && tunActive) {
      // 只放行新首跳。此时网卡仍按旧规则处理 DNS 和 IP，不能提前引入新流量。
      await _reconfigureTunLocked(
        configOverride: beforeActivation,
        extraControlHosts: [_controlHostnameFor(host)],
      );
      if (!isRunning) return false;
    }
    final gwCancel = _gatewayCancel = Completer<void>();
    final effectiveCancel = cancelled == null
        ? gwCancel.future
        : Future.any([cancelled, gwCancel.future]);
    try {
      final resolved =
          await (resolveCredentials ?? _resolveSavedCredentialsSilently)(host);
      if (gwCancel.isCompleted) return false;
      if (resolved == null) {
        _setGatewayRuntime(
          host.id,
          ProxyGatewayRuntime(
            gatewayId: host.id,
            phase: .failed,
            error: '未完成网关认证或凭据缺失',
          ),
        );
        return false;
      }
      if (resolved.host.gatewayType == GatewayType.page) {
        _pageGateways[host.id] = resolved;
        if (beforeActivation == null) {
          _setGatewayRuntime(
            host.id,
            ProxyGatewayRuntime(
              gatewayId: host.id,
              phase: ProxyGatewayPhase.connected,
            ),
          );
        }
        return true;
      }

      final controlHostname = tunControlHostnameForGateway(resolved);
      final normalizedHost = normalizeTunControlHostname(controlHostname);
      if (tunActive && !_tunControlAddresses.containsKey(normalizedHost)) {
        await _reconfigureTunLocked(
          configOverride: beforeActivation,
          extraControlHosts: [controlHostname],
        );
      }
      if (phase.value == GlobalProxyPhase.stopping) return false;
      final directAddresses =
          _tunControlAddresses[normalizedHost] ?? const <String>[];
      HostKeyReview? lastMismatch;
      final sshSession = await _engine.connectSshGateway(
        resolved,
        directAddresses: directAddresses,
        cancelled: effectiveCancel,
        verifyHostKey: (offered) async {
          final displayGateway =
              resolved.chain
                  .where(
                    (hop) =>
                        hop.host.hostname == offered.hostname &&
                        hop.host.port == offered.port,
                  )
                  .firstOrNull
                  ?.host ??
              resolved.host;
          final result = await _verifyGatewayHostKey(
            host.id,
            displayGateway,
            offered,
            reviewHostKey: reviewHostKey,
            onMismatch: (review) => lastMismatch = review,
          );
          if (result) {
            _setGatewayRuntime(
              host.id,
              runtimeOf(host.id).copyWith(
                phase: ProxyGatewayPhase.authenticating,
                clearHostKeyReview: true,
              ),
            );
          }
          return result;
        },
      );
      if (gwCancel.isCompleted) {
        await sshSession.close();
        return false;
      }
      _sshConnections[host.id] = (
        session: sshSession,
        controlHostname: controlHostname,
      );
      _setGatewayRuntime(
        host.id,
        ProxyGatewayRuntime(
          gatewayId: host.id,
          phase: beforeActivation == null
              ? ProxyGatewayPhase.connected
              : ProxyGatewayPhase.connecting,
          hostKeyFailure: lastMismatch,
        ),
      );
      _watchSshGateway(host.id, sshSession);
      return true;
    } on Object catch (err) {
      _setGatewayRuntime(
        host.id,
        ProxyGatewayRuntime(
          gatewayId: host.id,
          phase: ProxyGatewayPhase.failed,
          error: _messageOf(err),
        ),
      );
      return false;
    } finally {
      _gatewayCancel = null;
    }
  }

  Future<SshGateway?> _resolveSavedCredentialsSilently(Host endpoint) async {
    final cached = _gateways.entriesById;
    final nodes = cached.containsKey(endpoint.id)
        ? cached
        : await _gateways.loadChainNodes(endpoint.id);
    final chain = resolveGatewayChainById(endpoint.id, nodes);
    SshGateway? current;
    for (final hop in chain) {
      if (hop.gatewayType == GatewayType.page) {
        final token = await _gateways.passwordOf(hop.id);
        if (token == null || token.isEmpty) return null;
        current = SshGateway.page(host: hop, token: token);
      } else {
        final SshCredentials login;
        if (hop.identityId != null && hop.identityId!.isNotEmpty) {
          final identity = await _identities?.findSaved(hop.identityId);
          // Agent identities need no vault access or credential prompt here.
          if (identity == null ||
              identity.authType != AuthType.agent ||
              !identity.supports(ServiceType.ssh)) {
            return null;
          }
          login = SshCredentials.agent(
            username: identity.username,
            agentFingerprint: identity.agentFingerprint,
          );
        } else {
          final password = await _gateways.passwordOf(hop.id);
          if (password == null) return null;
          login = SshCredentials.password(password);
        }
        current = SshGateway(host: hop, credentials: login, gateway: current);
      }
    }
    return current;
  }

  Future<bool> _verifyGatewayHostKey(
    String runtimeGatewayId,
    Host gateway,
    SshHostKey offered, {
    GatewayHostKeyReviewer? reviewHostKey,
    void Function(HostKeyReview review)? onMismatch,
  }) async {
    final repo = _knownHosts;
    final existing = repo == null
        ? null
        : await repo.find(offered.hostname, offered.port);
    if (existing != null && existing.matches(offered)) {
      return true;
    }
    final review = HostKeyReview(presented: offered, trusted: existing);
    if (review.hasChanged) onMismatch?.call(review);
    if (reviewHostKey == null) return false;
    _setGatewayRuntime(
      runtimeGatewayId,
      runtimeOf(runtimeGatewayId).copyWith(
        phase: ProxyGatewayPhase.hostKeyPending,
        hostKeyReview: review,
      ),
    );
    final accepted = await reviewHostKey(gateway, review);
    if (accepted && repo != null && !review.hasChanged) {
      await repo.trustIfAbsent(offered);
    }
    return accepted;
  }

  // 入队前过滤已结束的旧连接。排队期间会话仍可能被替换，执行前再次核对。
  void _watchConnection(
    Future<void> done,
    bool Function() current,
    Future<void> Function(Object? error) ended,
  ) {
    void enqueue(Object? error) {
      if (_disposed || !current()) return;
      unawaited(
        _opQueue.run(() async {
          if (current()) await ended(error);
        }),
      );
    }

    unawaited(
      done.then((_) => enqueue(null), onError: (Object err) => enqueue(err)),
    );
  }

  void _watchSshGateway(String gatewayId, ProxyGatewaySession session) {
    _watchConnection(
      session.done,
      () => identical(_sshConnections[gatewayId]?.session, session),
      (err) async {
        _sshConnections.remove(gatewayId);
        if (!isRunning || _proxySession == null) return;
        _setGatewayRuntime(
          gatewayId,
          runtimeOf(gatewayId).copyWith(
            phase: ProxyGatewayPhase.failed,
            error: err == null ? 'SSH 网关连接已断开' : _messageOf(err),
          ),
        );
        // Fail-closed: keep gateway rules in Rust without a live binding so
        // matching traffic returns 502 instead of leaking directly.
        try {
          await _syncRustRoutesLocked();
          if (tunActive && _tunLease != null) {
            await _reconfigureTunLocked();
            await _syncRustRoutesLocked();
          }
        } on Object catch (err) {
          error.value = _messageOf(err);
        }
      },
    );
  }

  void _watchProxySession(GlobalDynamicProxySession session) {
    _watchConnection(session.done, () => identical(_proxySession, session), (
      err,
    ) async {
      _proxySession = null;
      final reason = err == null ? '动态代理监听已断开' : _messageOf(err);
      try {
        await _stopLocked();
      } on Object {
        // Restore errors are already recorded on tunError / systemProxyError.
      }
      error.value = reason;
    });
  }

  void _watchTunLease(ProxyTunLease lease) {
    unawaited(
      lease.done.then((_) {
        if (_disposed || !identical(_tunLease, lease)) return;
        unawaited(
          _opQueue.run(() async {
            if (!identical(_tunLease, lease)) return;
            try {
              await lease.restore();
              _tunLease = null;
              _tunControlAddresses = const {};
              tunPhase.value = GlobalTakeoverPhase.off;
              tunError.value = '虚拟网卡已意外断开，已恢复网络设置';
              await _setConfigPreference(
                config.value.copyWith(tunEnabled: false),
              );
              if (isRunning && _proxySession != null) {
                await _syncRustRoutesLocked(tunActiveOverride: false);
              }
            } on Object catch (err) {
              tunPhase.value = GlobalTakeoverPhase.restoreFailed;
              tunError.value = _messageOf(err);
            }
          }),
        );
      }),
    );
  }

  Future<void> _disconnectGatewayLocked(String gatewayId) async {
    _pageGateways.remove(gatewayId);
    final ssh = _sshConnections.remove(gatewayId)?.session;
    if (ssh != null) await _closeSshGateway(ssh);
  }

  Future<void> _closeSshGateway(ProxyGatewaySession session) async {
    try {
      await session.close();
    } on Object {
      // 远端可能已断开。
    }
  }

  Future<void> _closeAllGatewaysLocked() async {
    _pageGateways.clear();
    final connections = _sshConnections.values.toList();
    _sshConnections.clear();
    for (final connection in connections) {
      await _closeSshGateway(connection.session);
    }
  }

  TunRoutingSpec _buildTunSpec(
    GlobalDynamicProxyConfig cfg,
    List<Host> targets, {
    bool keepControlAddresses = false,
  }) => TunRoutingSpec(
    port: cfg.httpPort,
    global: cfg.mode == ProxyMode.global,
    systemProxyEnabled: cfg.autoSystemProxy,
    keepControlAddresses: keepControlAddresses,
    gateways: [
      for (final host in targets)
        TunGatewayRules(
          gatewayId: host.id,
          gatewayName: host.name,
          rules: cfg.rulesFor(host.id),
        ),
    ],
  );

  String _controlHostnameFor(Host host) =>
      resolveTunControlHostname(host, _gateways.hosts);

  bool _controlsArePinned(GlobalDynamicProxyConfig cfg) {
    final hosts = _collectControlHosts(
      _targetsForConfig(cfg),
      chainedUpstream.value,
    ).map(normalizeTunControlHostname).where((host) => host.isNotEmpty).toSet();
    return hosts.length == _tunControlAddresses.length &&
        hosts.every(_tunControlAddresses.containsKey);
  }

  List<String> _collectControlHosts(
    List<Host> targets,
    UpstreamProxyConfig? upstream, {
    Iterable<String> extra = const [],
  }) => <String>{
    for (final host in targets) _controlHostnameFor(host),
    // Editing the parent chain doesn't move an already authenticated socket.
    // Keep its real first hop out of the TUN until that connection closes.
    for (final connection in _sshConnections.values) connection.controlHostname,
    if (upstream != null) ...upstream.hostnames,
    ...extra,
  }.toList(growable: false);

  List<ProxyGatewayRoute> _buildRustGatewayRoutes(
    GlobalDynamicProxyConfig cfg,
    List<Host> targets,
  ) => [
    for (final host in targets)
      ProxyGatewayRoute(
        gatewayId: host.id,
        rules: cfg.rulesFor(host.id),
        sshSession: _sshConnections[host.id]?.session,
        pageGateway: _pageGateways[host.id],
      ),
  ];

  // 热更新与停止共用操作队列。停止时让出队列，由 _stopLocked 顺序恢复
  // 网卡和系统代理。迟到的更新结果不能写回已结束或重新启动的会话。
  Future<T?> _waitForRouteUpdate<T>(Future<T> update) async {
    final cancel = _cancelRouteUpdate = Completer<void>();
    try {
      return await Future.any<T?>([
        update,
        cancel.future.then<T?>((_) => null),
      ]);
    } finally {
      _cancelRouteUpdate = null;
    }
  }

  Future<void> _reconfigureTunLocked({
    GlobalDynamicProxyConfig? configOverride,
    UpstreamProxyConfig? upstreamOverride,
    bool clearUpstream = false,
    Iterable<String> extraControlHosts = const [],
    bool keepControlAddresses = false,
  }) async {
    final lease = _tunLease;
    if (lease == null ||
        !tunActive ||
        phase.value == GlobalProxyPhase.stopping) {
      return;
    }
    final cfg = configOverride ?? config.value;
    final targets = _targetsForConfig(cfg);
    final upstream = clearUpstream
        ? null
        : (upstreamOverride ?? chainedUpstream.value);
    final spec = _buildTunSpec(
      cfg,
      targets,
      keepControlAddresses: keepControlAddresses,
    );
    final hosts = _collectControlHosts(
      targets,
      upstream,
      extra: extraControlHosts,
    );
    final addresses = await _waitForRouteUpdate(
      lease.reconfigure(spec, controlHosts: hosts),
    );
    if (addresses != null) _tunControlAddresses = addresses;
  }

  Future<void> _syncRustRoutesLocked({
    GlobalDynamicProxyConfig? configOverride,
    UpstreamProxyConfig? upstreamOverride,
    bool clearUpstream = false,
    bool? tunActiveOverride,
  }) async {
    final session = _proxySession;
    if (session == null || phase.value == GlobalProxyPhase.stopping) return;
    final cfg = configOverride ?? config.value;
    final targets = _targetsForConfig(cfg);
    final upstream = clearUpstream
        ? null
        : (upstreamOverride ?? chainedUpstream.value);
    final isTunOn = tunActiveOverride ?? (tunActive || _tunLease != null);
    await _waitForRouteUpdate(
      session.updateRoutes(
        cfg,
        gateways: _buildRustGatewayRoutes(cfg, targets),
        upstream: upstream,
        tunActive: isTunOn,
        tunControlAddresses: isTunOn ? _tunControlAddresses : const {},
      ),
    );
  }

  List<Host> _targetsForConfig(GlobalDynamicProxyConfig cfg) {
    final hostsById = _gateways.entriesById;
    if (cfg.mode == ProxyMode.global) {
      final targetId = cfg.globalGatewayId;
      if (targetId == null || targetId.isEmpty) return const [];
      if (!cfg.hasGateway(targetId)) return const [];
      final host = hostsById[targetId];
      return host == null ? const [] : [host];
    }
    return [
      for (final entry in cfg.gateways)
        if (entry.enabled) ?hostsById[entry.gatewayId],
    ];
  }

  void _clearGatewayRuntimes() {
    if (_gatewayRuntimes.isEmpty) return;
    _gatewayRuntimes.clear();
    gatewaysVersion.value++;
  }

  void _setGatewayRuntime(String id, ProxyGatewayRuntime? runtime) {
    if (runtime == null) {
      _gatewayRuntimes.remove(id);
    } else {
      _gatewayRuntimes[id] = runtime;
    }
    gatewaysVersion.value++;
  }

  int _trafficObservers = 0;

  void attachTrafficObserver() {
    _trafficObservers++;
    if (_trafficObservers == 1 && isRunning && _proxySession != null) {
      unawaited(_pollTraffic());
      _startTrafficTimer();
    }
  }

  void detachTrafficObserver() {
    if (_trafficObservers > 0) _trafficObservers--;
    if (_trafficObservers == 0) _stopTrafficTimer();
  }

  void _startTrafficTimer() {
    _stopTrafficTimer();
    if (_trafficObservers <= 0 || _proxySession == null || !isRunning) return;
    _trafficTimer = Timer.periodic(
      const Duration(seconds: 1),
      (_) => unawaited(_pollTraffic()),
    );
  }

  void _stopTrafficTimer() {
    _trafficTimer?.cancel();
    _trafficTimer = null;
  }

  bool _updateGatewayTraffic(String id, int sent, int received) {
    final runtime = _gatewayRuntimes[id];
    if (runtime == null ||
        (runtime.sentBytes == sent && runtime.receivedBytes == received)) {
      return false;
    }
    _gatewayRuntimes[id] = runtime.copyWith(
      sentBytes: sent,
      receivedBytes: received,
    );
    return true;
  }

  Future<void> _pollTraffic() async {
    final session = _proxySession;
    if (_disposed || session == null || !isRunning) return;
    try {
      final snapshot = await session.readTraffic();
      if (_disposed || snapshot == null || !identical(_proxySession, session)) {
        return;
      }
      final now = DateTime.now();
      if (_lastSample case final last?) {
        final ms = now.difference(last.at).inMilliseconds;
        if (ms > 0) {
          int rate(int delta) => delta.clamp(0, 1 << 60) * 1000 ~/ ms;
          sendBytesPerSecond.value = rate(snapshot.sent - last.sent);
          receiveBytesPerSecond.value = rate(snapshot.received - last.received);
        }
      }
      _lastSample = (sent: snapshot.sent, received: snapshot.received, at: now);
      totalSentBytes.value = snapshot.sent;
      totalReceivedBytes.value = snapshot.received;

      var updated = false;
      for (final gw in snapshot.gateways) {
        if (_updateGatewayTraffic(gw.gatewayId, gw.sent, gw.received)) {
          updated = true;
        }
      }
      if (updated) _gatewayTrafficVersion.value++;
    } on Object {
      // Traffic polling is best-effort and must never disturb proxy operation.
    }
  }

  void _checkCancelled(Completer<void> cancel) {
    if (cancel.isCompleted) {
      throw const SshEngineException('连接已取消');
    }
  }

  String _messageOf(Object err) => switch (err) {
    SystemProxyException e => e.message,
    SshEngineException e => e.message,
    DaemonException e => e.message,
    StateError e => e.message,
    _ => err.toString(),
  };

  Object _mapDaemonException(DaemonException err) {
    if (err.code.startsWith('proxy_') || err.code.startsWith('tun_')) {
      return SystemProxyException(err.message);
    }
    return SshEngineException(err.message);
  }

  Future<Map<String, Object?>?> _prepareSingleDaemonOverride(
    Host host, {
    GatewayCredentialResolver? resolveCredentials,
  }) async {
    final resolver = resolveCredentials ?? onResolveGatewayCredentials;
    if (resolver != null) {
      final resolved = await resolver(host);
      if (resolved == null) return null;
      return encodeDaemonGatewayOverride(resolved);
    }
    await _syncGatewaySecrets?.call(host.id);
    return null;
  }

  Future<void> _refreshDaemonStatusSafely(
    DaemonClient daemon, {
    bool applyDaemonConfig = false,
  }) async {
    if (_disposed) return;
    try {
      _applyDaemonState(
        await daemon.request('proxy.status'),
        applyDaemonConfig: applyDaemonConfig,
      );
    } on Object {
      // Ignore secondary refresh errors.
    }
  }

  void _handleDaemonEvent(DaemonEvent event) {
    switch (event.event) {
      case 'proxy.state':
        _applyDaemonState(event.data, persistConfigChanges: true);
      case 'proxy.traffic':
        _applyDaemonTraffic(event.data);
    }
  }

  static T? _named<T extends Enum>(List<T> values, String? name) =>
      values.firstWhereOrNull((value) => value.name == name);

  void _applyDaemonState(
    Map<String, dynamic> data, {
    bool applyDaemonConfig = false,
    bool persistConfigChanges = false,
  }) {
    if (_disposed) return;
    if (data['systemProxySupported'] case final bool spSupported) {
      _daemonSystemProxySupported.value = spSupported;
    }
    if (data['tunSupported'] case final bool tunSupported) {
      _daemonTunSupported.value = tunSupported;
    }
    if (data['sharedNetworkHelper'] case final bool sharedHelper) {
      _daemonSharedNetworkHelper.value = sharedHelper;
    }

    phase.value =
        _named(GlobalProxyPhase.values, data['phase'] as String?) ??
        GlobalProxyPhase.stopped;
    error.value = data['error'] as String?;

    systemProxyPhase.value =
        _named(
          GlobalTakeoverPhase.values,
          data['systemProxyPhase'] as String?,
        ) ??
        GlobalTakeoverPhase.off;
    systemProxyError.value = data['systemProxyError'] as String?;
    chainedUpstream.value = decodeUpstreamProxy(
      data['chainedUpstream'],
      fromDaemon: true,
    );

    tunPhase.value =
        _named(GlobalTakeoverPhase.values, data['tunPhase'] as String?) ??
        GlobalTakeoverPhase.off;
    tunError.value = data['tunError'] as String?;

    if (data['tunInstallation'] case final String instName) {
      final parsedInst = _named(ProxyTunInstallation.values, instName);
      if (parsedInst != null) tunInstallation.value = parsedInst;
    }
    if (data.containsKey('tunInstallationAction')) {
      tunInstallationAction.value = _named(
        TunInstallationAction.values,
        data['tunInstallationAction'] as String?,
      );
    }

    _applyTrafficTotals(data);

    if (data['runtimes'] case final Map<String, dynamic> rawRuntimes) {
      final next = <String, ProxyGatewayRuntime>{};
      for (final entry in rawRuntimes.entries) {
        final val = entry.value;
        if (val is! Map<String, dynamic>) continue;
        final gwPhase =
            _named(ProxyGatewayPhase.values, val['phase'] as String?) ??
            ProxyGatewayPhase.idle;
        next[entry.key] = ProxyGatewayRuntime(
          gatewayId: entry.key,
          phase: gwPhase,
          error: val['error'] as String?,
          hostKeyReview: decodeDaemonHostKeyReview(val['hostKeyReview']),
          hostKeyFailure: decodeDaemonHostKeyReview(val['hostKeyFailure']),
          sentBytes: (val['sentBytes'] as num?)?.toInt() ?? 0,
          receivedBytes: (val['receivedBytes'] as num?)?.toInt() ?? 0,
        );
      }
      final structuralChanged = _runtimesStructurallyChanged(
        _gatewayRuntimes,
        next,
      );
      _gatewayRuntimes
        ..clear()
        ..addAll(next);
      if (structuralChanged) {
        gatewaysVersion.value++;
      } else {
        _gatewayTrafficVersion.value++;
      }
    }

    final shouldAdoptConfig =
        applyDaemonConfig ||
        (persistConfigChanges && data['configChanged'] == true);
    if (data['config'] case final Map<String, dynamic> raw
        when shouldAdoptConfig) {
      final parsed = GlobalDynamicProxyConfig.fromJson(raw);
      if (parsed != config.value) {
        _hasPersistedConfig = true;
        config.value = parsed;
        unawaited(_persistConfig(parsed));
      }
    }
  }

  void _applyTrafficTotals(Map<String, dynamic> data) {
    if (data['totalSentBytes'] case final num sent) {
      totalSentBytes.value = sent.toInt();
    }
    if (data['totalReceivedBytes'] case final num recv) {
      totalReceivedBytes.value = recv.toInt();
    }
    if (data['sendBytesPerSecond'] case final num sBps) {
      sendBytesPerSecond.value = sBps.toInt();
    }
    if (data['receiveBytesPerSecond'] case final num rBps) {
      receiveBytesPerSecond.value = rBps.toInt();
    }
  }

  void _applyDaemonTraffic(Map<String, dynamic> data) {
    if (_disposed) return;
    _applyTrafficTotals(data);
    if (data['gateways'] case final List<dynamic> list) {
      var updated = false;
      for (final item in list) {
        if (item is! Map<String, dynamic>) continue;
        final id = item['gatewayId'] as String?;
        final sent = (item['sentBytes'] as num?)?.toInt();
        final recv = (item['receivedBytes'] as num?)?.toInt();
        if (id == null || sent == null || recv == null) continue;
        if (_updateGatewayTraffic(id, sent, recv)) updated = true;
      }
      if (updated) _gatewayTrafficVersion.value++;
    }
  }

  static bool _runtimesStructurallyChanged(
    Map<String, ProxyGatewayRuntime> before,
    Map<String, ProxyGatewayRuntime> after,
  ) {
    if (before.length != after.length) return true;
    for (final entry in after.entries) {
      final prev = before[entry.key];
      if (prev == null) return true;
      final cur = entry.value;
      if (prev.phase != cur.phase ||
          prev.error != cur.error ||
          prev.hostKeyReview?.presented != cur.hostKeyReview?.presented ||
          prev.hostKeyReview?.trusted != cur.hostKeyReview?.trusted ||
          prev.hostKeyFailure?.presented != cur.hostKeyFailure?.presented ||
          prev.hostKeyFailure?.trusted != cur.hostKeyFailure?.trusted) {
        return true;
      }
    }
    return false;
  }

  Future<void> _handleDaemonCallback(
    DaemonClient daemon,
    DaemonCallback callback,
  ) async {
    switch (callback.method) {
      case 'ui.proxy_host_key_review':
        final gatewayId = callback.params['gatewayId'];
        final hopHostId = callback.params['hopHostId'] as String?;
        if (gatewayId is! String) return callback.replyApproval(daemon, false);
        final presented = decodeDaemonHostKey(callback.params);
        if (presented == null) return callback.replyApproval(daemon, false);
        final stored = await _knownHosts?.find(
          presented.hostname,
          presented.port,
          protocol: presented.protocol,
        );
        if (_disposed) return callback.replyApproval(daemon, false);
        if (stored != null) {
          return callback.replyApproval(daemon, stored.matches(presented));
        }
        final reviewer = _activeHostKeyReviewer ?? onReviewHostKey;
        if (reviewer == null) return callback.replyApproval(daemon, false);
        final displayHost =
            (hopHostId != null ? _gateways.byId(hopHostId) : null) ??
            _gateways.byId(gatewayId) ??
            Host(
              id: hopHostId ?? gatewayId,
              name: presented.hostname,
              hostname: presented.hostname,
              port: presented.port,
              username: '',
            );
        final accepted = await reviewer(
          displayHost,
          HostKeyReview(presented: presented),
        );
        if (accepted && !_disposed && _knownHosts != null) {
          await _knownHosts.trustIfAbsent(presented);
        }
        await callback.replyApproval(daemon, accepted && !_disposed);
      case 'ui.resolve_gateway_credentials':
        final gatewayId = callback.params['gatewayId'];
        Future<void> cancel() => daemon.replyCallback(
          callback.id,
          result: const {'cancelled': true},
        );
        if (gatewayId is! String || gatewayId.isEmpty) return cancel();
        final host = _gateways.byId(gatewayId);
        if (host == null) return cancel();
        try {
          await _syncGatewaySecrets?.call(gatewayId);
          final resolved = onResolveGatewayCredentials != null
              ? await onResolveGatewayCredentials!(host)
              : await _resolveSavedCredentialsSilently(host);
          if (_disposed || resolved == null) {
            await cancel();
            return;
          }
          await daemon.replyCallback(
            callback.id,
            result: {'overrideChain': encodeDaemonGatewayOverride(resolved)},
          );
        } on Object {
          await cancel();
        }
    }
  }
}
