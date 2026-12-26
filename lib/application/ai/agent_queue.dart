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
class AgentSessionMentionRange {
  const AgentSessionMentionRange({
    required this.start,
    required this.end,
    required this.session,
  });

  final int start;
  final int end;
  final Session session;
}

/// Snapshot of a pending queued message exposed to the UI Queue Dock.
class AgentQueuedItem {
  const AgentQueuedItem({
    required this.id,
    required this.entry,
    required this.text,
    required this.targets,
    required this.labels,
    required this.mentions,
  });

  final String id;
  final AgentEntry entry;
  final String text;
  final List<Session> targets;
  final Map<String, String> labels;
  final List<AgentSessionMentionRange> mentions;
}

class _AgentQueuedRequest {
  _AgentQueuedRequest({
    required this.id,
    required this.entry,
    required this.model,
    required this.reasoningEffort,
    required this.accessMode,
    this.mentions = const [],
    List<Session>? initialTargets,
    Map<String, String>? initialLabels,
    this.resuming = false,
  }) : currentEntry = entry,
       activeTargets = List<Session>.of(
         initialTargets ?? entry._references?.targets ?? const [],
       ),
       activeLabels = Map<String, String>.of(
         initialLabels ?? entry._references?.labels ?? const {},
       );

  final String id;
  final AgentEntry entry;
  AgentEntry currentEntry;
  final List<AgentSessionMentionRange> mentions;
  List<Session> get targets => entry._references!.targets;
  Map<String, String> get labels => entry._references!.labels;
  final List<Session> activeTargets;
  final Map<String, String> activeLabels;
  final List<_AgentQueuedRequest> pendingSteered = [];
  final List<_AgentQueuedRequest> consumedSteered = [];
  Completer<void>? steerWaiter;
  final AiModelConfig? model;
  final AiReasoningEffort? reasoningEffort;
  final AgentAccessMode? accessMode;
  final bool resuming;
  AiModelConfig? resolvedModel;
  AiReasoningEffort? resolvedEffort;
  AgentAccessMode? resolvedMode;
  String? system, anthropicScope;
  List<AgentTurn>? inFlightTurns;
  int inFlightResults = 0;
  final done = Completer<void>();
  _AgentTurnPreview? preview;
  AgentEntry? lastAnswer;

  AgentQueuedItem toQueuedItem() => AgentQueuedItem(
    id: id,
    entry: entry,
    text: entry.text,
    targets: List<Session>.unmodifiable(targets),
    labels: Map<String, String>.unmodifiable(labels),
    mentions: List<AgentSessionMentionRange>.unmodifiable(mentions),
  );

  void triggerSteer() {
    final waiter = steerWaiter;
    if (waiter != null && !waiter.isCompleted) waiter.complete();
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
    if (mentions.isNotEmpty) {
      final leadingTrim = input.length - input.trimLeft().length;
      final allowed = {for (final session in targets) session.id: session};
      final rebased = <AgentSessionMentionRange>[];
      for (final mention in mentions) {
        final session = allowed[mention.session.id];
        if (session == null || !identical(session, mention.session)) continue;
        final start = mention.start - leadingTrim;
        final end = mention.end - leadingTrim;
        if (start >= 0 && end <= text.length && start < end) {
          rebased.add(
            AgentSessionMentionRange(start: start, end: end, session: session),
          );
        }
      }
      rebased.sort((a, b) => a.start.compareTo(b.start));
      return List<AgentSessionMentionRange>.unmodifiable(rebased);
    }
    if (targets.isEmpty || labels.isEmpty) return const [];
    final inferred = <AgentSessionMentionRange>[];
    for (final target in targets) {
      final label = labels[target.id];
      if (label == null || label.isEmpty) continue;
      var cursor = 0;
      while (cursor <= text.length - label.length) {
        final index = text.indexOf(label, cursor);
        if (index < 0) break;
        final end = index + label.length;
        final overlaps = inferred.any(
          (existing) => index < existing.end && end > existing.start,
        );
        if (!overlaps) {
          inferred.add(
            AgentSessionMentionRange(start: index, end: end, session: target),
          );
        }
        cursor = end;
      }
    }
    inferred.sort((a, b) => a.start.compareTo(b.start));
    return List<AgentSessionMentionRange>.unmodifiable(inferred);
  }

