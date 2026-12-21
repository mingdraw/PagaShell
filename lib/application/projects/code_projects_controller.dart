import 'dart:async';

import 'package:get/get.dart';

import '../../domain/daemon/daemon_client.dart';
import '../../domain/entities/host.dart';
import '../../domain/mcp/mcp_models.dart';
import '../../domain/mcp/mcp_server_transport.dart';
import '../../domain/projects/code_project.dart';
import '../../domain/repositories/known_host_repository.dart';
import '../../domain/ssh/host_key.dart';
import '../../domain/vault/secret_store.dart';
import '../session/session_controller.dart';
import 'project_client.dart';
import 'project_connector.dart';
import 'project_mcp_delegate.dart';
import 'project_tools.dart';

typedef _Listener = ({McpServerHandle handle, ProjectMcpDelegate delegate});

class CodeProjectsController extends GetxController {
  CodeProjectsController({
    required this.enabled,
    required this._sessions,
    required this._connector,
    required this._repository,
    required this._secrets,
    required this._mcp,
    this._daemon,
    this._knownHosts,
    this._syncHostSecrets,
  });

  final RxBool enabled;
  final SessionController _sessions;
  final ProjectConnector _connector;
  final CodeProjectRepository _repository;
  final SecretStore _secrets;
  final ProjectMcpHost _mcp;
  final DaemonClient? _daemon;
  final KnownHostRepository? _knownHosts;
  final Future<void> Function(String hostId)? _syncHostSecrets;
  String get endpointUrl => _mcp.endpointUrl;
  final projects = <CodeProject>[].obs;
  final clients = <String, ProjectClient>{}.obs;
  final _listeners = <String, _Listener>{};
  final _workers = <Worker>[];
  final _activeDaemonReviews = <String, ProjectReview>{};
  final _pendingTrust = <String, ProjectTrust?>{};
  StreamSubscription<DaemonEvent>? _daemonEventsSub;
  StreamSubscription<DaemonCallback>? _daemonCallbacksSub;
  final serving = <String>{}.obs;
  final busy = false.obs;
  final loaded = false.obs;
  final loadFailed = false.obs;
  late final Future<void> ready;
  ReviewProjectAction? onReview;
  bool _reviewing = false;
  int _generation = 0;
  bool _stopping = false;

  @override
  void onInit() {
    super.onInit();
    if (_daemon case final daemon?) {
      _daemonEventsSub = daemon.events.listen(_handleDaemonEvent);
      _daemonCallbacksSub = daemon.callbacks.listen(
        (callback) => unawaited(_handleDaemonCallback(daemon, callback)),
      );
    }
    ready = _load();
    _workers.add(
      ever(enabled, (on) {
        if (_daemon != null) {
          unawaited(_syncProjectsToDaemon().catchError((Object _) => null));
          if (!on) {
            _generation++;
            _closeLocalDaemonWrappers();
          }
          if (!on &&
              _sessions.sessionById(SessionController.remoteCodeSessionId) !=
                  null) {
            unawaited(_sessions.close(SessionController.remoteCodeSessionId));
          }
          return;
        }
        if (on) return;
        unawaited(_revokeAll());
        if (_sessions.sessionById(SessionController.remoteCodeSessionId) !=
            null) {
          unawaited(_sessions.close(SessionController.remoteCodeSessionId));
        }
      }),
    );
    _workers.add(
      _connector.watch(() {
        if (_daemon != null || clients.isEmpty) return;
        final saved = {for (final s in services) s.id: s.address};
        for (final client in clients.values.toList()) {
          final p = client.target;
          if (saved[p.hostId] != p.address) unawaited(disconnect(p.id));
        }
      }),
    );
  }

  Future<void> _load() async {
    try {
      final list = await _repository.read();
      if (!isClosed) projects.assignAll(list);
    } on Object {
      if (!isClosed) loadFailed.value = true;
    } finally {
      if (!isClosed) loaded.value = true;
    }
    if (_daemon != null && !loadFailed.value && !isClosed) {
      try {
        final snap = await _syncProjectsToDaemon();
        if (!isClosed && snap != null) _applyDaemonState(snap);
      } on Object {
        // 守护进程暂未连接时保留已加载项目列表，待后续连接后再同步。
      }
    }
  }

  List<Host> get services => _connector.services;

  Future<T> _exclusive<T>(Future<T> Function() action) async {
    await ready;
    if (!enabled.value || isClosed || _stopping) {
      throw const ProjectException('disconnected');
    }
    if (loadFailed.value) throw const ProjectException('project_store_failed');
    if (busy.value) throw const ProjectException('project_busy');
    busy.value = true;
    try {
      return await action();
    } finally {
      busy.value = false;
    }
  }

