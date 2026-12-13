import 'dart:async';

import 'package:drift/drift.dart';

import '../../domain/entities/named_entry.dart';

/// 临时表只在当前连接可见，与原写入一起提交或回滚。
void createDirectoryEdits(Batch batch) {
  batch.customStatement(
    'CREATE TEMP TABLE directory_edits (source TEXT, slot INTEGER, revision INTEGER, '
    'entry_id TEXT, PRIMARY KEY (source, slot)) WITHOUT ROWID',
  );
  // 保存侧栏、窗口状态等设置也会改变连接的 total_changes()。
  // 仅扣除新增或更新设置和更新计数器的两行，不读取或记录设置内容。
  // DELETE 也可能来自 REPLACE 的隐式删除，不能假设它计入 total_changes()。
  batch.customStatement('CREATE TEMP TABLE settings_updates AS SELECT 0 AS n');
  for (final event in ['INSERT', 'UPDATE']) {
    batch.customStatement(
      'CREATE TEMP TRIGGER settings_$event AFTER $event ON main.app_settings '
      'BEGIN UPDATE settings_updates SET n = n + 2; END',
    );
  }
}

const _writes = 'total_changes() - (SELECT n FROM temp.settings_updates)';

extension DirectoryEditBatch on Batch {
  // 紧跟同一批次的单行写入。只记录成功写入的主键，每张表最多保留 16 条。
  void directoryEdit(
    TableInfo<Table, Object?> table,
    String id, [
    int slot = 0,
  ]) {
    if (slot >= 16) return;
    customStatement(
      'INSERT OR REPLACE INTO temp.directory_edits '
      'SELECT ?, ?, $_writes + 1, ? WHERE changes() = 1',
      [table.actualTableName, slot, id],
    );
  }
}

/// Drift 仍合并事务通知。变更序号和对应行在同一条查询内读取。
Stream<List<T>> watchDirectory<D extends Object, T extends NamedEntry>(
  GeneratedDatabase db,
  TableInfo<Table, D> table,
  Future<List<T>> Function() readAll,
  T? Function(D) decode,
) {
  final name = table.actualTableName;
  final updates = db
      .customSelect(
        'SELECT data_version, $_writes AS writes, e.revision, t.* '
        'FROM pragma_data_version LEFT JOIN temp.directory_edits e ON e.source = ? '
        'LEFT JOIN $name t ON t.id = e.entry_id ORDER BY e.revision DESC',
        variables: [Variable(name)],
        readsFrom: {table},
      )
      .watch();
  // 每位监听者有独立游标，晚加入和重新订阅都要先拿当前全量数据。
  return Stream.multi((sink) {
    List<T>? cached;
    int? version;
    var writes = 0;

    Future<List<T>> refresh(List<QueryRow> rows) async {
      final last = cached;
      cached = null;
      final previous = version;
      final since = writes;
      version = rows.first.read<int>('data_version');
      writes = rows.first.read<int>('writes');
      if (last == null ||
          version != previous ||
          writes <= since ||
          writes - since > 2 * rows.length) {
        return cached = await readAll();
      }
      // 每个主键对应一次数据写入和一次临时表写入。缺号表示漏掉了更新、
      // 回滚、其他写入或超出记录上限，此时必须重读。
      var cursor = writes;
      for (final row in rows) {
        if (cursor == since) break;
        final id = row.readNullable<String>('id');
        if (id == null || row.read<int>('revision') != cursor) break;
        final next = decode(await table.map(row.data));
        final index = last.indexWhere((item) => item.id == id);
        // 新增、移出当前组或重新启用时需要恢复原查询的行序。
        if ((next == null) != (index < 0)) break;
        if (next != null) last[index] = next;
        cursor -= 2;
      }
      return cached = cursor == since ? last : await readAll();
    }

    // 刷新过程中也暂停 Drift 的监听，避免在消费者暂停时积压全量快照。
    late final StreamSubscription<List<QueryRow>> sub;
    sub = updates.listen(
      (rows) {
        sub.pause(
          refresh(rows).then<void>(
            (entries) => sink.addSync(entries.toList()),
            onError: sink.addErrorSync,
          ),
        );
      },
      onError: sink.addErrorSync,
      onDone: sink.closeSync,
    );
    sink
      ..onPause = sub.pause
      ..onResume = sub.resume
      ..onCancel = sub.cancel;
  }, isBroadcast: true);
}
