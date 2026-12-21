import 'dart:async';

import 'package:get/get.dart';

import '../../domain/ssh/ssh_engine.dart';

/// 同一次采样的计数、列表和操作反馈共享结果，只保留最近一组条件。
class PanelFilter<T> {
  List<T>? _source;
  Object? _options;
  String _term = '';
  List<T> _result = const [];

  List<T> select(
    List<T> rows,
    String term,
    bool Function(T)? matches, {
    Object? options,
    Comparator<T>? compare,
    bool incremental = true,
  }) {
    final same = identical(rows, _source) && options == _options;
    if (same && term == _term) return _result;
    // 子串搜索追加字符只会缩小结果，已有的排序也仍然有效。
    final refine = same && incremental && term.startsWith(_term);
    final candidates = refine ? _result : rows;
    final found = matches == null ? candidates : candidates.where(matches);
    if (compare != null && !refine) {
      _result = List.unmodifiable(found.toList()..sort(compare));
    } else {
      _result = List.unmodifiable(found);
    }
    _source = rows;
    _options = options;
    _term = term;
    return _result;
  }

  void clear() {
    _source = null;
    _result = const [];
  }
}

/// 只保留最后一次筛选。晚到的结果不能覆盖新查询、刷新后的采样或已关闭面板。
class PanelSearch<T> {
  final _rows = Rxn<List<T>>();
  final _pending = false.obs;
  int _generation = 0;
  Future<void>? _running;
  Future<void> Function()? _queued;

  Future<void> get ready => _running ?? Future<void>.value();
  bool get pending => _pending.value;
  List<T> get rows => _rows.value ?? const [];

  void update(
    Future<List<T>> Function()? search,
    void Function(Object) onError,
  ) {
    final generation = ++_generation;
    _rows.value = null;
    _pending.value = search != null;
    if (search == null) {
      _queued = null;
      return;
    }
    // 一次在途、一次候选。快速输入或采样替换不会让旧的原生表排队等待释放。
    _queued = () async {
      try {
        final rows = await search();
        if (generation == _generation) _rows.value = rows;
      } on Object catch (error) {
        if (generation == _generation) onError(error);
      } finally {
        if (generation == _generation) _pending.value = false;
      }
    };
    _running ??= Future<void>.microtask(_drain);
  }

  Future<void> _drain() async {
    try {
      while (_queued != null) {
        final next = _queued!;
        _queued = null;
        await next();
      }
    } finally {
      _running = null;
    }
  }

  void dispose() {
    _generation++;
    _queued = null;
  }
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
abstract class PollingController<T> extends AutoRefreshController {
  PollingController({this.interval = const Duration(seconds: 3)});

  final Duration interval;
  @override
  final loading = false.obs;
  @override
  final updatedAt = Rxn<DateTime>();
  final error = RxnString();
  Timer? _timer;
  T? _previous;
  bool _enabled = false;
  bool _disposed = false;
  bool _inFlight = false;
  bool _manualQueued = false;
  int _generation = 0;

  bool get disposed => _disposed;
  bool get enabled => _enabled && !_disposed;
  int get refreshGeneration => _generation;
  T? get previousSample => _previous;

  Future<T> readSample();
  void applySample(T sample, T? previous);
  String failureMessage(Object cause);
  bool get canRetry;
  bool get queueManual => true;
  Duration nextDelay(Duration elapsed) => interval;

  @override
  void setEnabled(bool enabled) {
    if (_disposed || enabled == _enabled) return;
    _enabled = enabled;
    _generation++;
    _previous = null;
    _timer?.cancel();
    loading.value = false;
    if (enabled) unawaited(refreshPanel(automatic: !_manualQueued));
  }

  @override
  void setAutoRefreshPaused(bool paused) {
    if (_disposed || autoRefreshPaused.value == paused) return;
    autoRefreshPaused.value = paused;
    _timer?.cancel();
    if (!paused) unawaited(refreshPanel(automatic: true));
  }

  Future<void> refreshAfterAction() async {
    if (enabled) {
      await refreshPanel();
    } else if (!disposed) {
      _manualQueued = true;
    }
  }

  @override
  Future<void> refreshPanel({bool automatic = false}) async {
    if (!enabled || (automatic && autoRefreshPaused.value)) return;
    if (_inFlight) {
      if (!automatic && queueManual) _manualQueued = true;
      return;
    }
    _timer?.cancel();
    _inFlight = true;
    _manualQueued = false;
    final elapsed = Stopwatch()..start();
    final request = _generation;
    bool current() =>
        enabled &&
        request == _generation &&
        !(automatic && autoRefreshPaused.value);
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
      _inFlight = false;
      if (enabled) {
        loading.value = false;
        final manual = _manualQueued;
        if (manual || (!autoRefreshPaused.value && canRetry)) {
          _timer = Timer(
            manual || request != _generation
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
    _disposed = true;
    _generation++;
    _previous = null;
    _timer?.cancel();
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
