import '../../domain/ssh/server_status.dart';
import '../../src/rust/api/server_status.dart' as native;

/// Only the engine sees counters. Reuse the display objects when Rust reports
/// that the previous sample came from the same connection and identical disks.
class RustServerStatus extends ServerStatusSample {
  RustServerStatus._(
    native.StatusSample value,
    List<FilesystemUsage> filesystems,
    List<DiskUsage> storage,
  ) : baseline = value.baseline,
      super(
        system: value.system,
        systemRelease: value.systemRelease,
        architecture: value.architecture,
        uptimeSeconds: value.uptimeSeconds,
        loadAverage: value.loadAverage,
        cpuFraction: value.cpuFraction,
        cpuCores: {for (final row in value.cores) row.id: row.fraction},
        memoryTotal: value.memoryTotal,
        memoryAvailable: value.memoryAvailable,
        swapTotal: value.swapTotal,
        swapUsed: value.swapUsed,
        network: _rates(value.network),
        disks: _rates(value.disks),
        filesystems: filesystems,
        storage: storage,
      );

  final native.StatusBaseline baseline;

  factory RustServerStatus.fromNative(
    native.StatusSample value,
    RustServerStatus? previous,
  ) {
    final volumes = value.storage;
    if (volumes == null) {
      if (previous == null) throw StateError('缺少存储采样基线');
      return RustServerStatus._(value, previous.filesystems, previous.storage);
    }
    final filesystems = List<FilesystemUsage>.unmodifiable([
      for (final fs in volumes.filesystems)
        FilesystemUsage(
          mount: fs.mount,
          device: fs.device,
          name: fs.name,
          total: fs.total,
          used: fs.used,
          available: fs.available,
        ),
    ]);
    final storage = List<DiskUsage>.unmodifiable([
      for (final disk in volumes.disks)
        DiskUsage(
          id: disk.id,
          name: disk.name,
          devices: List.unmodifiable(disk.devices),
          total: disk.total,
          used: disk.used,
          available: disk.available,
          filesystems: List.unmodifiable([
            for (final index in disk.filesystemIndices) filesystems[index],
          ]),
        ),
    ]);
    return RustServerStatus._(value, filesystems, storage);
  }

  static Map<String, IoRate> _rates(List<native.StatusThroughput> rows) => {
    for (final row in rows)
      row.name: IoRate(row.readPerSecond, row.writePerSecond),
  };
}
