import 'dart:convert';
import 'dart:isolate';

import '../../domain/ai/agent_call_log.dart';
import '../../src/rust/api/workbench.dart' as native;

class RustAgentCallLog implements AgentCallLog {
  const RustAgentCallLog();

  @override
  Future<List<CallSample>> read() async {
    final rows = jsonDecode(await native.workbenchAgentHistory()) as List;
    final history = <CallSample>[];
    for (final row in rows) {
      if (row case {
        'timestampMs': final int timestamp,
        'durationMs': final int duration,
        'status': final String status,
      }) {
        final outcome = switch (status) {
          'success' => CallOutcome.success,
          'failed' => CallOutcome.failed,
          'cancelled' => CallOutcome.cancelled,
          _ => null,
        };
        if (outcome == null ||
            duration < 0 ||
            timestamp < 0 ||
            timestamp > 8640000000000000) {
          continue;
        }
        history.add((
          timestamp: DateTime.fromMillisecondsSinceEpoch(timestamp),
          durationMs: duration,
          outcome: outcome,
        ));
      }
    }
    return history;
  }

  @override
  Future<void> append(CallSample sample, AgentCallTrace trace) async {
    final record = await Isolate.run(() => trace.encode(sample));
    await native.workbenchRecordAgentCall(record: record);
  }
}
