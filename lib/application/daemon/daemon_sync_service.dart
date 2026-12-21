import 'dart:async';

import 'package:get/get.dart';

import '../../domain/daemon/daemon_client.dart';
import '../../domain/entities/host.dart';
import '../../domain/entities/identity.dart';
import '../../domain/repositories/host_repository.dart';
import '../../domain/repositories/identity_repository.dart';
import '../../domain/repositories/known_host_repository.dart';
import '../../domain/repositories/settings_repository.dart';
import '../../domain/ssh/agent_ops.dart';
import '../../domain/ssh/host_key.dart';
import '../ai/ai_settings_controller.dart';
import '../ai/ssh_ops_tools.dart';
import '../forward/global_port_forward_controller.dart';
import '../forward/x11_forwarding_controller.dart';
import '../gateways/gateway_controller.dart';
import '../hosts/host_controller.dart';
import '../identities/identity_controller.dart';
import '../mcp/mcp_server_controller.dart';
import '../projects/code_projects_controller.dart';
import '../proxy/global_dynamic_proxy_controller.dart';
import '../session/session.dart';
import '../session/session_controller.dart';
import '../settings/settings_controller.dart';
import '../tray/system_tray_controller.dart';
import 'daemon_secret_sync.dart';
import 'host_secret_callback.dart';

export 'daemon_secret_sync.dart';

/// 负责 Flutter UI 与 Rust 守护进程之间的状态快照、活动会话、凭据及系统托盘通知双向同步。
class DaemonSyncService extends GetxController {
  DaemonSyncService({
    required this._daemon,
    required this._hostRepository,
    required this._gatewayRepository,
    required this._identityRepository,
    required this._knownHosts,
    required this._settingsRepository,
    required this._secretSync,
    required this._hosts,
    required this._gateways,
    required this._identities,
    required this._settings,
    required this._aiSettings,
    required this._sessions,
    required this._globalForward,
    required this._globalProxy,
    required this._x11,
    required this._codeProjects,
    required this._mcp,
    this._tray,
  });

  final DaemonClient _daemon;
  final HostRepository _hostRepository;
  final HostRepository _gatewayRepository;
  final IdentityRepository _identityRepository;
  final KnownHostRepository _knownHosts;
  final SettingsRepository _settingsRepository;
  final DaemonSecretSync _secretSync;
  final HostController _hosts;
  final GatewayController _gateways;
  final IdentityController _identities;
  final SettingsController _settings;
  final AiSettingsController _aiSettings;
  final SessionController _sessions;
  final GlobalPortForwardController _globalForward;
  final GlobalDynamicProxyController _globalProxy;
  final X11ForwardingController _x11;
  final CodeProjectsController _codeProjects;
  final McpServerController _mcp;
  final SystemTrayController? _tray;

  static const _syncDebounce = Duration(milliseconds: 50);

  late final Future<void> ready = _initialize();
  final _workers = <Worker>[];
  StreamSubscription<void>? _trustSub;

  StreamSubscription<DaemonEvent>? _eventsSub;
  StreamSubscription<DaemonCallback>? _callbacksSub;
  Timer? _snapshotTimer;
  Timer? _sessionsTimer;
  Future<void> _syncChain = Future<void>.value();
  Future<void>? _queuedSnapshot;
  Future<void>? _queuedSessions;
  bool _started = false;
  bool _supportsUiDelta = false;
  bool _deltaQueued = false;
  bool _preferencesChanged = false;
  bool _focusChanged = false;
  bool _applyingDaemonMinimizeToTray = false;
  bool _uiAttachRequested = false;
  bool _disposed = false;

  @override
  void onInit() {
    super.onInit();
    _eventsSub = _daemon.events.listen(_handleDaemonEvent);
    _callbacksSub = _daemon.callbacks.listen(
      (callback) => unawaited(_handleDaemonCallback(callback)),
    );
    if (_knownHosts case final KnownHostChangeSource source) {
      _trustSub = source.changes.listen((_) => _scheduleSnapshotSync());
    }
    var lastMcp = _aiSettings.state.value.mcp;
    _workers.addAll([
      ever(_hosts.hosts, (_) => _scheduleSnapshotSync()),
      ever(_gateways.hosts, (_) => _scheduleSnapshotSync()),
      ever(_identities.identities, (_) => _scheduleSnapshotSync()),
      ever(_settings.languageCode, (_) => _scheduleUiDelta(preferences: true)),
      ever(_settings.minimizeToTrayOnClose, (_) {
        if (!_applyingDaemonMinimizeToTray) _scheduleUiDelta(preferences: true);
      }),
      ever(
        _settings.savingMinimizeToTrayOnClose,
        (_) => _scheduleUiDelta(preferences: true),
      ),
      ever(_settings.sshAgentEndpointRevision, (_) => _scheduleSnapshotSync()),
      ever(_settings.experimentalRemoteCode, (_) => _scheduleSnapshotSync()),
      ever(_aiSettings.state, (value) {
        if (lastMcp == value.mcp) return;
        lastMcp = value.mcp;
        _scheduleSnapshotSync();
      }),
      ever(_mcp.running, (_) => _scheduleSnapshotSync()),
      ever(_globalForward.config, (_) => _scheduleSnapshotSync()),
      ever(_globalProxy.config, (_) => _scheduleSnapshotSync()),
      ever(_codeProjects.projects, (_) => _scheduleSnapshotSync()),
      _x11.watchServiceIds(_scheduleSnapshotSync),
      ever(_sessions.sessions, (_) => _scheduleUiSessionsSync()),
      ever(_sessions.activeSessionId, (_) => _scheduleUiDelta(focus: true)),
    ]);
    unawaited(ready);
  }

