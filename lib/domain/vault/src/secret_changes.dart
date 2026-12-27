import '../secret_store.dart';

/// 一次元数据提交对应一次密文变更。回滚必须覆盖整笔数据库事务，
/// 包括事务回调已经成功、最终提交却失败的情况。
class SecretChanges(final SecretStore _store) {
  Map<String, String?>? _undo;

  Future<void> _write(String ref, String? value) =>
      value == null ? _store.delete(ref) : _store.put(ref, value);

  Future<void> apply(
    Map<String, String?> changes, {
    bool skipUnchanged = false,
  }) async {
    if (_store case final BatchSecretStore batch) {
      final previous = await batch.replaceMany(changes);
      if (changes.isNotEmpty) _undo = previous;
      return;
    }
    // 先读完再写。即使某次写入抛出异常，存储也可能已被修改。
    final previous = {
      for (final ref in changes.keys) ref: await _store.read(ref),
    };
    final undo = _undo = <String, String?>{};
    for (final MapEntry(:key, :value) in changes.entries) {
      if (skipUnchanged && previous[key] == value) continue;
      undo[key] = previous[key];
      await _write(key, value);
    }
  }

  Future<bool> restore() async {
    final undo = _undo;
    if (undo == null) return true;
    if (_store case final BatchSecretStore batch) {
      try {
        await batch.replaceMany(undo);
        return true;
      } on Object {
        return false;
      }
    }
    var restored = true;
    for (final ref in undo.keys.toList().reversed) {
      try {
        await _write(ref, undo[ref]);
      } on Object {
        restored = false;
      }
    }
    return restored;
  }
}
