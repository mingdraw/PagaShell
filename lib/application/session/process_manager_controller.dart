import 'package:get/get.dart';

import '../../domain/ssh/process_manager.dart';
import '../../domain/ssh/ssh_engine.dart';
import 'operations_controller.dart';

/// 采样与结束操作使用后台连接；隐藏面板时停止采样，保留排序、筛选和上次数据。
class ProcessManagerController extends PollingController<ProcessSnapshot>
    with OperationsListController {
  ProcessManagerController({required this.source, super.interval});

  final ProcessManagerSource source;
  final processes = PanelRows<ProcessUsage>();
  final Rx<ProcessSort> sort = ProcessSort.memory.obs;
  final RxSet<String> terminating = <String>{}.obs;

  @override
  bool get canRetry => error.value != '进程管理仅支持 Linux 和 macOS';
  @override
  String failureMessage(Object cause) => '无法读取进程列表，请重试';
  @override
  Future<ProcessSnapshot> readSample() => source.readProcesses();
  @override
  void applySample(ProcessSnapshot sample, ProcessSnapshot? previous) {
    processes.value = ProcessUsage.fromSamples(sample, previous);
  }

  Future<void> refreshProcesses({bool automatic = false}) =>
      refreshPanel(automatic: automatic);

  List<ProcessUsage> get visibleProcesses {
    final term = query.value.trim().toLowerCase();
    final order = sort.value;
    return processes.filtered(
      (term, order),
      (rows) =>
          rows.where((usage) {
            final p = usage.process;
            return term.isEmpty ||
                p.name.toLowerCase().contains(term) ||
                p.user.toLowerCase().contains(term) ||
                '${p.pid}'.contains(term);
          }).toList()..sort((a, b) {
            final compared = order == ProcessSort.cpu
                ? b.cpuPercent.compareTo(a.cpuPercent)
                : b.process.memoryBytes.compareTo(a.process.memoryBytes);
            return compared != 0
                ? compared
                : a.process.pid.compareTo(b.process.pid);
          }),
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
