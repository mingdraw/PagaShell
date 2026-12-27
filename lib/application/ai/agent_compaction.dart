part of 'agent_controller.dart';

const _compactBeta = 'compact-2026-09-04';
const _contextFull = AgentApiException('模型上下文不足，请缩短消息或减少引用的会话');

class _ContextRejected implements Exception {
  const _ContextRejected({this.invalidSummary = false});
  final bool invalidSummary;
}

class _RequestContext {
  _RequestContext(
    this.system,
    this.terminalSnapshot,
    AiModelConfig model,
    AiReasoningEffort effort,
  ) : scope =
          '${AgentApiCodec.responsesScope(model)}#${sha256.convert(utf8.encode(system))}#${effort.name}',
      systemTokens = estimateAgentTokens(system),
      snapshotTokens = terminalSnapshot == null
          ? 0
          : 32 + estimateAgentTokens(terminalSnapshot);

  final String system;
  String? terminalSnapshot;
  final String scope;
  final int systemTokens;
  final int snapshotTokens;
}

extension _AgentCompaction on AgentController {
  static final _toolCosts = <(AiApiFormat, bool), int>{};

  AgentContextWindow _contextWindow(
    AiModelConfig model,
    _RequestContext context,
    AiAvailableModel? details,
    List<Map<String, Object>>? projectTools, {
    required int questionTokens,
    required bool force,
  }) {
    final code = _codeAvailable;
    int toolCost() {
      final body = AgentApiCodec.request(
        model,
        '',
        const [],
        remoteCode: code,
        projectTools: projectTools,
      );
      return estimateAgentTokens(jsonEncode(body['tools']));
    }

    final tools = projectTools != null
        ? toolCost()
        : _toolCosts.putIfAbsent((model.format, code), toolCost);
    final overhead = context.systemTokens + tools;
    final maxInput = details?.maxInputTokens;
    final room = AgentContextWindow.available(overhead, maxInput);
    // A snapshot is optional. The model can still use read_terminal_output.
    // Never cut the actual question or remove access policies to fit a snapshot.
    if (force ||
        context.snapshotTokens > min(room ~/ 3, room - questionTokens)) {
      context.terminalSnapshot = null;
    }
    return AgentContextWindow(
      overhead:
          overhead +
          (context.terminalSnapshot == null ? 0 : context.snapshotTokens),
      maxInputTokens: maxInput,
    );
  }

  bool _canCompact(AiModelConfig model, AiAvailableModel? details) {
    if (details?.supportsCompaction == false ||
        _api.unsupportedCompaction.contains(_capabilityScope(model))) {
      return false;
    }
    return switch (model.format) {
      AiApiFormat.openaiResponses => true,
      // Messages uses the normal chat URL. Avoid accidentally submitting a
      // second chat to gateways that ignore unknown fields.
      AiApiFormat.anthropic =>
        details?.supportsCompaction == true ||
            model.endpoint.host == 'api.anthropic.com' ||
            model.model.toLowerCase().split('/').last.startsWith('claude-'),
      _ => false,
    };
  }

  Future<void> _prepareContext(
    _AgentQueuedRequest request,
    int generation,
    AiModelConfig model,
    String key,
    List<AgentTurn> turns,
    AiAvailableModel? details,
    int? limit,
    List<Map<String, Object>>? projectTools, {
    bool force = false,
  }) async {
    final context = request.context!;
    final hadSnapshot = context.terminalSnapshot != null;
    final question = turns.lastWhere((t) => t.role == 'user' && !t.isSummary);
    final window = _contextWindow(
      model,
      context,
      details,
      projectTools,
      questionTokens: AgentContextWindow.weight(question),
      force: force,
    );
    if (!window.fitsInput([question])) throw _contextFull;
    final first = turns.firstOrNull;
    var changed = false;
    if (first != null &&
        first.isRemoteSummary &&
        (!first.canReplaySummary(model) ||
            !_canCompact(model, details) ||
            force)) {
      turns[0] = AgentTurn('user', first.text, isSummary: true);
      changed = true;
    }
    final cut = window.prefixLength(turns, force: force);
    if (cut > 0) {
      final older = turns.sublist(0, cut);
      final local = AgentContextWindow.summarize(older);
      AgentTurn? summary;
      if (_canCompact(model, details)) {
        _setActivity(AgentActivityPhase.thinking, detail: '正在压缩上下文');
        if (!_live(generation)) return;
        summary = await _remoteSummary(
          request,
          generation,
          model,
          key,
          older,
          local,
          details,
          limit,
          projectTools,
        );
        if (!_live(generation)) return;
      }
      turns.replaceRange(0, cut, [summary ?? local]);
      changed = true;
    }
    if (window.bound(turns, force: force && cut == 0)) changed = true;
    if (!window.fitsInput(turns) || (force && !changed && !hadSnapshot)) {
      throw _contextFull;
    }
    request.compacted |= changed;
  }

