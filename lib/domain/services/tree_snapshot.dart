import 'dart:collection';

import '../entities/folder.dart';
import '../entities/tree_item.dart';

class TreeChanges<T> {
  TreeChanges({this.removedFolderId, this.orderOnly = false});

  final folders = <Folder>[];
  final entries = <T>[];
  final String? removedFolderId;
  final bool orderOnly;
  bool get isEmpty =>
      folders.isEmpty && entries.isEmpty && removedFolderId == null;

  void _add(
    TreeNode<TreeItem, T> node,
    String? parentId,
    int order, [
    String? name,
  ]) {
    if (node.folder case final folder?) {
      folders.add(
        folder.copyWith(parentId: parentId, sortOrder: order, name: name),
      );
    } else {
      entries.add(node.moveLeaf(parentId, order, name));
    }
  }
}

/// 服务、网关和凭证共用同级顺序规则，各自保留独立的引用类型和快照。
abstract class TreeSnapshot<I extends TreeItem, T, N extends TreeNode<I, T>> {
  TreeSnapshot(this._nodes, this._folderItem, this._entryLabel);

  final Map<I, N> _nodes;
  final I Function(String) _folderItem;
  final String _entryLabel;

  Iterable<N> get nodes => _nodes.values;
  N? operator [](I item) => _nodes[item];
  Folder? folderById(String id) => _nodes[_folderItem(id)]?.folder;

  late final _children = () {
    final groups = <String?, List<N>>{};
    for (final node in _nodes.values) {
      (groups[node.parentId] ??= []).add(node);
    }
    return groups;
  }();

  final _sorted = <String?>{};
  final _needsRenumber = <String?>{};

  bool _inOrder(List<N> nodes) {
    for (var i = 0; i < nodes.length; i++) {
      if (nodes[i].sortOrder != i) return false;
    }
    return true;
  }

  // 只排序展开或移动涉及的同级项；计数、保存和重名校验不需要排序。
  List<N> _ordered(String? parentId) {
    final nodes = _children[parentId];
    if (nodes == null) return <N>[];
    if (_sorted.add(parentId) && !_inOrder(nodes)) {
      nodes.sort((a, b) {
        final order = a.sortOrder.compareTo(b.sortOrder);
        if (order != 0) return order;
        if (a.isFolder != b.isFolder) return a.isFolder ? -1 : 1;
        final name = a.name.compareTo(b.name);
        return name != 0 ? name : a.item.id.compareTo(b.item.id);
      });
      if (!_inOrder(nodes)) _needsRenumber.add(parentId);
    }
    return nodes;
  }

  List<N> childrenOf(String? parentId) => List.of(_ordered(parentId));
  Iterable<N> orderedChildren(String? parentId) =>
      UnmodifiableListView(_ordered(parentId));
  int childCount(String? parentId) => _children[parentId]?.length ?? 0;

  void _validate(I item, String name, String? parentId) {
    if (parentId != null && !_nodes.containsKey(_folderItem(parentId))) {
      throw ArgumentError('目标文件夹不存在');
    }
    if (item.isFolder) {
      final visited = {item.id};
      var ancestor = parentId;
      while (ancestor != null) {
        if (!visited.add(ancestor)) throw ArgumentError('文件夹不能移动到自身或子文件夹');
        ancestor = folderById(ancestor)?.parentId;
      }
    }
    if (_children[parentId]?.any(
          (node) =>
              node.isFolder == item.isFolder &&
              node.name == name &&
              node.item != item,
        ) ??
        false) {
      final type = item.isFolder ? '文件夹' : _entryLabel;
      throw ArgumentError('同级下已存在同名$type：$name');
    }
  }

  int _nextOrder(String? parentId) {
    var largest = -1;
    for (final node in _children[parentId] ?? <N>[]) {
      if (node.sortOrder > largest) largest = node.sortOrder;
    }
    return largest + 1;
  }

  int prepareOrder(I item, String name, String? parentId) {
    _validate(item, name, parentId);
    final previous = _nodes[item];
    return previous != null && previous.parentId == parentId
        ? previous.sortOrder
        : _nextOrder(parentId);
  }

  Folder prepareFolder(Folder folder) => folder.copyWith(
    sortOrder: prepareOrder(
      _folderItem(folder.id),
      folder.name,
      folder.parentId,
    ),
  );

  // 同一拖拽在同一父级内切换锚点，重名和祖先校验结果不变。
  (I, String?)? _validated;
  N _moveSource(I item, TreePlacement<I> placement) {
    final node = _nodes[item];
    if (node == null) throw ArgumentError('拖拽项不存在');
    final parent = placement.parentId;
    if (_validated != (item, parent)) {
      _validate(item, node.name, parent);
      _validated = (item, parent);
    }
    final anchor = placement.anchor;
    if (anchor == item) throw ArgumentError('不能放到自身位置');
    if (anchor != null) {
      final target = _nodes[anchor];
      if (target == null || target.parentId != parent) {
        throw ArgumentError('插入位置不存在');
      }
    }
    return node;
  }

  bool canMove(I item, TreePlacement<I> placement) {
    try {
      final node = _moveSource(item, placement);
      final parent = placement.parentId;
      if (node.parentId != parent) return true;
      final siblings = _ordered(parent);
      // 旧数据有空洞或重复顺序时，即使原位放下也会重新编号。
      if (_needsRenumber.contains(parent)) return true;
      final anchor = placement.anchor;
      if (anchor == null) return node.sortOrder != siblings.length - 1;
      return node.sortOrder !=
          _nodes[anchor]!.sortOrder + (placement.after ? 1 : -1);
    } on ArgumentError {
      return false;
    }
  }

  TreeChanges<T> planMove(I item, TreePlacement<I> placement) {
    final node = _moveSource(item, placement);
    final changes = TreeChanges<T>(
      orderOnly: node.parentId == placement.parentId,
    );
    void reorder(String? parent, {required bool insert}) {
      final rows = childrenOf(parent)..remove(node);
      if (insert) {
        final anchor = placement.anchor;
        final index = anchor == null
            ? rows.length
            : rows.indexOf(_nodes[anchor]!) + (placement.after ? 1 : 0);
        rows.insert(index, node);
      }
      for (var order = 0; order < rows.length; order++) {
        final entry = rows[order];
        if (entry.parentId != parent || entry.sortOrder != order) {
          changes._add(entry, parent, order);
        }
      }
    }

    if (!changes.orderOnly) {
      reorder(node.parentId, insert: false);
    }
    reorder(placement.parentId, insert: true);
    return changes;
  }

  TreeChanges<T> planRemoveFolder(String id) {
    final folder = _nodes[_folderItem(id)];
    if (folder == null) return TreeChanges<T>();
    final changes = TreeChanges<T>(removedFolderId: id);
    final parent = folder.parentId;
    final taken = <(bool, String)>{
      for (final sibling in _children[parent] ?? <N>[])
        if (sibling != folder) (sibling.isFolder, sibling.name),
    };
    var order = _nextOrder(parent);
    for (final child in _ordered(id)) {
      var name = child.name;
      var suffix = 2;
      while (!taken.add((child.isFolder, name))) {
        name = '${child.name} (${suffix++})';
      }
      changes._add(child, parent, order++, name);
    }
    return changes;
  }
}
