import 'package:flutter/foundation.dart' show protected;

import '../../domain/entities/folder.dart';
import '../../domain/entities/named_entry.dart';
import '../../domain/entities/tree_item.dart';
import '../../domain/repositories/folder_repository.dart';
import '../../domain/services/tree_snapshot.dart';

/// 保存单项时只核对目标同级。重排时读取源、目标两组，叶子的原父级由存储查询。
final class TreeRead {
  const TreeRead._({this.saving, this.entryId, this.from, this.to});

  final NamedEntry? saving;
  final String? entryId;
  final String? from;
  final String? to;
}

/// 所有树变更都在事务内读取、验证并提交，删除目录前先上移子项。
abstract class StoredTreeRepository<
  I extends TreeItem,
  T,
  S extends TreeSnapshot<I, T, TreeNode<I, T>>
> {
  FolderRepository get folders;
  Future<R> transaction<R>(Future<R> Function() action);

  @protected
  Future<void> upsertEntry(T entry);

  @protected
  Future<List<T>> readEntries(TreeRead read);

  @protected
  S buildSnapshot(List<Folder> folders, List<T> entries);

  @protected
  Future<S> snapshotForSave(NamedEntry saving) async => buildSnapshot(
    await folders.getAll(),
    await readEntries(TreeRead._(saving: saving)),
  );

  Future<Folder> saveFolder(Folder folder) => transaction(() async {
    final saved = (await snapshotForSave(folder)).prepareFolder(folder);
    await folders.upsert(saved);
    return saved;
  });

  Future<void> move(I item, TreePlacement<I> placement) => _change(
    (current) => current.planMove(item, placement),
    fromFolder: item.isFolder ? item.id : null,
    fromEntry: item.isFolder ? null : item.id,
    to: placement.parentId,
  );

  Future<void> removeFolder(String id) => _change(
    (current) => current.planRemoveFolder(id),
    fromFolder: id,
    to: id,
  );

  Future<void> _change(
    TreeChanges<T> Function(S) plan, {
    String? fromFolder,
    String? fromEntry,
    required String? to,
  }) => transaction(() async {
    final all = await folders.getAll();
    // 删除目录需要其直接子项和当前同级，移动目录还要核对完整祖先链。
    final from = fromFolder == null
        ? null
        : all.where((f) => f.id == fromFolder).firstOrNull?.parentId;
    final read = TreeRead._(entryId: fromEntry, from: from, to: to);
    final current = buildSnapshot(all, await readEntries(read));
    final changes = plan(current);
    if (changes.isEmpty) return;
    await writeChanges(current, changes);
    final removed = changes.removedFolderId;
    if (removed != null) await folders.remove(removed);
  });

  @protected
  Future<void> writeChanges(S current, TreeChanges<T> changes) async {
    for (final folder in changes.folders) {
      await folders.upsert(folder);
    }
    for (final entry in changes.entries) {
      await upsertEntry(entry);
    }
  }
}
