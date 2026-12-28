import 'dart:convert';
import 'dart:math';

import 'agent_api_codec.dart';
import 'ssh_ops_tools.dart';

/// Local estimate only. Never use this for billing or cache-hit statistics.
int estimateAgentTokens(String text) {
  // Roughly three Latin characters or one CJK character per token. Punctuation
  // in JSON, shell output and numbers is denser than prose.
  var thirds = 0;
  for (var i = 0; i < text.length; i++) {
    final c = text.codeUnitAt(i);
    thirds += c >= 128
        ? 3
        : (c >= 65 && c <= 90 || c >= 97 && c <= 122 || c <= 32)
        ? 1
        : 2;
  }
  return (thirds + 2) ~/ 3;
}

/// A request can contain multiple signed tool batches. Only cut at complete
/// user turns. Leave headroom for new results instead of sliding every turn.
class AgentContextWindow {
  /// Display-only fallback for known public model IDs. Never use an advertised
  /// window to reject input or change the local compaction threshold.
  static int? referenceLimit(String id) =>
      switch (id.toLowerCase().split('/').last) {
        'deepseek-flash' ||
        'deepseek-v4-flash' ||
        'deepseek-v4-flash-vision-exp' ||
        'deepseek-v4.1-flash' ||
        'deepseek-v4.1-flash-1214' ||
        'deepseek-v4-pro' ||
        'deepseek-v4-pro-0813' ||
        'glm-5.2' ||
        'glm-5.3' ||
        'kimi-k3' ||
        'kimi-k3.1-pro' ||
        'kimi-k3.1-pro-highspeed' ||
        'minimax-m3' ||
        'minimax-m3.1-flash' ||
        'minimax-m4' ||
        'minimax-m4-highspeed' ||
        'claude-opus-4-6' ||
        'claude-opus-4-7' ||
        'claude-opus-4-8' ||
        'claude-opus-5' ||
        'claude-opus-5-5' ||
        'claude-opus-5-6' ||
        'claude-sonnet-4-6' ||
        'claude-sonnet-5-6' ||
        'claude-haiku-5-5' => 1000000,
        'glm-4.6' ||
        'glm-4.7' ||
        'glm-5' ||
        'glm-5.1' ||
        'claude-opus-4-5' ||
        'claude-sonnet-4-5' ||
        'claude-haiku-4-5' => 200000,
        'kimi-k2.6' => 262144,
        'glm-4.5' || 'glm-4.5-air' || 'gpt-4o' => 128000,
        'gpt-4.1' => 1047576,
        'gpt-5' ||
        'gpt-5-mini' ||
        'gpt-5.1' ||
        'gpt-5.2' ||
        'gpt-5.3-codex' => 400000,
        'gpt-5.4' || 'gpt-6.3-astra' => 1050000,
        'gemini-2.5-flash' ||
        'gemini-2.5-pro' ||
        'gemini-3.1-pro-preview' => 1048576,
        _ => null,
      };

  AgentContextWindow({required this.overhead, int? maxInputTokens})
    : budget = available(overhead, maxInputTokens),
      _limit = maxInputTokens == null ? null : maxInputTokens - overhead;

  static int available(int overhead, int? maxInputTokens) =>
      max(0, min(36000, (maxInputTokens ?? 48000) * 3 ~/ 4) - overhead);

  // The compaction target is deliberately lower than the hard input limit.
  // With no published limit, let the provider decide on a single long prompt.
  final int budget;
  final int overhead;
  final int? _limit;
  bool fitsInput(List<AgentTurn> turns) =>
      _limit == null || size(turns) <= _limit;
  static final _weights = Expando<int>();

  static int weight(AgentTurn turn) => _weights[turn] ??=
      8 +
      switch (turn) {
        _ when turn.geminiParts.isNotEmpty => estimateAgentTokens(
          jsonEncode(turn.geminiParts),
        ),
        _ when turn.anthropicContent.isNotEmpty => estimateAgentTokens(
          jsonEncode(turn.anthropicContent),
        ),
        _ when turn.responsesOutput.isNotEmpty => estimateAgentTokens(
          jsonEncode(turn.responsesOutput),
        ),
        _ =>
          estimateAgentTokens(
                turn.isSummary ? turn.historicalNotes : turn.text,
              ) +
              estimateAgentTokens(turn.chatReasoning ?? '') +
              estimateAgentTokens(turn.toolCallId ?? '') +
              turn.calls.fold<int>(
                0,
                (sum, call) =>
                    sum +
                    12 +
                    estimateAgentTokens(call.id) +
                    estimateAgentTokens(call.name) +
                    estimateAgentTokens(
                      call.rawArguments ?? jsonEncode(call.arguments),
                    ),
              ),
      };

  static int size(Iterable<AgentTurn> turns) =>
      turns.fold(0, (sum, turn) => sum + weight(turn));

