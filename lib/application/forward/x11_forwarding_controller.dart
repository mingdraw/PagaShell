import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:get/get.dart';

import '../../domain/daemon/daemon_client.dart';
import '../../domain/entities/host.dart';
import '../../domain/repositories/known_host_repository.dart';
import '../../domain/repositories/settings_repository.dart';
import '../../domain/ssh/host_key.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../../domain/ssh/x11_forwarding.dart';
import '../daemon/daemon_connect_override.dart';
import '../hosts/host_controller.dart';
import '../session/session.dart';
import '../session/session_controller.dart';

class DaemonX11Runtime {
  const DaemonX11Runtime({
    required this.hostId,
    required this.status,
    this.display,
    this.error,
    this.hostKeyFailure,
    this.active = false,
  });

  final String hostId;
  final X11Status status;
  final String? display;
  final String? error;
  final HostKeyReview? hostKeyFailure;
  final bool active;

  bool get isForwarding => active && status.isForwarding;
}

/// The center remembers shortcuts, never a grant to use the local display.
/// Forwarding state comes from the terminal or daemon tunnel that owns the SSH transport.
class X11ForwardingController extends GetxController {
  X11ForwardingController({
    required this._hosts,
    required this._sessions,
    required SettingsRepository settingsRepository,
    required SshEngine engine,
    this._daemon,
    this._knownHosts,
    this._syncHostSecrets,
    this.onReviewHostKey,
  }) : _settings = settingsRepository,
       _probe = engine is X11DisplayProbe ? engine as X11DisplayProbe : null;

  final HostController _hosts;
  final SessionController _sessions;
  final SettingsRepository _settings;
  final X11DisplayProbe? _probe;
  final DaemonClient? _daemon;
  final KnownHostRepository? _knownHosts;
  final Future<void> Function(String hostId)? _syncHostSecrets;
  Future<bool> Function(Host host, HostKeyReview review)? onReviewHostKey;
  final _ids = <String>[].obs;
  final _preparing = <String, Object>{}.obs;
  final daemonRuntimes = <String, DaemonX11Runtime>{}.obs;
  final focusedHostId = RxnString();
  final displayStatus = Rxn<X11Status>();
  final loadFailed = false.obs;
  late final Future<void> ready = _load();
  late Future<void> _writes = ready;
  Future<void>? _checkingDisplay;
  StreamSubscription<DaemonEvent>? _daemonEventsSub;
  StreamSubscription<DaemonCallback>? _daemonCallbacksSub;

  /// 托盘已单独订阅会话变化。服务顺序、改名与凭据准备阶段也会改变菜单。
  Worker watchServices(void Function() refresh) => everAll([
    _ids,
    _hosts.hosts,
    _preparing,
    daemonRuntimes,
  ], (_) => refresh());

  @override
  void onInit() {
    super.onInit();
    if (_daemon case final daemon?) {
      _daemonEventsSub = daemon.events.listen(_handleDaemonEvent);
      _daemonCallbacksSub = daemon.callbacks.listen(
        (cb) => unawaited(_handleDaemonCallback(daemon, cb)),
      );
    }
    unawaited(ready);
  }

  @override
  void onClose() {
    final eventsCancel = _daemonEventsSub?.cancel();
    final callbacksCancel = _daemonCallbacksSub?.cancel();
    _daemonEventsSub = null;
    _daemonCallbacksSub = null;
    if (eventsCancel != null) unawaited(eventsCancel);
    if (callbacksCancel != null) unawaited(callbacksCancel);
    super.onClose();
  }

