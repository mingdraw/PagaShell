import 'folder.dart';
import 'host.dart';
import 'tree_item.dart';

enum HostTreeItemKind { folder, host }

/// 服务树中的稳定引用，各类型的 id 分别属于各自命名空间。
class HostTreeItem implements TreeItem {
  const HostTreeItem.folder(this.id) : kind = HostTreeItemKind.folder;
  const HostTreeItem.host(this.id) : kind = HostTreeItemKind.host;

  @override
  final String id;
  final HostTreeItemKind kind;
  @override
  bool get isFolder => kind == HostTreeItemKind.folder;

  @override
  bool operator ==(Object other) =>
      other is HostTreeItem && other.id == id && other.kind == kind;

  @override
  int get hashCode => Object.hash(id, kind);
}

class HostTreeNode implements TreeNode<HostTreeItem, Host> {
  const HostTreeNode.folder(Folder value) : folder = value, host = null;
  const HostTreeNode.host(Host value) : host = value, folder = null;

  @override
  final Folder? folder;
  final Host? host;

  @override
  bool get isFolder => folder != null;
  @override
  HostTreeItem get item =>
      isFolder ? HostTreeItem.folder(folder!.id) : HostTreeItem.host(host!.id);
  @override
  String get name => folder?.name ?? host!.name;
  @override
  String? get parentId => isFolder ? folder!.parentId : host!.folderId;
  @override
  int get sortOrder => folder?.sortOrder ?? host!.sortOrder;
  @override
  Host moveLeaf(String? parentId, int order, String? name) =>
      host!.copyWith(folderId: parentId, sortOrder: order, name: name);
}

typedef HostTreePlacement = TreePlacement<HostTreeItem>;