  int prefixLength(List<AgentTurn> turns, {bool force = false}) {
    final starts = [
      for (var i = 0; i < turns.length; i++)
        if (turns[i].role == 'user' && !turns[i].isSummary) i,
    ];
    if (starts.length < 2) return 0;
    final total = size(turns);
    if (!force && total <= budget && starts.length <= 20) return 0;
    // Under token pressure, reserve space for the replacement itself. A
    // dense CJK summary can consume most of the headroom on smaller models.
    // A count-only rollover already has space for the notes.
    final reserve = total > budget ? min(_summaryChars, budget ~/ 5) : 0;
    final target = force ? min(budget, total) ~/ 2 : budget * 3 ~/ 5 - reserve;
    var retained = 0;
    var keep = 0;
    var end = turns.length;
    for (final start in starts.reversed) {
      final cost = size(turns.getRange(start, end));
      if (keep > 0 &&
          (retained + cost > target ||
              keep == 16 ||
              keep == starts.length - 1)) {
        break;
      }
      retained += cost;
      keep++;
      end = start;
    }
    return end;
  }

  // Only extract structured execution status. Never copy logs, commands,
  // environment or other tool-provided text into the portable notes.
  static Map<String, Object> _status(String text) {
    if (text.startsWith('Interrupted:')) return {'interrupted': true};
    if (text.startsWith('Not invoked:')) return {'invoked': false};
    if (!text.startsWith('{') || text.length > 24000) return const {};
    try {
      final data = jsonDecode(text);
      if (data is! Map) return const {};
      return {
        if (data['exitCode'] case final int code) 'exitCode': code,
        for (final name in const ['timedOut', 'cancelled', 'truncated'])
          if (data[name] == true) name: true,
        if (data['completionKnown'] == false) 'completionKnown': false,
      };
    } on FormatException {
      return const {};
    }
  }

  static const _summaryChars = 2400;

  /// Keep the first objective and recent requests, conclusions and operation
  /// names. Do not promote old tool output, thinking or arguments to instructions.
  static AgentTurn summarize(Iterable<AgentTurn> older) {
    final notes = <String>[];
    for (final turn in older) {
      if (turn.isSummary) {
        notes.add(turn.text);
        continue;
      }
      if (turn.role == 'tool') {
        final result = _status(turn.text);
        if (result.isNotEmpty) notes.add('result: ${jsonEncode(result)}');
        continue;
      }
      final text = turn.text.trim();
      if (text.isNotEmpty) {
        notes.add(
          '${turn.role}: ${truncateToolOutput(text, maxChars: turn.role == 'user' ? 480 : 320)}',
        );
      }
      if (turn.calls.isNotEmpty) {
        notes.add('tools: ${turn.calls.map((c) => c.name).join(', ')}');
      }
    }
    final memory = truncateToolOutput(
      notes.join('\n'),
      maxChars: _summaryChars,
    );
    return AgentTurn('user', memory, isSummary: true);
  }

  /// Even a single turn may overflow after several tools. Keep the current
  /// question and newest batch intact, including provider signatures and IDs.
  bool bound(List<AgentTurn> turns, {bool force = false}) {
    var total = size(turns);
    final limit = force ? min(budget, total ~/ 2) : budget;
    if (total <= limit) return false;
    var changed = false;
    void replace(int index, AgentTurn next) {
      final saved = weight(turns[index]) - weight(next);
      if (saved <= 0) return;
      total -= saved;
      turns[index] = next;
      changed = true;
    }

    if (turns.first.isSummary) {
      replace(
        0,
        AgentTurn(
          'user',
          truncateToolOutput(turns.first.text, maxChars: 600),
          isSummary: true,
        ),
      );
    }
    for (final length in [1200, 260]) {
      for (var i = 0; i < turns.length && total > limit; i++) {
        final turn = turns[i];
        if (turn.role == 'tool' && turn.text.length > length) {
          replace(
            i,
            AgentTurn(
              'tool',
              jsonEncode({
                ..._status(turn.text),
                'truncated': true,
                'preview': truncateToolOutput(turn.text, maxChars: length),
              }),
              toolCallId: turn.toolCallId,
            ),
          );
        }
      }
    }
    if (total <= limit) return changed;
    final start = turns.lastIndexWhere((t) => t.role == 'user');
    final latest = turns.lastIndexWhere((t) => t.role == 'assistant');
    if (start < 0 || latest <= start) return changed;
    // A signed call and all its results are indivisible. Fold whole older
    // batches into the prefix before considering the newest batch. Never
    // prepend an unsigned assistant block to a signed thinking block.
    for (final end in [latest, turns.length]) {
      if (end <= start + 1) continue;
      final note = summarize([
        ...turns.take(start),
        ...turns.getRange(start + 1, end),
      ]);
      final candidate = [note, turns[start], ...turns.skip(end)];
      final cost = size(candidate);
      if (cost >= total) continue;
      if (cost <= limit || end == turns.length) {
        turns.replaceRange(0, turns.length, candidate);
        return true;
      }
    }
    return changed;
  }
}
