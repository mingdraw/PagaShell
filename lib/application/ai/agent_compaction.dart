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
    this.effort,
  ) : scope =
          '${AgentApiCodec.responsesScope(model)}#${sha256.convert(utf8.encode(system))}#${effort.name}',
      systemTokens = estimateAgentTokens(system),
      snapshotTokens = terminalSnapshot == null
          ? 0
          : 32 + estimateAgentTokens(terminalSnapshot);

  final String system;
  final AiReasoningEffort effort;
  String? terminalSnapshot;
  final String scope;
  final int systemTokens;
  final int snapshotTokens;
}

enum AgentCompactResult { local, remote, tooShort, busy, cancelled }

extension AgentContextOperations on AgentController {
  static final _toolCosts = <(AiApiFormat, bool), int>{};

  String _sampleScope(AiModelConfig model) => sha256
      .convert(utf8.encode('${_providerScope(model)}#${model.model}'))
      .toString();

  List<Map<String, Object>>? _projectTools(ProjectClient? client) =>
      client == null
      ? null
      : [
          for (final tool in client.capabilities.definitions)
            <String, Object>{
              'name': tool.name,
              'description': tool.description,
              'parameters': tool.inputSchema,
            },
        ];

  int _toolTokens(
    AiModelConfig model,
    List<Map<String, Object>>? projectTools,
  ) {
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

    return projectTools != null
        ? toolCost()
        : _toolCosts.putIfAbsent((model.format, code), toolCost);
  }

  String get _baseSystem => project == null
      ? _system(const [], accessMode.value, const {})
      : _projectSystem;

  /// In-flight input or the last completed request for this exact model.
  /// Fall back to portable history after migration or a model switch.
  ({int used, int? limit, bool estimated, bool reference}) get contextUsage {
    final model = currentModel;
    final scope = model == null ? null : _sampleScope(model);
    final active = _activeSample.value;
    final sample = active != null && active.scope == scope
        ? active
        : _historySample?.scope == scope
        ? _historySample
        : null;
    final empty = _history.isEmpty && sample == null;
    final reported = model == null
        ? null
        : _api.models[_capabilityScope(model)]?.info.maxInputTokens ??
              model.cachedInputLimits[model.model] ??
              sample?.limit;
    final limit =
        reported ??
        (model == null ? null : AgentContextWindow.referenceLimit(model.model));
    return (
      used: empty ? 0 : sample?.tokens ?? _estimateHistory(model, _history),
      limit: limit,
      estimated: !empty && (sample?.estimated ?? true),
      reference: reported == null && limit != null,
    );
  }

  int _estimateHistory(AiModelConfig? model, List<AgentTurn> turns) {
    final overhead = model == null
        ? 0
        : estimateAgentTokens(_baseSystem) +
              _toolTokens(model, _projectTools(project));
    return overhead +
        AgentContextWindow.size(
          turns.map(
            (turn) =>
                turn.isRemoteSummary &&
                    (model == null || !turn.canReplaySummary(model))
                ? AgentTurn('user', turn.text, isSummary: true)
                : turn,
          ),
        );
  }

  AgentContextSample _sampleReply(AgentReply reply) {
    final request = _activeSample.value!;
    return AgentContextSample(
      scope: request.scope,
      tokens:
          reply.contextTokens ??
          (reply.usage?.input ?? request.tokens) +
              AgentContextWindow.weight(reply.turn),
      estimated: reply.contextTokens == null,
      limit: request.limit,
    );
  }

