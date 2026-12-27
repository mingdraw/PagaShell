import 'dart:async';

import 'package:get/get.dart';

import '../../domain/daemon/daemon_client.dart';
import '../../domain/entities/host.dart';
import '../../domain/projects/code_project.dart';
import '../../domain/repositories/known_host_repository.dart';
import '../../domain/ssh/host_key.dart';
import '../daemon/daemon_host_key.dart';
import '../session/session_controller.dart';
import 'project_client.dart';
import 'project_connector.dart';
import 'project_tools.dart';

class CodeProjectsController({
  required final RxBool enabled,
  required final SessionController _sessions,
  required final ProjectConnector _connector,
  required final CodeProjectRepository _repository,
  final DaemonClient? _daemon,
  final KnownHostRepository? _knownHosts,
  final Future<void> Function(String hostId)? _syncHostSecrets,
}) extends GetxController {
  final projects = <CodeProject>[].obs;
  final clients = <String, ProjectClient>{}.obs;
  final _workers = <Worker>[];
  final _activeDaemonReviews = <String, ProjectReview>{};
  final _pendingTrust = <String, ProjectTrust?>{};
  StreamSubscription<DaemonEvent>? _daemonEventsSub;
  StreamSubscription<DaemonCallback>? _daemonCallbacksSub;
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
        }
        if (on) return;
        if (_daemon != null) {
          _generation++;
          _closeLocalDaemonWrappers();
        } else {
          unawaited(_revokeAll());
        }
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
        // 本地服务暂未连接时保留已加载项目列表，待后续连接后再同步。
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
      all[index] = project;
    } else {
      all.add(project);
    }
    await _saveProjects(all);
  });

  Future<void> remove(CodeProject project) => _exclusive(() async {
    _checkSaved(project);
    await disconnect(project.id);
    await _saveProjects(projects.toList()..remove(project));
  });

  Future<void> _saveProjects(List<CodeProject> list) async {
    await _repository.save(list);
    projects.assignAll(list);
    if (_daemon != null) {
      final snap = await _syncProjectsToDaemon();
      if (!isClosed && snap != null) _applyDaemonState(snap);
    }
  }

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

  ProjectClient _buildClient(
    CodeProject project, [
    ProjectCapabilities? initialCapabilities,
  ]) {
    final id = project.id;
    final generation = _generation;
    late final ProjectClient client;
    bool valid() =>
        generation == _generation &&
        !_stopping &&
        !isClosed &&
        enabled.value &&
        identical(clients[id], client);
    final daemon = _daemon;
    client = daemon != null
        ? ProjectClient.daemon(
            target: project,
            daemon: daemon,
            bound: valid,
            initialCapabilities: initialCapabilities,
          )
        : ProjectClient(
            target: project,
            connector: _connector,
            bound: valid,
            review: _review,
            lost: () {
              if (valid()) unawaited(disconnect(id));
            },
          );
    return client;
  }

  ProjectClient _client(CodeProject project) {
    _checkSaved(project);
    final existing = clients[project.id];
    if (existing != null && existing.active) return existing;
    final client = _buildClient(project);
    clients[project.id] = client;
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
          if (!existed && identical(clients[project.id], client)) {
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
    await client?.close();
  }

  Future<void> _revokeAll() async {
    _generation++;
    final ids = clients.keys.toList();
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
          clients[pid] = _buildClient(target, caps);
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
          await callback.replyApproval(daemon, approved && !review.expired);
        } finally {
          _activeDaemonReviews.remove(reviewId);
        }
      case 'ssh.host_key_review':
        final projectId = callback.params['projectId'];
        final trust = projectId is String ? _pendingTrust[projectId] : null;
        final repository = _knownHosts;
        if (trust == null || repository == null) {
          return callback.replyApproval(daemon, false);
        }
        final presented = decodeDaemonHostKey(callback.params);
        if (presented == null) return callback.replyApproval(daemon, false);
        final stored = await repository.find(
          presented.hostname,
          presented.port,
        );
        if (stored != null && stored.matches(presented)) {
          return callback.replyApproval(daemon, true);
        }
        final review = HostKeyReview(presented: presented, trusted: stored);
        final accepted = await trust(review);
        if (!accepted || review.hasChanged || isClosed || _stopping) {
          return callback.replyApproval(daemon, false);
        }
        final recorded = await repository.trustIfAbsent(presented);
        await callback.replyApproval(daemon, recorded);
    }
  }
}
