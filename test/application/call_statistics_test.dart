import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/application/call_statistics.dart';
import 'package:pagashell/application/mcp/mcp_server_controller.dart';

class _Mcp extends Fake implements McpServerController {}

class _History implements AgentCallLog {
  final initial = Completer<List<CallSample>>();
  final writes = <CallSample>[];
  bool failNext = false;

  @override
  Future<List<CallSample>> read() => initial.future;

  @override
  Future<void> append(CallSample sample, AgentCallTrace trace) async {
    if (failNext) {
      failNext = false;
      throw StateError('unavailable');
    }
    writes.add(sample);
  }
}

void main() {
  final timestamp = DateTime(2026, 12, 23, 10, 0);

  CallSample sample(
    int durationMs, [
    CallOutcome outcome = CallOutcome.success,
  ]) => (timestamp: timestamp, durationMs: durationMs, outcome: outcome);

  AgentCallTrace trace() =>
      AgentCallTrace(model: 'demo', protocol: 'openai', apiKey: 'hidden-key');

  test('恢复历史时先显示新请求，按完成顺序写入，始终只保留最近 50 条', () async {
    final log = _History();
    final stats = CallStatistics(_Mcp(), agentLog: log);
    stats.recordAgent(sample(51, CallOutcome.failed), trace());
    stats.recordAgent(sample(52, CallOutcome.cancelled), trace());
    expect(stats.agent.map((s) => s.durationMs), [52, 51]);
    expect(log.writes, isEmpty);
    log.initial.complete([for (var i = 50; i >= 1; i--) sample(i)]);
    await stats.flush();
    expect(stats.agent, hasLength(50));
    expect(stats.agent.last.durationMs, 3);
    expect(log.writes, [
      sample(51, CallOutcome.failed),
      sample(52, CallOutcome.cancelled),
    ]);
    for (var i = 53; i <= 103; i++) {
      stats.recordAgent(sample(i), trace());
    }
    await stats.flush();
    expect(stats.agent, [for (var i = 103; i >= 54; i--) sample(i)]);
    expect(log.writes.last, sample(103));
  });

  test('读取历史失败和单次写入异常不影响之后的日志或当前统计', () async {
    final log = _History()..failNext = true;
    final stats = CallStatistics(_Mcp(), agentLog: log);
    log.initial.completeError(StateError('unreadable'));
    stats.recordAgent(sample(1), trace());
    stats.recordAgent(sample(2), trace());
    await stats.flush();
    expect(stats.agent, [sample(2), sample(1)]);
    expect(log.writes, [sample(2)]);
  });

  test('日志合并重试，移除地址凭据、查询串及服务商回显的密钥，停止后不再变更', () {
    final endpoint = Uri.parse(
      'https://user:pass@provider.test:8443/chat?key=private#hidden',
    );
    final details = trace()
      ..request(endpoint, {'stream': true}, stream: true)
      ..response(422, {'error': 'stream unsupported'})
      ..request(endpoint, {'stream': false})
      ..response(200, {
        'data': ['echo hidden-key'],
      })
      ..finish();
    final text = details.encode(sample(1));
    for (final part in ['user:pass', 'private', 'hidden', 'key=']) {
      expect(text, isNot(contains(part)));
    }
    final record = jsonDecode(text) as Map;
    final attempts = ((record['details'] as Map)['attempts'] as List)
        .cast<Map<String, Object?>>();
    expect(attempts, hasLength(2));
    expect(attempts.first['endpoint'], 'https://provider.test:8443/chat');
    expect(attempts.first['statusCode'], 422);
    expect((attempts.last['response'] as Map)['data'], ['echo [redacted]']);
    details.response(500, 'late');
    expect(details.encode(sample(1)), text);
  });

  test('流式中断保留已收到的正文，完成时使用合并后的响应', () {
    final details = trace()
      ..request(Uri.parse('https://provider.test/chat'), {}, stream: true)
      ..response(200, null)
      ..delta('first', false)
      ..delta('hidden-', false)
      ..delta('key', false)
      ..finish(error: 'interrupted');
    final text = details.encode(sample(1, CallOutcome.cancelled));
    expect(text, contains('first[redacted]'));
    expect(text, contains('interrupted'));
    expect(text, isNot(contains('hidden-key')));
  });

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

  testWidgets('deferRestore 在首帧前不读取历史，提前记录的新样本仍保持顺序', (tester) async {
    final log = _History();
    var readCount = 0;
    final countingLog = _CountingHistory(log, () => readCount++);
    final stats = CallStatistics(
      _Mcp(),
      agentLog: countingLog,
      deferRestore: true,
    );
    stats.recordAgent(sample(99, CallOutcome.failed), trace());
    expect(readCount, 0);
    expect(log.writes, isEmpty);

    log.initial.complete([sample(10), sample(20)]);
    await stats.flush();
    expect(readCount, 1);
    expect(stats.agent.map((s) => s.durationMs), [99, 10, 20]);
    expect(log.writes, [sample(99, CallOutcome.failed)]);
  });
}

class _CountingHistory implements AgentCallLog {
  _CountingHistory(this._delegate, this._onRead);
  final _History _delegate;
  final void Function() _onRead;

  @override
  Future<List<CallSample>> read() {
    _onRead();
    return _delegate.read();
  }

  @override
  Future<void> append(CallSample sample, AgentCallTrace trace) =>
      _delegate.append(sample, trace);
}
