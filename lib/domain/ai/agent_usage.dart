import 'ai_model.dart';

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
