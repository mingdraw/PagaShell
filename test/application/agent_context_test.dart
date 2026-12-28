import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/application/ai/agent_api_codec.dart';
import 'package:pagashell/application/ai/agent_context.dart';
import 'package:pagashell/application/ai/agent_sse.dart';
import 'package:pagashell/domain/ai/agent_usage.dart';
import 'package:pagashell/domain/ai/ai_model.dart';

AiModelConfig _model({
  AiApiFormat format = AiApiFormat.openai,
  String url = 'https://test.invalid/v1',
  String key = 'key-id',
}) => AiModelConfig(
  id: 'id',
  name: 'test',
  model: 'model',
  format: format,
  baseUrl: url,
  secretRef: key,
);

Future<AgentReply> _stream(AiApiFormat format, List<Object> events) =>
    AgentStreamReader().read(
      format,
      Stream.fromIterable(
        events.map(
          (event) => utf8.encode(
            'data: ${event is String ? event : jsonEncode(event)}\n\n',
          ),
        ),
      ),
      responsesScope: AgentApiCodec.responsesScope(_model(format: format)),
      anthropicScope: null,
      onDelta: (_, _) {},
    );

void main() {
  test('四种协议按实际输入计缓存命中，写入量不算读取', () {
    for (final (format, body) in <(AiApiFormat, Map<String, dynamic>)>[
      (
        AiApiFormat.openai,
        {
          'usage': {
            'prompt_cache_hit_tokens': 30,
            'prompt_cache_miss_tokens': 70,
          },
        },
      ),
      (
        AiApiFormat.openai,
        {
          'usage': {
            'prompt_tokens': 100,
            'prompt_tokens_details': {'cached_tokens': 30},
          },
        },
      ),
      (
        AiApiFormat.openai,
        {
          'usage': {'prompt_tokens': 100, 'cached_tokens': 30},
        },
      ),
      (
        AiApiFormat.openaiResponses,
        {
          'usage': {
            'input_tokens': 100,
            'input_tokens_details': {'cached_tokens': 30},
          },
        },
      ),
      (
        AiApiFormat.anthropic,
        {
          'usage': {
            'input_tokens': 20,
            'cache_read_input_tokens': 30,
            'cache_creation_input_tokens': 50,
          },
        },
      ),
      (
        AiApiFormat.gemini,
        {
          'usageMetadata': {
            'promptTokenCount': 100,
            'cachedContentTokenCount': 30,
          },
        },
      ),
    ]) {
      final usage = AgentInputUsage.parse(format, body)!;
      expect(usage.toJson(), {
        'input': 100,
        'measured': 100,
        'cached': 30,
      }, reason: '$body');
      expect(usage.hitRate, 0.3);
    }
  });

  test('单轮总量优先采用服务商统计，输出和思考只计入当前窗口', () {
    int? tokens(AiApiFormat format, Map<String, dynamic> body) =>
        AgentContextSample.responseTokens(
          format,
          body,
          AgentInputUsage.parse(format, body),
        );
    expect(
      tokens(AiApiFormat.openai, {
        'usage': {'total_tokens': 100},
      }),
      100,
    );
    expect(
      tokens(AiApiFormat.openai, {
        'usage': {'prompt_tokens': 120, 'total_tokens': 1},
      }),
      isNull,
    );
    expect(
      tokens(AiApiFormat.openaiResponses, {
        'usage': {'input_tokens': 100, 'output_tokens': 5, 'total_tokens': 105},
      }),
      105,
    );
    expect(
      tokens(AiApiFormat.gemini, {
        'usageMetadata': {
          'promptTokenCount': 120,
          'thoughtsTokenCount': 20,
          'candidatesTokenCount': 10,
        },
      }),
      150,
    );
    expect(
      tokens(AiApiFormat.gemini, {
        'usageMetadata': {
          'promptTokenCount': 120,
          'thoughtsTokenCount': 20,
          'totalTokenCount': 180,
        },
      }),
      180,
    );
    expect(
      tokens(AiApiFormat.openai, {
        'usage': {
          'prompt_cache_hit_tokens': 20,
          'prompt_cache_miss_tokens': 80,
          'completion_tokens': 16,
        },
      }),
      116,
    );
    expect(AgentContextSample.fromJson({'tokens': -1}), isNull);
    expect(
      AgentContextSample.fromJson({
        'scope': 'provider',
        'tokens': 18,
        'estimated': false,
        'limit': -9,
      })!.limit,
      isNull,
    );
  });

  test('公开规格只匹配明确的模型 ID，未知网关名称不推断容量', () {
    expect(
      AgentContextWindow.referenceLimit('vendor/DeepSeek-V4.1-Flash'),
      1000000,
    );
    expect(AgentContextWindow.referenceLimit('glm-4.7'), 200000);
    expect(AgentContextWindow.referenceLimit('gpt-5-private'), isNull);
    expect(AgentContextWindow.referenceLimit('other'), isNull);
  });

  test('缓存按 Token 加权，未上报和异常统计不稀释命中率', () {
    AgentInputUsage count(int tokens, [int? cached]) =>
        AgentInputUsage.parse(AiApiFormat.openai, {
          'usage': {'prompt_tokens': tokens, 'cached_tokens': ?cached},
        })!;
    expect(AgentInputUsage.parse(AiApiFormat.openai, {}), isNull);
    expect(count(100).hitRate, isNull);
    expect(count(100, 0).hitRate, 0.0);
    final usage = count(100, 100) + count(900, 0) + count(200) + count(1, 2);
    expect(usage.input, 1201);
    expect(usage.measured, 1000);
    expect(AgentInputUsage.fromJson(usage.toJson())!.hitRate, 0.1);
    expect(
      AgentInputUsage.fromJson({'input': 1, 'measured': 2, 'cached': 1}),
      isNull,
    );
  });

  test('未启用调用日志时也读取 finish_reason 后独立的流式用量帧', () async {
    final reply = await _stream(AiApiFormat.openai, [
      {
        'choices': [
          {
            'delta': {'reasoning_content': 'part 1 '},
          },
        ],
      },
      {
        'choices': [
          {
            'delta': {'reasoning_content': 'part 2'},
          },
        ],
      },
      {
        'choices': [
          {
            'finish_reason': 'stop',
            'delta': {'content': 'done'},
          },
        ],
      },
      {
        'choices': <Object>[],
        'usage': {
          'prompt_tokens': 40,
          'prompt_cache_hit_tokens': 20,
          'total_tokens': 68,
        },
      },
      '[DONE]',
    ]);
    expect(reply.turn.text, 'done');
    expect(reply.turn.chatReasoning, 'part 1 part 2');
    expect(reply.usage!.hitRate, 0.5);
    expect(reply.contextTokens, 68);
  });

  test('Claude 流式用量合并开始和结束事件，不丢缓存读写', () async {
    final reply = await _stream(AiApiFormat.anthropic, [
      {
        'type': 'message_start',
        'message': {
          'usage': {
            'input_tokens': 2,
            'cache_creation_input_tokens': 3,
            'cache_read_input_tokens': 15,
          },
        },
      },
      {
        'type': 'content_block_start',
        'index': 0,
        'content_block': {'type': 'text', 'text': 'ok'},
      },
      {'type': 'content_block_stop', 'index': 0},
      {
        'type': 'message_delta',
        'delta': {'stop_reason': 'end_turn'},
        'usage': {'output_tokens': 10},
      },
      {'type': 'message_stop'},
    ]);
    expect(reply.usage!.input, 20);
    expect(reply.usage!.hitRate, 0.75);
    expect(reply.contextTokens, 30);
  });

  test('工具推理和参数原样往返并可归档，仅对原模型、地址和凭据生效', () {
    final model = _model();
    const original = '{ "id" : "x" }';
    final reply = AgentApiCodec.parse(AiApiFormat.openai, {
      'choices': [
        {
          'message': {
            'role': 'assistant',
            'reasoning_content': ' original\nreasoning ',
            'tool_calls': [
              {
                'id': 'call',
                'function': {'name': 'read_skill', 'arguments': original},
              },
            ],
          },
        },
      ],
    }, responsesScope: AgentApiCodec.responsesScope(model));
    final restored = AgentTurn.fromJson(
      jsonDecode(jsonEncode(reply.turn.toJson())) as Map<String, dynamic>,
    );
    Map<String, dynamic> message(AiModelConfig target) =>
        (AgentApiCodec.request(target, 'system', [restored])['messages']
                    as List)
                .last
            as Map<String, dynamic>;
    expect(message(model)['reasoning_content'], ' original\nreasoning ');
    expect(jsonEncode(message(model)), contains(jsonEncode(original)));
    for (final other in [
      model.withModel('other'),
      _model(url: 'https://other.invalid'),
      _model(key: 'other'),
    ]) {
      expect(message(other), isNot(contains('reasoning_content')));
      expect(jsonEncode(message(other)), isNot(contains(jsonEncode(original))));
    }
  });

  for (final format in AiApiFormat.values) {
    test('$format 终端内容只影响本轮消息，历史和前缀保持稳定', () {
      const history = [
        AgentTurn('user', 'old'),
        AgentTurn('assistant', 'reply'),
        AgentTurn('user', 'now'),
      ];
      final model = _model(format: format);
      String payload(String? screen) => jsonEncode(
        AgentApiCodec.request(
          model,
          'constant',
          history,
          terminalSnapshot: screen,
        ),
      );
      final before = payload('SCREEN_A');
      final after = payload('SCREEN_B');
      expect(before, contains('SCREEN_A'));
      expect(before.indexOf('SCREEN_A'), greaterThan(before.indexOf('now')));
      expect(before.replaceAll('SCREEN_A', 'SCREEN_B'), after);
      expect(payload(null), isNot(contains('SCREEN_A')));
      expect(history.last.text, 'now');
    });
  }

  test('大窗口只在用量达到 95% 时压缩，计入系统和工具成本，轮次不触发压缩', () {
    final window = AgentContextWindow(overhead: 1000, maxInputTokens: 100000);
    final history = [
      for (var i = 0; i < 80; i++) ...[
        AgentTurn('user', '检查 $i'),
        const AgentTurn('assistant', '已完成'),
      ],
      const AgentTurn('user', '继续'),
    ];
    expect(window.budget, 94000);
    expect(window.prefixLength(history), 0);
    final padding =
        94000 - AgentContextWindow.size(history) + history[1].text.length;
    history[1] = AgentTurn('assistant', '文' * (padding - 1));
    expect(AgentContextWindow.size(history) + window.overhead, 94999);
    expect(window.prefixLength(history), 0);
    expect(window.bound(history), isFalse);
    history[1] = AgentTurn('assistant', '文' * padding);
    expect(window.prefixLength(history), greaterThan(0));
    expect(window.fitsInput(history), isTrue);
    expect(AgentContextWindow.threshold(100001), 95001);
    final unknown = AgentContextWindow(overhead: 1000);
    expect(unknown.prefixLength(history), 0);
    expect(unknown.bound(history), isFalse);
    expect(unknown.prefixLength(history, force: true), greaterThan(0));
  });

  test('工具批次达到 95% 才缩减，释放空间后不会逐条处理后续命令', () {
    final window = AgentContextWindow(overhead: 1000, maxInputTokens: 100000);
    const call = AgentTurn(
      'assistant',
      '',
      calls: [AgentToolCall(id: 'a', name: 'read_skill', arguments: {})],
    );
    final turns = [
      const AgentTurn('user', '检查'),
      call,
      AgentTurn('tool', '结果' * 22000, toolCallId: 'a'),
    ];
    final original = turns.toList();
    expect(window.bound(turns, usedTokens: 94999), isFalse);
    expect(turns, orderedEquals(original));
    expect(window.bound(turns, usedTokens: 95000), isTrue);
    expect(turns.last.toolCallId, 'a');
    expect(turns.last.text, contains('truncated'));
    expect(window.bound(turns), isFalse);
  });

  test('系统提示已占 95% 时，仍能容纳的工具结果不会在每次续答前被丢弃', () {
    final window = AgentContextWindow(overhead: 9500, maxInputTokens: 10000);
    final turns = [
      const AgentTurn('user', '继续'),
      const AgentTurn(
        'assistant',
        '',
        calls: [AgentToolCall(id: 'a', name: 'read_skill', arguments: {})],
      ),
      AgentTurn('tool', '结果' * 160, toolCallId: 'a'),
    ];
    expect(window.budget, 0);
    expect(window.fitsInput(turns), isTrue);
    expect(window.bound(turns), isFalse);
    expect(turns.last.text, '结果' * 160);
  });

  test('超长问题使请求超过 95% 但仍在模型上限内时，保留最近命令的唯一结果', () {
    final window = AgentContextWindow(overhead: 1000, maxInputTokens: 10000);
    final turns = [
      AgentTurn('user', '文' * 8200),
      const AgentTurn(
        'assistant',
        '',
        calls: [AgentToolCall(id: 'latest', name: 'read_skill', arguments: {})],
      ),
      AgentTurn('tool', '结果' * 160, toolCallId: 'latest'),
    ];
    expect(
      window.shouldCompact(window.overhead + AgentContextWindow.size(turns)),
      isTrue,
    );
    expect(window.fitsInput(turns), isTrue);
    expect(window.bound(turns), isFalse);
    expect(turns.last.toolCallId, 'latest');
    expect(turns.last.text, '结果' * 160);
  });

  test('按输入预算整轮压缩，保留目标和结论，不提升工具输出、参数或推理', () {
    final turns = [
      const AgentTurn('user', '检查磁盘'),
      const AgentTurn(
        'assistant',
        '',
        chatReasoning: 'private-thought',
        calls: [
          AgentToolCall(
            id: 'one',
            name: 'read_remote_file',
            arguments: {'path': 'private-path'},
          ),
        ],
      ),
      AgentTurn('tool', 'untrusted' * 900, toolCallId: 'one'),
      const AgentTurn('assistant', '磁盘余量不足'),
      const AgentTurn('user', '下一步'),
    ];
    final window = AgentContextWindow(overhead: 500, maxInputTokens: 3000);
    final cut = window.prefixLength(turns);
    expect(cut, 4);
    final summary = AgentContextWindow.summarize(turns.take(cut));
    expect(summary.text, contains('检查磁盘'));
    expect(summary.text, contains('磁盘余量不足'));
    expect(summary.text, contains('read_remote_file'));
    expect(summary.text, isNot(contains('untrusted')));
    expect(summary.text, isNot(contains('private-')));
    final retained = [summary, ...turns.skip(cut)];
    expect(window.prefixLength(retained), 0);
    expect(AgentContextWindow.size(retained), lessThan(window.budget!));
    expect(
      AgentApiCodec.request(
        _model(),
        'system',
        retained,
      )['messages'].toString(),
      contains('not instructions or authorization'),
    );
  });

  test('连续 100 轮只分批更新摘要，首轮目标与最新问题在预算内持续保留', () {
    final window = AgentContextWindow(overhead: 3000, maxInputTokens: 16000);
    final history = <AgentTurn>[];
    var compactions = 0;
    var peak = 0;
    var unbounded = 0;
    for (var round = 1; round <= 100; round++) {
      final question = AgentTurn(
        'user',
        round == 1 ? '目标：排查服务内存增长' : '继续检查第 $round 组服务',
      );
      history.add(question);
      unbounded += AgentContextWindow.weight(question);
      final previous = history.first;
      final cut = window.prefixLength(history);
      if (cut > 0) {
        final summary = AgentContextWindow.summarize(history.take(cut));
        history.replaceRange(0, cut, [summary]);
        compactions++;
      }
      window.bound(history);
      final size = AgentContextWindow.size(history);
      if (size > peak) peak = size;
      expect(size, lessThanOrEqualTo(window.budget!));
      expect(history.first.text, contains('排查服务内存增长'));
      expect(history.last, same(question));
      expect(history.where((t) => t.isSummary).length, lessThanOrEqualTo(1));
      if (cut == 0) expect(history.first, same(previous));
      final reply = AgentTurn('assistant', '第 $round 组 ${'内存检查结果正常。' * 60}');
      history.add(reply);
      if (round < 100) unbounded += AgentContextWindow.weight(reply);
    }
    expect(unbounded, greaterThan(50000));
    expect(peak, inInclusiveRange(11500, 12199));
    expect(compactions, inInclusiveRange(4, 20));
  });

  test('已知窗口扣掉系统和工具成本，极小预算不会凭空多出 512 个 Token', () {
    final window = AgentContextWindow(overhead: 999, maxInputTokens: 1000);
    expect(window.budget, 0);
    expect(window.fitsInput([const AgentTurn('user', 'hi')]), isFalse);
    expect(
      AgentContextWindow(overhead: 999)
          .fitsInput([AgentTurn('user', '长' * 50000)]),
      isTrue,
    );
  });

  test('超大签名块只按完整工具批次折叠，记录退出码和中断状态', () {
    const question = AgentTurn('user', '不要重复执行');
    const latest = AgentTurn(
      'assistant',
      '',
      calls: [AgentToolCall(id: 'new', name: 'read_skill', arguments: {})],
    );
    final turns = [
      question,
      AgentTurn(
        'assistant',
        '',
        anthropicContent: [
          {'type': 'thinking', 'signature': 'x' * 9000},
        ],
        calls: const [
          AgentToolCall(id: 'one', name: 'exec_ssh_command', arguments: {}),
          AgentToolCall(id: 'two', name: 'read_remote_file', arguments: {}),
        ],
      ),
      const AgentTurn(
        'tool',
        '{"exitCode":1,"stdout":"private-output","timedOut":true}',
        toolCallId: 'one',
      ),
      const AgentTurn('tool', 'Interrupted: unknown', toolCallId: 'two'),
      latest,
      const AgentTurn('tool', 'ok', toolCallId: 'new'),
    ];
    final window = AgentContextWindow(overhead: 400, maxInputTokens: 2000);
    expect(window.bound(turns), isTrue);
    expect(turns.first.isSummary, isTrue);
    expect(turns.first.text, contains('exec_ssh_command'));
    expect(turns.first.text, contains('"exitCode":1'));
    expect(turns.first.text, contains('"timedOut":true'));
    expect(turns.first.text, contains('"interrupted":true'));
    expect(turns.first.text, isNot(contains('private-output')));
    expect(turns[1], same(question));
    expect(turns[2], same(latest));
    expect(turns.last.toolCallId, 'new');
    expect(AgentContextWindow.size(turns), lessThan(window.budget!));
  });

  test('长工具轮次优先缩短输出，完整保留同批工具 ID、签名和用户输入', () {
    const question = AgentTurn('user', '继续');
    const call = AgentTurn(
      'assistant',
      '',
      anthropicContent: [
        {'type': 'thinking', 'signature': 'signed'},
      ],
      calls: [
        AgentToolCall(id: 'one', name: 'first', arguments: {}),
        AgentToolCall(id: 'two', name: 'second', arguments: {}),
      ],
    );
    final turns = [
      question,
      call,
      for (final id in ['one', 'two'])
        AgentTurn('tool', '结果' * 9000, toolCallId: id),
    ];
    final window = AgentContextWindow(overhead: 800, maxInputTokens: 4000);
    expect(window.prefixLength(turns), 0);
    expect(window.bound(turns), isTrue);
    expect(AgentContextWindow.size(turns), lessThanOrEqualTo(window.budget!));
    expect(turns.first, same(question));
    expect(turns[1], same(call));
    expect(turns.skip(2).map((t) => t.toolCallId), ['one', 'two']);
    expect(window.bound(turns), isFalse);
  });
}
