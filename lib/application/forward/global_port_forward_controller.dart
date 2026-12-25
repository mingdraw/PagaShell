import 'dart:async';

import 'package:get/get.dart';

import '../../domain/daemon/daemon_client.dart';
import '../../domain/entities/forward_port.dart';
import '../../domain/entities/global_port_forward_config.dart';
import '../../domain/entities/host.dart';
import '../../domain/forward/port_forward_conflict.dart';
import '../../domain/repositories/known_host_repository.dart';
import '../../domain/repositories/settings_repository.dart';
import '../../domain/ssh/host_key.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../daemon/daemon_connect_override.dart';
import '../daemon/host_secret_callback.dart';
import '../hosts/host_controller.dart';

/// 单个 SSH 服务在全局端口转发中心中的实时运行状态。
enum PortForwardServicePhase {
  stopped,
  connecting,
  ready,
  stopping,
  failed;

  bool get isAlive => this == connecting || this == ready || this == stopping;
  bool get isBusy => this == connecting || this == stopping;
}

typedef PortForwardSummary = ({
  int running,
  int busy,
  int failed,
  int withErrors,
  int mappings,
});

/// 单个 SSH 服务在端口转发中心中的实时运行快照（不可变）。
class PortForwardServiceRuntime {
  const PortForwardServiceRuntime({
    required this.hostId,
    this.phase = PortForwardServicePhase.stopped,
    this.error,
    this.portErrors = const {},
    this.hostKeyReview,
    this.hostKeyFailure,
    this.activePorts = const [],
  });

  final String hostId;
  final PortForwardServicePhase phase;
  final String? error;
  final Map<(ForwardPortDirection, int), String> portErrors;
  final HostKeyReview? hostKeyReview;
  final HostKeyReview? hostKeyFailure;
  final List<ForwardPort> activePorts;

  bool get isAlive => phase.isAlive;
  bool get isBusy => phase.isBusy;
  bool get hasPortLevelError => portErrors.isNotEmpty;

  bool hasPortError(ForwardPortDirection direction, int listenPort) =>
      portErrors.containsKey((direction, listenPort));

  PortForwardServiceRuntime copyWith({
    PortForwardServicePhase? phase,
    String? error,
    bool clearError = false,
    Map<(ForwardPortDirection, int), String>? portErrors,
    HostKeyReview? hostKeyReview,
    bool clearHostKeyReview = false,
    HostKeyReview? hostKeyFailure,
    bool clearHostKeyFailure = false,
    List<ForwardPort>? activePorts,
  }) => PortForwardServiceRuntime(
    hostId: hostId,
    phase: phase ?? this.phase,
    error: clearError ? null : (error ?? this.error),
    portErrors: portErrors == null
        ? this.portErrors
        : Map.unmodifiable(portErrors),
    hostKeyReview: clearHostKeyReview
        ? null
        : (hostKeyReview ?? this.hostKeyReview),
    hostKeyFailure: clearHostKeyFailure
        ? null
        : (hostKeyFailure ?? this.hostKeyFailure),
    activePorts: activePorts == null
        ? this.activePorts
        : List.unmodifiable(activePorts),
  );
}

/// 已解析的 SSH 服务连接目标（包含服务最新配置、SSH 凭据以及可选跳板网关）。
typedef PortForwardTarget = ({
  Host host,
  SshCredentials credentials,
  SshGateway? gateway,
});

typedef PortForwardTargetResolver = Future<PortForwardTarget?> Function(
  Host host,
);
typedef PortForwardHostKeyReviewer = Future<bool> Function(
  Host host,
  HostKeyReview review,
);

/// 全应用统一的端口转发中心控制器（面向左侧「服务」中的 SSH 服务）。
///
/// 端口映射配置独立持久化在应用设置中，生命周期与「端口转发中心」页签解耦
/// （关闭页签保持后台运行），支持按 SSH 服务独立启停与跨服务本地端口冲突检测；
/// 若所选 SSH 服务配置了跳板网关，启动时自动经其跳板网关建立隧道。
class GlobalPortForwardController extends GetxController {
  GlobalPortForwardController({
    required this._engine,
    required this._settingsRepository,
    required this._hosts,
    this._knownHosts,
    this._daemon,
    this._syncHostSecrets,
    this.handleResolveHostSecrets = true,
  });

  final SshEngine _engine;
  final SettingsRepository _settingsRepository;
  final HostController _hosts;
  final KnownHostRepository? _knownHosts;
  final DaemonClient? _daemon;
  final Future<void> Function(String hostId)? _syncHostSecrets;
  final bool handleResolveHostSecrets;

  final config = const GlobalPortForwardConfig().obs;
  final isLoaded = false.obs;
  final serviceRuntimes = <String, PortForwardServiceRuntime>{}.obs;

  /// 供端口转发中心自动展开并定位到刚加入或从侧栏跳转的目标 SSH 服务。
  final focusedHostId = RxnString();

  /// 服务列表变更版本号，供托盘等外部监听者感知服务增删改。
  final servicesVersion = 0.obs;

  /// 由主窗口壳层注册的交互回调（凭据/跳板网关准备、主机指纹确认与打开端口转发中心页签）。
  PortForwardTargetResolver? onResolveTarget;
  PortForwardHostKeyReviewer? onReviewHostKey;
  Future<void> Function({String? hostId})? onOpenForwardCenter;

