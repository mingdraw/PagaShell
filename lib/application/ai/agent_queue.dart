part of 'agent_controller.dart';

typedef _AgentSessionReferences = ({
  List<Session> targets,
  Map<String, String> labels,
});

/// 仅用于本轮回复下的工作区跳转。不持有连接，不写入历史，也不按主机重新匹配。
class AgentSessionLink {
  AgentSessionLink._(Session session, String? label)
    : id = session.id,
      label = label ?? session.title,
      _connection = _weak(session.engineSession ?? session.desktopSession),
      _terminal = _weak(session.terminal);

  final String id;
  final String label;
  final WeakReference<Object>? _connection;
  final WeakReference<Object>? _terminal;

  static WeakReference<Object>? _weak(Object? value) =>
      value == null ? null : WeakReference(value);

  Session? resolve(SessionController sessions) {
    final current = sessions.sessionById(id);
    final connection = _connection?.target;
    if (current == null ||
        current.phase != SessionPhase.ready ||
        connection == null) {
      return null;
    }
    if (current.kind == SessionKind.remoteDesktop) {
      return identical(current.desktopSession, connection) ? current : null;
    }
    return current.kind == SessionKind.terminal &&
            current.terminal != null &&
            identical(current.engineSession, connection) &&
            identical(current.terminal, _terminal?.target)
        ? current
        : null;
  }
}

/// Pure-Dart text offset range for a session mention inside a queued message.
class const AgentSessionMentionRange({
  required final int start,
  required final int end,
  required final Session session,
});

/// Snapshot of a pending queued message exposed to the UI Queue Dock.
class const AgentQueuedItem({
  required final String id,
  required final AgentEntry entry,
  required final String text,
  required final List<Session> targets,
  required final Map<String, String> labels,
  required final List<AgentSessionMentionRange> mentions,
});

class _AgentQueuedRequest {
  _AgentQueuedRequest({
    required this.id,
    required this.entry,
    required this.model,
    required this.reasoningEffort,
    required this.accessMode,
    this.mentions = const [],
    this.context,
    this.lastAnswer,
    DesktopCaller? desktopCaller,
    _DesktopTask? desktop,
    _AgentSessionReferences? resume,
  }) : currentEntry = entry,
       desktopCaller = desktopCaller ?? (mcp: false, identity: Object()),
       desktop = desktop ?? _DesktopTask(),
       resuming = resume != null {
    if (resume != null) {
      activeTargets = List.of(resume.targets);
      activeLabels = Map.of(resume.labels);
    }
  }

  final String id;
  final AgentEntry entry;
  // The step budget may pause a mixed task. Only its explicit continuation
  // inherits the identity, never a queued message or a new conversation.
  final DesktopCaller desktopCaller;
  final _DesktopTask desktop;
  AgentEntry currentEntry;
  // Only scope discovery when the user explicitly names a desktop protocol.
  // Referenced or newly connected sessions always take precedence.
  static final _visualTarget = RegExp(
    r'\b(?:rdp|vnc)\b|远程桌面|遠端桌面|remote desktop',
    caseSensitive: false,
  );
  static final _otherTarget = RegExp(
    r'\b(?:ssh|sftp|mosh|telnet|terminal)\b|终端|終端',
    caseSensitive: false,
  );
  bool get desktopDiscovery =>
      _visualTarget.hasMatch(currentEntry.text) &&
      !_otherTarget.hasMatch(currentEntry.text);
  final List<AgentSessionMentionRange> mentions;
  List<Session> get targets => entry._references!.targets;
  Map<String, String> get labels => entry._references!.labels;
  // 待发消息只保留不可变快照，真正执行时才复制可扩展的目标集合。
  late List<Session> activeTargets = List.of(targets);
  late Map<String, String> activeLabels = Map.of(labels);
  final List<_AgentQueuedRequest> pendingSteered = [];
  final List<_AgentQueuedRequest> consumedSteered = [];
  Completer<void>? steerWaiter;
  AiModelConfig? model;
  DesktopVisionWarning? lastVisionWarning;
  AiReasoningEffort? reasoningEffort;
  AgentAccessMode? accessMode;
  final bool resuming;
  _RequestContext? context;
  List<AgentTurn>? inFlightTurns;
  int inFlightResults = 0;
  final done = Completer<void>();
  _AgentTurnPreview? preview;
  AgentEntry? lastAnswer;

