import '../ssh/host_key.dart';

abstract interface class KnownHostRepository {
  /// 已保存的信任记录，按协议、主机名和端口排序。
  Future<List<SshHostKey>> listAll();

  Future<SshHostKey?> find(
    String hostname,
    int port, {
    ServerIdentityProtocol protocol = ServerIdentityProtocol.ssh,
  });

  /// 原子地保存首次确认的密钥。已有不同密钥时返回 false，禁止覆盖。
  Future<bool> trustIfAbsent(SshHostKey key);

  /// 只删除端点和指纹均与旧记录一致的密钥，避免清除并发更新后的信任。
  Future<bool> removeIfMatches(SshHostKey key);
}

/// 数据库事务提交后通知，覆盖手动信任、移除和配置导入。
abstract interface class KnownHostChangeSource {
  Stream<void> get changes;
}
