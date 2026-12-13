import '../../domain/entities/host.dart';
import '../../domain/services/host_tree.dart';
import '../../domain/services/tree_snapshot.dart';
import 'app_database.dart';
import 'drift_folder_repository.dart';
import 'drift_host_repository.dart';
import 'drift_tree_save.dart';
import 'stored_host_tree_repository.dart';
import 'stored_tree_repository.dart';

class DriftHostTreeRepository extends StoredHostTreeRepository {
  DriftHostTreeRepository(this._db, {bool gateways = false})
    : hosts = DriftHostRepository(_db, gateways: gateways),
      super(folders: DriftFolderRepository(_db, gateways: gateways));

  final AppDatabase _db;
  @override
  final DriftHostRepository hosts;

  @override
  Future<T> transaction<T>(Future<T> Function() action) =>
      _db.transaction(action);

  @override
  Future<List<Host>> readEntries(TreeRead read) => hosts.forTreeWrite(read);

  @override
  Future<void> writeChanges(
    HostTreeSnapshot current,
    TreeChanges<Host> changes,
  ) async {
    final gateways = hosts.gateways;
    await hosts.validateReorder(
      current.nodes.map((node) => node.host).whereType<Host>(),
      changes.entries,
    );
    await _db.batch((batch) {
      batch.insertAllOnConflictUpdate(
        _db.folders,
        changes.folders.map(
          (f) => DriftFolderRepository.toRow(f, gateways: gateways),
        ),
      );
      writeTreeEntries(
        batch,
        _db.hosts,
        changes,
        (h) => h.folderId,
        gateways: gateways,
      );
    });
  }
}