  void _checkSaved(CodeProject project) {
    if (!projects.contains(project)) {
      throw const ProjectException('project_changed');
    }
  }

  Future<void> save(CodeProject project) => _exclusive(() async {
    project.validate();
    final all = projects.toList();
    final index = all.indexWhere((p) => p.id == project.id);
    if (index >= 0) {
      await disconnect(project.id);
      // A token issued before editing must never acquire expanded grants.
      await _secrets.delete(project.tokenRef);
      all[index] = project;
    } else {
      all.add(project);
    }
    await _repository.save(all);
    projects.assignAll(all);
    if (_daemon != null) {
      final snap = await _syncProjectsToDaemon();
      if (!isClosed && snap != null) _applyDaemonState(snap);
    }
  });

  Future<void> remove(CodeProject project) => _exclusive(() async {
    _checkSaved(project);
    await disconnect(project.id);
    await _secrets.delete(project.tokenRef);
    final list = projects.toList()..remove(project);
    await _repository.save(list);
    projects.assignAll(list);
    if (_daemon != null) {
      final snap = await _syncProjectsToDaemon();
      if (!isClosed && snap != null) _applyDaemonState(snap);
    }
  });

  Future<bool> _review(ProjectReview request) async {
    final presenter = onReview;
    if (_reviewing || presenter == null || _stopping || !enabled.value) {
      return false;
    }
    _reviewing = true;
    try {
      return await presenter(request);
    } finally {
      _reviewing = false;
    }
  }

  ProjectClient _buildDaemonClient(
    CodeProject project, [
    ProjectCapabilities? initialCapabilities,
  ]) {
    final generation = _generation;
    late final ProjectClient client;
    bool valid() =>
        generation == _generation &&
        !_stopping &&
        !isClosed &&
        enabled.value &&
        identical(clients[project.id], client);
    client = ProjectClient.daemon(
      target: project,
      daemon: _daemon!,
      bound: valid,
      initialCapabilities: initialCapabilities,
    );
    return client;
  }

  ProjectClient _client(CodeProject project) {
    _checkSaved(project);
    final id = project.id;
    final existing = clients[id];
    if (existing != null && existing.active) return existing;
    if (_daemon != null) {
      final client = _buildDaemonClient(project);
      clients[id] = client;
      return client;
    }
    final generation = _generation;
    late final ProjectClient client;
    bool valid() =>
        generation == _generation &&
        !_stopping &&
        !isClosed &&
        enabled.value &&
        identical(clients[id], client);
    client = ProjectClient(
      target: project,
      connector: _connector,
      bound: valid,
      review: _review,
      onCapabilitiesChanged: () =>
          _listeners[id]?.handle.notifyToolsListChanged(),
      lost: () {
        if (valid()) unawaited(disconnect(id));
      },
    );
    clients[id] = client;
    return client;
  }

  Future<ProjectClient> forAgent(CodeProject project) =>
      _exclusive(() async => _client(project));

  Future<void> connect(CodeProject project, {ProjectTrust? trust}) =>
      _exclusive(() async {
        final existed = clients[project.id]?.active == true;
        final client = _client(project);
        _pendingTrust[project.id] = trust;
        try {
          if (_daemon != null) {
            await _syncHostSecrets?.call(project.hostId);
          }
          await client.ensureConnected(trust: trust);
        } on Object {
          if (!existed &&
              identical(clients[project.id], client) &&
              !_listeners.containsKey(project.id) &&
              !serving.contains(project.id)) {
            clients.remove(project.id);
            await client.close();
          }
          rethrow;
        } finally {
          if (identical(_pendingTrust[project.id], trust)) {
            _pendingTrust.remove(project.id);
          }
        }
      });

  Future<void> disconnect(String id) async {
    final client = clients.remove(id);
    if (_daemon case final daemon?) {
      serving.remove(id);
      await Future.wait([
        if (client != null) client.close(),
        daemon.request('projects.disconnect', {'projectId': id}).catchError((
          Object error,
          StackTrace stackTrace,
        ) {
          if (_stopping &&
              error is DaemonException &&
              error.code == 'daemon_disconnected') {
            return const <String, dynamic>{};
          }
          Error.throwWithStackTrace(error, stackTrace);
        }),
      ]);
      return;
    }
    await Future.wait([_stop(id), if (client != null) client.close()]);
  }

  Future<String> _getToken(CodeProject p) async {
    final saved = await _secrets.read(p.tokenRef);
    if (saved != null && RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(saved)) {
      return saved;
    }
    final token = CodeProject.randomId(32);
    await _secrets.put(p.tokenRef, token);
    return token;
  }

  Future<String> token(CodeProject p) => _exclusive(() async {
    _checkSaved(p);
    return _getToken(p);
  });

