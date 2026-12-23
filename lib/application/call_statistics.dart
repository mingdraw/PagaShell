import 'dart:math' as math;

import 'package:get/get.dart';

import '../domain/ai/agent_call_log.dart';
import '../domain/mcp/mcp_models.dart';
import 'mcp/mcp_server_controller.dart';

export '../domain/ai/agent_call_log.dart';

/// 成功率和平均耗时的分母都包括失败、取消和拒绝的调用。
class CallSummary {
  static const int heatLevels = 4;

  CallSummary(this.samples) {
    var successes = 0, failures = 0, total = 0, peak = 0;
    var minLog = double.infinity, maxLog = double.negativeInfinity;
    for (final sample in samples) {
      if (sample.outcome == CallOutcome.success) {
        successes++;
        final logged = math.log(math.max(0, sample.durationMs) + 1);
        if (logged < minLog) minLog = logged;
        if (logged > maxLog) maxLog = logged;
      }
      if (sample.outcome == CallOutcome.failed) failures++;
      total += sample.durationMs;
      if (sample.durationMs > peak) peak = sample.durationMs;
    }
    success = successes;
    failed = failures;
    other = samples.length - successes - failures;
    peakMs = peak;
    averageMs = samples.isEmpty ? null : (total / samples.length).round();
    if (successes == 0) {
      _minSuccessLog = 0.0;
      _maxSuccessLog = 0.0;
    } else {
      _minSuccessLog = minLog;
      _maxSuccessLog = maxLog;
    }
  }

  final List<CallSample> samples;
  late final int success;
  late final int failed;
  late final int other;
  late final int peakMs;
  late final int? averageMs;
  late final double _minSuccessLog;
  late final double _maxSuccessLog;

  /// 将成功调用的对数耗时映射到 0..heatLevels-1，均匀或单条样本返回中等偏强档位。
  int latencyLevel(int durationMs) {
    final span = _maxSuccessLog - _minSuccessLog;
    if (span < 0.15) return 2;
    final t = ((math.log(math.max(0, durationMs) + 1) - _minSuccessLog) / span)
        .clamp(0.0, 1.0);
    return math.min(heatLevels - 1, (t * heatLevels).floor());
  }
}

/// 工作区只持有最近的统计摘要，完整日志由存储层分开滚动保存。
class CallStatistics {
  CallStatistics(this._mcp, {this._agentLog}) {
    _pending = _restore();
  }

  static const limit = McpServerController.maxAuditEntries;
  final McpServerController _mcp;
  final AgentCallLog? _agentLog;
  late Future<void> _pending;
  final _agent = Rx<List<CallSample>>(const []);

  List<CallSample> get agent => _agent.value;

  Future<void> _restore() async {
    final log = _agentLog;
    if (log == null) return;
    try {
      final previous = await log.read();
      // Calls completed during startup are already visible but not on disk yet.
      _agent.value = List.unmodifiable([...agent, ...previous].take(limit));
    } on Object {
      // A missing or unreadable history must not prevent later writes.
    }
  }

  void recordAgent(CallSample sample, [AgentCallTrace? trace]) {
    _agent.value = List.unmodifiable([sample, ...agent.take(limit - 1)]);
    final log = _agentLog;
    if (log == null || trace == null) return;
    _pending = _pending.then((_) async {
      try {
        await log.append(sample, trace);
      } on Object {
        // Keep the live sample and allow the next write to proceed.
      }
    });
  }

  Future<void> flush() => _pending;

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
