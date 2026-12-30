import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:get/get.dart';

import '../../domain/ai/agent_call_log.dart';
import '../../domain/ai/agent_conversation.dart';
import '../../domain/ai/agent_diff.dart';
import '../../domain/ai/agent_skill.dart';
import '../../domain/ai/agent_usage.dart';
import '../../domain/ai/ai_catalog.dart' show OpsTool, desktopInstructions;
import '../../domain/ai/ai_model.dart';
import '../../domain/ai/command_classifier.dart';
import '../../domain/projects/code_project.dart';
import '../../domain/repositories/agent_conversation_repository.dart';
import '../../domain/repositories/known_host_repository.dart';
import '../../domain/ssh/agent_ops.dart';
import '../../domain/ssh/server_status.dart';
import '../../domain/vault/secret_store.dart';
import '../../src/desktop_payload.dart';
import '../../src/serial_queue.dart';
import '../gateways/gateway_controller.dart';
import '../hosts/host_controller.dart';
import '../hosts/saved_host_connection.dart';
import '../identities/identity_controller.dart';
import '../network/app_connect.dart';
import '../projects/code_projects_controller.dart';
import '../projects/project_client.dart';
import '../rdp/desktop_text.dart';
import '../rdp/desktop_tools.dart';
import '../session/session.dart';
import '../session/session_controller.dart';
import 'agent_api_codec.dart';
import 'agent_context.dart';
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
part 'agent_desktop.dart';
part 'agent_compaction.dart';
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
  compacting('正在压缩上下文'),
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
typedef _DesktopImage = ({
  String data,
  String frame,
  DesktopText text,
  DesktopCheck allowed,
});

enum DesktopVisionWarning {
  unsupported('模型「@model」不支持图像输入，无法识别远程桌面。请切换到支持识图的多模态模型。'),
  unknown('未能确认模型「@model」是否支持图像输入。操作远程桌面建议使用支持识图的多模态模型。'),
  rejected('模型「@model」或网关拒绝了桌面截图。请检查图像输入和工具调用支持。'),
  mismatch('模型「@model」的读数与桌面局部识别结果不一致，请核对原画面。');

  const DesktopVisionWarning(this.message);
  final String message;
}