  Future<void> resetToken(CodeProject p) => _exclusive(() async {
    _checkSaved(p);
    await _stop(p.id);
    await _secrets.put(p.tokenRef, CodeProject.randomId(32));
  });

  Future<void> startMcp(CodeProject p) => _exclusive(() async {
    final client = _client(p);
    if (_daemon case final daemon?) {
      if (serving.contains(p.id)) return;
      final token = await _getToken(p);
      if (!client.active) throw const ProjectException('disconnected');
      final uri = Uri.tryParse(_mcp.endpointUrl);
      final port = uri != null && uri.port > 0
          ? uri.port
          : McpServerConfig.defaultPort;
      try {
        final snap = await daemon.request('projects.start_mcp', {
          'projectId': p.id,
          'port': port,
          'token': token,
        });
        if (!client.active) {
          await daemon.request('projects.stop_mcp', {'projectId': p.id});
          throw const ProjectException('disconnected');
        }
        _applyDaemonState(snap);
      } on DaemonException catch (error) {
        throw McpServerException(error.message);
      }
      return;
    }
    if (_listeners.containsKey(p.id)) return;
    final token = await _getToken(p);
    if (!client.active) throw const ProjectException('disconnected');
    final delegate = ProjectMcpDelegate(client);
    final handle = await _mcp.registerProject(token: token, delegate: delegate);
    if (!client.active) {
      delegate.revoke();
      await handle.close();
      throw const ProjectException('disconnected');
    }
    _listeners[p.id] = (handle: handle, delegate: delegate);
    serving.add(p.id);
  });

  Future<void> stopMcp(CodeProject p) => _exclusive(() => _stop(p.id));

  Future<void> _stop(String id) async {
    if (_daemon case final daemon?) {
      serving.remove(id);
      final snap = await daemon.request('projects.stop_mcp', {'projectId': id});
      if (!isClosed) _applyDaemonState(snap);
      return;
    }
    final entry = _listeners.remove(id);
    serving.remove(id);
    if (entry == null) return;
    entry.delegate.revoke();
    await entry.handle.close();
  }

  Future<void> _revokeAll() async {
    _generation++;
    final ids = {...clients.keys, ..._listeners.keys, ...serving};
    await Future.wait(ids.map(disconnect));
  }

  Future<void> stopForExit() async {
    _stopping = true;
    try {
      await _revokeAll();
    } finally {
      _stopping = false;
    }
  }

  @override
  void onClose() {
    for (final worker in _workers) {
      worker.dispose();
    }
    onReview = null;
    if (_daemon != null) {
      final eventsCancel = _daemonEventsSub?.cancel();
      final callbacksCancel = _daemonCallbacksSub?.cancel();
      _daemonEventsSub = null;
      _daemonCallbacksSub = null;
      if (eventsCancel != null) unawaited(eventsCancel);
      if (callbacksCancel != null) unawaited(callbacksCancel);
      for (final review in _activeDaemonReviews.values) {
        review.expire();
      }
      _activeDaemonReviews.clear();
      _pendingTrust.clear();
      _closeLocalDaemonWrappers();
      super.onClose();
      return;
    }
    unawaited(stopForExit());
    super.onClose();
  }

  void _closeLocalDaemonWrappers() {
    final wrappers = clients.values.toList();
    clients.clear();
    serving.clear();
    for (final client in wrappers) {
      unawaited(client.close());
    }
  }

  Future<Map<String, dynamic>?> _syncProjectsToDaemon() async {
    final daemon = _daemon;
    if (daemon == null || isClosed) return null;
    return daemon.request('projects.sync', {
      'enabled': enabled.value,
      'projects': [for (final p in projects) p.toJson()],
    });
  }

  void _handleDaemonEvent(DaemonEvent event) {
    if (isClosed) return;
    switch (event.event) {
      case 'projects.state':
        _applyDaemonState(event.data);
      case 'project.review_expired':
        final reviewId = event.data['reviewId'];
        if (reviewId is String) {
          _activeDaemonReviews.remove(reviewId)?.expire();
        }
    }
  }

  void _applyDaemonState(Map<String, dynamic> data) {
    if (isClosed || _daemon == null) return;
    final servingRaw = data['serving'];
    if (servingRaw is List<dynamic>) {
      serving.assignAll(servingRaw.whereType<String>());
    }
    final clientsRaw = data['clients'];
    if (clientsRaw is List<dynamic>) {
      final seenIds = <String>{};
      final byId = {for (final p in projects) p.id: p};
      for (final raw in clientsRaw) {
        if (raw is! Map<String, dynamic>) continue;
        final pid = raw['projectId'];
        if (pid is! String) continue;
        final active = raw['active'] == true;
        final target = byId[pid];
        if (!active || target == null) continue;
        seenIds.add(pid);
        final capsRaw = raw['capabilities'];
        final caps = capsRaw is Map<String, dynamic>
            ? ProjectCapabilities.fromDaemonJson(target, capsRaw)
            : ProjectCapabilities.pending(target);
        final existing = clients[pid];
        if (existing != null && existing.active) {
          existing.updateDaemonCapabilities(caps);
        } else {
          clients[pid] = _buildDaemonClient(target, caps);
        }
      }
      for (final id in clients.keys.toList()) {
        if (!seenIds.contains(id)) {
          clients.remove(id)?.markDaemonDisconnected();
        }
      }
    }
  }

