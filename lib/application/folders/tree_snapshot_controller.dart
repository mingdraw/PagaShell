import 'dart:async';

import 'package:get/get.dart';

import '../../domain/entities/tree_item.dart';

abstract interface class TreeMover<I extends TreeItem> {
  bool canMove(I item, TreePlacement<I> placement);
  Future<void> move(I item, TreePlacement<I> placement);
}

/// 目录或内容发生变化时让树和搜索索引同时失效。实体相等只比较 ID，
/// 因此不能用列表相等判断同一 ID 的名称、标签或连接信息是否变化。
abstract class TreeSnapshotController<S extends Object> extends GetxController {
  TreeSnapshotController(this._folders, this._entries);

  final RxList<Object> _folders;
  final RxList<Object> _entries;
  S? _snapshot;
  List<StreamSubscription<Object?>>? _watchers;

  S buildSnapshot();

  S get snapshot {
    // 即使缓存命中，也要让当前 Obx 订阅两个列表。
    _folders.length;
    _entries.length;
    _watchers ??= [
      _folders.listen((_) => _snapshot = null),
      _entries.listen((_) => _snapshot = null),
    ];
    return _snapshot ??= buildSnapshot();
  }

  @override
  void onClose() {
    for (final watcher in _watchers ?? const <StreamSubscription<Object?>>[]) {
      unawaited(watcher.cancel());
    }
    _watchers = null;
    _snapshot = null;
    super.onClose();
  }
}
