import 'dart:async';

import 'package:get/get.dart';

import '../../domain/mcp/mcp_server_transport.dart';
import '../../domain/projects/code_project.dart';
import '../../domain/vault/secret_store.dart';
import '../ai/ssh_ops_tools.dart';
import '../session/session.dart';
import '../session/session_controller.dart';
import 'project_client.dart';
import 'project_mcp_delegate.dart';

typedef _Listener = ({McpServerHandle handle, ProjectMcpDelegate delegate});

class CodeProjectsController extends GetxController {
  CodeProjectsController({
    required this.enabled,
    required this._sessions,
    required this._repository,
    required this._secrets,
    required this._mcp,
  });

  final RxBool enabled;
  final SessionController _sessions;
  final CodeProjectRepository _repository;
  final SecretStore _secrets;
  final ProjectMcpHost _mcp;
  String get endpointUrl => _mcp.endpointUrl;
  final projects = <CodeProject>[].obs;
  final clients = <String, ProjectClient>{}.obs;
  final _listeners = <String, _Listener>{};
  final _bindings = <String, Session>{};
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
      ever(_sessions.sessions, (_) {
        for (final entry in _bindings.entries.toList()) {
          if (boundTerminal(entry.value) == null) {
            unawaited(disconnect(entry.key));
          }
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

  List<Session> get terminals => [
    for (final session in _sessions.sessions)
      if (isReadySshSession(session) && session.engineSession is PagaCodeSource)
        session,
  ];

  Session? boundTerminal(Session? selected) {
    if (selected == null) return null;
    final current = _sessions.boundSession(selected);
    if (current == null ||
        current.host.id != selected.host.id ||
        current.address != selected.address ||
        !isReadySshSession(current) ||
        current.engineSession is! PagaCodeSource) {
      return null;
    }
    return current;
  }

  bool matches(CodeProject p, Session s) =>
      p.hostId == s.host.id && p.address == s.address;
  List<Session> matching(CodeProject p) =>
      terminals.where((s) => matches(p, s)).toList();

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

  Future<void> connect(CodeProject project, Session session) =>
      _exclusive(() async {
        _checkSaved(project);
        final engine = session.engineSession;
        if (!matches(project, session) || boundTerminal(session) == null) {
          throw const ProjectException('wrong_terminal');
        }
        final generation = _generation;
        await disconnect(project.id);
        bool valid() =>
            generation == _generation &&
            !_stopping &&
            !isClosed &&
            enabled.value &&
            identical(_bindings[project.id], session) &&
            boundTerminal(session) != null;
        _bindings[project.id] = session;
        try {
          final client = await ProjectClient.connect(
            target: project,
            source: engine as PagaCodeSource,
            bound: valid,
            review: _review,
            lost: () {
              if (valid()) unawaited(disconnect(project.id));
            },
          );
          if (!valid()) {
            await client.close();
            throw const ProjectException('disconnected');
          }
          clients[project.id] = client;
        } on Object {
          if (identical(_bindings[project.id], session)) {
            _bindings.remove(project.id);
          }
          rethrow;
        }
      });

  Future<void> disconnect(String id) async {
    _bindings.remove(id);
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
    _checkSaved(p);
    final client = clients[p.id];
    if (client == null || !client.connected) {
      throw const ProjectException('disconnected');
    }
    if (_listeners.containsKey(p.id)) return;
    final token = await _getToken(p);
    if (!client.connected) throw const ProjectException('disconnected');
    final delegate = ProjectMcpDelegate(client);
    final handle = await _mcp.registerProject(token: token, delegate: delegate);
    if (!client.connected) {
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
    final ids = {..._bindings.keys, ...clients.keys, ..._listeners.keys};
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
