import '../../domain/entities/host_tree_item.dart';
import '../../domain/repositories/host_tree_repository.dart';
import '../../domain/services/host_tree.dart';
import '../folders/folder_controller.dart';
import '../folders/tree_snapshot_controller.dart';
import 'host_controller.dart';

class HostTreeController extends TreeSnapshotController<HostTreeSnapshot>
    implements TreeMover<HostTreeItem> {
  HostTreeController({
    required this.repository,
    required this.folders,
    required this.hosts,
  }) : super(folders.folders, hosts.hosts);

  final HostTreeRepository repository;
  final FolderController folders;
  final HostController hosts;

  @override
  HostTreeSnapshot buildSnapshot() =>
      HostTreeSnapshot(folders: folders.folders, hosts: hosts.hosts);

  List<HostTreeNode> childrenOf(String? parentId) =>
      snapshot.childrenOf(parentId);

  @override
  bool canMove(HostTreeItem item, HostTreePlacement placement) =>
      snapshot.canMove(item, placement);

  @override
  Future<void> move(HostTreeItem item, HostTreePlacement placement) async {
    await repository.move(item, placement);
    final parentId = placement.parentId;
    if (parentId != null) folders.expanded.add(parentId);
  }
}
