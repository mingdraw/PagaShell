import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/application/call_statistics.dart';

void main() {
  final timestamp = DateTime(2026, 12, 23, 10, 0);

  CallSample sample(
    int durationMs, [
    CallOutcome outcome = CallOutcome.success,
  ]) => (timestamp: timestamp, durationMs: durationMs, outcome: outcome);

  group('CallSummary', () {
    test('汇总成功、失败、其他结果与均值峰值', () {
      final summary = CallSummary([
        sample(100, CallOutcome.success),
        sample(200, CallOutcome.failed),
        sample(0, CallOutcome.denied),
        sample(300, CallOutcome.cancelled),
      ]);

      expect(summary.success, 1);
      expect(summary.failed, 1);
      expect(summary.other, 2);
      expect(summary.peakMs, 300);
      expect(summary.averageMs, 150);
    });

    test('对数耗时分级在存在大耗时峰值时仍覆盖全部 4 个档位', () {
      final summary = CallSummary([
        sample(300),
        sample(1000),
        sample(3500),
        sample(15000),
        sample(50000, CallOutcome.failed),
      ]);

      expect(summary.latencyLevel(300), 0);
      expect(summary.latencyLevel(1000), 1);
      expect(summary.latencyLevel(3500), 2);
      expect(summary.latencyLevel(15000), 3);
    });

    test('单条成功样本、空样本或耗时接近时返回中等偏强档位且无异常', () {
      expect(CallSummary(const []).averageMs, isNull);
      expect(CallSummary(const []).latencyLevel(0), 2);
      expect(CallSummary([sample(0, CallOutcome.denied)]).latencyLevel(0), 2);
      expect(CallSummary([sample(500)]).latencyLevel(500), 2);

      final tight = CallSummary([sample(100), sample(105), sample(110)]);
      expect(tight.latencyLevel(100), 2);
      expect(tight.latencyLevel(110), 2);
    });
  });
}
