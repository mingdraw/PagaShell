import 'folder.dart';

abstract interface class TreeItem {
  String get id;
  bool get isFolder;
}

abstract interface class TreeNode<I extends TreeItem, T> {
  I get item;
  Folder? get folder;
  bool get isFolder;
  String get name;
  String? get parentId;
  int get sortOrder;
  T moveLeaf(String? parentId, int order, String? name);
}

/// 无锚点时追加到父级末尾；有锚点时插入该同级项之前或之后。
class const TreePlacement<I extends TreeItem>({
  required final String? parentId,
  final I? anchor,
  final bool after = false,
}) {
  @override
  bool operator ==(Object other) =>
      other is TreePlacement<I> &&
      other.parentId == parentId &&
      other.anchor == anchor &&
      other.after == after;

  @override
  int get hashCode => Object.hash(parentId, anchor, after);
}
