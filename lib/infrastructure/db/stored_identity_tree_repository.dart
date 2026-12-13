import '../../domain/entities/folder.dart';
import '../../domain/entities/identity.dart';
import '../../domain/entities/identity_tree_item.dart';
import '../../domain/repositories/identity_folder_repository.dart';
import '../../domain/repositories/identity_repository.dart';
import '../../domain/repositories/identity_tree_repository.dart';
import '../../domain/services/identity_tree.dart';
import 'stored_tree_repository.dart';

abstract class StoredIdentityTreeRepository
    extends
        StoredTreeRepository<IdentityTreeItem, Identity, IdentityTreeSnapshot>
    implements IdentityTreeRepository {
  StoredIdentityTreeRepository({required this.folders});

  @override
  final IdentityFolderRepository folders;
  IdentityRepository get identities;

  @override
  Future<void> upsertEntry(Identity entry) => identities.upsert(entry);

  @override
  Future<List<Identity>> readEntries(TreeRead read) => identities.getAll();

  @override
  IdentityTreeSnapshot buildSnapshot(
    List<Folder> folders,
    List<Identity> entries,
  ) => IdentityTreeSnapshot(folders: folders, identities: entries);

  @override
  Future<Identity> saveIdentity(Identity identity) => transaction(() async {
    final saved = (await snapshotForSave(identity)).prepareIdentity(identity);
    await identities.upsert(saved);
    return saved;
  });
}
