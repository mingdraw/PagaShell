import 'folder.dart';
import 'identity.dart';
import 'tree_item.dart';

/// 凭证树的引用，与主机树的拖放类型和存储空间分离。
class IdentityTreeItem implements TreeItem {
  const IdentityTreeItem.folder(this.id) : isFolder = true;
  const IdentityTreeItem.identity(this.id) : isFolder = false;

  @override
  final String id;
  @override
  final bool isFolder;

  @override
  bool operator ==(Object other) =>
      other is IdentityTreeItem && other.id == id && other.isFolder == isFolder;
  @override
  int get hashCode => Object.hash(id, isFolder);
}

class IdentityTreeNode implements TreeNode<IdentityTreeItem, Identity> {
  const IdentityTreeNode.folder(Folder value) : folder = value, identity = null;
  const IdentityTreeNode.identity(Identity value)
    : identity = value,
      folder = null;

  @override
  final Folder? folder;
  final Identity? identity;
  @override
  bool get isFolder => folder != null;
  @override
  IdentityTreeItem get item => isFolder
      ? IdentityTreeItem.folder(folder!.id)
      : IdentityTreeItem.identity(identity!.id);
  @override
  String get name => isFolder ? folder!.name : identity!.name;
  @override
  String? get parentId => isFolder ? folder!.parentId : identity!.folderId;
  @override
  int get sortOrder => isFolder ? folder!.sortOrder : identity!.sortOrder;
  @override
  Identity moveLeaf(String? parentId, int order, String? name) =>
      identity!.copyWith(folderId: parentId, sortOrder: order, name: name);
}

typedef IdentityTreePlacement = TreePlacement<IdentityTreeItem>;