  AgentContextWindow _contextWindow(
    AiModelConfig model,
    _RequestContext context,
    AiAvailableModel? details,
    List<Map<String, Object>>? projectTools, {
    required int questionTokens,
    required bool force,
  }) {
    final overhead = context.systemTokens + _toolTokens(model, projectTools);
    final maxInput =
        details?.maxInputTokens ?? model.cachedInputLimits[model.model];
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

  /// Compact completed history in place without creating a synthetic chat turn.
  /// Preserve the latest exchange when possible and never split a tool batch.
  Future<AgentCompactResult> compactContext() async {
    if (isClosed) return AgentCompactResult.cancelled;
    if (busy.value ||
        _queue.active != null ||
        _queue.continuation != null ||
        _manualCompaction != null ||
        _storage.openingId != null) {
      return AgentCompactResult.busy;
    }
    final turns = List<AgentTurn>.of(_history);
    if (turns.isEmpty ||
        !turns.any((turn) => turn.role == 'user' && !turn.isSummary)) {
      return AgentCompactResult.tooShort;
    }
    final model = currentModel;
    final details = model == null
        ? null
        : _api.models[_capabilityScope(model)]?.info;
    final window = AgentContextWindow(
      overhead: 0,
      maxInputTokens:
          details?.maxInputTokens ?? model?.cachedInputLimits[model.model],
    );
    var cut = window.prefixLength(turns, force: true);
    final complete = turns.last.role == 'assistant' && turns.last.calls.isEmpty;
    if (cut == 0) {
      if (!complete) return AgentCompactResult.tooShort;
      if (turns.first.isSummary) {
        final recent = turns.skip(1);
        if (AgentContextWindow.weight(AgentContextWindow.summarize(recent)) >=
            AgentContextWindow.size(recent)) {
          return AgentCompactResult.tooShort;
        }
      }
      cut = turns.length;
    }
    final older = turns.sublist(0, cut);
    if (older.first.isRemoteSummary &&
        (model == null || !older.first.canReplaySummary(model))) {
      older[0] = AgentTurn('user', older.first.text, isSummary: true);
    }
    var local = AgentContextWindow.summarize(older);
    var originalSize = AgentContextWindow.size(older);
    // A short greeting followed by a long exchange has no useful prefix.
    // Include the completed exchange instead of claiming the chat is short.
    if (cut < turns.length &&
        complete &&
        AgentContextWindow.weight(local) >= originalSize) {
      older.addAll(turns.skip(cut));
      cut = turns.length;
      local = AgentContextWindow.summarize(older);
      originalSize = AgentContextWindow.size(older);
    }
    final canShrink = AgentContextWindow.weight(local) < originalSize;
    final remote = model != null && _canCompact(model, details);
    if (!remote && !canShrink) return AgentCompactResult.tooShort;

    final generation = ++_generation;
    final cancel = _manualCompaction = Completer<void>();
    final scope = model == null ? null : _capabilityScope(model);
    bool current() {
      final latest = currentModel;
      return _live(generation) &&
          !cancel.isCompleted &&
          (latest == null ? null : _capabilityScope(latest)) == scope;
    }

    try {
      _setActivity(AgentActivityPhase.thinking, detail: '正在压缩上下文');
      if (!current()) return AgentCompactResult.cancelled;
      busy.value = true;
      AgentTurn? summary;
      if (remote && current()) {
        String? key;
        try {
          key = await Future.any([
            _secretStore.read(model.secretRef),
            cancel.future.then<String?>((_) => null),
          ]);
        } on Object {
          // A locked vault must not prevent local compression.
        }
        if (!current()) return AgentCompactResult.cancelled;
        if (key != null && key.trim().isNotEmpty) {
          final context = _RequestContext(
            _baseSystem,
            null,
            model,
            activeReasoningEffort,
          );
          summary = await _remoteSummary(
            context,
            cancel,
            generation,
            model,
            key,
            older,
            local,
            details,
            _api.models[_capabilityScope(model)]?.lastLimit,
            _projectTools(project),
          );
        }
      }
      if (!current()) return AgentCompactResult.cancelled;
      if (summary != null &&
          AgentContextWindow.weight(summary) >= originalSize) {
        summary = null;
      }
      if (summary == null && !canShrink) return AgentCompactResult.tooShort;
      final next = [summary ?? local, ...turns.skip(cut)];
      final previous = contextUsage;
      _setHistory(
        next,
        compacted: true,
        sample: model == null
            ? null
            : AgentContextSample(
                scope: _sampleScope(model),
                tokens: _estimateHistory(model, next),
                estimated: true,
                limit: previous.reference ? null : previous.limit,
              ),
      );
      _saveConversation();
      return summary == null
          ? AgentCompactResult.local
          : AgentCompactResult.remote;
    } finally {
      if (identical(_manualCompaction, cancel)) {
        _manualCompaction = null;
        if (_live(generation)) _startNextRequest();
      }
    }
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
        final cancel = Completer<void>();
        request.steerWaiter = cancel;
        try {
          summary = await _remoteSummary(
            context,
            cancel,
            generation,
            model,
            key,
            older,
            local,
            details,
            limit,
            projectTools,
          );
        } finally {
          if (identical(request.steerWaiter, cancel)) {
            request.steerWaiter = null;
          }
        }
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
    // Sample once per request, including tool follow-ups. Streaming deltas
    // don't rescan the history, and cancelled estimates are never archived.
    _activeSample.value = AgentContextSample(
      scope: _sampleScope(model),
      tokens: window.overhead + AgentContextWindow.size(turns),
      estimated: true,
      limit: details?.maxInputTokens ?? model.cachedInputLimits[model.model],
    );
  }

  Future<AgentTurn?> _remoteSummary(
    _RequestContext context,
    Completer<void> cancel,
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
    final endpoint = anthropic
        ? model.endpoint
        : model.endpoint.replace(
            pathSegments: [...model.endpoint.pathSegments, 'compact'],
          );
    final trace = _startModelCall(model, key, kind: 'contextCompaction');
    var outcome = CallOutcome.failed;
    try {
      final body = AgentApiCodec.request(
        model,
        context.system,
        older,
        anthropicMaxTokens: limit ?? 16000,
        effort: context.effort,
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
