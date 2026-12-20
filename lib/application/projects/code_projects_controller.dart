import 'dart:async';

import 'package:get/get.dart';

import '../../domain/entities/host.dart';
import '../../domain/mcp/mcp_server_transport.dart';
import '../../domain/projects/code_project.dart';
import '../../domain/vault/secret_store.dart';
import '../session/session_controller.dart';
import 'project_client.dart';
import 'project_connector.dart';
import 'project_mcp_delegate.dart';

typedef _Listener = ({McpServerHandle handle, ProjectMcpDelegate delegate});

class CodeProjectsController extends GetxController {
  CodeProjectsController({
    required this.enabled,
    required this._sessions,
    required this._connector,
    required this._repository,
    required this._secrets,
    required this._mcp,
  });

  final RxBool enabled;
  final SessionController _sessions;
  final ProjectConnector _connector;
  final CodeProjectRepository _repository;
  final SecretStore _secrets;
  final ProjectMcpHost _mcp;
  String get endpointUrl => _mcp.endpointUrl;
  final projects = <CodeProject>[].obs;
  final clients = <String, ProjectClient>{}.obs;
  final _listeners = <String, _Listener>{};
  final _workers = <Worker>[];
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
    ready = _load();
    _workers.add(
      ever(enabled, (on) {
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
        if (clients.isEmpty) return;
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
      loadFailed.value = true;
    } finally {
      loaded.value = true;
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
  });

  Future<void> remove(CodeProject project) => _exclusive(() async {
    _checkSaved(project);
    await disconnect(project.id);
    await _secrets.delete(project.tokenRef);
    final list = projects.toList()..remove(project);
    await _repository.save(list);
    projects.assignAll(list);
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

  ProjectClient _client(CodeProject project) {
    _checkSaved(project);
    final id = project.id;
    final existing = clients[id];
    if (existing != null && existing.active) return existing;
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
      _exclusive(() => _client(project).ensureConnected(trust: trust));

  Future<void> disconnect(String id) async {
    final client = clients.remove(id);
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
    final entry = _listeners.remove(id);
    serving.remove(id);
    if (entry == null) return;
    entry.delegate.revoke();
    await entry.handle.close();
  }

  Future<void> _revokeAll() async {
    _generation++;
    final ids = {...clients.keys, ..._listeners.keys};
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
    unawaited(stopForExit());
    super.onClose();
  }
}
