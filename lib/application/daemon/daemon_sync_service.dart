import 'dart:async';

import 'package:collection/collection.dart' show DeepCollectionEquality;
import 'package:get/get.dart';

import '../../domain/daemon/daemon_client.dart';
import '../../domain/entities/host.dart';
import '../../domain/entities/identity.dart';
import '../../domain/rdp/desktop_tool.dart';
import '../../domain/repositories/host_repository.dart';
import '../../domain/repositories/identity_repository.dart';
import '../../domain/repositories/known_host_repository.dart';
import '../../domain/repositories/settings_repository.dart';
import '../../domain/ssh/agent_ops.dart';
import '../../domain/ssh/host_key.dart';
import '../../src/serial_queue.dart';
import '../ai/ai_settings_controller.dart';
import '../ai/ssh_ops_tools.dart';
import '../forward/global_port_forward_controller.dart';
import '../forward/x11_forwarding_controller.dart';
import '../gateways/gateway_controller.dart';
import '../hosts/host_controller.dart';
import '../identities/identity_controller.dart';
import '../projects/code_projects_controller.dart';
import '../proxy/global_dynamic_proxy_controller.dart';
import '../session/session.dart';
import '../session/session_controller.dart';
import '../settings/settings_controller.dart';
import 'daemon_secret_sync.dart';
import 'host_secret_callback.dart';

export 'daemon_secret_sync.dart';

typedef _Sync = Future<void> Function();

