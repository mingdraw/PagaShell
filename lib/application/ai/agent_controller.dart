import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';

import 'package:get/get.dart';

import '../../domain/ai/agent_call_log.dart';
import '../../domain/ai/agent_conversation.dart';
import '../../domain/ai/agent_diff.dart';
import '../../domain/ai/agent_skill.dart';
import '../../domain/ai/ai_model.dart';
import '../../domain/ai/command_classifier.dart';
import '../../domain/projects/code_project.dart';
import '../../domain/repositories/agent_conversation_repository.dart';
import '../../domain/repositories/known_host_repository.dart';
import '../../domain/ssh/agent_ops.dart';
import '../../domain/ssh/server_status.dart';
import '../../domain/vault/secret_store.dart';
import '../gateways/gateway_controller.dart';
import '../hosts/host_controller.dart';
import '../hosts/saved_host_connection.dart';
import '../identities/identity_controller.dart';
import '../network/app_connect.dart';
import '../projects/code_projects_controller.dart';
import '../projects/project_client.dart';
import '../session/session.dart';
import '../session/session_controller.dart';
import 'agent_api_codec.dart';
import 'agent_sse.dart';
import 'ai_settings_controller.dart';
import 'remote_code_schema.dart';
import 'remote_code_tools.dart';
import 'ssh_ops_tools.dart';

export '../../domain/ai/agent_conversation.dart'
    show
        AgentEntryKind,
        AgentCommandState,
        AgentRequestState,
        AgentCommandExecutionMode,
        AgentFileChangeState;
export '../../domain/ai/ai_model.dart' show AgentAccessMode;
export '../../domain/ai/command_classifier.dart' show AgentCommandRisk;

part 'agent_history.dart';
part 'agent_conversation_title.dart';
part 'agent_api.dart';
part 'agent_command_review.dart';
part 'agent_tools.dart';
part 'agent_exec_tools.dart';
part 'agent_file_tools.dart';
part 'agent_code_tools.dart';
part 'agent_inspection_tools.dart';
part 'agent_queue.dart';
part 'agent_preview.dart';

enum AgentActivityPhase {
  thinking('思考中'),
  executingCommand('执行命令中'),
  waitingForConfirmation('等待确认');

  const AgentActivityPhase(this.label);
  final String label;
}

class AgentEntry {
  AgentEntry(
    this.kind,
    String text, {
    this.command,
    this.archivedCommand,
    this.fileChange,
    this.archivedFileChange,
    AgentRequestState? requestState,
    String? requestError,
    int? turnElapsedMs,
    AgentToolSummary? toolSummary,
    this.hadSessionReferences = false,
    this.sessionLinks = const [],
  }) : _text = text.obs,
       _savedTurnElapsedMs = turnElapsedMs,
       _toolSummary = Rxn<AgentToolSummary>(toolSummary),
       requestState = Rxn<AgentRequestState>(requestState),
       requestError = RxnString(requestError);
  final AgentEntryKind kind;
  final RxString _text;
  String get text => _text.value;
  final Rxn<AgentToolSummary> _toolSummary;
  AgentToolSummary? get toolSummary => _toolSummary.value;
  final AgentCommandProposal? command;
  final AgentArchivedCommand? archivedCommand;
  final AgentFileChangeProposal? fileChange;
  final AgentArchivedFileChange? archivedFileChange;
  final Rxn<AgentRequestState> requestState;
  final RxnString requestError;
  final int? _savedTurnElapsedMs;
  Stopwatch? _turnTimer;
  bool get isTurnTimerRunning => _turnTimer?.isRunning ?? false;
  int? get turnElapsedMs =>
      _turnTimer?.elapsedMilliseconds ?? _savedTurnElapsedMs;
  final bool hadSessionReferences;
  final List<AgentSessionLink> sessionLinks;
  final _steeredPending = false.obs;
  bool get steeredPending => _steeredPending.value;
  _AgentSessionReferences? _references;
  bool _hasToolCheckpoint = false;