  List<AgentQueuedItem> _queuedItems() => [
    for (final request in _queue.pending.value) request.toQueuedItem(),
  ];

  _AgentQueuedRequest? _takePending(String id) {
    _AgentQueuedRequest? found;
    for (final item in _queue.pending.value) {
      if (item.id == id) {
        found = item;
        break;
      }
    }
    if (found == null) return null;
    _queue.pending.update((queue) => queue!.remove(found));
    return found;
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

  bool _removeQueued(String id) {
    if (isClosed) return false;
    final request = _takePending(id);
    if (request == null) return false;
    entries.remove(request.entry);
    if (!request.done.isCompleted) request.done.complete();
    if (entries.isNotEmpty) _saveConversation();
    return true;
  }

  AgentQueuedItem? _recallQueued(String id) {
    if (isClosed) return null;
    final request = _takePending(id);
    if (request == null) return null;
    final snapshot = request.toQueuedItem();
    entries.remove(request.entry);
    if (!request.done.isCompleted) request.done.complete();
    if (entries.isNotEmpty) _saveConversation();
    return snapshot;
  }

  bool _sendQueuedNow(String id) {
    if (isClosed) return false;
    _AgentQueuedRequest? candidate;
    for (final item in _queue.pending.value) {
      if (item.id == id) {
        candidate = item;
        break;
      }
    }
    if (candidate == null) return false;
    if (project != null && (!project!.active || candidate.targets.isNotEmpty)) {
      error.value = '远端项目不可用，请重新引用';
      return false;
    }
    if (candidate.targets.any((target) => _boundSession(target) == null)) {
      error.value = '排队消息引用的会话已关闭或重连，请重新选择会话后发送';
      return false;
    }
    final request = _takePending(id);
    if (request == null) return false;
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
      active.triggerSteer();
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
      reasoningEffort: modesLoaded ? reasoningEffort.value : null,
      accessMode: modesLoaded ? accessMode.value : null,
    );
    _queue.pending.update((queue) => queue!.addLast(request));
    _addEntry(request.entry);
    _startNextRequest();
    return request.done.future;
  }

  void _startNextRequest() {
    if (isClosed || _queue.active != null) return;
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
    _tools.activeTargets = List<Session>.unmodifiable(request.activeTargets);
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
    _saveConversation();
    if (paused && _live(generation)) canContinueTurn.value = true;
    if (_live(generation)) _startNextRequest();
  }

  void _discardContinuation() {
    _queue.continuation = null;
    canContinueTurn.value = false;
  }

  Future<void> _continueLastTurn() async {
    final previous = _queue.continuation;
    if (previous == null || _queue.active != null || isClosed) return;
    final model = previous.resolvedModel;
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
    final next =
        _AgentQueuedRequest(
            id: 'q-${++_queue.nextId}',
            entry: previous.currentEntry,
            model: model,
            reasoningEffort: previous.resolvedEffort,
            accessMode: previous.resolvedMode,
            initialTargets: previous.activeTargets,
            initialLabels: previous.activeLabels,
            resuming: true,
          )
          ..system = previous.system
          ..anthropicScope = previous.anthropicScope
          ..lastAnswer = previous.lastAnswer;
    _discardContinuation();
    _queue.pending.update((queue) => queue!.addFirst(next));
    _startNextRequest();
    await next.done.future;
  }

  void _checkpoint(
    _AgentQueuedRequest request,
    List<AgentTurn> turns, {
    bool deferredSave = true,
  }) {
    request.currentEntry._hasToolCheckpoint = true;
    _trimHistory(turns);
    _setHistory(List.of(turns));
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
    _checkpoint(request, complete, deferredSave: false);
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
        if (!steered.done.isCompleted) steered.done.complete();
      }
      for (final steered in active.consumedSteered) {
        if (!steered.done.isCompleted) steered.done.complete();
      }
      if (!active.done.isCompleted) active.done.complete();
    }
    for (final request in pending) {
      request.entry.requestState.value = AgentRequestState.cancelled;
      if (!request.done.isCompleted) request.done.complete();
    }
  }
}
