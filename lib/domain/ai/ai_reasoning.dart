part of 'ai_model.dart';

const _standardEfforts = {
  AiReasoningEffort.low,
  AiReasoningEffort.medium,
  AiReasoningEffort.high,
};
const _extendedEfforts = {..._standardEfforts, AiReasoningEffort.xhigh};
const _fullEfforts = {..._extendedEfforts, AiReasoningEffort.max};
const _thinkingSwitch = {AiReasoningEffort.none, AiReasoningEffort.enabled};

extension AiModelReasoning on AiAvailableModel {
  List<AiReasoningEffort> reasoningOptions(AiApiFormat format) {
    final budget = format == AiApiFormat.anthropic && usesThinkingBudget;
    // Legacy Messages models accept a token budget even without output_config.
    if (budget && (maxOutputTokens ?? 0) <= 1024) {
      return const [AiReasoningEffort.auto];
    }
    final advertised = efforts;
    final levels = budget && (advertised == null || advertised.isEmpty)
        ? _standardEfforts
        : advertised ?? _inferredEfforts(id, format);
    return [
      AiReasoningEffort.auto,
      for (final level in AiReasoningEffort.values.skip(1))
        if (levels.contains(level) &&
            switch (format) {
              AiApiFormat.gemini =>
                level == AiReasoningEffort.minimal ||
                    _standardEfforts.contains(level),
              AiApiFormat.anthropic =>
                budget
                    ? _standardEfforts.contains(level)
                    : _fullEfforts.contains(level) ||
                          level == AiReasoningEffort.none,
              AiApiFormat.openaiResponses => level != AiReasoningEffort.enabled,
              AiApiFormat.openai => true,
            })
          level,
    ];
  }

  AiReasoningEffort resolveEffort(
    AiApiFormat format,
    AiReasoningEffort choice,
  ) =>
      choice == AiReasoningEffort.auto ||
          reasoningOptions(format).contains(choice)
      ? choice
      : AiReasoningEffort.auto;
}

/// Some compatible /models endpoints only return IDs. Prefer advertised
/// capabilities, including an explicit empty set, over these family defaults.
Set<AiReasoningEffort> _inferredEfforts(String id, AiApiFormat format) {
  final name = id.toLowerCase().split('/').last.split(':').first;
  if (name.startsWith('gemini-')) {
    if (name.contains('-image')) return const {};
    if (name.startsWith('gemini-3-pro')) {
      return const {AiReasoningEffort.low, AiReasoningEffort.high};
    }
    if (name.startsWith('gemini-3.1-pro') ||
        name.startsWith('gemini-3.8-flash')) {
      return _standardEfforts;
    }
    if (name.startsWith('gemini-3') && name.contains('-flash')) {
      return const {AiReasoningEffort.minimal, ..._standardEfforts};
    }
    return const {};
  }
  if (format == AiApiFormat.gemini) return const {};
  if (name.startsWith('deepseek-v4') || name.startsWith('deepseek-flash')) {
    return const {
      AiReasoningEffort.none,
      AiReasoningEffort.low,
      AiReasoningEffort.high,
      AiReasoningEffort.max,
    };
  }
  if (name.startsWith('kimi-k3.2-flash') ||
      name.startsWith('minimax-m4') ||
      name.startsWith('minimax-m3.1-flash')) {
    return _fullEfforts;
  }
  if (name.startsWith('kimi-k3')) {
    return const {
      AiReasoningEffort.low,
      AiReasoningEffort.high,
      AiReasoningEffort.max,
    };
  }
  if (RegExp(r'^(glm-(4\.[567]|5)|kimi-k2\.[567])([.-]|$)').hasMatch(name)) {
    return format == AiApiFormat.openai ? _thinkingSwitch : const {};
  }
  if (name.startsWith('deepseek-') ||
      name.startsWith('glm-') ||
      name.startsWith('kimi-') ||
      name.startsWith('minimax-') ||
      name.startsWith('moonshot-')) {
    return const {};
  }
  if (name.startsWith('claude-')) {
    final version = name.replaceAll('.', '-');
    if (RegExp(r'^claude-(opus|sonnet)-4-6\b').hasMatch(version)) {
      return const {..._standardEfforts, AiReasoningEffort.max};
    }
    if (RegExp(r'^claude-(opus|sonnet|haiku|fable)-(4-[78]|5)\b')
        .hasMatch(version)) {
      return _fullEfforts;
    }
    if (version.startsWith('claude-opus-4-5')) return _standardEfforts;
    return const {};
  }
  if (name.startsWith('gpt-6')) return _fullEfforts;
  if (name.startsWith('gpt-5')) {
    if (name.contains('-chat')) return const {};
    if (name.contains('-pro')) {
      return name.startsWith('gpt-5-pro')
          ? const {AiReasoningEffort.high}
          : const {
              AiReasoningEffort.medium,
              AiReasoningEffort.high,
              AiReasoningEffort.xhigh,
            };
    }
    if (name.contains('-codex')) {
      return name.startsWith('gpt-5-codex') || name == 'gpt-5.1-codex'
          ? _standardEfforts
          : _extendedEfforts;
    }
    if (name.startsWith('gpt-5.1')) {
      return const {AiReasoningEffort.none, ..._standardEfforts};
    }
    if (name.startsWith('gpt-5.')) {
      return const {AiReasoningEffort.none, ..._extendedEfforts};
    }
    return const {AiReasoningEffort.minimal, ..._standardEfforts};
  }
  if (name.startsWith('gpt-') ||
      name.startsWith('o1-mini') ||
      name.startsWith('o1-preview')) {
    return const {};
  }
  // Keep custom OpenAI/Anthropic-compatible models usable without advertising
  // optional extremes that require specific model support.
  return _standardEfforts;
}
