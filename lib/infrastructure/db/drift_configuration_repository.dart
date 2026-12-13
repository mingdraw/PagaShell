import '../../domain/entities/connection_configuration.dart';
import '../../domain/entities/host.dart';
import '../../domain/vault/secret_store.dart';
import 'app_database.dart';
import 'drift_folder_repository.dart';
import 'drift_host_repository.dart';
import 'drift_identity_folder_repository.dart';
import 'drift_identity_repository.dart';
import 'stored_configuration_repository.dart';

class DriftConfigurationRepository extends StoredConfigurationRepository {
  DriftConfigurationRepository(this._db, SecretStore secretStore)
    : super(
        serviceFolders: DriftFolderRepository(_db),
        services: DriftHostRepository(_db),
        gatewayFolders: DriftFolderRepository(_db, gateways: true),
        gateways: DriftHostRepository(_db, gateways: true),
        identityFolders: DriftIdentityFolderRepository(_db),
        identities: DriftIdentityRepository(_db),
        secretStore: secretStore,
      );

  final AppDatabase _db;

  @override
  Future<void> validateImportNamespace(ConnectionConfiguration incoming) async {
    final hostGroups = {
      for (final host in incoming.services) host.id: false,
      for (final host in incoming.gateways) host.id: true,
    };
    final folderGroups = {
      for (final folder in incoming.serviceFolders) folder.id: false,
      for (final folder in incoming.gatewayFolders) folder.id: true,
    };
    // 包括已停用、界面不再展示的旧网关行，不能跨分组覆盖这些 ID。
    final h = _db.hosts;
    final f = _db.folders;
    for (final row in await (_db.selectOnly(
      h,
    )..addColumns([h.id, h.isGateway])).get()) {
      final group = hostGroups[row.read(h.id)];
      if (group != null && group != row.read(h.isGateway)) {
        throw const ConfigurationException('配置文件内容无效或引用不完整');
      }
    }
    for (final row in await (_db.selectOnly(
      f,
    )..addColumns([f.id, f.isGateway])).get()) {
      final group = folderGroups[row.read(f.id)];
      if (group != null && group != row.read(f.isGateway)) {
        throw const ConfigurationException('配置文件内容无效或引用不完整');
      }
    }
  }

  @override
  Future<void> writeMergedMetadata(
    ConnectionConfiguration merged,
    List<Host> gatewayWrites,
  ) => _db.batch((batch) {
    // 合并后的全部链路已在同一事务中校验，无需逐个网关重读全表。
    batch.insertAllOnConflictUpdate(
      _db.identityFolders,
      merged.identityFolders.map(DriftIdentityFolderRepository.toRow),
    );
    batch.insertAllOnConflictUpdate(
      _db.identities,
      merged.identities.map(DriftIdentityRepository.toRow),
    );
    batch.insertAllOnConflictUpdate(_db.folders, [
      for (final folder in merged.gatewayFolders)
        DriftFolderRepository.toRow(folder, gateways: true),
      for (final folder in merged.serviceFolders)
        DriftFolderRepository.toRow(folder, gateways: false),
    ]);
    batch.insertAllOnConflictUpdate(_db.hosts, [
      for (final host in gatewayWrites)
        DriftHostRepository.toRow(host, gateways: true),
      for (final host in merged.services)
        DriftHostRepository.toRow(host, gateways: false),
    ]);
  });

  @override
  Future<T> transaction<T>(Future<T> Function() action) =>
      _db.transaction(action);
}
