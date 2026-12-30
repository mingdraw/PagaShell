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
  static final _toolCosts = <(AiApiFormat, bool, bool, bool, bool), int>{};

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
    final desktop = _desktopAvailable;
    final focused = _desktopOnly;
    final capabilities = _modelCapabilities(model);
    final visual = desktop && capabilities.supportsVision != false;
    int toolCost() {
      final body = AgentApiCodec.request(
        model,
        '',
        const [],
        remoteCode: code,
        desktop: desktop,
        desktopOnly: focused,
        capabilities: capabilities,
        projectTools: projectTools,
      );
      return estimateAgentTokens(jsonEncode(body['tools']));
    }

    return projectTools != null
        ? toolCost()
        : _toolCosts.putIfAbsent((
            model.format,
            code,
            desktop,
            focused,
            visual,
          ), toolCost);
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
        : _api.models[_capabilityScope(model)]?.maxInputTokens ??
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
    final output = AgentContextWindow.weight(reply.turn);
    return AgentContextSample(
      scope: request.scope,
      tokens:
          reply.contextTokens ??
          (reply.usage?.input ?? request.tokens) + output,
      localTokens: (request.localTokens ?? request.tokens) + output,
      estimated: reply.contextTokens == null,
      limit: request.limit,
    );
  }

  AgentContextWindow _contextWindow(
    AiModelConfig model,
    _RequestContext context,
    int? maxInput,
    List<Map<String, Object>>? projectTools, {
    required int questionTokens,
    required bool force,
  }) {
    final overhead = context.systemTokens + _toolTokens(model, projectTools);
    final reference = AgentContextWindow.referenceLimit(model.model);
    final limit = maxInput ?? reference;
    final room = limit == null
        ? null
        : AgentContextWindow.threshold(limit) - overhead;
    // A snapshot is optional. The model can still use read_terminal_output.
    // Never cut the actual question or remove access policies to fit a snapshot.
    if (force ||
        (room != null &&
            context.snapshotTokens > min(room ~/ 3, room - questionTokens))) {
      context.terminalSnapshot = null;
    }
    return AgentContextWindow(
      overhead:
          overhead +
          (context.terminalSnapshot == null ? 0 : context.snapshotTokens),
      maxInputTokens: maxInput,
      referenceTokens: reference,
    );
  }

  // Commit the compressed prefix independently of the next reply. Stopping or
  // retrying that reply must not pay for the same remote compaction twice.
  void _commitCompaction(
    AiModelConfig? model,
    List<AgentTurn> history, {
    required int? inputLimit,
    required bool remote,
    required bool attemptedRemote,
  }) {
    _setHistory(
      history,
      compacted: true,
      sample: model == null
          ? null
          : AgentContextSample(
              scope: _sampleScope(model),
              tokens: _estimateHistory(model, history),
              estimated: true,
              limit: inputLimit,
            ),
    );
    // These markers are part of the transcript only, never the model input.
    final label = remote
        ? '上下文已远程压缩'
        : attemptedRemote
        ? '远程压缩未生效，已在本地压缩'
        : '上下文已本地压缩';
    _addEntry(AgentEntry(AgentEntryKind.compaction, label));
  }

  void _rejectRemoteSummary(AiModelConfig model, List<AgentTurn> turns) {
    _api.unsupportedCompaction.add(_capabilityScope(model));
    final local = AgentTurn('user', turns.first.text, isSummary: true);
    turns[0] = local;
    final previous = _activeTailIndex() - 1;
    if (previous >= 0 && entries[previous].kind == AgentEntryKind.compaction) {
      // The very first replay of this summary failed. Correct its marker.
      entries[previous] = AgentEntry(
        AgentEntryKind.compaction,
        '远程压缩未生效，已在本地压缩',
      );
    } else {
      _addEntry(
        AgentEntry(AgentEntryKind.compaction, '远程摘要已失效，已改用本地摘要'),
        persist: false,
      );
    }
    if (_history.firstOrNull?.isRemoteSummary ?? false) {
      _setHistory([local, ..._history.skip(1)]);
    }
    _saveConversation();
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
        _compactionCancel != null ||
        _storage.openingId != null) {
      return AgentCompactResult.busy;
    }
    final turns = List<AgentTurn>.of(_history);
    if (turns.isEmpty ||
        !turns.any((turn) => turn.role == 'user' && !turn.isSummary)) {
      return AgentCompactResult.tooShort;
    }
    final model = currentModel;
    final details = model == null ? null : _modelCapabilities(model);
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
    final cancel = _compactionCancel = Completer<void>();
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
      var attemptedRemote = false;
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
          attemptedRemote = true;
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
            details?.maxOutputTokens,
            _projectTools(project),
          );
        }
      }
      if (!current()) return AgentCompactResult.cancelled;
      if (summary == null && !canShrink) return AgentCompactResult.tooShort;
      final next = [summary ?? local, ...turns.skip(cut)];
      final previous = contextUsage;
      _commitCompaction(
        model,
        next,
        inputLimit: previous.reference ? null : previous.limit,
        remote: summary != null,
        attemptedRemote: attemptedRemote,
      );
      return summary == null
          ? AgentCompactResult.local
          : AgentCompactResult.remote;
    } finally {
      if (identical(_compactionCancel, cancel)) {
        _compactionCancel = null;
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
    Iterable<AgentTurn> observations = const [],
  }) async {
    final context = request.context!;
    final scope = _sampleScope(model);
    final previous = _historySample?.scope == scope ? _historySample : null;
    final inputLimit =
        details?.maxInputTokens ??
        model.cachedInputLimits[model.model] ??
        previous?.limit;
    final hadSnapshot = context.terminalSnapshot != null;
    final question = turns.lastWhere((t) => t.role == 'user' && !t.isSummary);
    final window = _contextWindow(
      model,
      context,
      inputLimit,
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
    var localTokens = window.overhead + AgentContextWindow.size(turns);
    var used = localTokens;
    if (previous != null && !changed) {
      // The provider's last total includes the previous system, tools and
      // snapshot. Adjust only for changes since that exact request.
      final baseline =
          previous.localTokens ?? _estimateHistory(model, _history);
      used = max(0, previous.tokens + localTokens - baseline);
    }
    AgentContextSample estimate() => AgentContextSample(
      scope: scope,
      tokens: used,
      localTokens: localTokens,
      estimated: true,
      limit: inputLimit,
    );

    if (force || window.shouldCompact(used)) {
      // New questions (including steering messages) are not committed until
      // a response or completed tool batch. Keep them outside the summary.
      final pending = turns.length - _history.length;
      final cut = min(
        _history.length,
        window.prefixLength(turns, force: force, usedTokens: used),
      );
      var attemptedRemote = false;
      var compressed = false;
      if (cut > 0) {
        final older = turns.sublist(0, cut);
        final local = AgentContextWindow.summarize(older);
        AgentTurn? summary;
        if (_canCompact(model, details)) {
          attemptedRemote = true;
          // Steering only changes the uncommitted suffix. Let it reuse the
          // in-flight summary instead of starting another paid request.
          _activeSample.value = estimate();
          if (!_live(generation)) return;
          final cancel = _compactionCancel = Completer<void>();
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
            if (identical(_compactionCancel, cancel)) {
              _compactionCancel = null;
            }
          }
          if (!_live(generation) || cancel.isCompleted) return;
        }
        if (summary != null ||
            AgentContextWindow.weight(local) < AgentContextWindow.size(older)) {
          turns.replaceRange(0, cut, [summary ?? local]);
          compressed = true;
        }
      }
      if (window.bound(
        turns,
        force: force && !compressed,
        usedTokens: compressed ? null : used,
        observations: observations,
      )) {
        compressed = true;
      }
      if (compressed) {
        changed = true;
        used = localTokens = window.overhead + AgentContextWindow.size(turns);
        _commitCompaction(
          model,
          turns.sublist(0, turns.length - pending),
          inputLimit: inputLimit,
          remote: attemptedRemote && turns.first.isRemoteSummary,
          attemptedRemote: attemptedRemote,
        );
        if (!_live(generation)) return;
      }
    }
    if (!window.fitsInput(turns, usedTokens: used) ||
        (force && !changed && !hadSnapshot)) {
      throw _contextFull;
    }
    _activeSample.value = estimate();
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
    _setActivity(AgentActivityPhase.compacting);
    if (!_live(generation) || cancel.isCompleted) return null;
    final anthropic = model.format == AiApiFormat.anthropic;
    final scope = _capabilityScope(model);
    final endpoint = anthropic
        ? model.endpoint
        : model.endpoint.replace(
            pathSegments: [...model.endpoint.pathSegments, 'compact'],
          );
    final trace = _startModelCall(model, key, kind: 'contextCompaction');
    if (trace != null &&
        (_desktopAvailable || older.any((turn) => turn.usesDesktop))) {
      trace.omitContent();
    }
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
        desktop: _desktopAvailable,
        desktopOnly: _desktopOnly,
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
      if (AgentContextWindow.weight(summary) >=
          AgentContextWindow.size(older)) {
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
