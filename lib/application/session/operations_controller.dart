import 'dart:async';

import 'package:get/get.dart';

import '../../domain/ssh/ssh_engine.dart';
import 'src/refresh_cycle.dart';

/// 同一次采样的计数、列表和操作反馈共享结果，只保留最近一组条件。
class PanelFilter<T> {
  ({List<T> source, Object? options, String term, List<T> result})? _last;

  List<T> select(
    List<T> rows,
    String term,
    bool Function(T)? matches, {
    Object? options,
    Comparator<T>? compare,
    bool incremental = true,
  }) {
    final last = _last;
    final same =
        last != null && identical(rows, last.source) && options == last.options;
    if (same && term == last.term) return last.result;
    // 子串搜索追加字符只会缩小结果，已有的排序也仍然有效。
    final refine = same && incremental && term.startsWith(last.term);
    final candidates = refine ? last.result : rows;
    final found = matches == null ? candidates : candidates.where(matches);
    final result = List<T>.unmodifiable(
      compare != null && !refine ? (found.toList()..sort(compare)) : found,
    );
    _last = (source: rows, options: options, term: term, result: result);
    return result;
  }

  void clear() => _last = null;
}

/// 只保留最后一次筛选。晚到的结果不能覆盖新查询、刷新后的采样或已关闭面板。
class PanelSearch<T> {
  // null 只表示搜索中，空结果和未筛选均为已完成。
  final _rows = Rxn<List<T>>(const []);
  Future<void>? _running;
  Future<void> Function()? _latest;

  Future<void> get ready => _running ?? Future<void>.value();
  bool get pending => _rows.value == null;
  List<T> get rows => _rows.value ?? const [];

  void update(
    Future<List<T>> Function()? search,
    void Function(Object) onError,
  ) {
    if (search == null) {
      _latest = null;
      _rows.value = const [];
      return;
    }
    // 一次在途、一次候选。每次提交有独立身份，即使传入相同的回调。
    late final Future<void> Function() request;
    request = () async {
      try {
        final rows = await search();
        if (identical(_latest, request)) _rows.value = rows;
      } on Object catch (error) {
        if (identical(_latest, request)) onError(error);
      } finally {
        if (identical(_latest, request)) {
          _latest = null;
          _rows.value ??= const [];
        }
      }
    };
    _latest = request;
    _rows.value = null;
    _running ??= Future<void>.microtask(_drain);
  }

  Future<void> _drain() async {
    try {
      while (_latest != null) {
        await _latest!();
      }
    } finally {
      _running = null;
    }
  }

  void dispose() => _latest = null;
}

class PanelRows<T> extends RxList<T> {
  final _filter = PanelFilter<T>();

  List<T> get currentRows => value;

  List<T> filtered(
    String term,
    bool Function(T)? matches, {
    Object? options,
    Comparator<T>? compare,
  }) => _filter.select(
    value, // 命中时也让每个 Obx 独立订阅。
    term,
    matches,
    options: options,
    compare: compare,
  );

  @override
  void refresh() {
    // 下标替换、添加等就地操作不会改变列表引用。
    _filter.clear();
    super.refresh();
  }
}

abstract class OperationsController extends GetxController {
  void setEnabled(bool enabled);
  RxBool get loading;
  Rxn<DateTime> get updatedAt;
  bool get busy => false;
  Future<void> refreshPanel();
}

abstract class AutoRefreshController extends OperationsController {
  final autoRefreshPaused = false.obs;
  void setAutoRefreshPaused(bool paused);
}

/// 每个可见面板最多有一次采样在途。隐藏后再次显示时丢弃旧响应和差分基线。
abstract class PollingController<T>({
  final Duration interval = const Duration(seconds: 3),
}) extends AutoRefreshController {
  @override
  final loading = false.obs;
  @override
  final updatedAt = Rxn<DateTime>();
  final error = RxnString();
  final _refresh = RefreshCycle();
  T? _previous;

  bool get disposed => _refresh.disposed;
  bool get enabled => _refresh.enabled;
  int get refreshGeneration => _refresh.generation;
  T? get previousSample => _previous;

  Future<T> readSample();
  void applySample(T sample, T? previous);
  String failureMessage(Object cause);
  bool get canRetry;
  bool get queueManual => true;
  Duration nextDelay(Duration elapsed) => interval;

  @override
  void setEnabled(bool enabled) {
    if (!_refresh.setEnabled(enabled)) return;
    _previous = null;
    loading.value = false;
    if (enabled) unawaited(refreshPanel(automatic: !_refresh.manual));
  }

  @override
  void setAutoRefreshPaused(bool paused) {
    if (disposed || autoRefreshPaused.value == paused) return;
    autoRefreshPaused.value = paused;
    _refresh.timer?.cancel();
    if (!paused) unawaited(refreshPanel(automatic: true));
  }

  Future<void> refreshAfterAction() async {
    if (enabled) {
      await refreshPanel();
    } else if (!disposed) {
      _refresh.next = RefreshRequest.manual;
    }
  }

  @override
  Future<void> refreshPanel({bool automatic = false}) async {
    if (!enabled || (automatic && autoRefreshPaused.value)) return;
    final request = _refresh.begin(
      !automatic && _refresh.running && queueManual
          ? RefreshRequest.manual
          : null,
    );
    if (request == null) return;
    final elapsed = Stopwatch()..start();
    bool current() =>
        _refresh.current(request) && !(automatic && autoRefreshPaused.value);
    loading.value = true;
    try {
      final sample = await readSample();
      if (!current()) return;
      applySample(sample, _previous);
      _previous = sample;
      updatedAt.value = DateTime.now();
      error.value = null;
    } on Object catch (e) {
      if (!current()) return;
      error.value = e is SshEngineException ? e.message : failureMessage(e);
      _previous = null;
    } finally {
      _refresh.running = false;
      if (enabled) {
        loading.value = false;
        final manual = _refresh.manual;
        if (manual || (!autoRefreshPaused.value && canRetry)) {
          _refresh.timer = Timer(
            manual || request != refreshGeneration
                ? Duration.zero
                : nextDelay(elapsed.elapsed),
            () => unawaited(refreshPanel(automatic: !manual)),
          );
        }
      }
    }
  }

  @override
  void onClose() {
    _refresh.dispose();
    _previous = null;
    super.onClose();
  }
}

mixin OperationsListController on OperationsController {
  final query = ''.obs;
  final actionError = RxnString();
  final notice = RxnString();
  Timer? _feedbackTimer;

  void clearActionFeedback() {
    _feedbackTimer?.cancel();
    notice.value = null;
    actionError.value = null;
  }

  void expireActionFeedback() {
    _feedbackTimer?.cancel();
    _feedbackTimer = Timer(const Duration(seconds: 8), clearActionFeedback);
  }

  @override
  void onClose() {
    _feedbackTimer?.cancel();
    super.onClose();
  }
}