  AgentQueuedItem toQueuedItem() => AgentQueuedItem(
    id: id,
    entry: entry,
    text: entry.text,
    targets: targets,
    labels: labels,
    mentions: mentions,
  );

  void complete() {
    for (final request in [...pendingSteered, ...consumedSteered, this]) {
      if (!request.done.isCompleted) request.done.complete();
    }
  }

  void interrupt(AgentRequestState state) {
    final current = preview;
    preview = null;
    final answer = current?.interrupt(state) ?? lastAnswer;
    answer?.requestState.value = state;
  }
}

class _AgentQueueState {
  final pending = ListQueue<_AgentQueuedRequest>().obs;
  int nextId = 0;
  _AgentQueuedRequest? active;
  _AgentQueuedRequest? continuation;
}

extension _AgentQueueOperations on AgentController {
  List<AgentSessionMentionRange> _rebaseMentions(
    String input,
    String text,
    List<Session> targets,
    Map<String, String> labels,
    List<AgentSessionMentionRange> mentions,
  ) {
    final ranges = <AgentSessionMentionRange>[];
    if (mentions.isNotEmpty) {
      final leadingTrim = input.length - input.trimLeft().length;
      final allowed = {for (final session in targets) session.id: session};
      for (final mention in mentions) {
        final session = allowed[mention.session.id];
        if (session == null || !identical(session, mention.session)) continue;
        final start = mention.start - leadingTrim;
        final end = mention.end - leadingTrim;
        if (start >= 0 && end <= text.length && start < end) {
          ranges.add(
            AgentSessionMentionRange(start: start, end: end, session: session),
          );
        }
      }
    } else {
      for (final target in targets) {
        final label = labels[target.id];
        if (label == null || label.isEmpty) continue;
        for (final match in label.allMatches(text)) {
          if (ranges.any(
            (range) => match.start < range.end && match.end > range.start,
          )) {
            continue;
          }
          ranges.add(
            AgentSessionMentionRange(
              start: match.start,
              end: match.end,
              session: target,
            ),
          );
        }
      }
    }
    ranges.sort((a, b) => a.start.compareTo(b.start));
    return List.unmodifiable(ranges);
  }

  _AgentQueuedRequest? _pendingRequest(String id) =>
      _queue.pending.value.where((item) => item.id == id).firstOrNull;

  bool _takePending(_AgentQueuedRequest request) {
    final pending = _queue.pending;
    if (!pending.value.remove(request)) return false;
    pending.refresh();
    return true;
  }

  int _activeTailIndex() {
    final pending = _queue.pending.value;
    if (pending.isEmpty) return entries.length;
    final index = entries.lastIndexOf(pending.first.entry);
    return index < 0 ? entries.length : index;
  }

  void _moveEntryToActiveTail(AgentEntry entry) {
    entries.remove(entry);
    final insertAt = _activeTailIndex();
    if (insertAt < entries.length) {
      entries.insert(insertAt, entry);
    } else {
      entries.add(entry);
    }
  }

  AgentQueuedItem? _recallQueued(String id) {
    if (isClosed) return null;
    final request = _pendingRequest(id);
    if (request == null || !_takePending(request)) return null;
    final snapshot = request.toQueuedItem();
    entries.remove(request.entry);
    request.complete();
    if (entries.isNotEmpty) _saveConversation();
    return snapshot;
  }

  bool _sendQueuedNow(String id) {
    if (isClosed) return false;
    final request = _pendingRequest(id);
    if (request == null) return false;
    if (project != null && (!project!.active || request.targets.isNotEmpty)) {
      error.value = '远端项目不可用，请重新引用';
      return false;
    }
    if (request.targets.any((target) => _boundSession(target) == null)) {
      error.value = '排队消息引用的会话已关闭或重连，请重新选择会话后发送';
      return false;
    }
    if (!_takePending(request)) return false;
    final active = _queue.active;
    if (active == null) {
      _discardContinuation();
      _moveEntryToActiveTail(request.entry);
      _queue.pending.update((queue) => queue!.addFirst(request));
      _startNextRequest();
      return true;
    }
    _moveEntryToActiveTail(request.entry);
    request.entry._steeredPending.value = true;
    request.entry.requestState.value = AgentRequestState.running;
    active.pendingSteered.add(request);
    error.value = null;
    if (active.steerWaiter case final waiter? when !waiter.isCompleted) {
      _api.activeStream?.cancel();
      if (identical(active.steerWaiter, waiter) && !waiter.isCompleted) {
        waiter.complete();
      }
    }
    return true;
  }