  AgentMessage toMessage() => AgentMessage(
    kind,
    text,
    requestState: switch (requestState.value) {
      AgentRequestState.queued ||
      AgentRequestState.running => AgentRequestState.cancelled,
      final state => state,
    },
    requestError: requestError.value,
    turnElapsedMs: turnElapsedMs,
    toolSummary: switch (toolSummary) {
      final summary? when summary.elapsedMs == null && !summary.cancelled =>
        AgentToolSummary(summary.target, cancelled: true),
      final summary => summary,
    },
    hadSessionReferences: hadSessionReferences,
    command: command?._archive() ?? archivedCommand,
    fileChange: fileChange?._archive() ?? archivedFileChange,
  );
}

typedef _ModelCall = ({Stopwatch timer, AgentCallTrace trace});

class AgentController extends GetxController {
  AgentController({
    required this._connect,
    required this._settings,
    required this._secretStore,
    required this._sessions,
    required this._conversations,
    this._shouldNameConversations,
    this._onModelCall,
    this._flushModelCalls,
    this._remoteCode,
    this.projects,
    this._hosts,
    this._gateways,
    this._identities,
    this._knownHosts,
    Stopwatch Function()? createTurnTimer,
  }) : _createTurnTimer = createTurnTimer ?? Stopwatch.new;

  final GetConnect _connect;
  final AiSettingsController _settings;
  final SecretStore _secretStore;
  final SessionController _sessions;
  final AgentConversationRepository _conversations;
  final bool Function()? _shouldNameConversations;
  final void Function(CallSample, AgentCallTrace)? _onModelCall;
  final Future<void> Function()? _flushModelCalls;
  _ModelCall? _modelCall;
  final RemoteCodeTools? _remoteCode;
  final CodeProjectsController? projects;
  final HostController? _hosts;
  final GatewayController? _gateways;
  final IdentityController? _identities;
  final KnownHostRepository? _knownHosts;
  final Stopwatch Function() _createTurnTimer;
  final _project = Rxn<ProjectClient>();
  ProjectClient? get project => _project.value;
  Worker watchProject(void Function() callback) =>
      ever(_project, (_) => callback());
  Worker? _projectWorker;
  String? _projectProvider;

  /// Project conversations are isolated from saved chats and SSH references.
  bool selectProject(ProjectClient? client) {
    if (busy.value || isClosed) return false;
    if (client != null &&
        (!client.active ||
            !identical(projects?.clients[client.target.id], client))) {
      return false;
    }
    if (identical(client, project)) return true;
    clear();
    _project.value = client;
    final api = currentModel;
    _projectProvider = client == null || api == null
        ? null
        : _providerScope(api);
    return true;
  }

  Worker? _codeWorker;
  bool get remoteCodeEnabled => _remoteCode?.enabled.value == true;
  bool supportsRemoteCode(Session session) =>
      remoteCodeEnabled && isReadySshSession(session);
  bool get _codeAvailable => _tools.activeTargets.any(supportsRemoteCode);
  final entries = <AgentEntry>[].obs;
  static const maxToolSteps = 24;
  final canContinueTurn = false.obs;
  final _storage = _AgentHistoryState();
  final _api = _AgentApiState();
  final _tools = _AgentToolState();
  final _queue = _AgentQueueState();
  int get queuedCount => _queue.pending.value.length;
  List<AgentQueuedItem> get queuedItems => _queuedItems();
  bool removeQueued(String id) => _removeQueued(id);
  AgentQueuedItem? recallQueued(String id) => _recallQueued(id);
  bool sendQueuedNow(String id) => _sendQueuedNow(id);
  AgentEntry? get pausedEntry =>
      canContinueTurn.value ? _queue.continuation?.currentEntry : null;
  RxList<AgentConversationSummary> get conversations => _storage.conversations;
  RxnString get currentConversationId => _storage.currentConversationId;
  RxBool get loadingHistory => _storage.loadingHistory;
  RxBool get historyLoadFailed => _storage.historyLoadFailed;
  RxnString get historyError => _storage.historyError;
  String? _conversationModel;
  final busy = false.obs;
  final selectedSessions = <Session>[].obs;
  final accessMode = AgentAccessMode.requestApproval.obs;
  final waitingForApproval = false.obs;
  final error = RxnString();
  final activityPhase = AgentActivityPhase.thinking.obs;
  final activityDetail = RxnString();
  final activity = '思考中'.obs;

