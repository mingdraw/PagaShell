import 'dart:async';

import 'package:get/get.dart';

import '../../domain/entities/forward_port.dart';
import '../../domain/entities/global_port_forward_config.dart';
import '../../domain/entities/host.dart';
import '../../domain/forward/port_forward_conflict.dart';
import '../../domain/repositories/known_host_repository.dart';
import '../../domain/repositories/settings_repository.dart';
import '../../domain/ssh/host_key.dart';
import '../../domain/ssh/ssh_engine.dart';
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
  });

  final SshEngine _engine;
  final SettingsRepository _settingsRepository;
  final HostController _hosts;
  final KnownHostRepository? _knownHosts;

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
  final _startings = <String, Completer<void>>{};
  final _cleanups = <String, Future<void>>{};
  final _hostKeyDecisions = <String, Completer<bool>>{};
  final _configQueue = _SerialQueue();
  Future<void> _saveQueue = Future<void>.value();

  bool _disposed = false;
  Worker? _hostWorker;
  late final Future<void> ready = _initialize();

  /// 等待待落盘的配置保存完成（供测试与关闭流程使用）。
  Future<void> get configSaved => _saveQueue;

  /// 已加入端口转发中心且仍存在的 SSH 服务（按中心排序，含独立映射配置）。
  List<({GlobalPortForwardServiceEntry entry, Host host})>
  get configuredServices {
    final hostsById = {
      for (final host in _hosts.hosts)
        if (!host.isDesktop) host.id: host,
    };
    return [
      for (final entry in config.value.services)
        if (hostsById[entry.hostId] case final host?)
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
        if (!host.isDesktop && !added.contains(host.id)) host,
    ];
  }

  /// 判断指定服务 ID 是否为可加入端口转发中心的 SSH 服务。
  bool canAddService(String hostId) {
    final host = _hosts.hosts.firstWhereOrNull((h) => h.id == hostId);
    return host != null && !host.isDesktop;
  }

  /// 读取单个 SSH 服务在端口转发中心中保存的映射列表。
  List<ForwardPort> portsOf(String hostId) => config.value.portsFor(hostId);

  PortForwardServiceRuntime runtimeOf(String hostId) =>
      serviceRuntimes[hostId] ?? PortForwardServiceRuntime(hostId: hostId);

  bool isServiceAlive(String hostId) => runtimeOf(hostId).phase.isAlive;

  List<Host> get activeServices => [
    for (final host in orderedServices)
      if (runtimeOf(host.id).phase.isAlive) host,
  ];

  int get runningServiceCount => orderedServices
      .where(
        (host) => runtimeOf(host.id).phase == PortForwardServicePhase.ready,
      )
      .length;

  int get busyServiceCount =>
      orderedServices.where((host) => runtimeOf(host.id).phase.isBusy).length;

  int get failedServiceCount => orderedServices
      .where(
        (host) => runtimeOf(host.id).phase == PortForwardServicePhase.failed,
      )
      .length;

  int get errorPortServiceCount => orderedServices
      .where(
        (host) =>
            runtimeOf(host.id).phase == PortForwardServicePhase.ready &&
            runtimeOf(host.id).hasPortLevelError,
      )
      .length;

  int get runningMappingCount {
    var count = 0;
    for (final host in orderedServices) {
      final runtime = runtimeOf(host.id);
      if (runtime.phase == PortForwardServicePhase.ready) {
        count += runtime.activePorts.length;
      }
    }
    return count;
  }

  int get runningLocalMappingCount {
    var count = 0;
    for (final host in orderedServices) {
      final runtime = runtimeOf(host.id);
      if (runtime.phase == PortForwardServicePhase.ready) {
        count += runtime.activePorts.where((p) => p.isLocal).length;
      }
    }
    return count;
  }

  int get runningRemoteMappingCount {
    var count = 0;
    for (final host in orderedServices) {
      final runtime = runtimeOf(host.id);
      if (runtime.phase == PortForwardServicePhase.ready) {
        count += runtime.activePorts.where((p) => p.isRemote).length;
      }
    }
    return count;
  }

  bool get hasActiveOrCleaningUp =>
      serviceRuntimes.values.any((r) => r.phase.isAlive) ||
      _cleanups.isNotEmpty;

  /// 跨服务本地端口冲突列表（基于中心内全部已加入 SSH 服务的已启用映射）。
  List<PortForwardConflict> get portConflicts => detectPortForwardConflicts([
    for (final item in configuredServices)
      PortForwardServiceSnapshot(
        hostId: item.host.id,
        hostName: item.host.name,
        ports: item.entry.ports,
        active: runtimeOf(item.host.id).phase.isAlive,
      ),
  ]);

  int get conflictingLocalPortCount =>
      countConflictingLocalPorts(portConflicts);

  @override
  void onInit() {
    super.onInit();
    unawaited(ready);
    _hostWorker = ever(_hosts.hosts, (_) => _onHostsChanged());
  }

  @override
  void onClose() {
    _disposed = true;
    _hostWorker?.dispose();
    for (final completer in _hostKeyDecisions.values) {
      if (!completer.isCompleted) completer.complete(false);
    }
    _hostKeyDecisions.clear();
    for (final cancel in _cancels.values) {
      if (!cancel.isCompleted) cancel.complete();
    }
    _cancels.clear();
    super.onClose();
  }

  Future<void> _initialize() async {
    try {
      final saved = await _settingsRepository.readGlobalPortForwardConfig();
      if (_disposed) return;
      if (saved != null) {
        config.value = saved;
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

  Future<void> _persistConfig(GlobalPortForwardConfig next) {
    final save = _saveQueue.then((_) async {
      if (_disposed) return;
      await _settingsRepository.saveGlobalPortForwardConfig(next);
    });
    _saveQueue = save.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return save;
  }

  Future<void> _setConfig(GlobalPortForwardConfig next) async {
    config.value = next;
    await _persistConfig(next);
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
    final host = _hosts.hosts.firstWhereOrNull((h) => h.id == hostId);
    if (host == null) {
      throw const SshEngineException('所选服务已不存在');
    }
    if (host.isDesktop) {
      throw const SshEngineException('远程桌面服务不支持 SSH 文件传输或端口转发');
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
  Future<void> updateServicePorts(String hostId, List<ForwardPort> ports) =>
      _configQueue.run(() async {
        if (isServiceAlive(hostId)) {
          throw StateError('请先停止端口转发再编辑配置');
        }
        ForwardPort.validateAll(ports);
        final current = config.value;
        final index = current.services.indexWhere(
          (entry) => entry.hostId == hostId,
        );
        if (index < 0) return;
        final updatedEntries = current.services.toList();
        updatedEntries[index] = updatedEntries[index].copyWith(
          ports: List.unmodifiable(ports),
        );
        await _setConfig(current.copyWith(services: updatedEntries));
      });

  /// 将 SSH 服务从端口转发中心移出（不删除侧栏原服务）；启用中不允许移出，需先停止转发。
  Future<void> removeService(String hostId) => _configQueue.run(() async {
    if (isServiceAlive(hostId)) {
      throw StateError('请先停止端口转发后再移出服务');
    }
    await _removeServiceEntryLocked(hostId);
  });

  /// 删除侧栏 SSH 服务前由 `HostController.remove` 调用：先停止转发，再清理中心条目。
  Future<void> handleServiceRemoving(String hostId) async {
    await stopService(hostId);
    await _configQueue.run(() => _removeServiceEntryLocked(hostId));
  }

  Future<void> _removeServiceEntryLocked(String hostId) async {
    final current = config.value;
    final remaining = [
      for (final entry in current.services)
        if (entry.hostId != hostId) entry,
    ];
    serviceRuntimes.remove(hostId);
    serviceRuntimes.refresh();
    if (focusedHostId.value == hostId) {
      focusedHostId.value = null;
    }
    if (remaining.length != current.services.length) {
      await _setConfig(current.copyWith(services: remaining));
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
    final previousCleanup = _cleanups[hostId];
    if (previousCleanup != null) await previousCleanup;
    if (_disposed || isServiceAlive(hostId)) return;

    final host = _hosts.hosts.firstWhereOrNull((h) => h.id == hostId);
    if (host == null) {
      throw const SshEngineException('所选服务已不存在');
    }
    if (host.isDesktop) {
      throw const SshEngineException('远程桌面服务不支持 SSH 文件传输或端口转发');
    }

    final ports = config.value.portsFor(hostId);
    ForwardPort.validateAll(ports, allowEmpty: false);
    final enabledPorts = [
      for (final port in ports)
        if (port.enabled) port,
    ];
    if (enabledPorts.isEmpty) {
      throw const SshEngineException('请至少启用一组端口映射');
    }

    // 启动前检查是否与其他正在运行的 SSH 服务存在本地端口冲突。
    final conflict = findRunningPortConflict(
      targetHostId: hostId,
      targetPorts: enabledPorts,
      services: [
        for (final item in configuredServices)
          () {
            final runtime = runtimeOf(item.host.id);
            return PortForwardServiceSnapshot(
              hostId: item.host.id,
              hostName: item.host.name,
              ports: runtime.activePorts.isNotEmpty
                  ? runtime.activePorts
                  : item.entry.ports,
              active: runtime.phase.isAlive,
            );
          }(),
      ],
    );
    if (conflict != null) {
      throw SshEngineException(
        '本地端口 ${conflict.localPort} 已被运行中的服务「${conflict.occupyingHostName}」占用',
      );
    }

    final resolver = resolveTarget ?? onResolveTarget;
    final target =
        resolvedTarget ?? (resolver == null ? null : await resolver(host));
    if (_disposed || target == null) return;
    if (isServiceAlive(hostId)) return;

    final cancel = Completer<void>();
    final starting = Completer<void>();
    _cancels[hostId] = cancel;
    _startings[hostId] = starting;
    _setRuntime(
      hostId,
      PortForwardServiceRuntime(
        hostId: hostId,
        phase: PortForwardServicePhase.connecting,
        activePorts: List.unmodifiable(enabledPorts),
      ),
    );

    try {
      final session = await _engine.connect(
        target.host,
        target.credentials,
        verifyHostKey: (key) => _verifyHostKey(
          hostId,
          target.host,
          key,
          cancelled: () => cancel.isCompleted,
          reviewHostKey: reviewHostKey ?? onReviewHostKey,
        ),
        cancelled: cancel.future,
        gateway: target.gateway,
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
    _setRuntime(
      hostId,
      runtimeOf(hostId).copyWith(clearHostKeyFailure: true, clearError: true),
    );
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
    serviceRuntimes.refresh();
  }

  String _displayFailure(Object err, String fallback) => switch (err) {
    SshEngineException e => e.message,
    StateError e => e.message,
    _ => fallback,
  };
}

class _SerialQueue {
  Future<void> _tail = Future<void>.value();

  Future<T> run<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    final next = _tail.then((_) async {
      try {
        completer.complete(await action());
      } on Object catch (err, st) {
        completer.completeError(err, st);
      }
    });
    _tail = next.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    unawaited(_tail);
    return completer.future;
  }
}