  final _sessions = <String, PortForwardSession>{};
  final _subscriptions = <String, StreamSubscription<PortForwardEvent>>{};
  final _cancels = <String, Completer<void>>{};
  // 启停请求在 Rust 中并行处理，序号用于拦截晚到的旧请求和指纹回调。
  static int _nextCommandId = 0;
  final _pendingCommands = <String, int>{};
  final _startings = <String, Completer<void>>{};
  final _cleanups = <String, Future<void>>{};
  final _hostKeyDecisions = <String, Completer<bool>>{};
  final _reviewHostKeyHandlers = <String, PortForwardHostKeyReviewer>{};
  final _portWrites = <String, Future<void>>{};
  final _configQueue = _SerialQueue();
  StreamSubscription<DaemonEvent>? _daemonEventsSub;
  StreamSubscription<DaemonCallback>? _daemonCallbacksSub;

  bool _disposed = false;
  Worker? _hostWorker;
  late final Future<void> ready = _initialize();

  /// 等待已排队的配置操作完成（供测试与关闭流程使用）。
  Future<void> get configSaved => _configQueue.done;

  /// 已加入端口转发中心且仍存在的 SSH 服务（按中心排序，含独立映射配置）。
  List<({GlobalPortForwardServiceEntry entry, Host host})>
  get configuredServices {
    final hostsById = _hosts.entriesById;
    return [
      for (final entry in config.value.services)
        // An imported configuration can change while a listener is running.
        // Keep its stop action visible until it is actually stopped.
        if (hostsById[entry.hostId] case final host?
            when host.supportsSshChannels || isServiceAlive(host.id))
          (entry: entry, host: host),
    ];
  }

  /// 按中心顺序排列的已加入 SSH 服务列表。
  List<Host> get orderedServices => [
    for (final item in configuredServices) item.host,
  ];

  /// 左侧「服务」栏中尚未加入端口转发中心的可添加 SSH 服务（自动排除 RDP/VNC 桌面服务）。
  List<Host> get availableServicesToAdd {
    final added = {for (final entry in config.value.services) entry.hostId};
    return [
      for (final host in _hosts.hosts)
        if (host.supportsSshChannels && !added.contains(host.id)) host,
    ];
  }

  /// 判断指定服务 ID 是否为可加入端口转发中心的 SSH 服务。
  bool canAddService(String hostId) =>
      _hosts.byId(hostId)?.supportsSshChannels == true;

  /// 读取单个 SSH 服务在端口转发中心中保存的映射列表。
  List<ForwardPort> portsOf(String hostId) => config.value.portsFor(hostId);

  PortForwardServiceRuntime runtimeOf(String hostId) =>
      serviceRuntimes[hostId] ?? PortForwardServiceRuntime(hostId: hostId);

  bool isServiceAlive(String hostId) => runtimeOf(hostId).phase.isAlive;

  Iterable<PortForwardServiceRuntime> get _configuredRuntimes sync* {
    if (serviceRuntimes.isEmpty) return;
    final hosts = _hosts.entriesById;
    for (final entry in config.value.services) {
      final runtime = serviceRuntimes[entry.hostId];
      if (runtime != null &&
          (runtime.isAlive ||
              hosts[entry.hostId]?.supportsSshChannels == true)) {
        yield runtime;
      }
    }
  }

  PortForwardSummary get summary {
    var running = 0, busy = 0, failed = 0, withErrors = 0, mappings = 0;
    for (final runtime in _configuredRuntimes) {
      if (runtime.phase == PortForwardServicePhase.ready) {
        running++;
        mappings += runtime.activePorts.length;
        if (runtime.hasPortLevelError) withErrors++;
      } else if (runtime.isBusy) {
        busy++;
      } else if (runtime.phase == PortForwardServicePhase.failed) {
        failed++;
      }
    }
    return (
      running: running,
      busy: busy,
      failed: failed,
      withErrors: withErrors,
      mappings: mappings,
    );
  }

  int get runningServiceCount => summary.running;
  int get errorPortServiceCount => summary.withErrors;
  int get runningMappingCount => summary.mappings;
  Iterable<ForwardPort> get _runningPorts => _configuredRuntimes
      .where((r) => r.phase == PortForwardServicePhase.ready)
      .expand((r) => r.activePorts);
  int get runningLocalMappingCount =>
      _runningPorts.where((p) => p.isLocal).length;
  int get runningRemoteMappingCount =>
      _runningPorts.where((p) => p.isRemote).length;

  bool get hasActiveOrCleaningUp =>
      serviceRuntimes.values.any((r) => r.phase.isAlive) ||
      _cancels.isNotEmpty ||
      _cleanups.isNotEmpty;

  /// 跨服务本地端口冲突列表（基于中心内全部已加入 SSH 服务的已启用映射）。
  List<PortForwardConflict> get portConflicts => detectPortForwardConflicts([
    for (final item in configuredServices)
      PortForwardServiceSnapshot(
        hostId: item.host.id,
        hostName: item.host.name,
        ports: item.entry.ports,
      ),
  ]);