  AgentActivityPhase get effectiveActivityPhase {
    if (waitingForApproval.value ||
        project?.reviewingCaller == ProjectCaller.agent) {
      return AgentActivityPhase.waitingForConfirmation;
    }
    return activityPhase.value;
  }

  void _setActivity(AgentActivityPhase phase, {String? detail}) {
    activityPhase.value = phase;
    activityDetail.value = detail;
    waitingForApproval.value =
        phase == AgentActivityPhase.waitingForConfirmation;
    activity.value = detail ?? phase.label;
  }

  final historyTrimmed = false.obs;
  final reasoningEffort = AiReasoningEffort.auto.obs;
  final modesError = RxnString();
  Future<void> _modeSave = Future<void>.value();
  bool _modesDirty = false;
  int _modeRevision = 0;
  List<AgentTurn> _history = [];
  Worker? _settingsWorker;
  Worker? _sessionsWorker;
  int _historyRevision = 0;
  int _generation = 0;
  bool _live(int generation) => !isClosed && generation == _generation;

  @override
  void onInit() {
    super.onInit();
    unawaited(loadConversations());
    _settingsWorker = ever(_settings.state, (_) => _syncApi());
    if (projects case final workspace?) {
      _projectWorker = ever(workspace.clients, (_) {
        final client = project;
        if (client != null &&
            !identical(workspace.clients[client.target.id], client)) {
          clear();
          error.value = '远端项目连接已结束，临时对话已清空';
        }
      });
    }
    if (_remoteCode case final code?) {
      _codeWorker = ever(code.enabled, (enabled) {
        if (!enabled && _tools.codeActive) {
          _rejectPending();
          _tools.cancelExec?.call();
        }
      });
    }
    _sessionsWorker = ever(_sessions.sessions, (_) {
      if (_tools.activeTargets.any((target) => _boundSession(target) == null) ||
          _queue.continuation?.activeTargets.any(
                (target) => _boundSession(target) == null,
              ) ==
              true) {
        stop();
      }
      // RxList.removeWhere 即使没有删除也会通知，先判断避免二次重建。
      if (selectedSessions.any((target) => _boundSession(target) == null)) {
        selectedSessions.removeWhere((target) => _boundSession(target) == null);
      }
    });
    unawaited(
      _settings.ready.then((_) {
        if (!isClosed) _syncApi();
      }),
    );
  }

  AiModelConfig? get currentModel => _settings.state.value.apiConfig;

  RxBool get loadingModels => _api.loadingModels;

  /// 当前 API 配置可切换的模型列表（优先读本地持久化缓存，始终包含当前模型）。
  List<String> get availableModels {
    final model = currentModel;
    if (model == null) return const [];
    final cached = model.cachedModels;
    if (cached.isEmpty) return [model.model];
    if (cached.contains(model.model)) return cached;
    return [model.model, ...cached];
  }

  /// 确保已存在本地模型列表缓存；已有缓存时直接返回，不重复发起网络请求。
  Future<List<String>> ensureCachedModels() async {
    await _settings.ready;
    final api = currentModel;
    if (api == null) return const [];
    if (api.cachedModels.isNotEmpty) return availableModels;
    final scope = _providerScope(api);
    if (_api.modelsFetch != null && _api.modelsFetchScope == scope) {
      return _api.modelsFetch!;
    }
    _api.loadingModels.value = true;
    final future = () async {
      try {
        final fetched = await fetchModels(
          format: api.format,
          baseUrl: api.baseUrl,
          modelConfigId: api.id,
        );
        if (isClosed) return const <String>[];
        final latest = currentModel;
        if (latest != null && _providerScope(latest) == scope) {
          final ids = fetched.map((m) => m.id).toList();
          if (ids.isNotEmpty) {
            try {
              await _settings.updateCachedModels(latest.id, ids);
            } on Object {
              // 缓存落库失败不阻断本次模型列表展示。
            }
            return AiModelConfig.normalizeModelIds([
              if (!ids.contains(latest.model)) latest.model,
              ...ids,
            ]);
          }
        }
        return availableModels;
      } finally {
        if (!isClosed && _api.modelsFetchScope == scope) {
          _api.modelsFetch = null;
          _api.modelsFetchScope = null;
          _api.loadingModels.value = false;
        }
      }
    }();
    _api.modelsFetch = future;
    _api.modelsFetchScope = scope;
    return future;
  }