  Future<void> _enqueue(
    String input, {
    List<Session>? referencedSessions,
    required Map<String, String> referenceLabels,
    List<AgentSessionMentionRange> mentions = const [],
  }) {
    final text = input.trim();
    if (text.isEmpty || isClosed) return Future<void>.value();
    if (project != null &&
        (!project!.active ||
            (referencedSessions ?? selectedSessions).isNotEmpty)) {
      error.value = '远端项目不可用，请重新引用';
      return Future<void>.value();
    }
    if (text.length > 20000) {
      error.value = '消息过长，请缩短后发送';
      return Future<void>.value();
    }
    if (modesLoaded) _syncModes();
    _discardContinuation();
    // Copy before any asynchronous work. An explicit reference that becomes
    // stale is checked by _runRequest, never silently replaced by the draft.
    final targets = List<Session>.unmodifiable(
      {
        for (final session in referencedSessions ?? selectedSessions)
          session.id: session,
      }.values,
    );
    final labels = Map<String, String>.unmodifiable(referenceLabels);
    final request = _AgentQueuedRequest(
      id: 'q-${++_queue.nextId}',
      entry: AgentEntry(
        AgentEntryKind.user,
        text,
        requestState: AgentRequestState.queued,
        hadSessionReferences: targets.isNotEmpty,
        sessionLinks: [
          for (final session in targets)
            AgentSessionLink._(session, labels[session.id]),
        ],
      ).._references = (targets: targets, labels: labels),
      mentions: _rebaseMentions(input, text, targets, labels, mentions),
      model: currentModel,
      reasoningEffort: modesLoaded ? activeReasoningEffort : null,
      accessMode: modesLoaded ? accessMode.value : null,
    );
    _queue.pending.update((queue) => queue!.addLast(request));
    _addEntry(request.entry);
    _startNextRequest();
    return request.done.future;
  }

  void _startNextRequest() {
    if (isClosed || _queue.active != null || _compactionCancel != null) return;
    if (_queue.continuation != null || _queue.pending.value.isEmpty) {
      _setActivity(AgentActivityPhase.thinking);
      busy.value = false;
      return;
    }
    final request = _queue.pending.value.first;
    final generation = ++_generation;
    _queue.active = request;
    _queue.pending.update((queue) => queue!.removeFirst());
    bool current() => _live(generation) && identical(_queue.active, request);
    if (!current()) return;
    _tools.activeTargets = request.activeTargets;
    // 续跑复用同一条用户消息的秒表，排队和等待继续的时间不计入用时。
    (request.currentEntry._turnTimer ??= _createTurnTimer()).start();
    request.currentEntry.requestState.value = AgentRequestState.running;
    if (!current()) return;
    error.value = null;
    if (!current()) return;
    _setActivity(AgentActivityPhase.thinking);
    if (!current()) return;
    busy.value = true;
    if (current()) unawaited(_runRequest(request, generation));
  }

  void _finishRequest(
    _AgentQueuedRequest request,
    int generation, {
    required bool committed,
    required bool paused,
  }) {
    if (!_live(generation)) return;
    request.currentEntry._turnTimer?.stop();
    if (!committed && !paused) _rejectPending();
    if (!_live(generation)) return;
    request.currentEntry.requestError.value = committed || paused
        ? null
        : error.value;
    if (!_live(generation)) return;
    request.currentEntry._steeredPending.value = false;
    if (committed) {
      request.entry._references = null;
      for (final steered in request.consumedSteered) {
        steered.entry._references = null;
      }
    }
    if (!committed && !paused) {
      for (final steered in request.pendingSteered) {
        steered.entry._steeredPending.value = false;
        steered.entry.requestError.value = error.value;
        steered.entry.requestState.value = AgentRequestState.failed;
      }
    }
    request.currentEntry.requestState.value = committed || paused
        ? AgentRequestState.completed
        : AgentRequestState.failed;
    if (!_live(generation)) return;
    _tools.activeTargets = const [];
    _queue.active = null;
    _releaseUnusedBackgroundSsh();
    _saveConversation();
    if (paused && _live(generation)) canContinueTurn.value = true;
    if (_live(generation)) _startNextRequest();
  }

