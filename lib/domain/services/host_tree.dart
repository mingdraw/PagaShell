import '../entities/folder.dart';
import '../entities/host.dart';
import '../entities/host_tree_item.dart';
import 'tree_snapshot.dart';

class HostTreeSnapshot extends TreeSnapshot<HostTreeItem, Host, HostTreeNode> {
  HostTreeSnapshot({required List<Folder> folders, required List<Host> hosts})
    : super(
        {
          for (final folder in folders)
            HostTreeItem.folder(folder.id): HostTreeNode.folder(folder),
          for (final host in hosts)
            HostTreeItem.host(host.id): HostTreeNode.host(host),
        },
        HostTreeItem.folder,
        '主机',
      );

  Host prepareHost(Host value) => value.copyWith(
    sortOrder: prepareOrder(
      HostTreeItem.host(value.id),
      value.name,
      value.folderId,
    ),
  );
}