/// 在主进程内同步 Flutter 界面和 Rust 服务的工作区状态、凭据和托盘菜单。
class DaemonSyncService({
  required final DaemonClient _daemon,
  required final HostRepository _hostRepository,
  required final HostRepository _gatewayRepository,
  required final IdentityRepository _identityRepository,
  required final KnownHostRepository _knownHosts,
  required final SettingsRepository _settingsRepository,
  required final DaemonSecretSync _secretSync,
  required final HostController _hosts,
  required final GatewayController _gateways,
  required final IdentityController _identities,
  required final SettingsController _settings,
  required final AiSettingsController _aiSettings,
  required final SessionController _sessions,
  required final GlobalPortForwardController _globalForward,
  required final GlobalDynamicProxyController _globalProxy,
  required final X11ForwardingController _x11,
  required final CodeProjectsController _codeProjects,
}) extends GetxController {
  static const _syncDebounce = Duration(milliseconds: 50);
  static final _desktopTools = [
    for (final tool in DesktopTool.values) tool.mcp.toJson(),
  ];

  late final Future<void> ready = _initialize();
  final _workers = <Worker>[];
  final _subscriptions = <StreamSubscription<Object?>>[];
  final _timers = <_Sync, Timer>{};
  final _queued = <_Sync, Future<void>>{};
  final _syncQueue = SerialQueue();
  bool _started = false;
  bool _supportsUiDelta = false;
  bool _preferencesChanged = false;
  bool _focusChanged = false;
  bool _applyingDaemonMinimizeToTray = false;
  bool _uiAttachRequested = false;
  bool _retryDesktopConfig = false;
  bool _disposed = false;
  Object? _snapshotConnection;

  Object? get _connection => switch (_daemon) {
    final DaemonConnectionIdentity client => client.connectionIdentity,
    _ => null,
  };

  bool get _hasConfirmedSnapshot =>
      _snapshotConnection != null &&
      identical(_snapshotConnection, _connection);

  @override
  void onInit() {
    super.onInit();
    _subscriptions.add(_daemon.events.listen(_handleDaemonEvent));
    _subscriptions.add(_daemon.callbacks.listen(_handleDaemonCallback));
    if (_knownHosts case final KnownHostChangeSource source) {
      _subscriptions.add(source.changes.listen((_) => _scheduleSnapshotSync()));
    }
    var lastMcp = _aiSettings.state.value.mcp;
    var previousHosts = _hosts.storedHosts;
    _workers.addAll([
      ever(_hosts.hosts, (visible) {
        final after = _hosts.storedHosts;
        // GetX assignAll 先通知 clear 再通知 addAll。真正清空时保存列表也为空。
        if (visible.isEmpty && after != null && after.isNotEmpty) return;
        final before = previousHosts;
        previousHosts = after;
        // 不动其他事件的定时器。失败、在途、重连和凭据重读仍走完整路径。
        if (_hasConfirmedSnapshot &&
            !_secretSync.hasWatchedSecrets &&
            _noteOnly(before, after)) {
          return;
        }
        _scheduleSnapshotSync();
      }),
      everAll([
        _gateways.hosts,
        _identities.identities,
        _settings.sshAgentEndpointRevision,
        _settings.experimentalRemoteCode,
        _globalForward.config,
        _globalProxy.config,
        _codeProjects.projects,
        _codeProjects.nodes,
      ], (_) => _scheduleSnapshotSync()),
      ever(_settings.experimentalDesktopControl, (_) {
        _retryDesktopConfig = true;
        _scheduleSnapshotSync();
      }),
      everAll([
        _settings.languageCode,
        _settings.savingMinimizeToTrayOnClose,
      ], (_) => _scheduleUiDelta(preferences: true)),
      ever(_settings.minimizeToTrayOnClose, (_) {
        if (!_applyingDaemonMinimizeToTray) _scheduleUiDelta(preferences: true);
      }),
      ever(_aiSettings.state, (value) {
        if (lastMcp == value.mcp) return;
        lastMcp = value.mcp;
        _scheduleSnapshotSync();
      }),
      _x11.watchServiceIds(_scheduleSnapshotSync),
      ever(_sessions.sessions, (_) => _scheduleUiSessionsSync()),
      ever(_sessions.activeSessionId, (_) => _scheduleUiDelta(focus: true)),
    ]);
    unawaited(ready);
  }

  @override
  void onClose() {
    _stopSync();
    for (final worker in _workers) {
      worker.dispose();
    }
    _workers.clear();
    for (final subscription in _subscriptions) {
      unawaited(subscription.cancel());
    }
    _subscriptions.clear();
    unawaited(_disposeDaemonQuietly());
    super.onClose();
  }

  Future<void> _disposeDaemonQuietly() async {
    try {
      await _daemon.dispose();
    } on Object {
      // 退出或重建清理失败不阻断释放流程。
    }
  }

  Future<void> _handleDaemonCallback(DaemonCallback callback) async {
    if (_disposed) return;
    switch (callback.method) {
      case 'ui.resolve_host_secrets':
        await replyHostSecrets(_daemon, callback, _secretSync.syncHostSecrets);
      case 'ui.resolve_code_node_secrets':
        if (!_settings.experimentalRemoteCode.value) {
          await _daemon.replyCallback(callback.id, result: const {'ok': false});
          return;
        }
        await replyHostSecrets(
          _daemon,
          callback,
          _secretSync.syncCodeNodeSecrets,
          idField: 'nodeId',
        );
    }
  }

  Future<void> _initialize() async {
    try {
      await Future.wait([
        _settings.ready,
        _aiSettings.ready,
        _globalForward.ready,
        _globalProxy.ready,
        _x11.ready,
        _codeProjects.ready,
      ]);
    } finally {
      // 单项配置读取失败时也允许后续保存触发重新同步。
      _started = !_disposed;
    }
    if (_disposed) return;
    await syncSnapshotNow();
  }

  /// 在桌面壳层完成托盘与对话回调注册后调用，通知本地服务可以安全投递排队指令。
  Future<void> markUiReady() async {
    if (_disposed || _uiAttachRequested) return;
    _uiAttachRequested = true;
    try {
      await ready;
    } on Object {
      // 个别本地配置加载失败时仍允许 UI 附着并响应托盘唤醒。
    }
    if (_disposed) return;
    try {
      final attached = await _daemon.request('ui.attach', {
        'trayUpdates': true,
      });
      _supportsUiDelta = attached['uiDelta'] == true;
      // 首次快照和附着之间的会话变更可能被本地服务忽略，附着后补发最新列表。
      await syncUiSessionsNow();
    } on Object {
      // 本地服务不可达时保持降级运行。
    }
  }

  void _scheduleSnapshotSync() => _schedule(_sendSnapshot, syncSnapshotNow);

  void _scheduleUiSessionsSync() =>
      _schedule(_sendUiSessions, syncUiSessionsNow);

  void _schedule(_Sync send, _Sync syncNow) {
    if (_disposed || !_started || _queued.containsKey(send)) return;
    _timers[send]?.cancel();
    _timers[send] = Timer(_syncDebounce, () {
      _timers.remove(send);
      if (!_disposed) unawaited(syncNow());
    });
  }

  // 同一个实例方法的 tear-off 相等，等待中的同类同步共享 Future。
  // 开始发送前移出队列，允许慢请求期间再排一次，轮到时读取最新值。
  Future<void> _enqueue(_Sync send) {
    _timers.remove(send)?.cancel();
    return _queued.putIfAbsent(
      send,
      () => _syncQueue.run(() async {
        unawaited(_queued.remove(send));
        if (!_disposed) await send();
      }),
    );
  }

  Future<void> syncSnapshotNow() => _enqueue(_sendSnapshot);

  Future<void> syncUiSessionsNow() => _enqueue(_sendUiSessions);

  void _scheduleUiDelta({bool preferences = false, bool focus = false}) {
    if (_disposed || !_started) return;
    if (!_supportsUiDelta) {
      if (preferences) _scheduleSnapshotSync();
      if (focus) _scheduleUiSessionsSync();
      return;
    }
    _preferencesChanged |= preferences;
    _focusChanged |= focus;
    unawaited(_enqueue(_sendUiDelta));
  }

  Future<void> _sendUiDelta() async {
    final preferences = _preferencesChanged;
    final focus = _focusChanged;
    _preferencesChanged = _focusChanged = false;
    try {
      final result = await _daemon.request('sync.ui_delta', {
        if (preferences) 'preferences': _trayPreferences(),
        if (focus) 'activeSessionId': _sessions.activeSessionId.value,
      });
      if (result['ok'] == true) return;
    } on DaemonException catch (error) {
      if (error.code == 'method_not_found') _supportsUiDelta = false;
    } on Object {
      // 连接已更换时用兼容路径补发，不能丢掉最后一次修改。
    }
    if (preferences) {
      _scheduleSnapshotSync();
    } else if (focus) {
      _scheduleUiSessionsSync();
    }
  }

  void _stopSync() {
    _disposed = true;
    _secretSync.dispose();
    for (final timer in _timers.values) {
      timer.cancel();
    }
    _timers.clear();
  }

  /// 仅在应用退出时停止进程内服务，并释放 MCP 和单实例端点。
  Future<void> shutdownDaemonForExit() async {
    // 在等待服务清理前拦住已排队的同步，避免退出时再次读凭据或提交快照。
    _stopSync();
    try {
      await _daemon
          .request('daemon.shutdown')
          .timeout(const Duration(seconds: 5));
    } on Object {
      // 本地服务可能已先行响应并断开连接。
    } finally {
      try {
        await _daemon.dispose().timeout(const Duration(seconds: 1));
      } on Object {
        // 断开与释放是尽力清理操作。
      }
    }
  }

  Map<String, Object?> _trayPreferences() => {
    'languageCode': _resolveLanguageCode(_settings.languageCode.value),
    'minimizeToTrayOnClose': _settings.minimizeToTrayOnClose.value,
    'savingMinimizeToTrayOnClose': _settings.savingMinimizeToTrayOnClose.value,
  };

  Future<void> _sendSnapshot() async {
    final confirmed = _hasConfirmedSnapshot;
    _snapshotConnection = null;
    final (hosts, gateways, identities, knownHosts, sshAgentEndpoint) = await (
      switch (_hostRepository) {
        final HostSnapshotReader source when confirmed =>
          source.readHostSnapshot(),
        _ => _hostRepository.getAll(),
      },
      _gatewayRepository.getAll(),
      _identityRepository.getAll(),
      _knownHosts.listAll(),
      _settingsRepository.readSshAgentEndpoint(),
    ).wait;
    if (_disposed) return;

    final forwardCfg = _globalForward.isLoaded.value
        ? _globalForward.config.value
        : await _settingsRepository.readGlobalPortForwardConfig();
    final proxyCfg = _globalProxy.isLoaded.value
        ? _globalProxy.config.value
        : await _settingsRepository.readGlobalDynamicProxyConfig();
    final x11Ids = _x11.loadFailed.value
        ? await _settingsRepository.readX11ServiceIds()
        : _x11.serviceIds;
    final ai = _aiSettings.state.value;
    final remoteCode = _settings.experimentalRemoteCode.value;
    final projectsJson = [for (final p in _codeProjects.projects) p.toJson()];
    final nodes = _codeProjects.nodes.toList(growable: false);
    await _secretSync.syncConfigured(
      hosts: hosts,
      gateways: gateways,
      identities: identities,
      hostIds: {
        if (forwardCfg != null)
          for (final entry in forwardCfg.services) entry.hostId,
        ...x11Ids,
        if (remoteCode)
          for (final p in _codeProjects.projects)
            if (!p.usesNode) p.hostId,
      },
      codeNodes: remoteCode ? nodes : const [],
      gatewayIds: [
        if (proxyCfg != null)
          for (final entry in proxyCfg.gateways) entry.gatewayId,
      ],
    );
    if (_disposed) return;

    try {
      final connection = _connection;
      final result = await _daemon.request('sync.snapshot', {
        'settings': {
          ..._trayPreferences(),
          'experimentalRemoteCode': remoteCode,
          'sshAgentEndpoint': sshAgentEndpoint,
          if (forwardCfg != null) 'portForwardConfig': forwardCfg.toJson(),
          if (proxyCfg != null) 'dynamicProxyConfig': proxyCfg.toJson(),
          'x11ServiceIds': x11Ids,
          'mcpConfig': {
            ...ai.mcp.toJson(),
            // Older daemons otherwise default to the interactive terminal.
            'useSshTerminal': false,
            'desktopTools': _settings.experimentalDesktopControl.value
                ? _desktopTools
                : const <Map<String, Object?>>[],
          },
          'codeProjects': projectsJson,
          'codeNodes': [for (final node in nodes) node.toDaemonJson()],
        },
        'hosts': [for (final host in hosts) _encodeHost(host)],
        'gateways': [for (final gw in gateways) _encodeHost(gw)],
        'identities': [for (final ident in identities) _encodeIdentity(ident)],
        'knownHosts': [for (final kh in knownHosts) _encodeKnownHost(kh)],
        'uiSessions': _encodeUiSessions(),
      });
      if (result['ok'] == true) {
        _snapshotConnection = connection;
        _retryDesktopConfig = false;
        return;
      }
    } on Object {
      // 本地服务暂未连接或已断开时忽略后台同步错误。
    }
    if (_retryDesktopConfig) {
      _retryDesktopConfig = false;
      _scheduleSnapshotSync();
    }
  }

  Future<void> _sendUiSessions() async {
    try {
      await _daemon.request('sync.ui_sessions', {
        'sessions': _encodeUiSessions(),
      });
    } on Object {
      // 忽略瞬态断连。
    }
  }

  // Host 的 == 只比较 ID。仅对单行替换复用协议编码，避免维护第二份字段清单。
  bool _noteOnly(List<Host>? before, List<Host>? after) {
    if (before == null || after == null || before.length != after.length) {
      return false;
    }
    var changed = false;
    for (var i = 0; i < after.length; i++) {
      final old = before[i];
      final next = after[i];
      if (identical(old, next)) continue;
      if (changed ||
          old.note == next.note ||
          !const DeepCollectionEquality().equals(
            _encodeHost(old),
            _encodeHost(next),
          )) {
        return false;
      }
      changed = true;
    }
    return changed;
  }

  // 只发送 Rust 后台服务消费的字段。其余使用协议 v1 的默认值。
  Map<String, Object?> _encodeHost(Host host) => {
    'id': host.id,
    'name': host.name,
    'hostname': host.hostname,
    'port': host.port,
    'username': host.username,
    if (host.gatewayId != null) 'gatewayId': host.gatewayId,
    if (host.gatewayType != GatewayType.ssh)
      'gatewayType': host.gatewayType.name,
    if (host.identityId != null) 'identityId': host.identityId,
    if (host.sshAuth != null) 'sshAuth': host.sshAuth?.name,
    if (host.sshAgentFingerprint != null)
      'sshAgentFingerprint': host.sshAgentFingerprint,
    if (host.pageClientId.isNotEmpty) 'pageClientId': host.pageClientId,
    if (host.pageServerFingerprint.isNotEmpty)
      'pageServerFingerprint': host.pageServerFingerprint,
    if (host.serviceType != ServiceType.ssh)
      'serviceType': host.serviceType.name,
    if (host.moshEnabled) 'moshEnabled': true,
    if (host.tags.isNotEmpty) 'tags': host.tags,
    if (host.identityId != null || host.sshAuth != null)
      'hasSavedCredentials': true,
  };

  Map<String, Object?> _encodeIdentity(Identity identity) => {
    'id': identity.id,
    'name': identity.name,
    'username': identity.username,
    'authType': identity.authType.index,
    'serviceType': identity.serviceType.name,
    'agentFingerprint': identity.agentFingerprint,
    'secretRef': identity.secretRef,
  };

  Map<String, Object?> _encodeKnownHost(SshHostKey key) => {
    'protocol': key.protocol.name,
    'hostname': key.hostname,
    'port': key.port,
    'keyType': key.keyType,
    'fingerprint': key.fingerprint,
  };

  List<Map<String, Object?>> _encodeUiSessions() {
    final activeId = _sessions.activeSessionId.value;
    final remoteCodeOn = _settings.experimentalRemoteCode.value;
    return _sessions.sessions
        .map((s) {
          final ready = isReadySshSession(s);
          final files = ready && s.engineSession is RemoteFileOpsSource;
          return <String, Object?>{
            'id': s.id,
            'title': s.host.name,
            'kind': s.kind.name,
            'phase': s.phase.name,
            'hostId': s.host.id,
            if (s.isLocalShell) 'isLocalShell': true,
            if (s.host.moshEnabled) 'moshEnabled': true,
            if (s.host.isVnc) 'isVnc': true,
            if (s.isX11Forwarding) 'isX11Forwarding': true,
            if (s.x11Active) 'x11Active': true,
            if (s.x11Status != null) 'x11Status': s.x11Status?.name,
            if (_sessions.proxyNeedsCleanup(s.id)) 'needsProxyCleanup': true,
            'proxySummary': ?_proxySummaryFor(s),
            'hostname': s.host.hostname,
            'port': s.host.port,
            'username': s.loginUsername ?? s.host.username,
            'protocol': s.host.serviceType.name,
            if (s.host.gatewayId != null) 'viaGateway': true,
            if (s.id == activeId) 'active': true,
            if (_settings.experimentalDesktopControl.value &&
                s.kind == SessionKind.remoteDesktop &&
                s.phase == SessionPhase.ready &&
                s.desktopSession != null)
              'supportsDesktop': true,
            if (ready) 'supportsOps': true,
            if (ready && s.engineSession is SshExecSource) 'supportsExec': true,
            if (files) 'supportsFileOps': true,
            if (remoteCodeOn &&
                files &&
                s.engineSession is RemoteCodeQuerySource)
              'supportsRemoteCode': true,
          };
        })
        .toList(growable: false);
  }

  String? _proxySummaryFor(Session s) {
    if (s.kind != SessionKind.dynamicProxy) return null;
    final cfg = s.host.proxyConfig;
    final parts = <String>[
      if (cfg.httpEnabled) 'HTTP :${cfg.httpPort}',
      if (cfg.socks5Enabled) 'SOCKS5 :${cfg.socks5Port}',
    ];
    return parts.isEmpty ? null : parts.join(' · ');
  }

  String _resolveLanguageCode(String? saved) {
    if (saved != null && saved.trim().isNotEmpty) return saved.trim();
    final locale = Get.locale;
    if (locale == null) return 'zh_CN';
    if (locale.languageCode == 'en') return 'en_US';
    if (locale.countryCode == 'TW' ||
        locale.countryCode == 'HK' ||
        locale.scriptCode == 'Hant') {
      return 'zh_TW';
    }
    return 'zh_CN';
  }

  void _handleDaemonEvent(DaemonEvent event) {
    if (_disposed) return;
    switch (event.event) {
      case 'daemon.reconnected':
        if (_started) {
          _scheduleSnapshotSync();
          if (_uiAttachRequested) {
            _uiAttachRequested = false;
            unawaited(markUiReady());
          }
        }
      case 'settings.minimize_to_tray_changed':
        final next = event.data['minimizeToTrayOnClose'];
        if (next is bool) {
          unawaited(_applyMinimizeToTrayFromDaemon(next));
        }
    }
  }

  Future<void> _applyMinimizeToTrayFromDaemon(bool enabled) async {
    if (_disposed || _settings.minimizeToTrayOnClose.value == enabled) return;
    _applyingDaemonMinimizeToTray = true;
    try {
      await _settings.setMinimizeToTrayOnClose(enabled);
    } on Object {
      // 忽略本地设置写入异常。
    } finally {
      _applyingDaemonMinimizeToTray = false;
    }
  }
}
