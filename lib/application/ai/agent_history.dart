part of 'agent_controller.dart';

final _whitespaceCollapse = RegExp(r'\s+');
const _historyReadError = '历史对话读取失败，请检查本地存储和凭据保险库后重试';

class _AgentHistoryState {
  final conversations = <AgentConversationSummary>[].obs;
  final currentConversationId = RxnString();
  final loadingHistory = false.obs;
  final historyLoadFailed = false.obs;
  final historyError = RxnString();
  Future<void>? loading;
  Future<void> persistence = Future<void>.value();
  final unsaved = <String, AgentConversation>{};
  final deleting = <String>{};
  final deleted = <String>{};
  bool needsTitle = false;
  final naming = <String>{};
  String? failedDeleteId;
  String? openingId;
  int openRevision = 0;
  Timer? saveDebounce;
  bool savePending = false;
  final turnWeights = Map<AgentTurn, int>.identity();
  List<Map<String, dynamic>>? serializedTurns;
}

extension _AgentHistoryOperations on AgentController {
  Future<void> _loadConversations({bool retry = false}) {
    if (_storage.loading != null && (!retry || loadingHistory.value)) {
      return _storage.loading!;
    }
    loadingHistory.value = true;
    return _storage.loading = (() async {
      try {
        final saved = await _conversations.readSummaries();
        if (isClosed) return;
        final merged = {
          for (final item in saved)
            if (!_storage.deleted.contains(item.id)) item.id: item,
        };
        for (final item in conversations) {
          if (!_storage.deleted.contains(item.id)) merged[item.id] = item;
        }
        conversations.value = merged.values.toList()
          ..sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
        historyLoadFailed.value = false;
        if (_storage.unsaved.isEmpty && _storage.failedDeleteId == null) {
          historyError.value = null;
        }
      } on Object {
        if (!isClosed) {
          historyLoadFailed.value = true;
          historyError.value = _historyReadError;
        }
      } finally {
        if (!isClosed) loadingHistory.value = false;
      }
    })();
  }

  Future<bool> _persist(Future<void> Function() action) {
    final done = Completer<bool>();
    _storage.persistence = _storage.persistence.then((_) async {
      try {
        await action();
        done.complete(true);
      } on Object {
        if (!isClosed) {
          historyError.value = '历史对话保存或删除失败，请重试';
        }
        done.complete(false);
      }
    });
    return done.future;
  }

  void _addEntry(AgentEntry entry, {bool persist = true}) {
    // 排队的用户消息位于末尾，工具和回复一次插到首条排队消息之前。
    final pending = _queue.pending.value;
    final nextUser = entry.kind == AgentEntryKind.user || pending.isEmpty
        ? -1
        : entries.lastIndexOf(pending.first.entry);
    if (nextUser < 0) {
      entries.add(entry);
    } else {
      entries.insertAll(nextUser, [entry]);
    }
    if (persist) _saveConversation();
  }

  void _setHistory(List<AgentTurn> next) {
    _history = next;
    _storage.serializedTurns = null;
  }

  void _cancelPendingSave() {
    _storage.saveDebounce?.cancel();
    _storage.saveDebounce = null;
    _storage.savePending = false;
  }

  void _flushPendingSave() {
    if (!_storage.savePending) return;
    _cancelPendingSave();
    _saveConversationNow();
  }

  void _saveConversation({bool deferred = false}) {
    if (project != null || entries.isEmpty || isClosed) return;
    if (deferred) {
      _storage.savePending = true;
      _storage.saveDebounce ??= Timer(const Duration(milliseconds: 2000), () {
        _storage.saveDebounce = null;
        if (!isClosed && _storage.savePending) {
          _storage.savePending = false;
          _saveConversationNow();
        }
      });
      return;
    }
    _cancelPendingSave();
    _saveConversationNow();
  }