  @override
  void onClose() {
    _disposed = true;
    _secretSync.dispose();
    unawaited(_trustSub?.cancel());
    _trustSub = null;
    _snapshotTimer?.cancel();
    _snapshotTimer = null;
    _sessionsTimer?.cancel();
    _sessionsTimer = null;
    for (final worker in _workers) {
      worker.dispose();
    }
    _workers.clear();
    if (_eventsSub?.cancel() case final Future<void> cancel) {
      unawaited(cancel);
    }
    _eventsSub = null;
    if (_callbacksSub?.cancel() case final Future<void> cancel) {
      unawaited(cancel);
    }
    _callbacksSub = null;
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
    if (_disposed || callback.method != 'ui.resolve_host_secrets') return;
    await replyHostSecrets(_daemon, callback, _secretSync.syncHostSecrets);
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

  /// 在桌面壳层完成托盘与对话回调注册后调用，通知守护进程可以安全投递排队指令。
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
      final attached = await _daemon.request('ui.attach');
      _supportsUiDelta = attached['uiDelta'] == true;
      // 首次快照和附着之间的会话变更可能被守护进程忽略，附着后补发最新列表。
      await syncUiSessionsNow();
    } on Object {
      // 守护进程不可达时保持降级运行。
    }
  }

  void _scheduleSnapshotSync() {
    if (_disposed || !_started || _queuedSnapshot != null) return;
    _snapshotTimer?.cancel();
    _snapshotTimer = Timer(_syncDebounce, () {
      _snapshotTimer = null;
      if (!_disposed) unawaited(syncSnapshotNow());
    });
  }

  void _scheduleUiSessionsSync() {
    if (_disposed || !_started || _queuedSessions != null) return;
    _sessionsTimer?.cancel();
    _sessionsTimer = Timer(_syncDebounce, () {
      _sessionsTimer = null;
      if (!_disposed) unawaited(syncUiSessionsNow());
    });
  }

  // 合并同一轮 UI 的变化。慢请求执行期间至多再排队一次，发送时读取最新值。
  void _scheduleUiDelta({bool preferences = false, bool focus = false}) {
    if (_disposed || !_started) return;
    if (!_supportsUiDelta) {
      if (preferences) _scheduleSnapshotSync();
      if (focus) _scheduleUiSessionsSync();
      return;
    }
    _preferencesChanged |= preferences;
    _focusChanged |= focus;
    if (_deltaQueued) return;
    _deltaQueued = true;
    unawaited(
      _runSerialized(() async {
        _deltaQueued = false;
        final sendPreferences = _preferencesChanged;
        final sendFocus = _focusChanged;
        _preferencesChanged = _focusChanged = false;
        try {
          final result = await _daemon.request('sync.ui_delta', {
            if (sendPreferences) 'preferences': _trayPreferences(),
            if (sendFocus) 'activeSessionId': _sessions.activeSessionId.value,
          });
          if (result['ok'] == true) return;
        } on DaemonException catch (error) {
          if (error.code == 'method_not_found') _supportsUiDelta = false;
        } on Object {
          // 连接已更换时用兼容路径补发，不能丢掉最后一次修改。
        }
        if (sendPreferences) {
          _scheduleSnapshotSync();
        } else if (sendFocus) {
          _scheduleUiSessionsSync();
        }
      }),
    );
  }

  Future<void> syncSnapshotNow() {
    _snapshotTimer?.cancel();
    _snapshotTimer = null;
    return _queuedSnapshot ??= _runSerialized(() async {
      _queuedSnapshot = null;
      await _sendSnapshotLocked();
    });
  }

  Future<void> syncUiSessionsNow() {
    _sessionsTimer?.cancel();
    _sessionsTimer = null;
    return _queuedSessions ??= _runSerialized(() async {
      _queuedSessions = null;
      await _sendUiSessionsLocked();
    });
  }

  /// 无交互页签最小化到托盘时，刷盘并移交控制权给纯原生守护进程后断开 UI 连接。
  Future<bool> detachToTray() async {
    if (_disposed) return false;
    _snapshotTimer?.cancel();
    _snapshotTimer = null;
    _sessionsTimer?.cancel();
    _sessionsTimer = null;
    try {
      await syncSnapshotNow().timeout(const Duration(seconds: 2));
    } on Object {
      // 尽快完成退入托盘；非致命同步超时不阻断脱离。
    }
    if (_disposed) return false;
    try {
      await _daemon
          .request('ui.detach_to_tray')
          .timeout(const Duration(seconds: 2));
    } on Object {
      return false;
    }
    try {
      await _daemon.disconnect().timeout(const Duration(seconds: 1));
    } on Object {
      // 守护进程已接管托盘，断开收尾超时或异常不影响 UI 退出。
    }
    return true;
  }

  /// 应用彻底退出时通知守护进程停止后台服务并清理套接字。
  Future<void> shutdownDaemonForExit() async {
    _snapshotTimer?.cancel();
    _snapshotTimer = null;
    _sessionsTimer?.cancel();
    _sessionsTimer = null;
    try {
      await _daemon
          .request('daemon.shutdown')
          .timeout(const Duration(seconds: 5));
    } on Object {
      // 守护进程可能已先行响应并断开连接。
    } finally {
      try {
        await _daemon.dispose().timeout(const Duration(seconds: 1));
      } on Object {
        // 断开与释放是尽力清理操作。
      }
    }
  }

  Future<void> _runSerialized(Future<void> Function() task) {
    final next = _syncChain.then((_) async {
      if (_disposed) return;
      await task();
    });
    _syncChain = next.catchError((Object _) {});
    return next;
  }

  Map<String, Object?> _trayPreferences() => {
    'languageCode': _resolveLanguageCode(_settings.languageCode.value),
    'minimizeToTrayOnClose': _settings.minimizeToTrayOnClose.value,
    'savingMinimizeToTrayOnClose': _settings.savingMinimizeToTrayOnClose.value,
  };

  Future<void> _sendSnapshotLocked() async {
    if (_disposed) return;
    final (hosts, gateways, identities, knownHosts, sshAgentEndpoint) = await (
      _hostRepository.getAll(),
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
    final mcp = _aiSettings.state.value.mcp;
    final mcpEnabled = _mcp.running.value || mcp.enabled;
    final remoteCode = _settings.experimentalRemoteCode.value;
    final projectsJson = [for (final p in _codeProjects.projects) p.toJson()];
    await _secretSync.syncConfigured(
      hosts: hosts,
      gateways: gateways,
      identities: identities,
      hostIds: {
        if (forwardCfg != null)
          for (final entry in forwardCfg.services) entry.hostId,
        ...x11Ids,
        if (remoteCode)
          for (final p in _codeProjects.projects) p.hostId,
      },
      gatewayIds: [
        if (proxyCfg != null)
          for (final entry in proxyCfg.gateways) entry.gatewayId,
      ],
      includeSshHosts: mcpEnabled,
      tokenRef: mcpEnabled ? mcp.tokenSecretRef : null,
    );
    if (_disposed) return;

    try {
      await _daemon.request('sync.snapshot', {
        'settings': {
          ..._trayPreferences(),
          'experimentalRemoteCode': remoteCode,
          'sshAgentEndpoint': sshAgentEndpoint,
          if (forwardCfg != null) 'portForwardConfig': forwardCfg.toJson(),
          if (proxyCfg != null) 'dynamicProxyConfig': proxyCfg.toJson(),
          'x11ServiceIds': x11Ids,
          'mcpConfig': mcp.toJson(),
          'codeProjects': projectsJson,
        },
        'hosts': [for (final host in hosts) _encodeHost(host)],
        'gateways': [for (final gw in gateways) _encodeHost(gw)],
        'identities': [for (final ident in identities) _encodeIdentity(ident)],
        'knownHosts': [for (final kh in knownHosts) _encodeKnownHost(kh)],
        'uiSessions': _encodeUiSessions(),
      });
    } on Object {
      // 守护进程暂未连接或已断开时忽略后台同步错误。
    }
  }

  Future<void> _sendUiSessionsLocked() async {
    if (_disposed) return;
    try {
      await _daemon.request('sync.ui_sessions', {
        'sessions': _encodeUiSessions(),
      });
    } on Object {
      // 忽略瞬态断连。
    }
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
      case 'settings.minimize_to_tray_changed':
        final next = event.data['minimizeToTrayOnClose'];
        if (next is bool) {
          unawaited(_applyMinimizeToTrayFromDaemon(next));
        }
      case 'tray.notice':
        if (event.data['kind'] == 'mcp_copy') {
          if (event.data['ok'] == true) {
            _tray?.onNoticeSuccess?.call('已复制 MCP 地址'.tr);
          } else {
            _tray?.onNoticeError?.call('复制失败，请手动复制'.tr);
          }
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
