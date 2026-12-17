import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:get/get.dart';

import '../../domain/entities/host.dart';
import '../../domain/repositories/settings_repository.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../../domain/ssh/x11_forwarding.dart';
import '../hosts/host_controller.dart';
import '../session/session.dart';
import '../session/session_controller.dart';

/// The center remembers shortcuts, never a grant to use the local display.
/// Forwarding state comes from the terminal that owns the SSH transport.
class X11ForwardingController extends GetxController {
  X11ForwardingController({
    required this._hosts,
    required this._sessions,
    required SettingsRepository settingsRepository,
    required SshEngine engine,
  }) : _settings = settingsRepository,
       _probe = engine is X11DisplayProbe ? engine as X11DisplayProbe : null;

  final HostController _hosts;
  final SessionController _sessions;
  final SettingsRepository _settings;
  final X11DisplayProbe? _probe;
  final _ids = <String>[].obs;
  final _preparing = <String, Object>{}.obs;
  final focusedHostId = RxnString();
  final displayStatus = Rxn<X11Status>();
  final loadFailed = false.obs;
  late final Future<void> ready = _load();
  late Future<void> _writes = ready;
  Future<void>? _checkingDisplay;

  /// 托盘已单独订阅会话变化。服务顺序、改名与凭据准备阶段也会改变菜单。
  Worker watchServices(void Function() refresh) =>
      everAll([_ids, _hosts.hosts, _preparing], (_) => refresh());

  @override
  void onInit() {
    super.onInit();
    unawaited(ready);
  }

  Future<void> _load() async {
    try {
      final saved = await _settings.readX11ServiceIds();
      if (!isClosed) {
        _ids.assignAll(saved);
        loadFailed.value = false;
      }
    } on Object {
      if (!isClosed) loadFailed.value = true;
    }
  }

  void openCenter() {
    _sessions.openX11Center();
    unawaited(checkDisplay());
  }

  Future<void> checkDisplay() => _checkingDisplay ??= _checkDisplay()
      .whenComplete(() => _checkingDisplay = null);

  Future<void> _checkDisplay() async {
    displayStatus.value = X11Status.requesting;
    try {
      final result = await _probe?.probeX11();
      if (!isClosed) displayStatus.value = result ?? X11Status.unavailable;
    } on Object {
      if (!isClosed) displayStatus.value = X11Status.unavailable;
    }
  }

  Map<String, Session> get terminals => {
    for (final session in _sessions.sessions)
      if (session.x11Status != null &&
          (session.x11Active || _ids.contains(session.host.id)))
        session.host.id: session,
  };

  List<Host> get orderedServices {
    final hosts = _hosts.entriesById;
    final active = terminals;
    final ids = {..._ids, ...active.keys};
    return [
      for (final id in ids)
        if (active[id] case final session? when session.x11Active)
          session.host
        else if (hosts[id] case final host? when host.supportsSshChannels)
          host,
    ];
  }

  List<Host> get availableServicesToAdd {
    final added = _ids.toSet();
    return [
      for (final host in _hosts.hosts)
        if (host.supportsSshChannels && !added.contains(host.id)) host,
    ];
  }

  bool canAddService(String id) => _hosts.byId(id)?.supportsSshChannels == true;
  bool isPreparing(String id) => _preparing.containsKey(id);
  bool get hasPending => _preparing.isNotEmpty;

  // Serialize quick add, reorder and delete gestures, including during load.
  Future<void> _write(List<String> Function(List<String>) change) {
    final next = _writes.then<void>((_) async {
      if (loadFailed.value) await _load();
      if (loadFailed.value) throw StateError('无法读取 X11 服务列表');
      if (isClosed) return;
      final updated = change(_ids.toList());
      if (listEquals(updated, _ids)) return;
      await _settings.saveX11ServiceIds(updated);
      if (!isClosed) _ids.assignAll(updated);
    });
    _writes = next.catchError((Object _) {});
    return next;
  }

  Future<void> addService(String id, {int? insertAt}) async {
    await _write((ids) {
      if (!canAddService(id)) throw StateError('所选服务已不存在');
      final previous = ids.indexOf(id);
      if (previous >= 0 && insertAt == null) return ids;
      ids.remove(id);
      var index = insertAt ?? ids.length;
      if (previous >= 0 && previous < index) index--;
      ids.insert(index.clamp(0, ids.length), id);
      return ids;
    });
    focusService(id);
  }

  void focusService(String id) {
    focusedHostId.value = null;
    focusedHostId.value = id;
  }

  Future<void> reorderServices(List<String> order) => _write((ids) {
    final remaining = ids.toSet();
    return [
      for (final id in order)
        if (remaining.remove(id)) id,
      ...remaining,
    ];
  });

  void checkServiceRemoval(String id) {
    if (isPreparing(id) || terminals[id]?.x11Active == true) {
      throw StateError('请先停止 X11 转发后再移出服务');
    }
  }

  Future<void> removeService(String id) async {
    await _write((ids) {
      checkServiceRemoval(id);
      return ids..remove(id);
    });
    if (focusedHostId.value == id) focusedHostId.value = null;
    final old = _sessions.sessions.firstWhereOrNull(
      (s) => s.host.id == id && s.x11Status != null && !s.x11Active,
    );
    if (old != null) await _sessions.stopX11(old.id);
  }

  void locate(String id) {
    final session = terminals[id];
    if (session != null) _sessions.activate(session.id);
  }

  Future<void> start(
    String id,
    Future<({Host host, SshCredentials credentials, SshGateway? gateway})?>
    Function(Host host)
    prepare, {
    bool checkDisplayFirst = false,
  }) async {
    if (terminals[id]?.x11Active == true) return locate(id);
    if (isPreparing(id) || !_ids.contains(id) || !canAddService(id)) return;
    final token = Object();
    _preparing[id] = token;
    bool current() => !isClosed && identical(_preparing[id], token);
    try {
      // A removal may already be committing while the previous row is visible.
      await _writes;
      if (!current() || !_ids.contains(id)) return;
      // 从托盘直接启动时可能从未打开过中心。检查失败时显示诊断，不发起 SSH 登录。
      if (checkDisplayFirst) {
        await checkDisplay();
        if (!current()) return;
        if (displayStatus.value != X11Status.ready) {
          _sessions.openX11Center();
          focusService(id);
          return;
        }
      }
      final host = _hosts.byId(id);
      if (host == null || !host.supportsSshChannels) return;
      final login = await prepare(host);
      if (login == null || !current()) return;
      // A credentials or gateway dialog may outlive the selected service.
      final saved = await _hosts.findSaved(id);
      if (!current()) return;
      if (saved == null ||
          !saved.supportsSshChannels ||
          !login.host.supportsSshChannels ||
          saved.id != login.host.id ||
          saved.hostname != login.host.hostname ||
          saved.port != login.host.port ||
          saved.gatewayId != login.host.gatewayId ||
          !_ids.contains(id)) {
        throw const SshEngineException('服务配置已变更，请重新连接');
      }
      _preparing.remove(id);
      await _sessions.openX11Terminal(
        login.host,
        login.credentials,
        gateway: login.gateway,
      );
    } finally {
      if (current()) _preparing.remove(id);
    }
  }

  Future<void> stop(String id) async {
    _preparing.remove(id);
    final session = terminals[id];
    if (session != null) await _sessions.stopX11(session.id);
  }

  Future<void> stopAll() async {
    _preparing.clear();
    await Future.wait([
      for (final session in terminals.values)
        if (session.x11Active) _sessions.stopX11(session.id),
    ]);
  }
}