  /// 切换当前使用的模型 ID，持久化到当前 API 配置并按需重置不支持的思考强度。
  Future<void> selectActiveModel(String modelId) async {
    final trimmed = modelId.trim();
    final current = currentModel;
    if (trimmed.isEmpty || current == null || current.model == trimmed) return;
    await _settings.setActiveModelId(trimmed);
    if (isClosed) return;
    if (modesLoaded && !reasoningOptions.contains(reasoningEffort.value)) {
      _syncModes();
      reasoningEffort.value = AiReasoningEffort.auto;
      _saveModes();
    }
  }

  String _providerScope(AiModelConfig api) =>
      '${api.format.name}#${api.modelsUri}#${api.geminiApiKeyHeader.name}#${api.secretRef}#${api.id}';

  List<AiReasoningEffort> get reasoningOptions {
    _api.capabilityRevision.value;
    final model = currentModel;
    if (model == null) return [AiReasoningEffort.auto];
    final detail =
        _api.modelDetails[_capabilityScope(model)] ??
        AiAvailableModel(model.model);
    return detail.reasoningOptions(model.format);
  }

  AiReasoningEffort get activeReasoningEffort =>
      currentModel?.format == AiApiFormat.gemini
      ? AiReasoningEffort.auto
      : reasoningEffort.value;

  void selectReasoningEffort(AiReasoningEffort value) {
    if (modesLoaded && reasoningOptions.contains(value)) {
      _syncModes();
      reasoningEffort.value = value;
      _saveModes();
    }
  }

  bool get modesLoaded =>
      _settings.isLoaded.value && !_settings.loadFailed.value;
  Future<void> get modesSaved => _modeSave;

  void _syncModes() {
    if (_modesDirty) return;
    reasoningEffort.value = _settings.state.value.reasoningEffort;
    accessMode.value = _settings.state.value.accessMode;
  }

  void _saveModes() {
    final revision = ++_modeRevision;
    final effort = reasoningEffort.value;
    final access = accessMode.value;
    _modesDirty = true;
    _modeSave = _modeSave.then((_) async {
      try {
        await _settings.setAgentModes(
          reasoningEffort: effort,
          accessMode: access,
        );
        if (revision == _modeRevision && !isClosed) {
          _modesDirty = false;
          modesError.value = null;
        }
      } on Object {
        if (revision == _modeRevision && !isClosed) {
          modesError.value = 'Agent 模式保存失败，请重试';
        }
      }
    });
  }

  Future<void> retryModes() async {
    _saveModes();
    await modesSaved;
  }

  void _syncApi() {
    _syncModes();
    final api = _settings.state.value.apiConfig;
    final scope = api == null ? null : _providerScope(api);
    if (project != null &&
        _projectProvider != null &&
        scope != _projectProvider) {
      clear();
      error.value = '模型服务已变更，请重新引用远端项目';
    }
    if (_api.scope != scope) {
      _api.scope = scope;
      _api.lastModelId = api?.model;
      _api.modelDetails.clear();
      _api.modelLimits.clear();
      _api.modelsFetch = null;
      _api.modelsFetchScope = null;
      _api.loadingModels.value = false;
      _api.capabilityRevision.value++;
    } else if (_api.lastModelId != api?.model) {
      _api.lastModelId = api?.model;
      _api.capabilityRevision.value++;
    }
  }

  Future<void> loadConversations({bool retry = false}) =>
      _loadConversations(retry: retry);
  Future<void> get historySaved {
    _flushPendingSave();
    return _storage.persistence;
  }

  Future<void> retryHistory() => _retryHistory();
  Future<bool> prepareForExit() => _prepareForExit();
  Future<bool> openConversation(String id, {bool Function()? canApply}) =>
      _openConversation(id, canApply: canApply);
  Future<bool> deleteConversation(String id) => _deleteConversation(id);
  static const maxTitleLength = 60;
  Future<bool> renameConversation(String id, String title) =>
      _renameConversation(id, title);
  Future<bool> restoreLastConversation(
    String? preferredId, {
    required bool Function() canApply,
  }) => _restoreLastConversation(preferredId, canApply);

