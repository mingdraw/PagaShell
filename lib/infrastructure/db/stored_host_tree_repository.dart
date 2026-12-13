import '../../domain/entities/folder.dart';
import '../../domain/entities/host.dart';
import '../../domain/entities/host_tree_item.dart';
import '../../domain/entities/proxy_config.dart';
import '../../domain/repositories/folder_repository.dart';
import '../../domain/repositories/host_repository.dart';
import '../../domain/repositories/host_tree_repository.dart';
import '../../domain/services/host_tree.dart';
import 'stored_tree_repository.dart';

abstract class StoredHostTreeRepository
    extends StoredTreeRepository<HostTreeItem, Host, HostTreeSnapshot>
    implements HostTreeRepository {
  StoredHostTreeRepository({required this.folders});

  @override
  final FolderRepository folders;
  HostRepository get hosts;

  @override
  Future<void> upsertEntry(Host entry) => hosts.upsert(entry);

  @override
  Future<List<Host>> readEntries(TreeRead read) => hosts.getAll();

  @override
  HostTreeSnapshot buildSnapshot(List<Folder> folders, List<Host> entries) =>
      HostTreeSnapshot(folders: folders, hosts: entries);

  @override
  Future<void> saveHost(Host host) => transaction(() async {
    await hosts.upsert((await snapshotForSave(host)).prepareHost(host));
  });

  @override
  Future<Host> saveProxyConfig(String hostId, ProxyConfig config) =>
      transaction(() async {
        config.validate();
        final current = await hosts.getById(hostId);
        if (current == null) throw StateError('所选网关已不存在');
        final host = current.copyWith(
          proxyConfig: ProxyConfig.fromJson(config.toJson()),
        );
        await hosts.upsert(host);
        return host;
      });
}
