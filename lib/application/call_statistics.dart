import 'package:get/get.dart';

import '../domain/mcp/mcp_models.dart';
import 'mcp/mcp_server_controller.dart';

enum CallOutcome { success, failed, cancelled, denied }

typedef CallSample = ({
  DateTime timestamp,
  int durationMs,
  CallOutcome outcome,
});

/// 成功率和平均耗时的分母都包括失败、取消和拒绝的调用。
class CallSummary {
  CallSummary(this.samples) {
    var successes = 0, failures = 0, total = 0, peak = 0;
    for (final sample in samples) {
      if (sample.outcome == CallOutcome.success) successes++;
      if (sample.outcome == CallOutcome.failed) failures++;
      total += sample.durationMs;
      if (sample.durationMs > peak) peak = sample.durationMs;
    }
    success = successes;
    failed = failures;
    peakMs = peak;
    averageMs = samples.isEmpty ? null : (total / samples.length).round();
  }

  final List<CallSample> samples;
  late final int success;
  late final int failed;
  late final int peakMs;
  late final int? averageMs;
}

/// 两个来源分别按结束时间从新到旧展示。只保留计时和结果，不保存会话内容。
class CallStatistics {
  CallStatistics(this._mcp);

  static const limit = McpServerController.maxAuditEntries;
  final McpServerController _mcp;
  final _agent = Rx<List<CallSample>>(const []);

  List<CallSample> get agent => _agent.value;

  void recordAgent(CallSample sample) {
    _agent.value = List.unmodifiable([sample, ...agent.take(limit - 1)]);
  }

  // 直接投影当前审计窗口，清空、重连或重放快照时不会重复累计。
  List<CallSample> get mcp => [
    for (final entry in _mcp.auditLogs.take(limit))
      (
        timestamp: entry.timestamp,
        durationMs: entry.durationMs,
        outcome: switch (entry.status) {
          McpAuditStatus.success => CallOutcome.success,
          McpAuditStatus.error => CallOutcome.failed,
          McpAuditStatus.denied => CallOutcome.denied,
        },
      ),
  ];
}