  static bool _selectable(Session? session) =>
      session != null &&
      session.phase == SessionPhase.ready &&
      (session.kind == SessionKind.remoteDesktop ||
          (session.kind == SessionKind.terminal &&
              session.engineSession != null &&
              session.terminal != null));

  List<Session> get selectableSessions =>
      _sessions.sessions.where(_selectable).toList();

  bool canReferenceSession(Session session) =>
      project == null && _selectable(_boundSession(session));

  /// 当前草稿的关联。发送后使用独立快照，编辑下一条草稿不改变运行目标。
  void setReferencedSessions(Iterable<Session> sessions) {
    final next = {
      for (final session in sessions)
        if (canReferenceSession(session)) session.id: session,
    }.values.toList();
    if (selectedSessions.length == next.length &&
        Iterable<int>.generate(
          next.length,
        ).every((index) => identical(selectedSessions[index], next[index]))) {
      return;
    }
    selectedSessions.value = next;
  }

  void selectAccessMode(AgentAccessMode mode) {
    if (!modesLoaded) return;
    _syncModes();
    accessMode.value = mode;
    _saveModes();
  }

  bool canSendCommand(AgentCommandProposal proposal) =>
      _canSendCommand(proposal);
  bool canFillCommand(AgentCommandProposal proposal) =>
      _boundSession(proposal.target) != null &&
      _sessions.canSendCommandToSession(proposal.target.id);
  bool canFillFileChange(AgentFileChangeProposal proposal) =>
      _ownsFileCard(proposal) &&
      _boundSession(proposal.target) != null &&
      _sessions.canSendCommandToSession(proposal.target.id);

  bool canApplyFileChange(AgentFileChangeProposal proposal) =>
      _canApplyFileChange(proposal);
  bool approveFileChange(AgentFileChangeProposal proposal) =>
      _approveFileChange(proposal);
  void rejectFileChange(AgentFileChangeProposal proposal) =>
      _rejectFileChange(proposal);
  bool canRollbackFileChange(AgentFileChangeProposal proposal) =>
      _canRollbackFileChange(proposal);
  Future<bool> rollbackFileChange(AgentFileChangeProposal proposal) =>
      _rollbackFileChange(proposal);

  Future<List<AiAvailableModel>> fetchModels({
    required AiApiFormat format,
    required String baseUrl,
    String? apiKey,
    String? modelConfigId,
    GeminiApiKeyHeader? geminiApiKeyHeader,
  }) => _fetchModels(
    format: format,
    baseUrl: baseUrl,
    apiKey: apiKey,
    modelConfigId: modelConfigId,
    geminiApiKeyHeader: geminiApiKeyHeader,
  );

  Future<void> testConnection(AiModelConfig model, {String? apiKey}) =>
      _testConnection(model, apiKey: apiKey);

  Future<void> send(
    String input, {
    List<Session>? referencedSessions,
    Map<String, String> referenceLabels = const {},
    List<AgentSessionMentionRange> mentions = const [],
  }) => _enqueue(
    input,
    referencedSessions: referencedSessions,
    referenceLabels: referenceLabels,
    mentions: mentions,
  );

  Future<void> continueLastTurn() => _continueLastTurn();

  /// Retry the original text and live connection identities, not the draft.
  Future<void> retry(AgentEntry entry) async {
    final state = entry.requestState.value;
    if (isClosed ||
        entry.kind != AgentEntryKind.user ||
        (state != AgentRequestState.failed &&
            state != AgentRequestState.cancelled) ||
        !entries.contains(entry)) {
      return;
    }
    final references = entry._references;
    if (entry._hasToolCheckpoint) {
      error.value = '上一次已执行部分工具，请查看记录后发送新的指令';
      return;
    }
    if ((entry.hadSessionReferences && references == null) ||
        references?.targets.any((target) => _boundSession(target) == null) ==
            true) {
      error.value = '原消息引用的会话不可用，请重新选择会话后发送';
      return;
    }
    await _enqueue(
      entry.text,
      referencedSessions: references?.targets ?? const [],
      referenceLabels: references?.labels ?? const {},
    );
  }

  AgentCallTrace? _startModelCall(
    AiModelConfig model,
    String key, {
    String kind = 'chat',
  }) => (_modelCall = _createModelCall(model, key, kind))?.trace;

