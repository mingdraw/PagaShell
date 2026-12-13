import '../../domain/entities/identity.dart';
import '../../domain/services/identity_tree.dart';
import '../../domain/services/tree_snapshot.dart';
import 'app_database.dart';
import 'drift_identity_folder_repository.dart';
import 'drift_identity_repository.dart';
import 'drift_tree_save.dart';
import 'stored_identity_tree_repository.dart';
import 'stored_tree_repository.dart';

class DriftIdentityTreeRepository extends StoredIdentityTreeRepository {
  DriftIdentityTreeRepository(this._db)
    : identities = DriftIdentityRepository(_db),
      super(folders: DriftIdentityFolderRepository(_db));

  final AppDatabase _db;
  @override
  final DriftIdentityRepository identities;

  @override
  Future<T> transaction<T>(Future<T> Function() action) =>
      _db.transaction(action);

  @override
  Future<List<Identity>> readEntries(TreeRead read) =>
      identities.forTreeWrite(read);

  @override
  Future<void> writeChanges(
    IdentityTreeSnapshot current,
    TreeChanges<Identity> changes,
  ) => _db.batch((batch) {
    batch.insertAllOnConflictUpdate(
      _db.identityFolders,
      changes.folders.map(DriftIdentityFolderRepository.toRow),
    );
    writeTreeEntries(batch, _db.identities, changes, (entry) => entry.folderId);
  });
}
