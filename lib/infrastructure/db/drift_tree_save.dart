import 'package:drift/drift.dart';

import '../../domain/entities/folder.dart';
import '../../domain/entities/host.dart';
import '../../domain/entities/identity.dart';
import '../../domain/entities/named_entry.dart';
import '../../domain/services/tree_snapshot.dart';
import 'drift_directory_watch.dart';
import 'stored_tree_repository.dart';

/// 同级重排只改顺序，避免反复重写名称索引。跨目录时保留上移后的新名称。
void writeTreeEntries<T extends NamedEntry>(
  Batch batch,
  TableInfo<Table, Object?> table,
  TreeChanges<T> changes,
  String? Function(T) folderId, {
  bool? gateways,
}) {
  final updates = [TableUpdate.onTable(table, kind: UpdateKind.update)];
  final fields = changes.orderOnly ? '' : 'name = ?, folder_id = ?, ';
  final group = gateways == null ? '' : ' AND is_gateway = ?';
  final sql =
      'UPDATE ${table.actualTableName} SET ${fields}sort_order = ? WHERE id = ?$group';
  var slot = 0;
  for (final entry in changes.entries) {
    batch.customStatement(sql, [
      if (!changes.orderOnly) ...[entry.name, folderId(entry)],
      entry.sortOrder,
      entry.id,
      if (gateways != null) gateways ? 1 : 0,
    ], updates);
    batch.directoryEdit(table, entry.id, slot++);
  }
}

/// 保留所有参与混排的同级项，排序、重名和祖先校验仍由 TreeSnapshot 完成。
Expression<bool> treeWriteFilter(
  TreeRead read,
  JoinedSelectStatement<HasResultSet, Object?> Function() select, {
  required Expression<String> id,
  required Expression<String> name,
  required Expression<String> folderId,
  required Expression<int> sortOrder,
  Expression<bool>? group,
}) {
  final entry = read.saving;
  if (entry == null) {
    final target = folderId.equalsNullable(read.to);
    final sourceId = read.entryId;
    if (sourceId == null) {
      return read.from == read.to
          ? target
          : target | folderId.equalsNullable(read.from);
    }
    // 主键子查询与外层读取在同一条语句内，IS 也匹配根目录的 NULL。
    final lookup = select()
      ..addColumns([folderId])
      ..where(id.equals(sourceId));
    if (group != null) lookup.where(group);
    return target | folderId.isExp(subqueryExpression<String>(lookup));
  }
  // 同级修改优先读原位置。仅新增或换目录时才需要取末项。
  final parent = switch (entry) {
    Folder f => f.parentId,
    Host h => h.folderId,
    Identity i => i.folderId,
    _ => throw ArgumentError('不支持的目录项'),
  };
  final siblings = folderId.equalsNullable(parent);
  final lookup = select()
    ..addColumns([id])
    ..where(group == null ? siblings : group & siblings)
    ..orderBy([OrderingTerm.desc(sortOrder)])
    ..limit(1);
  if (entry is Folder) return id.isInQuery(lookup);
  final previous = select()
    ..addColumns([id])
    ..where(id.equals(entry.id) & siblings);
  if (group != null) previous.where(group);
  final orderSource = coalesce([
    subqueryExpression<String>(previous),
    subqueryExpression<String>(lookup),
  ]);
  return id.equalsExp(orderSource) | (siblings & name.equals(entry.name));
}
