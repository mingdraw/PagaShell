import '../entities/folder.dart';
import '../entities/identity.dart';
import '../entities/identity_tree_item.dart';
import 'tree_snapshot.dart';

class IdentityTreeSnapshot
    extends TreeSnapshot<IdentityTreeItem, Identity, IdentityTreeNode> {
  IdentityTreeSnapshot({
    required List<Folder> folders,
    required List<Identity> identities,
  }) : super(
         {
           for (final folder in folders)
             IdentityTreeItem.folder(folder.id): IdentityTreeNode.folder(
               folder,
             ),
           for (final identity in identities)
             IdentityTreeItem.identity(identity.id): IdentityTreeNode.identity(
               identity,
             ),
         },
         IdentityTreeItem.folder,
         '凭证',
       );

  Identity prepareIdentity(Identity value) => value.copyWith(
    sortOrder: prepareOrder(
      IdentityTreeItem.identity(value.id),
      value.name,
      value.folderId,
    ),
  );
}
