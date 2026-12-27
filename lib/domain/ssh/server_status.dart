/// 独立 SSH 命令通道采样，不使用交互终端的输入或输出。
abstract interface class ServerStatusSource {
  Future<ServerStatusSample> readServerStatus({ServerStatusSample? previous});
}

class ServerStatusSample {
  const ServerStatusSample({
    this.system = 'Linux',
    this.systemRelease,
    this.architecture,
    this.loadAverage = const [],
    this.swapTotal,
    this.swapUsed,
    this.storage = const [],
    this.cpuFraction,
    this.cpuCores = const {},
    required this.uptimeSeconds,
    required this.memoryTotal,
    required this.memoryAvailable,
    required this.filesystems,
    required this.network,
    required this.disks,
  });

  final String system;
  final String? systemRelease;
  final String? architecture;

  /// 最近 1、5、15 分钟的系统负载，并非 CPU 百分比。
  final List<double> loadAverage;
  String get systemLabel => systemRelease ?? system;

  /// 速率由引擎使用同一连接上最近一次接受的采样计算。首次采样或重置时为空。
  final double? cpuFraction;
  final double uptimeSeconds;
  final Map<int, double?> cpuCores;
  final int memoryTotal;
  final int memoryAvailable;
  final int? swapTotal;
  final int? swapUsed;
  final List<FilesystemUsage> filesystems;
  final List<DiskUsage> storage;
  final Map<String, IoRate> network;
  final Map<String, IoRate> disks;

  int get memoryUsed => (memoryTotal - memoryAvailable).clamp(0, memoryTotal);
  double get memoryFraction => memoryTotal > 0 ? memoryUsed / memoryTotal : 0;
  double? get swapFraction => swapTotal == null || swapUsed == null
      ? null
      : swapTotal! > 0
      ? (swapUsed! / swapTotal!).clamp(0, 1).toDouble()
      : 0;
}

class const FilesystemUsage({
  required final String mount,
  final String? name,
  final String? device,
  required final int total,
  required final int used,
  required final int available,
}) {
  // df 的占用比例排除文件系统保留块。
  double get fraction => used + available > 0
      ? (used / (used + available)).clamp(0, 1).toDouble()
      : 0;
}

/// 按整盘或共享存储池归组；total 仅汇总已挂载文件系统/容器一次。
/// 无挂载数据时保留设备容量，used/available 为空，不能视为零占用。
class const DiskUsage({
  required final String id,
  required final String name,
  required final List<String> devices,
  required final int total,
  required final int? used,
  required final int? available,
  required final List<FilesystemUsage> filesystems,
}) {
  double? get fraction => used == null || available == null
      ? null
      : used! + available! > 0
      ? (used! / (used! + available!)).clamp(0, 1).toDouble()
      : 0;
}

class const IoRate(final double? readPerSecond, final double? writePerSecond);