  _ModelCall? _createModelCall(AiModelConfig model, String key, String kind) {
    if (_onModelCall == null) return null;
    final trace = AgentCallTrace(
      model: model.model,
      protocol: model.format.name,
      apiKey: key,
      kind: kind,
    );
    return (timer: Stopwatch()..start(), trace: trace);
  }

  void _finishModelCall(CallOutcome outcome, {String? failure}) {
    final call = _modelCall;
    _modelCall = null;
    _recordModelCall(call, outcome, failure: failure);
  }

  void _recordModelCall(
    _ModelCall? call,
    CallOutcome outcome, {
    String? failure,
  }) {
    if (call == null) return;
    try {
      call.trace.finish(error: failure);
      _onModelCall?.call((
        timestamp: DateTime.now(),
        durationMs: call.timer.elapsedMilliseconds,
        outcome: outcome,
      ), call.trace);
    } on Object {
      // 工作区统计异常不能改变响应结果或中断队列清理。
    }
  }

  Future<void> _runRequest(_AgentQueuedRequest request, int generation) async {
    final text = request.entry.text;
    final targets = request.targets;
    var committed = false;
    var paused = false;
    try {
      await _settings.ready;
      _syncModes();
      await loadConversations();
      if (!_live(generation)) return;
      if (_settings.loadFailed.value) {
        throw const AgentApiException('AI 设置读取失败，请重试');
      }
      if (targets.any((target) => _boundSession(target) == null)) {
        throw const AgentApiException('排队消息引用的会话已关闭或重连，请重新选择会话后发送');
      }
      final model = request.model ?? currentModel;
      if (model == null) throw const AgentApiException('请先在设置中配置 AI API');
      final client = project;
      if (client != null) {
        _projectProvider ??= _providerScope(model);
        if (!client.active ||
            targets.isNotEmpty ||
            _projectProvider != _providerScope(model)) {
          throw const AgentApiException('远端项目不可用，请重新引用');
        }
      }
      final mode = request.accessMode ?? accessMode.value;
      _conversationModel = model.model;
      final effort = model.format == AiApiFormat.gemini
          ? AiReasoningEffort.auto
          : request.reasoningEffort ?? reasoningEffort.value;
      request.resolvedModel = model;
      request.resolvedMode = mode;
      request.resolvedEffort = effort;
      final key = await _secretStore.read(model.secretRef);
      if (!_live(generation)) return;
      if (key == null || key.trim().isEmpty) {
        throw const AgentApiException('API Key 不可用，请在设置中重新保存');
      }
      final limit = await _anthropicMaxTokens(model, key);
      if (!_live(generation)) return;
      final turns = [
        ..._history,
        if (!request.resuming) AgentTurn('user', text),
      ];
      _trimHistory(turns);
      if (!_live(generation)) return;
      final capabilities = _api.modelDetails[_capabilityScope(model)];
      var system = request.system ??= client == null
          ? _system(request.activeTargets, mode, request.activeLabels)
          : _projectSystem;
      var anthropicScope = request.anthropicScope ??=
          '${AgentApiCodec.responsesScope(model)}#$system#${effort.name}#$_historyRevision';
      bool consumeSteered(List<AgentTurn> turns) {
        if (request.pendingSteered.isEmpty) return false;
        final batch = List<_AgentQueuedRequest>.of(request.pendingSteered);
        request.pendingSteered.clear();
        request.currentEntry._turnTimer?.stop();
        request.currentEntry._steeredPending.value = false;
        request.currentEntry.requestState.value = AgentRequestState.completed;
        var targetsChanged = false;
        for (var i = 0; i < batch.length; i++) {
          final steered = batch[i];
          steered.entry._steeredPending.value = false;
          if (i == batch.length - 1) {
            request.currentEntry = steered.entry;
            (steered.entry._turnTimer ??= _createTurnTimer()).start();
            steered.entry.requestState.value = AgentRequestState.running;
          } else {
            steered.entry.requestState.value = AgentRequestState.completed;
          }
          for (final target in steered.targets) {
            if (_boundSession(target) == null) continue;
            final exists = request.activeTargets.any(
              (existing) => existing.id == target.id,
            );
            if (!exists) {
              request.activeTargets.add(target);
              targetsChanged = true;
            }
          }
          for (final entry in steered.labels.entries) {
            if (request.activeLabels[entry.key] != entry.value) {
              request.activeLabels[entry.key] = entry.value;
              targetsChanged = true;
            }
          }
          turns.add(AgentTurn('user', steered.entry.text));
          request.consumedSteered.add(steered);
        }
        if (targetsChanged && client == null) {
          _tools.activeTargets = List<Session>.unmodifiable(
            request.activeTargets,
          );
          system = request.system = _system(
            request.activeTargets,
            mode,
            request.activeLabels,
          );
          anthropicScope = request.anthropicScope =
              '${AgentApiCodec.responsesScope(model)}#$system#${effort.name}#$_historyRevision';
        }
        _trimHistory(turns);
        _saveConversation(deferred: true);
        return true;
      }

      Future<_ReadOnlyApproval?> checkCommand(
        String command, {
        required bool directExec,
        List<String> arguments = const [],
      }) => _checkReadOnly(
        command,
        model,
        key,
        generation,
        mode,
        directExec: directExec,
        arguments: arguments,
      );
      consumeSteered(turns);
      var toolSteps = 0;
      var steerCount = 0;
      while (toolSteps < maxToolSteps && steerCount < 64) {
        if (!_live(generation)) return;
        consumeSteered(turns);
        _setActivity(AgentActivityPhase.thinking);
        final preview = _AgentTurnPreview(this, generation, key);
        request.preview = preview;
        final steer = Completer<void>();
        request.steerWaiter = steer;
        // 一轮对话可请求模型多次。流式回退计为同一次，连接测试和工具执行不计入。
        final trace = _startModelCall(model, key);
        AgentReply? reply;
        var steered = false;
        try {
          final callFuture = _request(
            model,
            key,
            system,
            turns,
            trace: trace,
            anthropicMaxTokens: limit,
            effort: effort,
            capabilities: capabilities,
            anthropicScope: anthropicScope,
            // The first tool can narrow the saved grant during SSH negotiation.
            projectTools: client == null
                ? null
                : [
                    for (final tool in client.capabilities.definitions)
                      {
                        'name': tool.name,
                        'description': tool.description,
                        'parameters': tool.inputSchema,
                      },
                  ],
            onDelta: (delta, reasoning) {
              if (!steer.isCompleted) preview.add(delta, reasoning);
            },
          );
          unawaited(callFuture.then<void>((_) {}, onError: (Object _) {}));
          final raced = await Future.any<AgentReply?>([
            callFuture,
            steer.future.then<AgentReply?>((_) => null),
          ]);
          if (raced == null || steer.isCompleted) {
            steered = true;
          } else {
            reply = raced;
          }
        } on AgentApiException {
          if (steer.isCompleted || request.pendingSteered.isNotEmpty) {
            steered = true;
          } else {
            rethrow;
          }
        } on Object {
          if (steer.isCompleted) {
            steered = true;
          } else {
            rethrow;
          }
        } finally {
          if (identical(request.steerWaiter, steer)) {
            request.steerWaiter = null;
          }
        }
        if (!_live(generation)) return;
        if (steered) {
          _finishModelCall(CallOutcome.cancelled);
          preview.interrupt(AgentRequestState.cancelled);
          request.preview = null;
          steerCount++;
          continue;
        }
        final completedReply = reply!;
        _finishModelCall(CallOutcome.success);
        request.lastAnswer =
            preview.commit(completedReply) ?? request.lastAnswer;
        request.preview = null;
        if (!_live(generation)) return;
        final turn = completedReply.turn;
        if (completedReply.truncated && turn.calls.isNotEmpty) {
          throw const AgentApiException('AI 回复达到服务商长度上限，请缩小问题或继续提问');
        }
        turns.add(turn);
        if (turn.calls.isEmpty) {
          if (request.pendingSteered.isNotEmpty) {
            _checkpoint(request, turns);
            steerCount++;
            continue;
          }
          _trimHistory(turns);
          if (!_live(generation)) return;
          _setHistory(turns);
          committed = true;
          if (completedReply.truncated) {
            error.value = 'AI 回复达到服务商长度上限，请缩小问题或继续提问';
          }
          if (client == null) _nameNewConversation(model, key);
          break;
        }
        request.inFlightTurns = turns;
        request.inFlightResults = 0;
        for (final call in turn.calls) {
          if (!_live(generation)) return;
          final beforeCount = request.activeTargets.length;
          final result = await _tool(
            call,
            request.activeTargets,
            generation,
            mode,
            request.activeLabels,
            checkCommand,
          );
          if (!_live(generation)) return;
          if (request.activeTargets.length != beforeCount && client == null) {
            _tools.activeTargets = List<Session>.unmodifiable(
              request.activeTargets,
            );
            system = request.system = _system(
              request.activeTargets,
              mode,
              request.activeLabels,
            );
            anthropicScope = request.anthropicScope =
                '${AgentApiCodec.responsesScope(model)}#$system#${effort.name}#$_historyRevision';
          }
          turns.add(
            AgentTurn('tool', _limitToolResult(result), toolCallId: call.id),
          );
          request.inFlightResults++;
        }
        request.inFlightTurns = null;
        _checkpoint(request, turns);
        toolSteps++;
        _setActivity(AgentActivityPhase.thinking);
      }
      if (!committed && _live(generation)) {
        _queue.continuation = request;
        paused = true;
      }
    } on AgentApiException catch (e) {
      if (_live(generation)) error.value = e.message;
    } on TimeoutException {
      if (_live(generation)) error.value = 'AI 请求超时，请重试';
    } on Object {
      // 不展示平台/服务端异常原文，以免其中带入请求头或密钥。
      if (_live(generation)) error.value = 'AI 请求失败，请检查模型配置或凭据存储';
    } finally {
      request.steerWaiter = null;
      if (_live(generation)) {
        _finishModelCall(CallOutcome.failed, failure: error.value);
      }
      if (!committed && !paused && _live(generation)) {
        _preserveInterruptedBatch(request);
        request.interrupt(AgentRequestState.failed);
      }
      _finishRequest(request, generation, committed: committed, paused: paused);
      for (final steered in request.pendingSteered) {
        if (!steered.done.isCompleted) steered.done.complete();
      }
      for (final steered in request.consumedSteered) {
        if (!steered.done.isCompleted) steered.done.complete();
      }
      if (!request.done.isCompleted) request.done.complete();
    }
  }