typedef DesktopVisionNotice = ({DesktopVisionWarning warning, String model});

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
    this._desktop,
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
  final DesktopTools? _desktop;
  DesktopOpenRequest? _desktopOpening;
  final pendingDesktopCertificate = Rxn<Session>();
  static const _imageRejected = AgentApiException(
    '模型或网关拒绝了桌面截图，请检查图像输入和工具调用支持',
  );
  final _visionWarnings = StreamController<DesktopVisionNotice>.broadcast();
  Stream<DesktopVisionNotice> get visionWarnings => _visionWarnings.stream;

  void _warnVision(_AgentQueuedRequest request, DesktopVisionWarning warning) {
    if (request.lastVisionWarning == warning || _visionWarnings.isClosed) {
      return;
    }
    request.lastVisionWarning = warning;
    _visionWarnings.add((warning: warning, model: request.model!.model));
  }

  bool get _hasDesktop => _tools.activeTargets.any(
    (s) => s.kind == SessionKind.remoteDesktop && s.desktopSession != null,
  );
  bool get _desktopEnabled =>
      project == null && _desktop?.enabled.value == true;
  bool get _desktopAvailable => _desktopEnabled && _hasDesktop;
  bool get _desktopOnly {
    if (!_desktopEnabled) return false;
    if (_tools.activeTargets.isEmpty) {
      return _queue.active?.desktopDiscovery == true;
    }
    return _hasDesktop &&
        _tools.activeTargets.every((s) => s.kind == SessionKind.remoteDesktop);
  }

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
  final _workers = <Worker>[];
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
  List<AgentQueuedItem> get queuedItems => [
    for (final request in _queue.pending.value) request.toQueuedItem(),
  ];
  bool removeQueued(String id) => _recallQueued(id) != null;
  AgentQueuedItem? recallQueued(String id) => _recallQueued(id);
  bool sendQueuedNow(String id) => _sendQueuedNow(id);
  AgentEntry? get pausedEntry =>
      canContinueTurn.value ? _queue.continuation?.currentEntry : null;
  RxList<AgentConversationSummary> get conversations => _storage.conversations;
  RxnString get currentConversationId => _storage.currentConversationId;
  AgentConversationSummary? get currentConversation {
    final id = currentConversationId.value;
    return id == null
        ? null
        : conversations.firstWhereOrNull((item) => item.id == id);
  }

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
  final remoteSummary = false.obs;
  final inputUsage = Rxn<AgentInputUsage>();
  final reasoningEffort = AiReasoningEffort.auto.obs;
  final modesError = RxnString();
  Future<void> _modeSave = Future<void>.value();
  bool _modesDirty = false;
  final _history = <AgentTurn>[].obs;
  AgentContextSample? _historySample;
  final _activeSample = Rxn<AgentContextSample>();
  Completer<void>? _compactionCancel;
  int _historyRevision = 0;
  int _generation = 0;
  bool _live(int generation) => !isClosed && generation == _generation;

  @override
  void onInit() {
    super.onInit();
    unawaited(loadConversations());
    var terminal = useSshTerminal;
    _workers.add(
      ever(_settings.state, (_) {
        final model = _queue.active?.model;
        if ((_hasDesktop || _desktopOpening?.sessionId != null) &&
            model != null &&
            !_sameDesktopModel(model)) {
          stop();
        }
        if (terminal != useSshTerminal) {
          terminal = useSshTerminal;
          // An approval and its captured screen belong to the original route.
          bool usesSsh(Session target) => target.host.supportsSshChannels;
          if ((_queue.active?.context != null &&
                  _tools.activeTargets.any(usesSsh)) ||
              (_queue.continuation?.activeTargets.any(usesSsh) ?? false)) {
            stop();
          }
          _tools.backgroundOutput = SshExecOutput();
          unawaited(_sessions.closeBackgroundSsh(owner: this));
          selectedSessions.removeWhere((s) => _boundSession(s) == null);
        }
        _syncApi();
      }),
    );
    if (projects case final workspace?) {
      _workers.add(
        ever(workspace.clients, (_) {
          final client = project;
          if (client != null &&
              !identical(workspace.clients[client.target.id], client)) {
            clear();
            error.value = '远端项目连接已结束，临时对话已清空';
          }
        }),
      );
    }
    if (_desktop case final desktop?) {
      _workers.add(
        ever(desktop.enabled, (enabled) {
          if (!enabled && (_hasDesktop || _desktopOpening?.sessionId != null)) {
            stop();
          }
        }),
      );
    }
    if (_remoteCode case final code?) {
      _workers.add(
        ever(code.enabled, (enabled) {
          if (!enabled && _tools.codeActive) {
            _rejectPending();
            _tools.cancelExec?.call();
          }
        }),
      );
    }
    _workers.add(
      ever(_sessions.sessions, (_) {
        bool disconnected(Session target) => _boundSession(target) == null;
        if (_tools.activeTargets.any(disconnected) ||
            (_queue.continuation?.activeTargets.any(disconnected) ?? false)) {
          stop();
        }
        // RxList.removeWhere 即使没有删除也会通知，先判断避免二次重建。
        if (selectedSessions.any(disconnected)) {
          selectedSessions.removeWhere(disconnected);
        }
      }),
    );
    unawaited(
      _settings.ready.then((_) {
        if (!isClosed) _syncApi();
      }),
    );
  }

  AiModelConfig? get currentModel => _settings.state.value.apiConfig;
  bool _sameDesktopModel(AiModelConfig model) {
    final current = currentModel;
    return current != null &&
        current.model == model.model &&
        _providerScope(current) == _providerScope(model);
  }

  bool get useSshTerminal => _settings.state.value.useSshTerminal;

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
    final pending = _api.modelsFetch;
    if (pending != null && pending.scope == scope) return pending.future;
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
              await _settings.updateCachedModels(
                latest.id,
                ids,
                inputLimits: AiAvailableModel.inputLimits(fetched),
                reasoning: AiAvailableModel.reasoningCache(fetched),
                source: api,
              );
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
        if (!isClosed && _api.modelsFetch?.scope == scope) {
          _api.modelsFetch = null;
          _api.loadingModels.value = false;
        }
      }
    }();
    _api.modelsFetch = (scope: scope, future: future);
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

  AiAvailableModel _modelCapabilities(AiModelConfig model) =>
      _api.models[_capabilityScope(model)] ?? model.catalogModel(model.model);

  List<AiReasoningEffort> get reasoningOptions {
    final model = currentModel;
    if (model == null) return const [AiReasoningEffort.auto];
    return _modelCapabilities(model).reasoningOptions(model.format);
  }

  AiReasoningEffort get activeReasoningEffort =>
      reasoningOptions.contains(reasoningEffort.value)
      ? reasoningEffort.value
      : AiReasoningEffort.auto;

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
    late final Future<void> save;
    final effort = reasoningEffort.value;
    final access = accessMode.value;
    _modesDirty = true;
    save = _modeSave.then((_) async {
      try {
        await _settings.setAgentModes(
          reasoningEffort: effort,
          accessMode: access,
        );
        if (identical(_modeSave, save) && !isClosed) {
          _modesDirty = false;
          modesError.value = null;
        }
      } on Object {
        if (identical(_modeSave, save) && !isClosed) {
          modesError.value = 'Agent 模式保存失败，请重试';
        }
      }
    });
    _modeSave = save;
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
      _api.models.clear();
      _api.unsupportedCompaction.clear();
      _api.unsupportedOptions.clear();
      _api.acceptedDesktopImages.clear();
      _api.modelsFetch = null;
      _api.loadingModels.value = false;
    }
  }

  Future<void> loadConversations({bool retry = false}) =>
      _loadConversations(retry: retry);
  Future<void> get historySaved {
    _flushPendingSave();
    return _storage.persistence.done;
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

  List<Session> get selectableSessions => [
    ..._sessions.sessions.where(_selectable),
    if (!useSshTerminal) ..._sessions.backgroundSshSessions(this),
  ];

  bool canReferenceSession(Session session) =>
      project == null &&
      (_selectable(_boundSession(session)) ||
          (!useSshTerminal &&
              _sessions.backgroundSshSessions(this).contains(session)));

  Future<OpenSavedHostOutcome> connectBackgroundHost(
    String hostId, {
    required bool Function() cancelled,
  }) async {
    await _settings.ready;
    final hosts = _hosts;
    final gateways = _gateways;
    final identities = _identities;
    if (hosts == null ||
        gateways == null ||
        identities == null ||
        _settings.loadFailed.value ||
        useSshTerminal ||
        isClosed) {
      return const OpenSavedHostOutcome(error: 'Background SSH unavailable.');
    }
    return openSavedHostSession(
      sessions: _sessions,
      hosts: hosts,
      gateways: gateways,
      identities: identities,
      hostId: hostId,
      sshOnly: true,
      backgroundSshOwner: this,
      cancelled: () => cancelled() || isClosed || useSshTerminal,
    );
  }

  void _releaseUnusedBackgroundSsh() {
    if (useSshTerminal) return;
    unawaited(
      _sessions.closeBackgroundSsh(
        owner: this,
        keep: {
          for (final session in selectedSessions) session.id,
          for (final session in _tools.activeTargets) session.id,
          for (final steered
              in _queue.active?.pendingSteered ?? const <_AgentQueuedRequest>[])
            for (final session in steered.targets) session.id,
          for (final item in _queue.pending.value)
            for (final session in item.targets) session.id,
          for (final session
              in _queue.continuation?.activeTargets ?? const <Session>[])
            session.id,
        },
      ),
    );
  }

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
    final removed = selectedSessions.any(
      (s) => s.terminal == null && !next.contains(s),
    );
    selectedSessions.value = next;
    // Sending clears the draft immediately before enqueueing its snapshot.
    if (removed && !useSshTerminal) {
      scheduleMicrotask(_releaseUnusedBackgroundSsh);
    }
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
      final model = request.model ??= currentModel;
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
      final mode = request.accessMode ??= accessMode.value;
      _conversationModel = model.model;
      final selectedEffort = request.reasoningEffort ?? reasoningEffort.value;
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
      final capabilities = _modelCapabilities(model);
      final effort = request.reasoningEffort = capabilities.resolveEffort(
        model.format,
        selectedEffort,
      );
      _RequestContext buildContext() => _RequestContext(
        client == null
            ? _system(request.activeTargets, mode, request.activeLabels)
            : _projectSystem,
        client == null
            ? _terminalSnapshot(
                request.activeTargets,
                capabilities.maxInputTokens ??
                    model.cachedInputLimits[model.model],
              )
            : null,
        model,
        effort,
      );

      if (request.context?.effort != effort) request.context = buildContext();

      // Images are transient, tied to the exact result object (IDs may be
      // reused by compatible gateways), and excluded from every checkpoint.
      final observations = <AgentTurn, _DesktopImage>{};
      void consumeSteered() {
        if (request.pendingSteered.isEmpty) return;
        // Steering keeps the same task. Discard old frames, but keep continuous
        // control bound to its original session. A new target needs approval.
        if (_hasDesktop) {
          _desktop?.resetObservations(request.desktopCaller);
          observations.clear();
          request.desktop.clear();
        }
        final batch = List<_AgentQueuedRequest>.of(request.pendingSteered);
        request.pendingSteered.clear();
        request.currentEntry._turnTimer?.stop();
        request.currentEntry._steeredPending.value = false;
        request.currentEntry.requestState.value = AgentRequestState.completed;
        final previousFocus = _desktopOnly;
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
        if (client == null &&
            (targetsChanged || previousFocus != _desktopOnly)) {
          request.context = buildContext();
        }
        _saveConversation(deferred: true);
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
      var ordinarySteps = 0;
      var steerCount = 0;
      var recovered = false;
      var forceCompression = false;
      while (ordinarySteps < maxToolSteps && steerCount < 64) {
        if (!_live(generation)) return;
        consumeSteered();
        if (_desktopAvailable &&
            _modelCapabilities(model).supportsVision == false) {
          _warnVision(request, DesktopVisionWarning.unsupported);
        }
        // The first project tool may narrow the grant during negotiation.
        final projectTools = _projectTools(client);
        await _prepareContext(
          request,
          generation,
          model,
          key,
          turns,
          capabilities,
          limit,
          projectTools,
          force: forceCompression,
          // Both attachments belong to exact tool receipts. Preserve their
          // call/result batch even if the provider requests compaction.
          observations: observations.keys.followedBy(
            request.desktop.reports.keys,
          ),
        );
        if (!_live(generation)) return;
        forceCompression = false;
        if (request.pendingSteered.isNotEmpty) {
          steerCount++;
          continue;
        }
        _setActivity(AgentActivityPhase.thinking);
        final preview = _AgentTurnPreview(this, generation, key);
        request.preview = preview;
        final steer = Completer<void>();
        request.steerWaiter = steer;
        // 一轮对话可请求模型多次。流式回退计为同一次，连接测试和工具执行不计入。
        final trace = _startModelCall(model, key);
        if (trace != null &&
            (_desktopAvailable ||
                observations.isNotEmpty ||
                turns.any((turn) => turn.usesDesktop))) {
          trace.omitContent();
        }
        AgentReply? reply;
        try {
          final callFuture = _request(
            model,
            key,
            request.context!.system,
            turns,
            trace: trace,
            anthropicMaxTokens: limit,
            effort: effort,
            capabilities: capabilities,
            anthropicScope: request.context!.scope,
            terminalSnapshot: request.context!.terminalSnapshot,
            desktopTask: _desktopAvailable ? request.desktop : null,
            // A steered turn may clear or replace the queue while a previous
            // request is encoding its image. Its guards must stay attached.
            observations: observations.isEmpty
                ? const {}
                : Map.of(observations),
            projectTools: projectTools,
            onDelta: (delta, reasoning) {
              if (!steer.isCompleted) preview.add(delta, reasoning);
            },
          );
          // Future.any 同时接管两个结束路径，包括被插队后迟到的异常。
          reply = await Future.any<AgentReply?>([
            callFuture,
            steer.future.then<AgentReply?>((_) => null),
          ]);
          if (steer.isCompleted) reply = null;
        } on _ContextRejected catch (rejection) {
          if (!_live(generation)) return;
          if (recovered) throw _contextFull;
          recovered = true;
          _finishModelCall(CallOutcome.failed, failure: 'context_rejected');
          request.preview = null;
          if (rejection.invalidSummary) {
            _rejectRemoteSummary(model, turns);
          } else {
            forceCompression = true;
          }
          continue;
        } on Object catch (error) {
          if (!steer.isCompleted &&
              !(error is AgentApiException &&
                  request.pendingSteered.isNotEmpty)) {
            rethrow;
          }
        } finally {
          if (identical(request.steerWaiter, steer)) {
            request.steerWaiter = null;
          }
        }
        if (!_live(generation)) return;
        if (reply == null) {
          _finishModelCall(CallOutcome.cancelled);
          preview.interrupt(AgentRequestState.cancelled);
          request.preview = null;
          steerCount++;
          continue;
        }
        if (observations.isNotEmpty &&
            _sameDesktopModel(model) &&
            observations.entries.any(
              (e) => turns.contains(e.key) && e.value.allowed(),
            )) {
          _api.acceptedDesktopImages.add(_capabilityScope(model));
        }
        final checks = _DesktopTask.checkReadings(reply.turn, observations);
        if (reply.turn.calls.isEmpty &&
            _desktopOnly &&
            request.activeTargets.length == 1 &&
            request.desktop.disputedAnswer(reply.turn.text, observations)) {
          _warnVision(request, DesktopVisionWarning.mismatch);
        }
        observations.clear();
        request.desktop.reports.clear();
        if (reply.turn.usesDesktop) {
          trace?.omitContent();
        }
        _finishModelCall(CallOutcome.success);
        if (!_live(generation)) return;
        if (reply.usage case final usage?) {
          inputUsage.value =
              (inputUsage.value ?? const AgentInputUsage.empty()) + usage;
        }
        if (!_live(generation)) return;
        request.lastAnswer = preview.commit(reply) ?? request.lastAnswer;
        request.preview = null;
        if (!_live(generation)) return;
        final turn = reply.turn;
        if (reply.truncated && turn.calls.isNotEmpty) {
          throw const AgentApiException('AI 回复达到服务商长度上限，请缩小问题或继续提问');
        }
        final savedTurn = turn.withoutDesktopInput();
        turns.add(savedTurn);
        final sample = _sampleReply(reply);
        if (turn.calls.isEmpty) {
          if (request.pendingSteered.isNotEmpty) {
            _checkpoint(request, turns, sample: sample);
            steerCount++;
            continue;
          }
          if (!_live(generation)) return;
          _setHistory(turns, sample: sample);
          committed = true;
          if (reply.truncated) {
            error.value = 'AI 回复达到服务商长度上限，请缩小问题或继续提问';
          }
          if (client == null) _nameNewConversation(model, key);
          break;
        }
        request.inFlightTurns = turns;
        request.inFlightResults = 0;
        _activeSample.value = sample;
        // A preceding open_service in this batch cannot silently select a
        // newly connected desktop for a call without an explicit session.
        final implicitDesktop =
            _desktopOnly && request.activeTargets.length == 1
            ? request.activeTargets.single
            : null;
        for (final call in turn.calls) {
          if (!_live(generation)) return;
          final tool = DesktopTool.named(call.name);
          if (tool != null && tool.needsVision && _desktopAvailable) {
            final support = _modelCapabilities(model).supportsVision;
            if (support == false) {
              _warnVision(request, DesktopVisionWarning.unsupported);
              throw const AgentApiException('当前模型不支持图像输入，请切换到支持识图的多模态模型');
            }
            if (support == null &&
                !_api.acceptedDesktopImages.contains(_capabilityScope(model))) {
              _warnVision(request, DesktopVisionWarning.unknown);
            }
          }
          final beforeCount = request.activeTargets.length;
          _DesktopImage? image;
          _DesktopStep? desktopStep;
          final result = await _tool(
            call,
            request.activeTargets,
            generation,
            mode,
            request.activeLabels,
            checkCommand,
            (value) => image = value,
            (value) => desktopStep = value,
            implicitDesktop,
          );
          if (!_live(generation)) return;
          if (request.activeTargets.length != beforeCount && client == null) {
            request.context = buildContext();
          }
          final output = AgentTurn(
            'tool',
            _limitToolResult(result),
            toolCallId: call.id,
          );
          turns.add(output);
          if (desktopStep case final step?) {
            request.desktop.record(step, turn, savedTurn, turns, checks[call]);
          }
          if (image case final observation?) observations[output] = observation;
          request.inFlightResults++;
        }
        // A later release (or zoom replacing the same observation) in the
        // batch invalidates an earlier screenshot before the provider sees it.
        observations.removeWhere((_, previous) => !previous.allowed());
        request.inFlightTurns = null;
        _checkpoint(request, turns, sample: sample);
        // A visual task may need an arbitrary number of observe / act
        // cycles. Mixed batches and unrelated or invented calls still consume
        // the normal budget, even when a desktop is attached.
        if (!_desktopAvailable ||
            !turn.calls.every(
              (call) =>
                  DesktopTool.named(call.name) != null &&
                  _toolTarget(call, request.activeTargets)?.desktopSession !=
                      null,
            )) {
          ordinarySteps++;
        }
        _setActivity(AgentActivityPhase.thinking);
      }
      if (!committed && _live(generation)) {
        _queue.continuation = request;
        paused = true;
      }
    } on AgentApiException catch (e) {
      if (_live(generation)) {
        if (identical(e, _imageRejected)) {
          _api.acceptedDesktopImages.remove(_capabilityScope(request.model!));
          _warnVision(request, DesktopVisionWarning.rejected);
        }
        error.value = e.message;
      }
    } on TimeoutException {
      if (_live(generation)) error.value = 'AI 请求超时，请重试';
    } on Object {
      // 不展示平台/服务端异常原文，以免其中带入请求头或密钥。
      if (_live(generation)) error.value = 'AI 请求失败，请检查模型配置或凭据存储';
    } finally {
      request.steerWaiter = null;
      if (paused) {
        _desktop?.resetObservations(request.desktopCaller);
      } else {
        _desktop?.revoke(request.desktopCaller);
        request.desktop.clear();
      }
      if (_live(generation)) {
        _activeSample.value = null;
        _finishModelCall(CallOutcome.failed, failure: error.value);
      }
      if (!committed && !paused && _live(generation)) {
        _preserveInterruptedBatch(request);
        request.interrupt(AgentRequestState.failed);
      }
      _finishRequest(request, generation, committed: committed, paused: paused);
      request.complete();
    }
  }

  bool approveCommand(AgentCommandProposal proposal, {String? editedCommand}) =>
      _approveCommand(proposal, editedCommand ?? proposal.command);
  void rejectCommand(AgentCommandProposal proposal) => _rejectCommand(proposal);

  void stop() {
    final opening = _desktopOpening;
    _desktopOpening = null;
    pendingDesktopCertificate.value = null;
    if (opening != null) unawaited(opening.cancel());
    final active = _queue.active;
    if (active != null) _desktop?.revoke(active.desktopCaller);
    project?.cancelApproval(ProjectCaller.agent);
    active?.entry._turnTimer?.stop();
    final wasBusy = busy.value || active != null;
    _discardContinuation();
    _preserveInterruptedBatch(active);
    ++_generation;
    _activeSample.value = null;
    _compactionCancel?.complete();
    _compactionCancel = null;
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
    unawaited(_sessions.closeBackgroundSsh(owner: this));
    selectedSessions.removeWhere((s) => _boundSession(s) == null);
    if (wasBusy || _storage.saveDebounce != null) _saveConversation();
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
    _tools.backgroundOutput = SshExecOutput();
    selectedSessions.clear();
    entries.clear();
    _setHistory([]);
    inputUsage.value = null;
    _historyRevision = 0;
    historyTrimmed.value = false;
    error.value = null;
  }

  @override
  void onClose() {
    _storage.naming.clear();
    for (final worker in _workers) {
      worker.dispose();
    }
    _workers.clear();
    stop();
    unawaited(_visionWarnings.close());
    _cancelPendingSave();
    _cancelHistoryOpen();
    _setHistory([]);
    super.onClose();
  }
}
