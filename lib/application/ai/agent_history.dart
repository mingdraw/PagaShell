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
  final persistence = SerialQueue();
  final unsaved = <String, AgentConversation>{};
  final deleting = <String>{};
  final deleted = <String>{};
  bool needsTitle = false;
  final naming = <String>{};
  String? failedDeleteId;
  bool get hasPendingWrites => unsaved.isNotEmpty || failedDeleteId != null;
  String? openingId;
  int openRevision = 0;
  Timer? saveDebounce;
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
        if (!_storage.hasPendingWrites) historyError.value = null;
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

  Future<bool> _persist(Future<void> Function() action) =>
      _storage.persistence.run(() async {
        try {
          await action();
          return true;
        } on Object {
          if (!isClosed) historyError.value = '历史对话保存或删除失败，请重试';
          return false;
        }
      });

  void _addEntry(AgentEntry entry, {bool persist = true}) {
    // 排队的用户消息位于末尾，工具和回复一次插到首条排队消息之前。
    final index = entry.kind == AgentEntryKind.user
        ? entries.length
        : _activeTailIndex();
    if (index == entries.length) {
      entries.add(entry);
    } else {
      entries.insertAll(index, [entry]);
    }
    if (persist) _saveConversation();
  }

  void _setHistory(
    List<AgentTurn> next, {
    bool compacted = false,
    AgentContextSample? sample,
  }) {
    _storage.serializedTurns = null;
    _historySample = sample;
    _history.value = next;
    _activeSample.value = null;
    if (compacted) {
      _historyRevision++;
      historyTrimmed.value = true;
    }
    remoteSummary.value = next.firstOrNull?.isRemoteSummary ?? false;
  }

  void _cancelPendingSave() {
    _storage.saveDebounce?.cancel();
    _storage.saveDebounce = null;
  }

  void _flushPendingSave() {
    if (_storage.saveDebounce == null) return;
    _cancelPendingSave();
    _saveConversationNow();
  }

  void _saveConversation({bool deferred = false}) {
    if (project != null || entries.isEmpty || isClosed) return;
    if (deferred) {
      _storage.saveDebounce ??= Timer(const Duration(seconds: 2), () {
        _storage.saveDebounce = null;
        if (!isClosed) _saveConversationNow();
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
      inputUsage: inputUsage.value,
      contextSample: _historySample,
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
    if (!isClosed && !_storage.hasPendingWrites) historyError.value = null;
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
    if (_storage.hasPendingWrites) await retryHistory();
    await _flushModelCalls?.call();
    return !_modesDirty && !_storage.hasPendingWrites;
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
      _setHistory(turns, sample: saved.contextSample);
      _historyRevision = saved.historyRevision;
      historyTrimmed.value = saved.historyTrimmed;
      inputUsage.value = saved.inputUsage;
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
}
