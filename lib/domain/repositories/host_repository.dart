import '../entities/host.dart';

typedef HostLabels = ({List<String> tags, int? colorValue});
typedef HostLabelUpdate = HostLabels? Function(HostLabels current);

/// 主机存储的抽象接口。
///
/// M0/M1 使用内存实现，M2 切换为 drift(SQLite) 实现，上层无感知。
abstract interface class HostRepository {
  /// 监听全量主机列表（含首帧当前值）。
  Stream<List<Host>> watchAll();

  /// 支持精确名称及已转为小写的 Host.searchText 子串匹配。
  Future<List<Host>> getAll({String? name, String query = ''});

  Future<Host?> getById(String id);

  /// 读取所选网关及其上级，保留损坏链路交给领域层判定。
  Future<Map<String, Host>> gatewayNodes(String id);

  /// 保存前检查上级及原网关的子孙深度，写入时仍须在事务内复核。
  Future<void> checkGatewayParent(Host gateway);

  /// 当前分组内是否有条目直接使用指定网关。
  Future<bool> usesGateway(String id);

  /// 在同一份快照上批量更新标签和色标。返回 null 的行保持原样。
  Future<int> updateLabels(HostLabelUpdate change);

  /// 新增或按 id 覆盖。
  Future<void> upsert(Host host);

  Future<void> remove(String id);
}

/// 为后台同步读取完整主机目录。无法确认已发布目录仍最新时须重新读取。
abstract interface class HostSnapshotReader {
  Future<List<Host>> readHostSnapshot();
}

/// 仅用于无网关、无凭证写入的新增服务。失败必须回滚整批，供导入器逐条重试。
abstract interface class ServiceBatchWriter {
  Future<void> appendDirectServices(List<Host> services);
}
