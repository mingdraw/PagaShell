import '../../domain/entities/identity_tree_item.dart';
import '../../domain/repositories/identity_tree_repository.dart';
import '../../domain/services/identity_tree.dart';
import '../folders/tree_snapshot_controller.dart';
import 'identity_controller.dart';
import 'identity_folder_controller.dart';

class IdentityTreeController
    extends TreeSnapshotController<IdentityTreeSnapshot>
    implements TreeMover<IdentityTreeItem> {
  IdentityTreeController({
    required this.repository,
    required this.folders,
    required this.identities,
  }) : super(folders.folders, identities.identities);
  final IdentityTreeRepository repository;
  final IdentityFolderController folders;
  final IdentityController identities;

  @override
  IdentityTreeSnapshot buildSnapshot() => IdentityTreeSnapshot(
    folders: folders.folders,
    identities: identities.identities,
  );

  List<IdentityTreeNode> childrenOf(String? parentId) =>
      snapshot.childrenOf(parentId);
  @override
  bool canMove(IdentityTreeItem item, IdentityTreePlacement placement) =>
      snapshot.canMove(item, placement);
  @override
  Future<void> move(
    IdentityTreeItem item,
    IdentityTreePlacement placement,
  ) async {
    await repository.move(item, placement);
    if (placement.parentId != null) folders.expanded.add(placement.parentId!);
  }
}