  void _saveConversationNow() {
    if (project != null || entries.isEmpty) return;
    final now = DateTime.now();
    if (currentConversationId.value == null) {
      _storage.needsTitle = _shouldNameConversations?.call() ?? false;
    }
    final id = currentConversationId.value ??= List.generate(
      16,
      (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    if (_storage.deleting.contains(id) || _storage.deleted.contains(id)) return;
    final previous = conversations.where((item) => item.id == id).firstOrNull;
    final serializedTurns = _storage.serializedTurns ??= List.unmodifiable(
      _history.map((turn) => turn.toJson()),
    );
    final snapshot = AgentConversation(
      id: id,
      title: previous?.title ?? _firstMessageTitle(),
      createdAt: previous?.createdAt ?? now,
      updatedAt: now,
      model: _conversationModel ?? currentModel?.model ?? '',
      messages: List.unmodifiable(entries.map((entry) => entry.toMessage())),
      turns: serializedTurns,
      historyTrimmed: historyTrimmed.value,
      historyRevision: _historyRevision,
      error: error.value,
    );
    // 续写最近的对话只更新首项，不复制整个目录或通知临时空列表。
    if (conversations.firstOrNull?.id == id) {
      conversations[0] = snapshot.summary;
    } else {
      conversations.value = [
        snapshot.summary,
        for (final item in conversations)
          if (item.id != id) item,
      ];
    }
    _queueSave(snapshot);
  }

  void _queueSave(AgentConversation snapshot) {
    final id = snapshot.id;
    if (_storage.deleting.contains(id) || _storage.deleted.contains(id)) return;
    _storage.unsaved[id] = snapshot;
    unawaited(_persist(() => _writeLatest(id)));
  }

  Future<void> _writeLatest(String id) async {
    await loadConversations();
    if (historyLoadFailed.value) throw const FormatException();
    if (_storage.deleted.contains(id)) return;
    // 写入排队期间可能又产生了更新的快照。旧任务只写最新一份，避免重复加密落库。
    final latest = _storage.unsaved[id];
    if (latest != null) {
      await _conversations.save(latest);
      if (identical(_storage.unsaved[id], latest)) {
        _storage.unsaved.remove(id);
      }
    }
    if (!isClosed &&
        _storage.unsaved.isEmpty &&
        _storage.failedDeleteId == null) {
      historyError.value = null;
    }
  }

  Future<void> _retryHistory() async {
    if (historyLoadFailed.value) await loadConversations(retry: true);
    if (historyLoadFailed.value) return;
    for (final snapshot in _storage.unsaved.values.toList()) {
      _queueSave(snapshot);
    }
    await historySaved;
    final deletion = _storage.failedDeleteId;
    if (deletion != null) await deleteConversation(deletion);
  }

  /// 窗口关闭和系统退出均先排空本地写入，不等待仍在服务商运行的请求。
  Future<bool> _prepareForExit() async {
    _storage.naming.clear();
    stop();
    await modesSaved;
    if (_modesDirty) await retryModes();
    await historySaved;
    if (_storage.unsaved.isNotEmpty || _storage.failedDeleteId != null) {
      await retryHistory();
    }
    await _flushModelCalls?.call();
    return !_modesDirty &&
        _storage.unsaved.isEmpty &&
        _storage.failedDeleteId == null;
  }

  void _cancelHistoryOpen() {
    _storage.openRevision++;
    _storage.openingId = null;
  }

  Future<bool> _restoreLastConversation(
    String? preferredId,
    bool Function() canApply,
  ) async {
    final revision = _storage.openRevision;
    bool idle() =>
        !isClosed &&
        currentConversationId.value == null &&
        entries.isEmpty &&
        !busy.value &&
        project == null &&
        selectedSessions.isEmpty &&
        canApply();
    if (!idle() || _storage.openingId != null) return false;
    await loadConversations();
    // 在目录加载期间，用户可能已主动新建、发送或选择了另一条对话。
    if (!idle() || revision != _storage.openRevision || conversations.isEmpty) {
      return false;
    }
    final id = conversations.any((item) => item.id == preferredId)
        ? preferredId!
        : conversations.first.id;
    return _openConversation(id, canApply: idle);
  }

  Future<bool> _openConversation(String id, {bool Function()? canApply}) async {
    _cancelHistoryOpen();
    final revision = _storage.openRevision;
    bool live() =>
        !isClosed &&
        revision == _storage.openRevision &&
        !_storage.deleting.contains(id) &&
        !_storage.deleted.contains(id) &&
        (canApply?.call() ?? true);

    if (!live() || !conversations.any((item) => item.id == id)) {
      return false;
    }
    if (currentConversationId.value == id) {
      if (_storage.failedDeleteId == id) _storage.failedDeleteId = null;
      return true;
    }
    _storage.openingId = id;
    try {
      // A queued save can still be encrypting a newer snapshot of this item.
      final stored = _storage.unsaved[id] ?? await _conversations.read(id);
      if (!live()) return false;
      final saved = _storage.unsaved[id] ?? stored;
      if (saved == null || saved.id != id) throw const FormatException();
      final turns = saved.turns.map(AgentTurn.fromJson).toList();
      if (_storage.failedDeleteId == id) _storage.failedDeleteId = null;
      stop();
      _resetConversation();
      currentConversationId.value = saved.id;
      _conversationModel = saved.model;
      entries.value = [
        for (final message in saved.messages)
          AgentEntry(
            message.kind,
            message.text,
            archivedCommand: message.command,
            archivedFileChange: message.fileChange,
            requestState: message.requestState,
            requestError: message.requestError,
            turnElapsedMs: message.turnElapsedMs,
            toolSummary: message.toolSummary,
            hadSessionReferences: message.hadSessionReferences,
          ),
      ];
      _setHistory(turns);
      _historyRevision = saved.historyRevision;
      historyTrimmed.value = saved.historyTrimmed;
      error.value = saved.error;
      if (!historyLoadFailed.value && historyError.value == _historyReadError) {
        historyError.value = null;
      }
      return true;
    } on Object {
      if (live()) historyError.value = _historyReadError;
      return false;
    } finally {
      if (revision == _storage.openRevision) _storage.openingId = null;
    }
  }

  Future<bool> _deleteConversation(String id) async {
    if (!_storage.deleting.add(id)) return false;
    _storage.naming.remove(id);
    if (_storage.openingId == id) _cancelHistoryOpen();
    if (currentConversationId.value == id) {
      stop();
      _resetConversation();
    }
    final removed = await _persist(() => _conversations.remove(id));
    if (removed) {
      _storage.deleted.add(id);
      if (_storage.failedDeleteId == id) _storage.failedDeleteId = null;
      _storage.unsaved.remove(id);
      conversations.removeWhere((item) => item.id == id);
      if (!isClosed && _storage.unsaved.isEmpty && !historyLoadFailed.value) {
        historyError.value = null;
      }
    } else {
      _storage.failedDeleteId = id;
    }
    _storage.deleting.remove(id);
    return removed;
  }

  /// 移除旧轮次并压缩长工具链。可见对话及审阅卡片不受影响。
  void _trimHistory(List<AgentTurn> turns) {
    const budget = 120000;
    final weightCache = _storage.turnWeights;
    int weight(AgentTurn turn) => weightCache[turn] ??= switch (turn) {
      _ when turn.geminiParts.isNotEmpty => jsonEncode(turn.geminiParts).length,
      _ when turn.anthropicContent.isNotEmpty => jsonEncode(
        turn.anthropicContent,
      ).length,
      _ when turn.responsesOutput.isNotEmpty => jsonEncode(
        turn.responsesOutput,
      ).length,
      _ =>
        turn.text.length +
            (turn.toolCallId?.length ?? 0) +
            turn.calls.fold(
              0,
              (sum, call) =>
                  sum +
                  call.id.length +
                  call.name.length +
                  jsonEncode(call.arguments).length,
            ),
    };
    final weights = turns.map(weight).toList();
    var size = weights.fold(0, (sum, value) => sum + value);
    var trimmed = false;

    // 沿完整轮次找到保留边界，再一次移除旧内容，避免反复搬移后续消息。
    int trimBatches(int start, String role, {int excess = 0}) {
      var end = start;
      var tools = 0;
      while (end + 1 < turns.length && (excess > 0 || size > budget)) {
        final next = turns.indexWhere((turn) => turn.role == role, end + 1);
        if (next < 0) break;
        for (; end < next; end++) {
          size -= weights[end];
          if (turns[end].role == 'tool') tools++;
        }
        excess--;
      }
      if (end > start) {
        turns.removeRange(start, end);
        weights.removeRange(start, end);
        trimmed = true;
      }
      return tools;
    }

    final userTurns = turns.where((turn) => turn.role == 'user').length;
    trimBatches(0, 'user', excess: userTurns - 20);

    void compact(int index, AgentTurn turn) {
      final shrunk = weight(turn);
      if (shrunk >= weights[index]) return;
      size -= weights[index] - shrunk;
      weights[index] = shrunk;
      turns[index] = turn;
      trimmed = true;
    }

    // Preserve complete call/result pairs. A long tool chain usually fits
    // after cropping result bodies, while signed thinking blocks stay intact.
    for (final limit in [1200, 260]) {
      for (var i = 0; i < turns.length && size > budget; i++) {
        final turn = turns[i];
        if (turn.role != 'tool' || turn.text.length <= limit) continue;
        compact(
          i,
          AgentTurn(
            'tool',
            truncateToolOutput(turn.text, maxChars: limit),
            toolCallId: turn.toolCallId,
          ),
        );
      }
    }
    // Large model-authored file payloads or reasoning can be bigger than the
    // entire budget. Rebuild the oldest oversized reply from the portable
    // fields, keeping tool IDs and the operation's main arguments.
    for (var i = 0; i < turns.length && size > budget; i++) {
      final turn = turns[i];
      if (turn.role != 'assistant' ||
          (turn.geminiParts.isNotEmpty && turn.calls.isNotEmpty)) {
        continue;
      }
      compact(
        i,
        AgentTurn(
          'assistant',
          truncateToolOutput(turn.text, maxChars: 1800),
          calls: [
            for (final call in turn.calls)
              AgentToolCall(
                id: call.id,
                name: call.name,
                arguments: {
                  for (final arg in call.arguments.entries)
                    if (const {
                          'session_id',
                          'id',
                          'path',
                          'command',
                          'purpose',
                          'kind',
                        }.contains(arg.key) &&
                        arg.value is String)
                      arg.key: truncateToolOutput(
                        arg.value as String,
                        maxChars: 240,
                      ),
                },
              ),
          ],
        ),
      );
    }
    // Repeated continuations can make even compact pairs exceed the budget.
    // Roll up complete early batches while leaving the latest batch intact.
    final summarized = trimBatches(1, 'assistant');
    if (summarized > 0) {
      turns.insert(
        1,
        AgentTurn(
          'assistant',
          '$summarized earlier tool results were compacted for space. They may include changes. Verify current state before repeating actions.',
        ),
      );
    }
    if (weightCache.length > turns.length + 64) {
      final live = Set<AgentTurn>.identity()..addAll(turns);
      weightCache.removeWhere((turn, _) => !live.contains(turn));
    }
    if (trimmed) {
      ++_historyRevision;
      historyTrimmed.value = true;
    }
  }
}
