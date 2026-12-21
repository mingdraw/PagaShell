import 'package:get/get.dart';

import '../../domain/ssh/process_manager.dart';
import '../../domain/ssh/ssh_engine.dart';
import 'operations_controller.dart';

/// 采样与结束操作使用后台连接；隐藏面板时停止采样，保留排序、筛选和上次数据。
class ProcessManagerController extends PollingController<ProcessSnapshot>
    with OperationsListController {
  ProcessManagerController({required this.source, super.interval}) {
    _worker = everAll([query, sort], (_) => _updateSearch());
  }

  final ProcessManagerSource source;
  final processes = PanelRows<ProcessUsage>();
  IndexedProcessSnapshot? _indexed;
  final search = PanelSearch<ProcessUsage>();
  late final Worker _worker;
  final Rx<ProcessSort> sort = ProcessSort.memory.obs;
  final RxSet<String> terminating = <String>{}.obs;

  @override
  bool get canRetry => error.value != '进程管理仅支持 Linux 和 macOS';
  @override
  String failureMessage(Object cause) => '无法读取进程列表，请重试';
  @override
  Future<ProcessSnapshot> readSample() =>
      source.readProcesses(previous: previousSample);
  @override
  void applySample(ProcessSnapshot sample, ProcessSnapshot? previous) {
    _indexed = sample is IndexedProcessSnapshot ? sample : null;
    processes.value =
        _indexed?.rows() ??
        [
          for (final process in sample.processes)
            ProcessUsage(
              process: process,
              cpuPercent: process.cpuPercent,
              memoryPercent: sample.memoryTotal > 0
                  ? process.memoryBytes / sample.memoryTotal * 100
                  : 0,
            ),
        ];
    _updateSearch();
  }

  void _updateSearch() {
    final snapshot = _indexed;
    final term = query.value.trim();
    final order = sort.value;
    search.update(
      snapshot == null || term.isEmpty
          ? null
          : () => snapshot.search(order, term),
      (cause) => error.value = failureMessage(cause),
    );
  }

  @override
  void onClose() {
    _worker.dispose();
    search.dispose();
    super.onClose();
  }

  Future<void> refreshProcesses({bool automatic = false}) =>
      refreshPanel(automatic: automatic);

  List<ProcessUsage> get visibleProcesses {
    final term = query.value.trim().toLowerCase();
    final order = sort.value;
    // 每个 Obx 都要独立订阅表的替换。
    final rows = processes.currentRows;
    if (_indexed case final snapshot? when identical(rows, snapshot.rows())) {
      return term.isEmpty ? snapshot.rows(order: order) : search.rows;
    }
    return processes.filtered(
      term,
      term.isEmpty
          ? null
          : (usage) {
              final p = usage.process;
              return p.name.toLowerCase().contains(term) ||
                  p.user.toLowerCase().contains(term) ||
                  '${p.pid}'.contains(term);
            },
      options: order,
      compare: (a, b) {
        final compared = order == ProcessSort.cpu
            ? b.cpuPercent.compareTo(a.cpuPercent)
            : b.process.memoryBytes.compareTo(a.process.memoryBytes);
        return compared != 0
            ? compared
            : a.process.pid.compareTo(b.process.pid);
      },
    );
  }

  Future<ProcessDetails> readDetails(
    RemoteProcess process, {
    bool fromInspector = false,
  }) async {
    if (disposed || (!enabled && !fromInspector)) {
      throw const SshEngineException('进程管理连接已关闭');
    }
    final generation = refreshGeneration;
    final details = await source.readProcessDetails(process);
    if (disposed ||
        (!fromInspector && (!enabled || generation != refreshGeneration))) {
      throw const SshEngineException('进程管理连接已关闭');
    }
    if (details.process.identity != process.identity) {
      throw const SshEngineException('进程已变化，请刷新后重试');
    }
    return details;
  }

  Future<bool> terminate(RemoteProcess process) async {
    if (!enabled ||
        !process.canTerminate ||
        terminating.contains(process.identity)) {
      return false;
    }
    terminating.add(process.identity);
    clearActionFeedback();
    try {
      await source.terminateProcess(process);
      if (disposed) return false;
      notice.value = '已发送结束请求';
      expireActionFeedback();
      await refreshAfterAction();
      return true;
    } on Object catch (e) {
      if (!disposed) {
        actionError.value = e is SshEngineException ? e.message : '结束进程失败，请重试';
        expireActionFeedback();
      }
      return false;
    } finally {
      if (!disposed) terminating.remove(process.identity);
    }
  }
}
