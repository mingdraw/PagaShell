import 'dart:async';

import 'package:get/get.dart';

import '../../domain/ssh/network_ports.dart';
import '../../domain/ssh/process_manager.dart';
import '../../domain/ssh/ssh_engine.dart';
import 'operations_controller.dart';

enum NetworkPortsFilter { all, tcp, udp }

typedef NetworkPortTerminationFailure = ({int pid, String message});

class NetworkPortsController extends PollingController<NetworkPortsSnapshot>
    with OperationsListController {
  NetworkPortsController({
    required this.source,
    super.interval,
    this.timeout = networkPortsQueryTimeout,
  }) {
    _worker = everAll([query, filter], (_) => _updateSearch());
  }
  final NetworkPortsSource source;
  final Duration timeout;
  final ports = PanelRows<ListeningNetworkPort>();
  final search = PanelSearch<ListeningNetworkPort>();
  late final Worker _worker;
  final filter = NetworkPortsFilter.all.obs;
  final actionFailures = <NetworkPortTerminationFailure>[].obs;
  final preparing = <int>{}.obs;
  final terminating = <int>{}.obs;
  final limited = false.obs;
  final missingOwners = false.obs;
  Set<(NetworkPortProtocol, int)> _terminablePorts = const {};

  bool get canTerminate => source is ProcessManagerSource;

  @override
  bool get canRetry =>
      error.value != '网络端口仅支持 Linux 和 macOS' &&
      error.value != '未找到端口采集工具，请安装 ss 或 lsof';
  @override
  String failureMessage(Object cause) =>
      cause is TimeoutException ? '网络端口查询超时，请重试' : '无法读取网络端口，请重试';
  @override
  Future<NetworkPortsSnapshot> readSample() =>
      source.readNetworkPorts().timeout(timeout);
  @override
  void applySample(
    NetworkPortsSnapshot sample,
    NetworkPortsSnapshot? previous,
  ) {
    final rows = sample.ports;
    _terminablePorts = rows is IndexedNetworkPorts
        ? const {}
        : _indexTerminablePorts(rows);
    ports.value = rows;
    limited.value = sample.limited;
    missingOwners.value = rows is IndexedNetworkPorts
        ? rows.missingOwners
        : rows.any((port) => port.processes.isEmpty);
    _updateSearch();
  }

  Future<void> refreshPorts({bool automatic = false}) =>
      refreshPanel(automatic: automatic);

  Future<RemoteProcess> locateProcess(
    ListeningNetworkPort port,
    NetworkPortProcess owner,
  ) async {
    final reader = source;
    if (!enabled || reader is! ProcessManagerSource || owner.pid < 1) {
      throw const SshEngineException('此连接不支持查看进程');
    }
    final generation = refreshGeneration;
    final processSource = reader as ProcessManagerSource;
    return (() async {
      final processes = await processSource.readProcesses();
      final process = processes is IndexedProcessSnapshot
          ? processes.lookup(owner.pid)
          : processes.processes.firstWhereOrNull((p) => p.pid == owner.pid);
      final current = await source.readNetworkPorts();
      if (!enabled ||
          generation != refreshGeneration ||
          process == null ||
          process.startedAt.isEmpty ||
          !_samePort(current.ports, port).any(
            (item) => item.processes.any(
              (p) => p.pid == owner.pid && p.name == owner.name,
            ),
          )) {
        throw const SshEngineException('端口对应的进程已变化，请刷新后重试');
      }
      return process;
    })().timeout(timeout);
  }

  Future<ProcessDetails> readProcessDetails(
    RemoteProcess process, {
    bool fromInspector = false,
  }) async {
    if (disposed ||
        (!enabled && !fromInspector) ||
        source is! ProcessManagerSource) {
      throw const SshEngineException('进程管理连接已关闭');
    }
    final generation = refreshGeneration;
    final details = await (source as ProcessManagerSource)
        .readProcessDetails(process)
        .timeout(timeout);
    if (disposed ||
        (!fromInspector && (!enabled || generation != refreshGeneration)) ||
        details.process.identity != process.identity) {
      throw const SshEngineException('进程已变化，请刷新后重试');
    }
    return details;
  }

  bool canTerminateProcess(NetworkPortProcess process) =>
      canTerminate && process.pid > 1 && process.name.isNotEmpty;

  List<ListeningNetworkPort> _samePort(
    Iterable<ListeningNetworkPort> entries,
    ListeningNetworkPort port,
  ) => entries is IndexedNetworkPorts
      ? entries.group(port.protocol, port.port)
      : entries
            .where((p) => p.protocol == port.protocol && p.port == port.port)
            .toList();

  bool canTerminatePort(ListeningNetworkPort port) =>
      ports.currentRows is IndexedNetworkPorts
      ? canTerminate && port.ownersVerified
      : _terminablePorts.contains((port.protocol, port.port));

  Set<(NetworkPortProtocol, int)> _indexTerminablePorts(
    List<ListeningNetworkPort> snapshot,
  ) {
    if (!canTerminate) return const {};
    final byPort = <(NetworkPortProtocol, int), Map<int, String>>{};
    final invalid = <(NetworkPortProtocol, int)>{};
    for (final entry in snapshot) {
      final key = (entry.protocol, entry.port);
      if (invalid.contains(key)) continue;
      final owners = byPort.putIfAbsent(key, () => {});
      if (entry.processes.isEmpty) invalid.add(key);
      for (final owner in entry.processes) {
        if (!canTerminateProcess(owner) ||
            owners.putIfAbsent(owner.pid, () => owner.name) != owner.name) {
          invalid.add(key);
          break;
        }
      }
    }
    return byPort.keys.toSet().difference(invalid);
  }

  Map<int, String> _owners(List<ListeningNetworkPort> group) {
    if (group.isEmpty) {
      throw const SshEngineException('端口对应的进程已变化，请刷新后重试');
    }
    if (group.any(
      (p) =>
          p.processes.isEmpty ||
          p.processes.any((owner) => !canTerminateProcess(owner)),
    )) {
      throw const SshEngineException('无法核对此端口的全部进程，请刷新后重试');
    }
    final owners = <int, String>{};
    for (final owner in group.expand((p) => p.processes)) {
      if (owners.containsKey(owner.pid) && owners[owner.pid] != owner.name) {
        throw const SshEngineException('端口对应的进程已变化，请刷新后重试');
      }
      owners[owner.pid] = owner.name;
    }
    return owners;
  }

  NetworkPortProtocol? get _selected => switch (filter.value) {
    NetworkPortsFilter.all => null,
    NetworkPortsFilter.tcp => NetworkPortProtocol.tcp,
    NetworkPortsFilter.udp => NetworkPortProtocol.udp,
  };

  void _updateSearch() {
    final rows = ports.currentRows;
    final term = query.value.trim();
    final selected = _selected;
    search.update(
      rows is IndexedNetworkPorts && (term.isNotEmpty || selected != null)
          ? () => rows.select(selected, term)
          : null,
      (cause) => error.value = failureMessage(cause),
    );
  }

  @override
  void onClose() {
    _worker.dispose();
    search.dispose();
    super.onClose();
  }

  List<ListeningNetworkPort> get visiblePorts {
    final term = query.value.trim().toLowerCase();
    final selected = _selected;
    if (ports.currentRows case final IndexedNetworkPorts native) {
      return selected == null && term.isEmpty ? native : search.rows;
    }
    return ports.filtered(
      term,
      selected == null && term.isEmpty
          ? null
          : (p) =>
                (selected == null || p.protocol == selected) && p.matches(term),
      options: selected,
    );
  }

  /// 仅在点击结束时读取进程身份；不在端口轮询中遍历进程。
  Future<List<RemoteProcess>?> prepareTermination(
    ListeningNetworkPort port,
  ) async {
    if (!enabled || !canTerminatePort(port)) {
      return null;
    }
    final displayed = _owners(_samePort(ports.currentRows, port));
    if (displayed.keys.any(
      (pid) => preparing.contains(pid) || terminating.contains(pid),
    )) {
      return null;
    }
    final generation = refreshGeneration;
    preparing.addAll(displayed.keys);
    clearActionFeedback();
    try {
      final processes = await (() async {
        final snapshot = await (source as ProcessManagerSource).readProcesses();
        final targets = <RemoteProcess>[];
        final seen = <int>{};
        final candidates = snapshot is IndexedProcessSnapshot
            ? displayed.keys.map(snapshot.lookup).whereType<RemoteProcess>()
            : snapshot.processes;
        for (final process in candidates) {
          if (!displayed.containsKey(process.pid)) continue;
          if (!seen.add(process.pid) ||
              !process.canTerminate ||
              process.name.trim().isEmpty ||
              process.startedAt.isEmpty) {
            throw const SshEngineException('端口对应的进程已变化，请刷新后重试');
          }
          targets.add(process);
        }
        if (targets.length != displayed.length) {
          throw const SshEngineException('端口对应的进程已变化，请刷新后重试');
        }
        // 先读取启动时间，再核对端口归属；执行 TERM 时原生层再次核对启动时间。
        final current = await source.readNetworkPorts();
        final owners = _owners(_samePort(current.ports, port));
        if (owners.length != displayed.length ||
            displayed.entries.any((e) => owners[e.key] != e.value)) {
          throw const SshEngineException('端口对应的进程已变化，请刷新后重试');
        }
        targets.sort((a, b) => a.pid.compareTo(b.pid));
        return List<RemoteProcess>.unmodifiable(targets);
      })().timeout(timeout);
      if (!enabled || generation != refreshGeneration) return null;
      return processes;
    } on Object catch (e) {
      if (enabled && generation == refreshGeneration) {
        actionError.value = e is TimeoutException
            ? '核对端口进程超时，请重试'
            : e is SshEngineException
            ? e.message
            : '无法核对端口对应的进程，请重试';
        expireActionFeedback();
      }
      return null;
    } finally {
      if (!disposed) preparing.removeAll(displayed.keys);
    }
  }

  Future<bool> terminate(
    ListeningNetworkPort port,
    List<RemoteProcess> processes,
  ) async {
    final targets = {for (final process in processes) process.pid: process};
    if (!enabled ||
        !canTerminate ||
        targets.isEmpty ||
        targets.length != processes.length ||
        processes.any(
          (p) =>
              !p.canTerminate ||
              preparing.contains(p.pid) ||
              terminating.contains(p.pid),
        )) {
      return false;
    }
    terminating.addAll(targets.keys);
    clearActionFeedback();
    try {
      final generation = refreshGeneration;
      final current = await source.readNetworkPorts().timeout(timeout);
      final owners = _owners(_samePort(current.ports, port));
      if (!enabled || generation != refreshGeneration) return false;
      if (owners.length != targets.length ||
          owners.keys.any((pid) => !targets.containsKey(pid))) {
        throw const SshEngineException('端口对应的进程已变化，请刷新后重试');
      }
      var sent = 0;
      final failures = <NetworkPortTerminationFailure>[];
      for (final process in processes) {
        if (disposed) return false;
        try {
          await (source as ProcessManagerSource).terminateProcess(process);
          sent++;
        } on Object catch (e) {
          if (!disposed) {
            failures.add((
              pid: process.pid,
              message: e is SshEngineException ? e.message : '结束进程失败，请重试',
            ));
          }
        }
      }
      if (disposed) return false;
      actionFailures.assignAll(failures);
      if (failures.isEmpty) {
        notice.value = '已向全部关联进程发送结束请求';
      } else {
        actionError.value = sent > 0 ? '部分进程未能结束，请查看失败原因' : '未能结束端口关联的进程';
      }
      expireActionFeedback();
      await refreshAfterAction();
      return failures.isEmpty;
    } on Object catch (e) {
      if (!disposed) {
        actionError.value = e is SshEngineException ? e.message : '结束进程失败，请重试';
        expireActionFeedback();
      }
      return false;
    } finally {
      if (!disposed) terminating.removeAll(targets.keys);
    }
  }

  @override
  void clearActionFeedback() {
    super.clearActionFeedback();
    actionFailures.clear();
  }
}