  Future<void> _load() async {
    try {
      final saved = await _settings.readX11ServiceIds();
      if (!isClosed) {
        _ids.assignAll(saved);
        loadFailed.value = false;
      }
      if (_daemon case final daemon?) {
        try {
          final status = await daemon.request('x11.sync_config', {
            'serviceIds': _ids.toList(),
          });
          if (!isClosed) _applyDaemonState(status);
        } on Object {
          // Daemon may not be attached yet.
        }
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
      if (_daemon case final daemon?) {
        final res = await daemon.request('x11.probe');
        if (!isClosed) {
          displayStatus.value =
              _parseX11Status(res['status'] as String?) ??
              X11Status.unavailable;
        }
        return;
      }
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

  List<String> get serviceIds => List.unmodifiable(_ids);

  bool isDaemonActive(String id) => daemonRuntimes[id]?.active == true;
  bool get hasActiveDaemonTunnels =>
      daemonRuntimes.values.any((rt) => rt.active);

  List<Host> get orderedServices {
    final hosts = _hosts.entriesById;
    final active = terminals;
    final ids = {
      ..._ids,
      ...active.keys,
      for (final entry in daemonRuntimes.entries)
        if (entry.value.active) entry.key,
    };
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
  bool get hasPending =>
      _preparing.isNotEmpty ||
      daemonRuntimes.values.any(
        (rt) => rt.active && rt.status == X11Status.requesting,
      );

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
      if (_daemon case final daemon?) {
        try {
          final status = await daemon.request('x11.sync_config', {
            'serviceIds': updated,
          });
          if (!isClosed) _applyDaemonState(status);
        } on Object {
          // 守护进程未连接时不阻断本地配置保存。
        }
      }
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
    if (isPreparing(id) ||
        terminals[id]?.x11Active == true ||
        isDaemonActive(id)) {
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
    if (_daemon != null && isDaemonActive(id)) return;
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
      if (_daemon case final daemon?) {
        final overrideChain = encodeDaemonConnectOverride(
          login.host,
          login.credentials,
          login.gateway,
        );
        try {
          final status = await daemon.request('x11.start', {
            'hostId': id,
            'allowHostKeyPrompt': true,
            'overrideChain': overrideChain,
          });
          if (!isClosed) _applyDaemonState(status);
        } on DaemonException catch (err) {
          if (!isClosed && err.code == 'ssh_host_key_changed') {
            try {
              final latest = await daemon.request('x11.status');
              if (!isClosed) _applyDaemonState(latest);
            } on Object {
              // 忽略状态补拉错误。
            }
            if (daemonRuntimes[id]?.hostKeyFailure case final review?) {
              throw HostKeyChangedException(review, err.message);
            }
          }
          throw SshEngineException(err.message);
        }
        return;
      }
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
    if (_daemon case final daemon?) {
      final status = await daemon.request('x11.stop', {'hostId': id});
      if (!isClosed) _applyDaemonState(status);
    }
    final session = terminals[id];
    if (session != null) await _sessions.stopX11(session.id);
  }

  Future<void> stopAll() async {
    _preparing.clear();
    if (_daemon case final daemon?) {
      final status = await daemon.request('x11.stop_all');
      if (!isClosed) _applyDaemonState(status);
    }
    await Future.wait([
      for (final session in terminals.values)
        if (session.x11Active) _sessions.stopX11(session.id),
    ]);
  }

  /// 应用显式退出前停止全部活跃 X11 隧道。
  Future<void> shutdownForExit() => stopAll();

  void _handleDaemonEvent(DaemonEvent event) {
    if (isClosed || event.event != 'x11.state') return;
    _applyDaemonState(event.data);
  }

  void _applyDaemonState(Map<String, dynamic> data) {
    if (isClosed) return;
    final tunnelsRaw = data['tunnels'];
    if (tunnelsRaw is! Map) return;
    final next = <String, DaemonX11Runtime>{};
    for (final entry in tunnelsRaw.entries) {
      final hostId = entry.key;
      final val = entry.value;
      if (hostId is! String || val is! Map<String, dynamic>) continue;
      final status =
          _parseX11Status(val['status'] as String?) ?? X11Status.unavailable;
      next[hostId] = DaemonX11Runtime(
        hostId: hostId,
        status: status,
        display: val['display'] as String?,
        error: val['error'] as String?,
        hostKeyFailure: _parseHostKeyFailure(val['hostKeyFailure']),
        active: val['active'] == true,
      );
    }
    daemonRuntimes.assignAll(next);
  }

  static X11Status? _parseX11Status(String? wire) {
    if (wire == null) return null;
    for (final status in X11Status.values) {
      if (status.name == wire) return status;
    }
    return null;
  }

  static HostKeyReview? _parseHostKeyFailure(Object? raw) {
    if (raw is! Map<String, dynamic>) return null;
    final presented = _parseHostKeyRecord(raw['presented']);
    if (presented == null) return null;
    final trusted = _parseHostKeyRecord(raw['trusted']);
    return HostKeyReview(presented: presented, trusted: trusted);
  }

  static SshHostKey? _parseHostKeyRecord(Object? raw) {
    if (raw is! Map<String, dynamic>) return null;
    final hostname = raw['hostname'];
    final port = raw['port'];
    final keyType = raw['keyType'];
    final fingerprint = raw['fingerprint'];
    if (hostname is! String ||
        port is! num ||
        keyType is! String ||
        fingerprint is! String) {
      return null;
    }
    return SshHostKey(
      hostname: hostname,
      port: port.toInt(),
      keyType: keyType,
      fingerprint: fingerprint,
    );
  }

  Future<void> _handleDaemonCallback(
    DaemonClient daemon,
    DaemonCallback callback,
  ) async {
    switch (callback.method) {
      case 'ui.x11_host_key_review':
        final hostId = callback.params['hostId'];
        final hostname = callback.params['hostname'];
        final port = callback.params['port'];
        final keyType = callback.params['keyType'];
        final fingerprint = callback.params['fingerprint'];
        if (hostId is! String ||
            hostname is! String ||
            port is! num ||
            keyType is! String ||
            fingerprint is! String) {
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
        final stored = await _knownHosts?.find(
          presented.hostname,
          presented.port,
          protocol: presented.protocol,
        );
        if (isClosed) {
          await daemon.replyCallback(
            callback.id,
            result: const {'approved': false},
          );
          return;
        }
        if (stored != null && stored.matches(presented)) {
          await daemon.replyCallback(
            callback.id,
            result: const {'approved': true},
          );
          return;
        }
        final review = HostKeyReview(presented: presented, trusted: stored);
        final reviewer = onReviewHostKey;
        final targetHost = _hosts.byId(hostId);
        if (review.hasChanged || reviewer == null || targetHost == null) {
          await daemon.replyCallback(
            callback.id,
            result: const {'approved': false},
          );
          return;
        }
        final trusted = await reviewer(targetHost, review);
        if (!trusted || isClosed) {
          await daemon.replyCallback(
            callback.id,
            result: const {'approved': false},
          );
          return;
        }
        final repository = _knownHosts;
        if (repository != null) {
          final saved = await repository.trustIfAbsent(presented);
          if (!saved) {
            final latest = await repository.find(
              presented.hostname,
              presented.port,
              protocol: presented.protocol,
            );
            if (latest != null && !latest.matches(presented)) {
              await daemon.replyCallback(
                callback.id,
                result: const {'approved': false},
              );
              return;
            }
          }
        }
        await daemon.replyCallback(
          callback.id,
          result: const {'approved': true},
        );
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
