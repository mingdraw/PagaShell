import 'dart:collection';

import '../entities/forward_port.dart';

/// 参与跨服务本地端口冲突分析的单个 SSH 服务快照。
class PortForwardServiceSnapshot {
  const PortForwardServiceSnapshot({
    required this.hostId,
    required this.hostName,
    required this.ports,
    this.active = false,
  });

  final String hostId;
  final String hostName;
  final List<ForwardPort> ports;

  /// 该 SSH 服务端口转发当前是否处于运行中或启动中。
  final bool active;
}

/// 跨服务本地端口冲突记录（指向具体 SSH 服务及其映射行下标）。
class PortForwardConflict {
  const PortForwardConflict({
    required this.hostId,
    required this.portIndex,
    required this.localPort,
    required this.conflictingHostIds,
    required this.conflictingHostNames,
  });

  final String hostId;
  final int portIndex;
  final int localPort;
  final List<String> conflictingHostIds;
  final List<String> conflictingHostNames;
}

/// 启动单个 SSH 服务前的运行态本地端口冲突结果。
class RunningPortForwardConflict {
  const RunningPortForwardConflict({
    required this.localPort,
    required this.occupyingHostId,
    required this.occupyingHostName,
  });

  final int localPort;
  final String occupyingHostId;
  final String occupyingHostName;
}

/// 同一端口的冲突记录共用一份列表，按下标跳过当前服务。
class _OtherHosts extends ListBase<String> {
  _OtherHosts(this._all, this._self);
  final List<String> _all;
  final int _self;

  @override
  int get length => _all.length - 1;
  @override
  String operator [](int index) => _all[index < _self ? index : index + 1];
  @override
  void operator []=(int index, String value) =>
      throw UnsupportedError('read-only');
  @override
  set length(int value) => throw UnsupportedError('read-only');
}

/// 检测不同 SSH 服务的已启用本地端口映射之间是否存在本地端口冲突（含 127.0.0.1 与 0.0.0.0 交叉占用）。
/// 远程端口转发监听在远端 SSH 服务器上，不占用本机端口，因此不参与跨服务本地端口冲突检测。
List<PortForwardConflict> detectPortForwardConflicts(
  List<PortForwardServiceSnapshot> services,
) {
  final claimants =
      <int, List<({String hostId, String hostName, int portIndex})>>{};
  for (final service in services) {
    for (var index = 0; index < service.ports.length; index++) {
      final port = service.ports[index];
      if (!port.enabled || !port.isLocal) continue;
      (claimants[port.listenPort] ??= []).add((
        hostId: service.hostId,
        hostName: service.hostName,
        portIndex: index,
      ));
    }
  }

  final conflicts = <PortForwardConflict>[];
  for (final entry in claimants.entries) {
    if (entry.value.length < 2) continue;
    final indices = <String, int>{};
    final names = <String>[];
    for (final c in entry.value) {
      if (indices.containsKey(c.hostId)) continue;
      indices[c.hostId] = names.length;
      names.add(c.hostName);
    }
    if (names.length < 2) continue;
    final ids = indices.keys.toList(growable: false);
    for (final claimant in entry.value) {
      final index = indices[claimant.hostId]!;
      conflicts.add(
        PortForwardConflict(
          hostId: claimant.hostId,
          portIndex: claimant.portIndex,
          localPort: entry.key,
          conflictingHostIds: _OtherHosts(ids, index),
          conflictingHostNames: _OtherHosts(names, index),
        ),
      );
    }
  }
  return List.unmodifiable(conflicts);
}

/// 返回冲突涉及的唯一本地端口数量，便于顶部徽章汇总展示。
int countConflictingLocalPorts(List<PortForwardConflict> conflicts) =>
    {for (final conflict in conflicts) conflict.localPort}.length;

/// 启动前检查目标 SSH 服务的已启用本地转发端口是否已被其他活跃服务占用。
RunningPortForwardConflict? findRunningPortConflict({
  required String targetHostId,
  required List<ForwardPort> targetPorts,
  required List<PortForwardServiceSnapshot> services,
}) {
  final enabledLocalPorts = {
    for (final port in targetPorts)
      if (port.enabled && port.isLocal) port.listenPort,
  };
  if (enabledLocalPorts.isEmpty) return null;
  for (final service in services) {
    if (!service.active || service.hostId == targetHostId) continue;
    for (final port in service.ports) {
      if (port.enabled &&
          port.isLocal &&
          enabledLocalPorts.contains(port.listenPort)) {
        return RunningPortForwardConflict(
          localPort: port.listenPort,
          occupyingHostId: service.hostId,
          occupyingHostName: service.hostName,
        );
      }
    }
  }
  return null;
}
