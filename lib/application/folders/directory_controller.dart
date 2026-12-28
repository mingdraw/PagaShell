import 'dart:async';
import 'dart:collection';

import 'package:collection/collection.dart' show IdentityEquality, ListEquality;
import 'package:flutter/foundation.dart' show mustCallSuper, protected;
import 'package:get/get.dart';

import '../../domain/entities/named_entry.dart';

/// 在目录内容发生变化时丢弃索引，按需创建。相同 ID 的替换也必须生效。
abstract class DirectoryController<T extends NamedEntry>(
  final Stream<List<T>> Function() _watchAll,
) extends GetxController {
  final RxList<T> entries = <T>[].obs;
  StreamSubscription<List<T>>? _subscription;
  StreamSubscription<List<T>>? _changes;
  List<T>? _sorted;
  Map<String, T>? _byId;

  @protected
  Stream<List<T>> watchEntries() => _watchAll();

  @override
  void onInit() {
    super.onInit();
    // 服务和网关共表，只跳过每一项都复用原对象的通知。同 ID 改名也要刷新。
    const same = ListEquality<Object>(IdentityEquality());
    var first = true;
    _subscription = watchEntries().listen((items) {
      if (first || !same.equals(entries, items)) entries.assignAll(items);
      first = false;
    });
  }

  @protected
  void observeEntries() {
    // 缓存命中时也需要让 Obx 订阅列表。
    entries.length;
    _changes ??= entries.listen((_) => clearEntryCaches());
  }

  @protected
  @mustCallSuper
  void clearEntryCaches() {
    _sorted = null;
    _byId = null;
  }

  List<T> get sorted {
    observeEntries();
    return _sorted ??= UnmodifiableListView(
      entries.toList()..sort((a, b) => a.name.compareTo(b.name)),
    );
  }

  Map<String, T> get entriesById {
    observeEntries();
    return _byId ??= UnmodifiableMapView({
      for (final item in entries) item.id: item,
    });
  }

  T? byId(String? id) => id == null ? null : entriesById[id];

  @override
  void onClose() {
    unawaited(_subscription?.cancel());
    unawaited(_changes?.cancel());
    _changes = null;
    clearEntryCaches();
    super.onClose();
  }
}