  Future<void> _handleDaemonCallback(
    DaemonClient daemon,
    DaemonCallback callback,
  ) async {
    switch (callback.method) {
      case 'project.review':
        final reviewId = callback.params['reviewId'];
        final projectRaw = callback.params['project'];
        final toolName = callback.params['tool'];
        final callerName = callback.params['caller'];
        final summary = callback.params['summary'];
        if (reviewId is! String ||
            projectRaw is! Map ||
            toolName is! String ||
            callerName is! String ||
            summary is! String) {
          await daemon.replyCallback(
            callback.id,
            errorCode: 'invalid_params',
            errorMessage: '无效项目审批请求',
          );
          return;
        }
        final CodeProject target;
        try {
          final parsed = CodeProject.fromJson(
            Map<String, dynamic>.from(projectRaw),
          );
          target =
              projects.where((p) => p.id == parsed.id).firstOrNull ?? parsed;
        } on Object {
          await daemon.replyCallback(
            callback.id,
            errorCode: 'invalid_params',
            errorMessage: '无效项目元数据',
          );
          return;
        }
        final tool = ProjectTool.values
            .where((t) => t.toolName == toolName)
            .firstOrNull;
        if (tool == null) {
          await daemon.replyCallback(
            callback.id,
            errorCode: 'invalid_params',
            errorMessage: '未知项目工具',
          );
          return;
        }
        final caller = switch (callerName) {
          'agent' => ProjectCaller.agent,
          'mcp' => ProjectCaller.mcp,
          _ => ProjectCaller.desktop,
        };
        final review = ProjectReview(
          target,
          tool,
          caller,
          summary,
          diff: callback.params['diff'] as String?,
        );
        _activeDaemonReviews[reviewId] = review;
        try {
          final approved = await _review(review);
          await daemon.replyCallback(
            callback.id,
            result: {'approved': approved && !review.expired},
          );
        } finally {
          _activeDaemonReviews.remove(reviewId);
        }
      case 'ssh.host_key_review':
        final projectId = callback.params['projectId'];
        final hostname = callback.params['hostname'];
        final port = callback.params['port'];
        final keyType = callback.params['keyType'];
        final fingerprint = callback.params['fingerprint'];
        if (hostname is! String ||
            port is! num ||
            keyType is! String ||
            fingerprint is! String) {
          await daemon.replyCallback(
            callback.id,
            result: const {'approved': false},
          );
          return;
        }
        final trust = projectId is String ? _pendingTrust[projectId] : null;
        final repository = _knownHosts;
        if (trust == null || repository == null) {
          await daemon.replyCallback(
            callback.id,
            result: const {'approved': false},
          );
          return;
        }
        final presented = SshHostKey(
          hostname: hostname,
          port: port.toInt(),
          keyType: keyType,
          fingerprint: fingerprint,
        );
        final stored = await repository.find(
          presented.hostname,
          presented.port,
        );
        if (stored != null && stored.matches(presented)) {
          await daemon.replyCallback(
            callback.id,
            result: const {'approved': true},
          );
          return;
        }
        final review = HostKeyReview(presented: presented, trusted: stored);
        final accepted = await trust(review);
        if (!accepted || review.hasChanged || isClosed || _stopping) {
          await daemon.replyCallback(
            callback.id,
            result: const {'approved': false},
          );
          return;
        }
        final recorded = await repository.trustIfAbsent(presented);
        await daemon.replyCallback(callback.id, result: {'approved': recorded});
      case 'ui.resolve_host_secrets':
        final syncFn = _syncHostSecrets;
        if (syncFn == null) return;
        final hostId = callback.params['hostId'];
        if (hostId is! String || hostId.isEmpty) {
          await daemon.replyCallback(
            callback.id,
            errorCode: 'invalid_params',
            errorMessage: '缺少 hostId',
          );
          return;
        }
        try {
          await syncFn(hostId);
          await daemon.replyCallback(callback.id, result: const {'ok': true});
        } on Object catch (error) {
          await daemon.replyCallback(
            callback.id,
            errorCode: 'resolve_secrets_failed',
            errorMessage: error.toString(),
          );
        }
    }
  }
}
