import 'dart:async';

import 'package:get/get.dart';

import '../../domain/ssh/crontab.dart';
import '../../domain/ssh/ssh_engine.dart';
import 'operations_controller.dart';

/// Read only on opening the tool or on request. No polling of user crontabs.
class CrontabController extends OperationsController
    with OperationsListController {
  CrontabController(this.source, {required this.endpoint});

  // Separate tabs can point to the same account. Do not let two local
  // writers both pass the remote snapshot check before either installs.
  static final _writers = <(String, String)>{};
  final String endpoint;
  final CrontabSource source;
  final snapshot = Rxn<CrontabSnapshot>();
  final _filter = PanelFilter<CronJob>();
  final error = RxnString();
  @override
  final loading = false.obs;
  @override
  final updatedAt = Rxn<DateTime>();
  final _saving = false.obs;
  bool _enabled = false;
  bool _disposed = false;
  bool _refreshPending = false;
  int _generation = 0;

  @override
  bool get busy => _saving.value;

  bool get canEdit =>
      // A retained panel can first build while hidden. Keep its create
      // button subscribed to the first snapshot even in that state.
      snapshot.value != null &&
      !_disposed &&
      _enabled &&
      !busy &&
      !loading.value &&
      error.value == null;

  List<CronJob> get visibleJobs {
    final jobs = snapshot.value?.jobs ?? const [];
    final term = query.value.trim().toLowerCase();
    if (term.isEmpty) {
      _filter.clear();
      return jobs;
    }
    return _filter.select(
      jobs,
      term,
      (job) =>
          job.expression.toLowerCase().contains(term) ||
          job.command.toLowerCase().contains(term),
    );
  }

  DateTime get serverNow => snapshot.value!.serverTime.add(
    DateTime.now().difference(updatedAt.value!),
  );

  @override
  void setEnabled(bool enabled) {
    if (_disposed || enabled == _enabled) return;
    _enabled = enabled;
    _generation++;
    if (!enabled) return;
    if (loading.value || busy) {
      _refreshPending = true;
    } else {
      unawaited(refreshPanel());
    }
  }

  void _accept(CrontabSnapshot table) {
    updatedAt.value = DateTime.now();
    snapshot.value = table;
    error.value = null;
  }

  void _drain() {
    if (!_disposed && _enabled && _refreshPending) unawaited(refreshPanel());
  }

  @override
  Future<void> refreshPanel() async {
    if (_disposed || !_enabled || loading.value || busy) return;
    _refreshPending = false;
    final generation = _generation;
    loading.value = true;
    clearActionFeedback();
    try {
      final result = await source.readCrontab();
      if (generation == _generation) _accept(result);
    } on Object catch (cause) {
      if (generation == _generation) {
        error.value = cause is SshEngineException
            ? cause.message
            : '无法读取定时任务，请检查连接和 crontab 权限';
      }
    } finally {
      if (!_disposed) loading.value = false;
      _drain();
    }
  }

  Future<void> save(CrontabSnapshot base, String content) async {
    if (!canEdit ||
        snapshot.value?.content != base.content ||
        snapshot.value?.login != base.login) {
      throw const SshEngineException('定时任务列表已失效，请刷新后重试');
    }
    if (content == base.content) return;
    final account = (endpoint.toLowerCase(), base.login);
    if (!_writers.add(account)) {
      throw const SshEngineException('其他窗口正在保存此用户的定时任务，请稍后刷新');
    }
    _saving.value = true;
    clearActionFeedback();
    try {
      final result = await source.writeCrontab(
        expected: base.content,
        content: content,
      );
      if (_disposed) return;
      _accept(result);
      notice.value = '定时任务已更新';
      expireActionFeedback();
    } on SshEngineException catch (cause) {
      if (!_disposed &&
          (cause.message == '远端定时任务已变更，请刷新后重新编辑' ||
              cause.message == '定时任务保存结果未确认，请刷新后核对')) {
        error.value = cause.message;
      }
      rethrow;
    } on Object {
      const unknown = '定时任务保存结果未确认，请刷新后核对';
      if (!_disposed) error.value = unknown;
      throw const SshEngineException(unknown);
    } finally {
      _writers.remove(account);
      if (!_disposed) _saving.value = false;
      _drain();
    }
  }

  @override
  void onClose() {
    _disposed = true;
    _generation++;
    super.onClose();
  }
}