  void _discardContinuation({bool resuming = false}) {
    final previous = _queue.continuation;
    _queue.continuation = null;
    if (!resuming && previous != null) _desktop?.revoke(previous.desktopCaller);
    canContinueTurn.value = false;
  }

  Future<void> _continueLastTurn() async {
    final previous = _queue.continuation;
    if (previous == null || _queue.active != null || isClosed) return;
    final model = previous.model;
    final current = currentModel;
    if (model == null ||
        current == null ||
        current.id != model.id ||
        current.format != model.format ||
        current.geminiApiKeyHeader != model.geminiApiKeyHeader ||
        AgentApiCodec.responsesScope(current) !=
            AgentApiCodec.responsesScope(model) ||
        previous.activeTargets.any((target) => _boundSession(target) == null)) {
      _discardContinuation();
      error.value = '原模型或会话已变更，请重新选择后发送';
      _startNextRequest();
      return;
    }
    final next = _AgentQueuedRequest(
      id: 'q-${++_queue.nextId}',
      entry: previous.currentEntry,
      model: model,
      reasoningEffort: previous.reasoningEffort,
      accessMode: previous.accessMode,
      resume: (targets: previous.activeTargets, labels: previous.activeLabels),
      desktopCaller: previous.desktopCaller,
      desktop: previous.desktop,
      context: previous.context,
      lastAnswer: previous.lastAnswer,
    );
    _discardContinuation(resuming: true);
    _queue.pending.update((queue) => queue!.addFirst(next));
    _startNextRequest();
    await next.done.future;
  }

  void _checkpoint(
    _AgentQueuedRequest request,
    List<AgentTurn> turns, {
    AgentContextSample? sample,
    bool deferredSave = true,
  }) {
    request.currentEntry._hasToolCheckpoint = true;
    if (sample != null && turns.last.role == 'tool') {
      final start =
          turns.lastIndexWhere((turn) => turn.role == 'assistant') + 1;
      sample = sample.withToolResults(
        AgentContextWindow.size(turns.skip(start)),
      );
    }
    _setHistory(List.of(turns), sample: sample);
    _saveConversation(deferred: deferredSave);
  }

  void _preserveInterruptedBatch(_AgentQueuedRequest? request) {
    final turns = request?.inFlightTurns;
    if (request == null || turns == null) return;
    request.inFlightTurns = null;
    final assistant = turns.lastWhere((turn) => turn.role == 'assistant');
    final complete = [
      ...turns,
      for (var i = request.inFlightResults; i < assistant.calls.length; i++)
        AgentTurn(
          'tool',
          i == request.inFlightResults
              ? 'Interrupted: result unavailable; the operation may have started. Verify before retrying.'
              : 'Not invoked: user interrupted this batch.',
          toolCallId: assistant.calls[i].id,
        ),
    ];
    _checkpoint(
      request,
      complete,
      sample: _activeSample.value,
      deferredSave: false,
    );
  }

  void _cancelQueuedRequests() {
    final active = _queue.active;
    final pending = _queue.pending.value.toList();
    _queue.active = null;
    _queue.pending.update((queue) => queue!.clear());
    if (active != null) {
      active.steerWaiter = null;
      active.entry._turnTimer?.stop();
      active.currentEntry._turnTimer?.stop();
      active.currentEntry._steeredPending.value = false;
      active.currentEntry.requestState.value = AgentRequestState.cancelled;
      for (final steered in active.pendingSteered) {
        steered.entry._steeredPending.value = false;
        steered.entry.requestState.value = AgentRequestState.cancelled;
      }
      active.complete();
    }
    for (final request in pending) {
      request.entry.requestState.value = AgentRequestState.cancelled;
      request.complete();
    }
  }
}