  int get conflictingLocalPortCount =>
      countConflictingLocalPorts(portConflicts);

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
    _hostWorker = ever(_hosts.hosts, (_) => _onHostsChanged());
  }

  @override
  void onClose() {
    _disposed = true;
    _hostWorker?.dispose();
    final eventsCancel = _daemonEventsSub?.cancel();
    final callbacksCancel = _daemonCallbacksSub?.cancel();
    _daemonEventsSub = null;
    _daemonCallbacksSub = null;
    if (eventsCancel != null) unawaited(eventsCancel);
    if (callbacksCancel != null) unawaited(callbacksCancel);
    _reviewHostKeyHandlers.clear();
    for (final completer in _hostKeyDecisions.values) {
      if (!completer.isCompleted) completer.complete(false);
    }
    _hostKeyDecisions.clear();
    for (final cancel in _cancels.values) {
      if (!cancel.isCompleted) cancel.complete();
    }
    _cancels.clear();
    _pendingCommands.clear();
    super.onClose();
  }

  Future<void> _initialize() async {
    try {
      final saved = await _settingsRepository.readGlobalPortForwardConfig();
      if (_disposed) return;
      if (saved != null) {
        config.value = saved;
      }
      if (_daemon case final daemon?) {
        try {
          await daemon.request('forward.sync_config', config.value.toJson());
          final status = await daemon.request('forward.status');
          if (!_disposed) _applyDaemonState(status);
        } on Object {
          // Daemon may not be attached in standalone mode or during early startup.
        }
      }
    } on Object {
      // Fall back to defaults so startup is never blocked.
    } finally {
      if (!_disposed) {
        isLoaded.value = true;
      }
    }
  }

  void _onHostsChanged() {
    if (_disposed) return;
    // RxList.assignAll 会先 clear() 再 addAll()，绝不在回调中裁切已保存配置；
    // 服务删除由 HostController.remove -> handleServiceRemoving 显式清理。
    servicesVersion.value++;
  }

  // 所有修改均在 _configQueue 内串行执行，写入失败时恢复上次配置，允许重试。
  Future<void> _setConfig(GlobalPortForwardConfig next) async {
    if (_disposed) return;
    final previous = config.value;
    config.value = next;
    try {
      await _settingsRepository.saveGlobalPortForwardConfig(next);
    } on Object {
      if (!_disposed && identical(config.value, next)) config.value = previous;
      rethrow;
    }
    if (_daemon case final daemon?) {
      try {
        await daemon.request('forward.sync_config', next.toJson());
      } on Object {
        // 本地服务暂未连接时不阻断本地配置持久化。
      }
    }
  }

  /// 打开「端口转发中心」页签；若指定了 SSH 服务 [hostId] 且尚未加入中心，则自动加入并定位展开。
  Future<void> openForwardCenter({String? hostId}) async {
    if (hostId != null) {
      if (!config.value.hasService(hostId)) {
        if (canAddService(hostId)) {
          await addService(hostId);
        }
      }
      focusedHostId.value = hostId;
    }
    await onOpenForwardCenter?.call(hostId: hostId);
  }

  /// 将左侧 SSH 服务加入端口转发中心；若已存在且指定 [insertAt] 则调整展示位置。
  Future<bool> addService(
    String hostId, {
    int? insertAt,
    List<ForwardPort> ports = const [],
  }) => _configQueue.run(() async {
    final host = _hosts.byId(hostId);
    if (host == null) {
      throw const SshEngineException('所选服务已不存在');
    }
    if (!host.supportsSshChannels) {
      throw SshEngineException.unsupportedChannels(host);
    }
    ForwardPort.validateAll(ports);
    final current = config.value;
    final existingIndex = current.services.indexWhere(
      (entry) => entry.hostId == hostId,
    );
    if (existingIndex >= 0) {
      focusedHostId.value = hostId;
      if (insertAt != null) {
        final entries = current.services.toList();
        final moved = entries.removeAt(existingIndex);
        final target = insertAt.clamp(0, entries.length);
        if (target != existingIndex) {
          entries.insert(target, moved);
          await _setConfig(current.copyWith(services: entries));
        }
      }
      return false;
    }

    final entries = current.services.toList();
    final targetIndex = insertAt == null
        ? entries.length
        : insertAt.clamp(0, entries.length);
    entries.insert(
      targetIndex,
      GlobalPortForwardServiceEntry(
        hostId: hostId,
        ports: List.unmodifiable(ports),
      ),
    );
    await _setConfig(current.copyWith(services: entries));
    focusedHostId.value = hostId;
    return true;
  });

  /// 拖拽调整端口转发中心内 SSH 服务卡片展示顺序。
  Future<void> reorderServices(List<String> newOrder) => _configQueue.run(
    () async {
      final current = config.value;
      final byId = {for (final entry in current.services) entry.hostId: entry};
      final reordered = <GlobalPortForwardServiceEntry>[
        for (final id in newOrder) ?byId.remove(id),
        ...byId.values,
      ];
      await _setConfig(current.copyWith(services: reordered));
    },
  );

  /// 更新单个 SSH 服务在端口转发中心中的独立端口映射（不修改服务实体）。
  Future<void> updateServicePorts(String hostId, List<ForwardPort> ports) {
    final write = _configQueue.run(() async {
      if (isServiceAlive(hostId)) {
        throw StateError('请先停止端口转发再编辑配置');
      }
      if (_hosts.byId(hostId)?.moshEnabled == true) {
        throw const SshEngineException(SshEngineException.moshChannelsMessage);
      }
      ForwardPort.validateAll(ports);
      final current = config.value;
      final index = current.services.indexWhere(
        (entry) => entry.hostId == hostId,
      );
      if (index < 0) return;
      final updatedEntries = current.services.toList();
      // 配置 copyWith 统一冻结映射列表。
      updatedEntries[index] = GlobalPortForwardServiceEntry(
        hostId: hostId,
        ports: ports,
      );
      await _setConfig(current.copyWith(services: updatedEntries));
    });
    _portWrites[hostId] = write;
    return write.whenComplete(() {
      if (identical(_portWrites[hostId], write)) {
        unawaited(_portWrites.remove(hostId));
      }
    });
  }

  void checkServiceRemoval(String hostId) {
    if (isServiceAlive(hostId)) {
      throw StateError('请先停止端口转发后再移出服务');
    }
  }

  /// 将 SSH 服务从端口转发中心移出（不删除侧栏原服务）；启用中不允许移出，需先停止转发。
  Future<void> removeService(String hostId) async {
    checkServiceRemoval(hostId);
    await _configQueue.run(() {
      checkServiceRemoval(hostId);
      return _removeServiceEntryLocked(hostId);
    });
  }

  /// 从侧栏删除服务时同样要求先停止转发。
  Future<void> handleServiceRemoving(String hostId) => removeService(hostId);

  Future<void> _removeServiceEntryLocked(String hostId) async {
    final current = config.value;
    final remaining = [
      for (final entry in current.services)
        if (entry.hostId != hostId) entry,
    ];
    serviceRuntimes.remove(hostId);
    if (focusedHostId.value == hostId) {
      focusedHostId.value = null;
    }
    if (remaining.length != current.services.length) {
      await _setConfig(current.copyWith(services: remaining));
    }
  }

  void _checkRunningConflicts(String hostId, List<ForwardPort> ports) {
    if (!serviceRuntimes.values.any((r) => r.isAlive)) return;
    final conflict = findRunningPortConflict(
      targetHostId: hostId,
      targetPorts: ports,
      services: [
        for (final item in configuredServices)
          if (serviceRuntimes[item.host.id] case final runtime?
              when runtime.isAlive)
            PortForwardServiceSnapshot(
              hostId: item.host.id,
              hostName: item.host.name,
              ports: runtime.activePorts.isNotEmpty
                  ? runtime.activePorts
                  : item.entry.ports,
              active: true,
            ),
      ],
    );
    if (conflict != null) {
      throw SshEngineException(
        '本地端口 ${conflict.localPort} 已被运行中的服务「${conflict.occupyingHostName}」占用',
      );
    }
  }

  /// 独立启动单个 SSH 服务的端口转发（互不阻塞其他服务；若绑定了跳板网关则自动经网关跳转）。
  Future<void> startService(
    String hostId, {
    PortForwardTarget? resolvedTarget,
    PortForwardTargetResolver? resolveTarget,
    PortForwardHostKeyReviewer? reviewHostKey,
  }) async {
    if (_disposed) return;
    // 解析凭据也属于这一次启动。停止后，即便弹窗或 IPC 迟到也不能重新启动。
    final cancel = _daemon == null ? null : Completer<void>();
    if (cancel != null) {
      if (_cancels.containsKey(hostId)) return;
      _cancels[hostId] = cancel;
    }
    try {
      final start = _startService(
        hostId,
        resolvedTarget: resolvedTarget,
        resolveTarget: resolveTarget,
        reviewHostKey: reviewHostKey,
        daemonCancel: cancel,
      );
      if (cancel == null) {
        await start;
      } else {
        await Future.any([start, cancel.future]);
      }
    } finally {
      if (cancel != null && identical(_cancels[hostId], cancel)) {
        _cancels.remove(hostId);
        _pendingCommands.remove(hostId);
        _reviewHostKeyHandlers.remove(hostId);
      }
    }
  }

  Future<void> _startService(
    String hostId, {
    PortForwardTarget? resolvedTarget,
    PortForwardTargetResolver? resolveTarget,
    PortForwardHostKeyReviewer? reviewHostKey,
    Completer<void>? daemonCancel,
  }) async {
    bool cancelled() => _disposed || daemonCancel?.isCompleted == true;
    final previousCleanup = _cleanups[hostId];
    if (previousCleanup != null) await previousCleanup;
    // 托盘可直接启动服务，只等当前服务的映射写入。
    while (_portWrites.containsKey(hostId)) {
      await _portWrites[hostId];
    }
    if (cancelled() || isServiceAlive(hostId)) return;

    final host = _hosts.byId(hostId);
    if (host == null) {
      throw const SshEngineException('所选服务已不存在');
    }
    if (!host.supportsSshChannels) {
      throw SshEngineException.unsupportedChannels(host);
    }

    final initial = config.value;
    var ports = initial.portsFor(hostId);
    ForwardPort.validateAll(ports, allowEmpty: false);
    _checkRunningConflicts(hostId, ports);
    final resolver = resolveTarget ?? onResolveTarget;
    final target =
        resolvedTarget ?? (resolver == null ? null : await resolver(host));
    while (_portWrites.containsKey(hostId)) {
      await _portWrites[hostId];
    }
    final abortedWithoutTarget =
        target == null && (_daemon == null || resolver != null);
    if (cancelled() || abortedWithoutTarget || isServiceAlive(hostId)) return;
    // The SSH service may have switched to Mosh while prompting for credentials.
    if ((target != null &&
            (target.host.id != hostId || !target.host.supportsSshChannels)) ||
        !canAddService(hostId)) {
      throw const SshEngineException('服务配置已变更，请重新连接');
    }

    // 等待凭据时，用户仍可编辑映射，其他服务也可能开始监听。
    if (resolvedTarget == null) {
      if (!identical(initial, config.value)) {
        ports = portsOf(hostId);
        ForwardPort.validateAll(ports, allowEmpty: false);
      }
      _checkRunningConflicts(hostId, ports);
    }
    final enabledPorts = List<ForwardPort>.unmodifiable(
      ports.where((p) => p.enabled),
    );
    if (_daemon case final daemon?) {
      final overrideChain = target == null
          ? null
          : encodeDaemonConnectOverride(
              target.host,
              target.credentials,
              target.gateway,
            );
      if (overrideChain == null) {
        await _syncHostSecrets?.call(hostId);
      }
      if (cancelled() || isServiceAlive(hostId)) return;
      if (reviewHostKey != null) {
        _reviewHostKeyHandlers[hostId] = reviewHostKey;
      }
      final commandId = _pendingCommands[hostId] = ++_nextCommandId;
      _setRuntime(
        hostId,
        PortForwardServiceRuntime(
          hostId: hostId,
          phase: PortForwardServicePhase.connecting,
          activePorts: enabledPorts,
        ),
      );
      try {
        final status = await daemon.request('forward.start', {
          'hostId': hostId,
          'commandId': commandId,
          'ports': [for (final p in ports) p.toJson()],
          'allowHostKeyPrompt': true,
          'overrideChain': ?overrideChain,
        });
        // 监听就绪或失败的事件可能比启动回复先到，不能用旧快照覆盖。
        if (!cancelled() &&
            runtimeOf(hostId).phase == PortForwardServicePhase.connecting) {
          _applyDaemonState(status, onlyHost: hostId);
        }
      } on Object catch (err) {
        if (cancelled()) return;
        // 参数解析错误发生在登记转发任务之前，不会收到 forward.state。
        if (err is! DaemonException || err.code != 'invalid_params') {
          final latest = await _forwardStatus(daemon);
          if (cancelled()) return;
          if (latest != null) _applyDaemonState(latest, onlyHost: hostId);
        }
        final runtime = runtimeOf(hostId);
        if (err is DaemonException && err.code == 'ssh_host_key_changed') {
          if (runtime.hostKeyFailure case final review?) {
            throw HostKeyChangedException(review, err.message);
          }
        }
        final message = _displayFailure(err, '端口转发启动失败');
        if (runtime.phase != PortForwardServicePhase.ready &&
            runtime.phase != PortForwardServicePhase.failed) {
          _setRuntime(
            hostId,
            PortForwardServiceRuntime(
              hostId: hostId,
              phase: PortForwardServicePhase.failed,
              error: message,
            ),
          );
        }
        throw SshEngineException(message);
      }
      return;
    }
    final cancel = Completer<void>();
    final starting = Completer<void>();
    _cancels[hostId] = cancel;
    _startings[hostId] = starting;
    _setRuntime(
      hostId,
      PortForwardServiceRuntime(
        hostId: hostId,
        phase: PortForwardServicePhase.connecting,
        activePorts: enabledPorts,
      ),
    );

    final resolved = target!;
    try {
      final session = await _engine.connect(
        resolved.host,
        resolved.credentials,
        verifyHostKey: (key) => _verifyHostKey(
          hostId,
          resolved.host,
          key,
          cancelled: () => cancel.isCompleted,
          reviewHostKey: reviewHostKey ?? onReviewHostKey,
        ),
        cancelled: cancel.future,
        gateway: resolved.gateway,
      );
      if (session is! PortForwardSession) {
        await session.close();
        throw const SshEngineException('当前引擎不支持端口转发');
      }
      final forwarder = session as PortForwardSession;
      if (_disposed ||
          cancel.isCompleted ||
          !identical(_cancels[hostId], cancel)) {
        await forwarder.close();
        return;
      }
      _sessions[hostId] = forwarder;
      _subscriptions[hostId] = forwarder
          .startPortForwards(enabledPorts)
          .listen(
            (event) {
              if (!identical(_sessions[hostId], forwarder)) return;
              if (event.kind == 'ready') {
                _setRuntime(
                  hostId,
                  runtimeOf(hostId).copyWith(
                    phase: PortForwardServicePhase.ready,
                    clearError: true,
                    clearHostKeyReview: true,
                    clearHostKeyFailure: true,
                  ),
                );
              } else if (event.kind == 'connectionRecovered') {
                final listenPort = event.listenPort;
                if (listenPort == null) return;
                final key = (
                  event.direction ?? ForwardPortDirection.local,
                  listenPort,
                );
                final runtime = runtimeOf(hostId);
                if (!runtime.portErrors.containsKey(key)) return;
                _setRuntime(
                  hostId,
                  runtime.copyWith(
                    portErrors: Map.of(runtime.portErrors)..remove(key),
                  ),
                );
              } else if (event.kind == 'connectionError') {
                final detail = event.message?.trim();
                final direction = event.direction ?? ForwardPortDirection.local;
                final listenPort = event.listenPort;
                if (listenPort == null) return;
                final message = direction.isRemote
                    ? (detail != null && detail.isNotEmpty
                          ? '远程端口 $listenPort 的本地目标连接失败：$detail'
                          : '远程端口 $listenPort 的本地目标连接失败，请检查本机目标地址和端口')
                    : (detail != null && detail.isNotEmpty
                          ? '本地端口 $listenPort 的目标连接失败：$detail'
                          : '本地端口 $listenPort 的目标连接失败，请检查目标地址、端口和 SSH 转发权限');
                final runtime = runtimeOf(hostId);
                final key = (direction, listenPort);
                if (runtime.portErrors[key] == message) return;
                _setRuntime(
                  hostId,
                  runtime.copyWith(
                    portErrors: {...runtime.portErrors, key: message},
                  ),
                );
              } else if (event.kind == 'closed') {
                unawaited(
                  _handleUnexpectedFailure(hostId, forwarder, '端口转发已断开'),
                );
              }
            },
            onError: (Object err) => unawaited(
              _handleUnexpectedFailure(
                hostId,
                forwarder,
                _displayFailure(err, '端口转发已断开'),
              ),
            ),
            onDone: () => unawaited(
              _handleUnexpectedFailure(hostId, forwarder, '端口转发已断开'),
            ),
          );
    } on Object catch (err) {
      if (_disposed || cancel.isCompleted) return;
      final hostKeyFailure = err is HostKeyChangedException ? err.review : null;
      _setRuntime(
        hostId,
        PortForwardServiceRuntime(
          hostId: hostId,
          phase: PortForwardServicePhase.failed,
          error: _displayFailure(err, '端口转发启动失败'),
          hostKeyFailure: hostKeyFailure,
        ),
      );
      await _cleanupService(hostId);
    } finally {
      if (!starting.isCompleted) starting.complete();
      if (identical(_startings[hostId], starting)) {
        _startings.remove(hostId);
      }
    }
  }

  /// 停止单个 SSH 服务的端口转发（含连接中取消与迟到句柄回收）。
  Future<void> stopService(String hostId) async {
    if (_daemon case final daemon?) {
      await _stopOnDaemon(daemon, hostId: hostId);
      return;
    }
    final runtime = runtimeOf(hostId);
    if (!runtime.phase.isAlive && _sessions[hostId] == null) {
      final pending = _cleanups[hostId];
      if (pending != null) await pending;
      return;
    }
    if (runtime.phase != PortForwardServicePhase.stopping) {
      _setRuntime(
        hostId,
        PortForwardServiceRuntime(
          hostId: hostId,
          phase: PortForwardServicePhase.stopping,
          activePorts: runtime.activePorts,
        ),
      );
    }
    final decision = _hostKeyDecisions.remove(hostId);
    if (decision != null && !decision.isCompleted) decision.complete(false);
    final cancel = _cancels.remove(hostId);
    if (cancel != null && !cancel.isCompleted) cancel.complete();
    await _cleanupService(hostId, waitForStart: _startings[hostId]?.future);
  }

  /// 停止全部活跃的端口转发。
  Future<void> stopAll() async {
    if (_daemon case final daemon?) {
      await _stopOnDaemon(daemon);
      return;
    }
    final ids = <String>{
      for (final entry in serviceRuntimes.entries)
        if (entry.value.phase.isAlive) entry.key,
      ..._sessions.keys,
      ..._cleanups.keys,
    };
    if (ids.isEmpty) return;
    await Future.wait(ids.map(stopService));
  }

  /// 应用退出前停止所有活跃端口转发并释放监听端口。
  Future<void> shutdownForExit() => stopAll();

  Future<Map<String, dynamic>?> _forwardStatus(DaemonClient daemon) async {
    try {
      return await daemon
          .request('forward.status')
          .timeout(const Duration(seconds: 1));
    } on Object {
      return null;
    }
  }

  Future<void> _stopOnDaemon(DaemonClient daemon, {String? hostId}) async {
    final ids = hostId == null
        ? {...serviceRuntimes.keys, ..._cancels.keys, ..._hostKeyDecisions.keys}
        : {hostId};
    final previous = <String, PortForwardServiceRuntime>{};
    for (final id in ids) {
      _cancels.remove(id)?.complete();
      _pendingCommands.remove(id);
      _reviewHostKeyHandlers.remove(id);
      _hostKeyDecisions.remove(id)?.complete(false);
      final runtime = runtimeOf(id);
      if (!runtime.isAlive ||
          runtime.phase == PortForwardServicePhase.stopping) {
        continue;
      }
      previous[id] = runtime;
      _setRuntime(
        id,
        runtime.copyWith(
          phase: PortForwardServicePhase.stopping,
          clearHostKeyReview: true,
        ),
      );
    }
    try {
      final request = daemon.request(
        hostId == null ? 'forward.stop_all' : 'forward.stop',
        {'hostId': ?hostId, 'commandId': ++_nextCommandId},
      );
      final status = await request.timeout(const Duration(seconds: 4));
      _applyDaemonState(status, onlyHost: hostId);
    } on Object catch (err) {
      final latest = await _forwardStatus(daemon);
      if (latest != null) _applyDaemonState(latest, onlyHost: hostId);
      // 未确认停止时保留原来的停止入口，不能把可能仍在监听的端口显示成已释放。
      for (final entry in previous.entries) {
        if (runtimeOf(entry.key).phase == PortForwardServicePhase.stopping) {
          _setRuntime(
            entry.key,
            entry.value.copyWith(clearHostKeyReview: true),
          );
        }
      }
      throw SshEngineException(_displayFailure(err, '端口转发停止失败'));
    }
  }

  /// 内联主机指纹卡片的用户确认回调（当未配置全局弹窗确认器时使用）。
  void confirmHostKey(String hostId, {required bool trust}) {
    final completer = _hostKeyDecisions.remove(hostId);
    if (completer != null && !completer.isCompleted) {
      completer.complete(trust);
    }
    if (runtimeOf(hostId).hostKeyReview != null) {
      _setRuntime(hostId, runtimeOf(hostId).copyWith(clearHostKeyReview: true));
    }
  }

  /// 清除已变更的 SSH 主机指纹并重新启动该服务转发。
  Future<void> clearHostKeyAndRetry(
    String hostId, {
    PortForwardTargetResolver? resolveTarget,
    PortForwardHostKeyReviewer? reviewHostKey,
  }) async {
    final failure = runtimeOf(hostId).hostKeyFailure;
    final trusted = failure?.trusted;
    if (failure == null || trusted == null) return;
    await _knownHosts?.removeIfMatches(trusted);
    if (_daemon case final daemon?) {
      final status = await daemon.request('forward.clear_host_key_failure', {
        'hostId': hostId,
        'trusted': {
          'protocol': trusted.protocol.name,
          'hostname': trusted.hostname,
          'port': trusted.port,
          'keyType': trusted.keyType,
          'fingerprint': trusted.fingerprint,
        },
      });
      if (!_disposed) _applyDaemonState(status);
    } else {
      _setRuntime(
        hostId,
        runtimeOf(hostId).copyWith(clearHostKeyFailure: true, clearError: true),
      );
    }
    await startService(
      hostId,
      resolveTarget: resolveTarget,
      reviewHostKey: reviewHostKey,
    );
  }

  Future<bool> _verifyHostKey(
    String hostId,
    Host targetHost,
    SshHostKey presented, {
    required bool Function() cancelled,
    PortForwardHostKeyReviewer? reviewHostKey,
  }) async {
    final knownHosts = _knownHosts;
    if (knownHosts == null) return true;
    final stored = await knownHosts.find(
      presented.hostname,
      presented.port,
      protocol: presented.protocol,
    );
    if (cancelled() || _disposed) return false;
    if (stored != null && stored.matches(presented)) return true;
    final review = HostKeyReview(presented: presented, trusted: stored);
    if (review.hasChanged) {
      throw HostKeyChangedException(review, '主机指纹已变化，请确认服务器身份后再连接');
    }
    final bool trusted;
    if (reviewHostKey != null) {
      trusted = await reviewHostKey(targetHost, review);
    } else {
      final completer = Completer<bool>();
      _hostKeyDecisions[hostId] = completer;
      _setRuntime(hostId, runtimeOf(hostId).copyWith(hostKeyReview: review));
      trusted = await completer.future;
    }
    if (!trusted || cancelled() || _disposed) return false;
    final saved = await knownHosts.trustIfAbsent(presented);
    if (!saved) {
      final latest = await knownHosts.find(
        presented.hostname,
        presented.port,
        protocol: presented.protocol,
      );
      if (latest != null && !latest.matches(presented)) {
        throw HostKeyChangedException(
          HostKeyReview(presented: presented, trusted: latest),
          '主机指纹已变化，请确认服务器身份后再连接',
        );
      }
    }
    return true;
  }

  Future<void> _handleUnexpectedFailure(
    String hostId,
    PortForwardSession source,
    String message,
  ) async {
    if (!identical(_sessions[hostId], source)) return;
    if (runtimeOf(hostId).phase == PortForwardServicePhase.stopping) return;
    _setRuntime(
      hostId,
      PortForwardServiceRuntime(
        hostId: hostId,
        phase: PortForwardServicePhase.failed,
        error: message,
      ),
    );
    await _cleanupService(hostId);
  }

  Future<void> _cleanupService(
    String hostId, {
    Future<void>? waitForStart,
  }) async {
    final existing = _cleanups[hostId];
    if (existing != null) {
      await existing;
      return;
    }
    final cleanup = () async {
      try {
        await waitForStart;
      } on Object {
        // Ignore start errors during cleanup.
      }
      final sub = _subscriptions.remove(hostId);
      final session = _sessions.remove(hostId);
      // 原生或 async* 转发流可能需要断开连接后才结束；并发发起取消与关闭，避免互等。
      final subCancel = sub?.cancel().catchError((Object _) {});
      await Future.wait<void>([
        ?subCancel,
        () async {
          try {
            await session?.close();
          } on Object {
            // Ignore close errors during teardown.
          }
        }(),
      ]);
      if (!_disposed &&
          runtimeOf(hostId).phase == PortForwardServicePhase.stopping) {
        _setRuntime(hostId, PortForwardServiceRuntime(hostId: hostId));
      }
    }();
    _cleanups[hostId] = cleanup;
    try {
      await cleanup;
    } finally {
      if (identical(_cleanups[hostId], cleanup)) {
        unawaited(_cleanups.remove(hostId));
      }
    }
  }

  void _setRuntime(String hostId, PortForwardServiceRuntime runtime) {
    if (_disposed) return;
    serviceRuntimes[hostId] = runtime;
  }

  String _displayFailure(Object err, String fallback) => switch (err) {
    DaemonException e => e.message,
    SshEngineException e => e.message,
    StateError e => e.message,
    _ => fallback,
  };

  void _handleDaemonEvent(DaemonEvent event) {
    if (_disposed || event.event != 'forward.state') return;
    _applyDaemonState(event.data);
  }

  void _applyDaemonState(Map<String, dynamic> data, {String? onlyHost}) {
    if (_disposed) return;
    final rawRuntimes = data['runtimes'];
    if (rawRuntimes is! Map) return;
    final next = <String, PortForwardServiceRuntime>{};
    for (final entry in rawRuntimes.entries) {
      final hostId = entry.key;
      final val = entry.value;
      if (onlyHost != null && onlyHost != hostId) continue;
      if (hostId is! String || val is! Map<String, dynamic>) continue;
      final phaseName = val['phase'] as String? ?? 'stopped';
      final phase =
          PortForwardServicePhase.values
              .where((p) => p.name == phaseName)
              .firstOrNull ??
          PortForwardServicePhase.stopped;
      final portErrors = <(ForwardPortDirection, int), String>{};
      if (val['portErrors'] case final List<dynamic> errs) {
        for (final item in errs) {
          if (item is! Map<String, dynamic>) continue;
          final port = item['listenPort'];
          final msg = item['message'];
          if (port is num && msg is String) {
            final dir = ForwardPortDirection.fromWire(
              item['direction'] as String?,
            );
            portErrors[(dir, port.toInt())] = msg;
          }
        }
      }
      final activePorts = <ForwardPort>[
        if (val['activePorts'] case final List<dynamic> rawPorts)
          for (final item in rawPorts)
            if (item is Map<String, dynamic>) ForwardPort.fromJson(item),
      ];
      final existingReview = _hostKeyDecisions.containsKey(hostId)
          ? serviceRuntimes[hostId]?.hostKeyReview
          : null;
      next[hostId] = PortForwardServiceRuntime(
        hostId: hostId,
        phase: phase,
        error: val['error'] as String?,
        portErrors: Map.unmodifiable(portErrors),
        hostKeyReview: existingReview,
        hostKeyFailure: _parseHostKeyFailure(val['hostKeyFailure']),
        activePorts: List.unmodifiable(activePorts),
      );
    }
    if (onlyHost == null) {
      serviceRuntimes.assignAll(next);
    } else if (next[onlyHost] case final runtime?) {
      _setRuntime(onlyHost, runtime);
    } else {
      serviceRuntimes.remove(onlyHost);
    }
  }

  static HostKeyReview? _parseHostKeyFailure(Object? raw) {
    if (raw is! Map<String, dynamic>) return null;
    final presented = _parseHostKeyRecord(raw['presented']);
    if (presented == null) return null;
    final trusted = _parseHostKeyRecord(raw['trusted']);
    return HostKeyReview(presented: presented, trusted: trusted);
  }

  static SshHostKey? _parseHostKeyRecord(Object? raw) {
    if (raw is! Map<String, dynamic>) return null;
    final hostname = raw['hostname'];
    final port = raw['port'];
    final keyType = raw['keyType'];
    final fingerprint = raw['fingerprint'];
    if (hostname is! String ||
        port is! num ||
        keyType is! String ||
        fingerprint is! String) {
      return null;
    }
    return SshHostKey(
      hostname: hostname,
      port: port.toInt(),
      keyType: keyType,
      fingerprint: fingerprint,
    );
  }

  Future<void> _handleDaemonCallback(
    DaemonClient daemon,
    DaemonCallback callback,
  ) async {
    switch (callback.method) {
      case 'ui.forward_host_key_review':
        var approved = false;
        try {
          approved = await _reviewForwardKey(callback.params);
        } on Object {
          // 读取、确认或保存指纹失败时立即拒绝，不让 SSH 一直等待。
        }
        try {
          await daemon.replyCallback(
            callback.id,
            result: {'approved': approved},
          );
        } on DaemonException {
          // 取消启动或退出时可能已释放回调。
        }
      case 'ui.resolve_host_secrets':
        if (!handleResolveHostSecrets) return;
        final syncFn = _syncHostSecrets;
        if (syncFn == null) return;
        await replyHostSecrets(daemon, callback, syncFn);
    }
  }

  Future<bool> _reviewForwardKey(Map<String, dynamic> params) async {
    final hostId = params['hostId'];
    final hostname = params['hostname'];
    final port = params['port'];
    final keyType = params['keyType'];
    final fingerprint = params['fingerprint'];
    if (hostId is! String ||
        hostname is! String ||
        port is! num ||
        keyType is! String ||
        fingerprint is! String) {
      return false;
    }
    final commandId = params['commandId'];
    if (commandId != null && commandId != _pendingCommands[hostId]) {
      return false;
    }
    final attempt = _cancels[hostId];
    if (attempt == null) return false;
    bool cancelled() =>
        _disposed ||
        attempt.isCompleted ||
        !identical(_cancels[hostId], attempt);
    final presented = SshHostKey(
      hostname: hostname,
      port: port.toInt(),
      keyType: keyType,
      fingerprint: fingerprint,
    );
    final repository = _knownHosts;
    final stored = await repository?.find(
      hostname,
      presented.port,
      protocol: presented.protocol,
    );
    if (cancelled()) return false;
    if (stored != null) return stored.matches(presented);

    final review = HostKeyReview(presented: presented);
    final reviewer = _reviewHostKeyHandlers[hostId] ?? onReviewHostKey;
    final targetHost = _hosts.byId(hostId);
    final bool trusted;
    if (reviewer != null && targetHost != null) {
      trusted = await reviewer(targetHost, review);
    } else {
      final decision = Completer<bool>();
      _hostKeyDecisions[hostId] = decision;
      _setRuntime(hostId, runtimeOf(hostId).copyWith(hostKeyReview: review));
      trusted = await decision.future;
    }
    if (!trusted || cancelled()) return false;
    if (repository != null && !await repository.trustIfAbsent(presented)) {
      final latest = await repository.find(
        hostname,
        presented.port,
        protocol: presented.protocol,
      );
      if (latest == null || !latest.matches(presented)) return false;
    }
    return !cancelled();
  }
}

class _SerialQueue {
  Future<void> _tail = Future<void>.value();

  Future<void> get done => _tail;

  Future<T> run<T>(Future<T> Function() action) {
    final next = _tail.then<T>((_) => action());
    _tail = next.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return next;
  }
}