  bool approveCommand(AgentCommandProposal proposal, {String? editedCommand}) =>
      _approveCommand(proposal, editedCommand ?? proposal.command);
  void rejectCommand(AgentCommandProposal proposal) => _rejectCommand(proposal);

  void stop() {
    project?.cancelApproval(ProjectCaller.agent);
    final active = _queue.active;
    active?.entry._turnTimer?.stop();
    final wasBusy = busy.value || active != null;
    _discardContinuation();
    _preserveInterruptedBatch(active);
    ++_generation;
    _finishModelCall(CallOutcome.cancelled);
    _api.activeStream?.cancel();
    active?.interrupt(AgentRequestState.cancelled);
    _tools.cancelRunningTool?.call();
    _tools.cancelRunningTool = null;
    _tools.cancelExec?.call();
    _tools.cancelExec = null;
    _tools.codeActive = false;
    _tools.cancelOutputWait?.call();
    _tools.activeTargets = const [];
    _setActivity(AgentActivityPhase.thinking);
    busy.value = false;
    _rejectPending();
    _cancelQueuedRequests();
    if (wasBusy || _storage.savePending) {
      _saveConversation();
    } else {
      _cancelPendingSave();
    }
  }

  void clear() {
    stop();
    _resetConversation();
  }

  void _resetConversation() {
    _cancelPendingSave();
    _cancelHistoryOpen();
    _storage.needsTitle = false;
    currentConversationId.value = null;
    _conversationModel = null;
    _project.value = null;
    _projectProvider = null;
    selectedSessions.clear();
    entries.clear();
    _setHistory([]);
    _storage.turnWeights.clear();
    _historyRevision = 0;
    historyTrimmed.value = false;
    error.value = null;
  }

  @override
  void onClose() {
    _storage.naming.clear();
    _codeWorker?.dispose();
    _projectWorker?.dispose();
    _settingsWorker?.dispose();
    _sessionsWorker?.dispose();
    stop();
    _cancelPendingSave();
    _cancelHistoryOpen();
    _setHistory([]);
    _storage.turnWeights.clear();
    super.onClose();
  }
}
