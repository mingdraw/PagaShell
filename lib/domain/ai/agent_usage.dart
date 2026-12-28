import 'ai_model.dart';

/// A single completed request, scoped to its provider and model. Unlike the
/// input counters below, this value is replaced, never summed across turns.
class const AgentContextSample({
  required final String scope,
  required final int tokens,
  required final bool estimated,
  final int? limit,
  // Matching local estimate, so the next request adds only the delta to the
  // provider's count (including after a tool checkpoint or a restart).
  final int? localTokens,
}) {
  AgentContextSample withToolResults(int extra) => AgentContextSample(
    scope: scope,
    tokens: tokens + extra,
    estimated: true,
    limit: limit,
    localTokens: localTokens == null ? null : localTokens! + extra,
  );

  Map<String, Object> toJson() => {
    'scope': scope,
    'tokens': tokens,
    'estimated': estimated,
    'limit': ?limit,
    'localTokens': ?localTokens,
  };

  static AgentContextSample? fromJson(Object? value) {
    if (value
        case {
          'scope': final String scope,
          'tokens': final int tokens,
          'estimated': final bool estimated,
        }
        when scope.isNotEmpty && tokens > 0) {
      final limit = (value as Map)['limit'];
      final local = value['localTokens'];
      return AgentContextSample(
        scope: scope,
        tokens: tokens,
        estimated: estimated,
        limit: limit is int && limit > 0 ? limit : null,
        localTokens: local is int && local > 0 ? local : null,
      );
    }
    return null;
  }

  static int? responseTokens(
    AiApiFormat format,
    Map<String, dynamic> data,
    AgentInputUsage? input,
  ) {
    final gemini = format == AiApiFormat.gemini;
    final usage = data[gemini ? 'usageMetadata' : 'usage'];
    if (usage is! Map) return null;
    int? count(Object? value) => value is int && value >= 0 ? value : null;
    final total = count(usage[gemini ? 'totalTokenCount' : 'total_tokens']);
    if (total != null && total > 0 && total >= (input?.input ?? 0)) {
      return total;
    }
    if (input == null) return null;
    final output = gemini
        ? count(usage['candidatesTokenCount'])
        : count(usage['completion_tokens']) ?? count(usage['output_tokens']);
    if (output == null) return null;
    return input.input +
        output +
        (gemini ? count(usage['thoughtsTokenCount']) ?? 0 : 0);
  }
}

/// Only requests reporting cache reads contribute to the hit-rate denominator.
/// A missing counter and a reported miss have different meanings.
class AgentInputUsage {
  const AgentInputUsage.empty() : this._(0, 0, 0);
  const AgentInputUsage._(this.input, this.measured, this.cached);

  final int input;
  final int measured;
  final int cached;
  double? get hitRate => measured == 0 ? null : cached / measured;

  AgentInputUsage operator +(AgentInputUsage other) => AgentInputUsage._(
    input + other.input,
    measured + other.measured,
    cached + other.cached,
  );

  Map<String, int> toJson() => {
    'input': input,
    'measured': measured,
    'cached': cached,
  };

  static AgentInputUsage? fromJson(Object? raw) {
    if (raw
        case {
          'input': final int input,
          'measured': final int measured,
          'cached': final int cached,
        }
        when input > 0 &&
            input >= measured &&
            measured >= cached &&
            cached >= 0) {
      return AgentInputUsage._(input, measured, cached);
    }
    return null;
  }

  static AgentInputUsage? parse(AiApiFormat format, Map<String, dynamic> data) {
    final usage = format == AiApiFormat.gemini
        ? data['usageMetadata']
        : data['usage'];
    if (usage is! Map) return null;
    int? count(Object? value) => value is int && value >= 0 ? value : null;
    int? input;
    int? cached;
    switch (format) {
      case AiApiFormat.gemini:
        input = count(usage['promptTokenCount']);
        cached = count(usage['cachedContentTokenCount']);
      case AiApiFormat.anthropic:
        // Messages reports uncached input separately from both reads and writes.
        final uncached = count(usage['input_tokens']);
        cached = count(usage['cache_read_input_tokens']);
        final written = count(usage['cache_creation_input_tokens']);
        if (uncached != null) input = uncached + (cached ?? 0) + (written ?? 0);
      case AiApiFormat.openai:
      case AiApiFormat.openaiResponses:
        final details =
            usage['prompt_tokens_details'] ?? usage['input_tokens_details'];
        cached =
            count(usage['prompt_cache_hit_tokens']) ??
            (details is Map ? count(details['cached_tokens']) : null) ??
            count(usage['cached_tokens']);
        input = count(usage['prompt_tokens']) ?? count(usage['input_tokens']);
        final missed = count(usage['prompt_cache_miss_tokens']);
        if (cached != null && missed != null) input ??= cached + missed;
    }
    if (input == null || input <= 0) return null;
    if (cached == null || cached > input) return AgentInputUsage._(input, 0, 0);
    return AgentInputUsage._(input, input, cached);
  }
}
