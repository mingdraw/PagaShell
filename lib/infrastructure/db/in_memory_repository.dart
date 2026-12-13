import 'dart:async';

import 'package:flutter/foundation.dart' show protected;

import '../../domain/entities/named_entry.dart';

/// 主机、凭证和文件夹内存仓库共用的按 ID 存取及不可变快照。
abstract class InMemoryRepository<T extends NamedEntry> {
  final _items = <String, T>{};
  final _changes = StreamController<List<T>>.broadcast();

  @protected
  Iterable<T> get values => _items.values;

  Stream<List<T>> watchAll() async* {
    yield List.unmodifiable(values);
    yield* _changes.stream;
  }

  Future<List<T>> getAll() async => List.unmodifiable(values);
  Future<T?> getById(String id) async => _items[id];

  @protected
  void storeAll(Iterable<T> items) {
    for (final item in items) {
      _items[item.id] = item;
    }
    _notify();
  }

  Future<void> remove(String id) async {
    _items.remove(id);
    _notify();
  }

  void _notify() {
    if (_changes.hasListener) _changes.add(List.unmodifiable(values));
  }

  void dispose() => _changes.close();
}

/// 内存替身串行处理写入，避免并发新增取到相同的末尾位置。
mixin InMemoryTreeTransactions {
  Future<void>? _pending;

  Future<T> transaction<T>(Future<T> Function() action) {
    final result = _pending?.then((_) => action()) ?? Future<T>.sync(action);
    _pending = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }
}