  Future<AgentTurn?> _remoteSummary(
    _AgentQueuedRequest request,
    int generation,
    AiModelConfig model,
    String key,
    List<AgentTurn> older,
    AgentTurn fallback,
    AiAvailableModel? details,
    int? limit,
    List<Map<String, Object>>? projectTools,
  ) async {
    final anthropic = model.format == AiApiFormat.anthropic;
    final scope = _capabilityScope(model);
    final context = request.context!;
    final endpoint = anthropic
        ? model.endpoint
        : model.endpoint.replace(
            pathSegments: [...model.endpoint.pathSegments, 'compact'],
          );
    final cancel = Completer<void>();
    request.steerWaiter = cancel;
    final trace = _startModelCall(model, key, kind: 'contextCompaction');
    var outcome = CallOutcome.failed;
    try {
      final body = AgentApiCodec.request(
        model,
        context.system,
        older,
        anthropicMaxTokens: limit ?? 16000,
        effort: request.reasoningEffort!,
        capabilities: details,
        anthropicScope: context.scope,
        remoteCode: _codeAvailable,
        projectTools: projectTools,
      );
      if (anthropic) {
        body['compaction'] = const {'type': 'summarize'};
      } else {
        body.removeWhere(
          (name, _) => !const {'model', 'input', 'instructions'}.contains(name),
        );
      }
      trace?.request(endpoint, body);
      final response = await Future.any<Response<dynamic>?>([
        _connect
            .post<dynamic>(
              endpoint.toString(),
              body,
              contentType: 'application/json',
              headers: {
                ..._headers(
                  model.format,
                  key,
                  geminiApiKeyHeader: model.geminiApiKeyHeader,
                ),
                if (anthropic) 'anthropic-beta': _compactBeta,
              },
            )
            .timeout(const Duration(seconds: 30)),
        cancel.future.then<Response<dynamic>?>((_) => null),
      ]);
      if (!_live(generation) || cancel.isCompleted || response == null) {
        outcome = CallOutcome.cancelled;
        return null;
      }
      trace?.response(response.statusCode, response.body);
      if (!response.isOk ||
          response.statusCode == null ||
          response.statusCode! < 200 ||
          response.statusCode! >= 300) {
        if (const {404, 405, 501}.contains(response.statusCode) ||
            (const {400, 422}.contains(response.statusCode) &&
                RegExp(
                  'compact|unsupported|unknown field|not supported',
                  caseSensitive: false,
                ).hasMatch(jsonEncode(response.body)))) {
          _api.unsupportedCompaction.add(scope);
        }
        return null;
      }
      final raw = response.body;
      Object? data = raw;
      if (raw is String) {
        try {
          data = jsonDecode(raw);
        } on FormatException {
          _api.unsupportedCompaction.add(scope);
          return null;
        }
      }
      final summary = _parseSummary(model, data, fallback.text);
      // A gateway may ignore the parameter and return a normal completion.
      // Never run tools, display a reply, or replay a partial compaction.
      if (summary == null) {
        _api.unsupportedCompaction.add(scope);
        return null;
      }
      if (AgentContextWindow.weight(summary) >
          max(1024, AgentContextWindow.size(older))) {
        return null;
      }
      outcome = CallOutcome.success;
      return summary;
    } on Object {
      // Optional operation. Keep the original chat request independent of it.
      return null;
    } finally {
      if (identical(request.steerWaiter, cancel)) request.steerWaiter = null;
      if (_live(generation)) _finishModelCall(outcome);
    }
  }

  AgentTurn? _parseSummary(
    AiModelConfig model,
    Object? response,
    String portable,
  ) {
    if (response is! Map<String, dynamic>) return null;
    final scope = AgentApiCodec.responsesScope(model);
    if (model.format == AiApiFormat.anthropic) {
      if (response['stop_reason'] != 'compaction') return null;
      if (response['content'] case [final Map<String, dynamic> block]) {
        if (block
            case {
              'type': 'compaction',
              'content': final String text,
              'signature': final String signature,
            }
            when text.trim().isNotEmpty && signature.isNotEmpty) {
          return AgentTurn(
            'user',
            portable,
            isSummary: true,
            anthropicContent: [block],
            anthropicScope: scope,
          );
        }
      }
      return null;
    }
    final output = response['output'];
    if (output is! List ||
        output.isEmpty ||
        (response['object'] != null &&
            response['object'] != 'response.compaction') ||
        (response['status'] != null && response['status'] != 'completed')) {
      return null;
    }
    var hasCompaction = false;
    for (final item in output) {
      if (item is! Map<String, dynamic>) return null;
      if (item['type'] == 'compaction') {
        final content = item['encrypted_content'];
        if (content is! String ||
            content.trim().isEmpty ||
            item.containsKey('role')) {
          return null;
        }
        hasCompaction = true;
      } else if (item['role'] != 'user' ||
          (item['type'] != null && item['type'] != 'message') ||
          (item['content'] is! String && item['content'] is! List)) {
        // This client sends no configuration updates. A normal completion
        // or tool call mixed into a compact response is not safe to replay.
        return null;
      }
    }
    if (!hasCompaction) return null;
    return AgentTurn(
      'user',
      portable,
      isSummary: true,
      responsesOutput: List.unmodifiable(output.cast<Map<String, dynamic>>()),
      responsesScope: scope,
    );
  }
}
