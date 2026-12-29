import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/ai/ai_model.dart';

void main() {
  test('目录只有 ID 时按模型和协议提供不同档位，兼容命名空间与日期后缀', () {
    List<String> levels(String id, [AiApiFormat format = AiApiFormat.openai]) =>
        AiAvailableModel(id)
            .reasoningOptions(format)
            .map((e) => e.name)
            .toList();

    expect(levels('deepseek/DeepSeek-V4.1-Flash:free'), [
      'auto',
      'none',
      'low',
      'high',
      'max',
    ]);
    expect(levels('z-ai/glm-4.7'), ['auto', 'none', 'enabled']);
    expect(levels('moonshotai/kimi-k2.5'), ['auto', 'none', 'enabled']);
    expect(levels('kimi-k3'), ['auto', 'low', 'high', 'max']);
    expect(levels('MiniMax-M2.5'), ['auto']);
    expect(levels('MiniMax-M4'), [
      'auto',
      'low',
      'medium',
      'high',
      'xhigh',
      'max',
    ]);
    expect(levels('gpt-4o'), ['auto']);
    expect(levels('openai/gpt-5-mini'), [
      'auto',
      'minimal',
      'low',
      'medium',
      'high',
    ]);
    expect(levels('gpt-5.2-2025-12-11', AiApiFormat.openaiResponses), [
      'auto',
      'none',
      'low',
      'medium',
      'high',
      'xhigh',
    ]);
    expect(levels('gpt-5.3-codex', AiApiFormat.openaiResponses), [
      'auto',
      'low',
      'medium',
      'high',
      'xhigh',
    ]);
    expect(levels('claude-sonnet-4-6', AiApiFormat.anthropic), [
      'auto',
      'low',
      'medium',
      'high',
      'max',
    ]);
    expect(levels('gemini-3-pro-preview', AiApiFormat.gemini), [
      'auto',
      'low',
      'high',
    ]);
    expect(levels('gemini-3-flash-preview', AiApiFormat.gemini), [
      'auto',
      'minimal',
      'low',
      'medium',
      'high',
    ]);
    expect(levels('custom'), ['auto', 'low', 'medium', 'high']);
    expect(levels('custom', AiApiFormat.gemini), ['auto']);
  });

  test('网关明确列出的档位优先，保留自动并排除当前协议无法编码的值', () {
    const gateway = AiAvailableModel(
      'gpt-4o',
      efforts: {
        AiReasoningEffort.auto,
        AiReasoningEffort.enabled,
        AiReasoningEffort.high,
        AiReasoningEffort.max,
      },
    );
    expect(gateway.reasoningOptions(AiApiFormat.openaiResponses), [
      AiReasoningEffort.auto,
      AiReasoningEffort.high,
      AiReasoningEffort.max,
    ]);
    expect(gateway.reasoningOptions(AiApiFormat.gemini), [
      AiReasoningEffort.auto,
      AiReasoningEffort.high,
    ]);
    const smallBudget = AiAvailableModel(
      'legacy',
      budgetThinking: true,
      maxOutputTokens: 1024,
    );
    expect(smallBudget.reasoningOptions(AiApiFormat.anthropic), [
      AiReasoningEffort.auto,
    ]);
  });
}
