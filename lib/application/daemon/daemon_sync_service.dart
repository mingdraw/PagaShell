import 'dart:async';
import 'dart:convert';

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
import '../../domain/vault/secret_store.dart';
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
import 'host_secret_callback.dart';

/// 将本地凭据保险库中的后台服务密文增量同步到守护进程内存（禁止落盘）。
class DaemonSecretSync {
  const DaemonSecretSync({
    required this._daemon,
    required this._hostRepository,
    required this._gatewayRepository,
    required this._identityRepository,
    required this._secretStore,
  });

  static const mcpTokenSecretKey = '__daemon.mcp.ops.token';

  final DaemonClient _daemon;
  final HostRepository _hostRepository;
  final HostRepository _gatewayRepository;
  final IdentityRepository _identityRepository;
  final SecretStore _secretStore;

  Future<void> syncHostSecrets(String hostId) async {
    final host = await _hostRepository.getById(hostId);
    if (host == null) return;
    final updates = <String, String?>{};
    final visitedGateways = <String>{};
    await _collectEndpointSecrets(host, updates, visitedGateways);
    await pushUpdates(updates);
  }

  Future<void> syncGatewaySecrets(String gatewayId) async {
    final updates = <String, String?>{};
    final visitedGateways = <String>{};
    await _collectGatewayChainSecrets(gatewayId, updates, visitedGateways);
    await pushUpdates(updates);
  }

  Future<Map<String, String?>> collectBatch({
    Iterable<String> hostIds = const [],
    Iterable<String> gatewayIds = const [],
    String? mcpToken,
    bool includeMcpToken = false,
  }) async {
    final updates = <String, String?>{};
    final visitedGateways = <String>{};
    for (final hostId in hostIds) {
      final host = await _hostRepository.getById(hostId);
      if (host != null) {
        await _collectEndpointSecrets(host, updates, visitedGateways);
      }
    }
    for (final gatewayId in gatewayIds) {
      await _collectGatewayChainSecrets(gatewayId, updates, visitedGateways);
    }
    if (includeMcpToken && mcpToken != null && mcpToken.isNotEmpty) {
      updates[mcpTokenSecretKey] = mcpToken;
    }
    return updates;
  }

  Future<void> pushUpdates(Map<String, String?> updates) async {
    if (updates.isEmpty) return;
    try {
      await _daemon.request('sync.secrets', {'entries': updates});
    } on Object {
      // 守护进程断开或锁屏状态下跳过，下次交互时会重新按需同步。
    }
  }

  Future<void> _collectGatewayChainSecrets(
    String gatewayId,
    Map<String, String?> updates,
    Set<String> visited,
  ) async {
    var currentId = gatewayId;
    while (visited.add(currentId)) {
      final gw = await _gatewayRepository.getById(currentId);
      if (gw == null) break;
      await _collectEndpointSecrets(gw, updates, visited, walkGateway: false);
      final nextId = gw.gatewayId;
      if (nextId == null || nextId.isEmpty) break;
      currentId = nextId;
    }
  }

  Future<void> _collectEndpointSecrets(
    Host host,
    Map<String, String?> updates,
    Set<String> visitedGateways, {
    bool walkGateway = true,
  }) async {
    if (host.gatewayType == GatewayType.page) {
      await _readSecretRef(hostPasswordSecretRef(host.id), updates);
    } else if (host.identityId case final idId?) {
      final identity = await _identityRepository.getById(idId);
      if (identity?.secretRef case final ref? when ref.isNotEmpty) {
        await _readSecretRef(ref, updates);
      }
    } else if (host.sshAuth == SshServiceAuth.privateKey) {
      await _readSecretRef(servicePrivateKeySecretRef(host.id), updates);
    } else if (host.sshAuth == null) {
      await _readSecretRef(hostPasswordSecretRef(host.id), updates);
    }

    if (walkGateway) {
      if (host.gatewayId case final gwId? when gwId.isNotEmpty) {
        await _collectGatewayChainSecrets(gwId, updates, visitedGateways);
      }
    }
  }

  Future<void> _readSecretRef(String ref, Map<String, String?> updates) async {
    if (updates.containsKey(ref)) return;
    try {
      updates[ref] = await _secretStore.read(ref);
    } on Object {
      // 钥匙串受锁时跳过该条目，避免覆盖守护进程中仍有效的缓存。
    }
  }
}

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
  final _knownPresentSecretRefs = <String>{};

  StreamSubscription<DaemonEvent>? _eventsSub;
  StreamSubscription<DaemonCallback>? _callbacksSub;
  Timer? _snapshotTimer;
  Timer? _sessionsTimer;
  Future<void> _syncChain = Future<void>.value();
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
    _workers.addAll([
      ever(_hosts.hosts, (_) => _scheduleSnapshotSync()),
      ever(_gateways.hosts, (_) => _scheduleSnapshotSync()),
      ever(_identities.identities, (_) => _scheduleSnapshotSync()),
      ever(_settings.languageCode, (_) => _scheduleSnapshotSync()),
      ever(_settings.minimizeToTrayOnClose, (_) {
        if (!_applyingDaemonMinimizeToTray) _scheduleSnapshotSync();
      }),
      ever(
        _settings.savingMinimizeToTrayOnClose,
        (_) => _scheduleSnapshotSync(),
      ),
      ever(_settings.experimentalRemoteCode, (_) => _scheduleSnapshotSync()),
      ever(_aiSettings.state, (_) => _scheduleSnapshotSync()),
      ever(_globalForward.config, (_) => _scheduleSnapshotSync()),
      ever(_globalProxy.config, (_) => _scheduleSnapshotSync()),
      ever(_codeProjects.projects, (_) => _scheduleSnapshotSync()),
      _x11.watchServices(_scheduleSnapshotSync),
      ever(_sessions.sessions, (_) => _scheduleUiSessionsSync()),
      ever(_sessions.activeSessionId, (_) => _scheduleUiSessionsSync()),
    ]);
    unawaited(ready);
  }

  @override
  void onClose() {
    _disposed = true;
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
    await Future.wait([
      _settings.ready,
      _aiSettings.ready,
      _globalForward.ready,
      _globalProxy.ready,
      _x11.ready,
      _codeProjects.ready,
    ]);
    if (_disposed) return;
    await _runSerialized(() async {
      await _syncConfiguredSecretsLocked();
      await _sendSnapshotLocked();
    });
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
      await _daemon.request('ui.attach');
      // 首次快照和附着之间的会话变更可能被守护进程忽略，附着后补发最新列表。
      await syncUiSessionsNow();
    } on Object {
      // 守护进程不可达时保持降级运行。
    }
  }

  void _scheduleSnapshotSync() {
    if (_disposed) return;
    _snapshotTimer?.cancel();
    _snapshotTimer = Timer(_syncDebounce, () {
      _snapshotTimer = null;
      if (!_disposed) unawaited(syncSnapshotNow());
    });
  }

  void _scheduleUiSessionsSync() {
    if (_disposed) return;
    _sessionsTimer?.cancel();
    _sessionsTimer = Timer(_syncDebounce, () {
      _sessionsTimer = null;
      if (!_disposed) unawaited(syncUiSessionsNow());
    });
  }

  Future<void> syncSnapshotNow() => _runSerialized(() async {
    await _syncConfiguredSecretsLocked();
    await _sendSnapshotLocked();
  });

  Future<void> syncUiSessionsNow() => _runSerialized(_sendUiSessionsLocked);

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

  Future<void> _syncConfiguredSecretsLocked() async {
    if (_disposed) return;
    final forwardHostIds = [
      for (final entry in _globalForward.config.value.services) entry.hostId,
    ];
    final proxyGatewayIds = [
      for (final entry in _globalProxy.config.value.gateways) entry.gatewayId,
    ];
    final x11Ids = _x11.serviceIds;
    final projectHostIds = _settings.experimentalRemoteCode.value
        ? [for (final p in _codeProjects.projects) p.hostId]
        : const <String>[];

    final mcpEnabled =
        _mcp.running.value || _aiSettings.state.value.mcp.enabled;
    final allHosts = mcpEnabled
        ? await _hostRepository.getAll()
        : const <Host>[];
    final mcpHostIds = [
      for (final host in allHosts)
        if (host.supportsSshChannels) host.id,
    ];
    String? mcpToken;
    if (mcpEnabled && _aiSettings.state.value.mcp.tokenSecretRef != null) {
      try {
        mcpToken = await _aiSettings.readMcpToken();
      } on Object {
        mcpToken = null;
      }
    }

    final updates = await _secretSync.collectBatch(
      hostIds: {...forwardHostIds, ...x11Ids, ...projectHostIds, ...mcpHostIds},
      gatewayIds: proxyGatewayIds,
      mcpToken: mcpToken,
      includeMcpToken: mcpEnabled,
    );
    for (final entry in updates.entries) {
      if (entry.value != null) {
        _knownPresentSecretRefs.add(entry.key);
      } else {
        _knownPresentSecretRefs.remove(entry.key);
      }
    }
    await _secretSync.pushUpdates(updates);
  }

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
    final x11Set = x11Ids.toSet();
    final projectsJson = [for (final p in _codeProjects.projects) p.toJson()];

    try {
      await _daemon.request('sync.snapshot', {
        'settings': {
          'languageCode': _resolveLanguageCode(_settings.languageCode.value),
          'minimizeToTrayOnClose': _settings.minimizeToTrayOnClose.value,
          'savingMinimizeToTrayOnClose':
              _settings.savingMinimizeToTrayOnClose.value,
          'experimentalRemoteCode': _settings.experimentalRemoteCode.value,
          'sshAgentEndpoint': sshAgentEndpoint,
          if (forwardCfg != null) 'portForwardConfig': forwardCfg.toJson(),
          if (proxyCfg != null) 'dynamicProxyConfig': proxyCfg.toJson(),
          'x11ServiceIds': x11Ids,
          'mcpConfig': _aiSettings.state.value.mcp.toJson(),
          'codeProjects': projectsJson,
        },
        'hosts': [
          for (final host in hosts)
            _encodeHost(
              host,
              isGateway: false,
              x11Enabled: x11Set.contains(host.id),
            ),
        ],
        'gateways': [
          for (final gw in gateways)
            _encodeHost(gw, isGateway: true, x11Enabled: false),
        ],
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

  Map<String, Object?> _encodeHost(
    Host host, {
    required bool isGateway,
    required bool x11Enabled,
  }) {
    final secretRef = host.sshAuth == SshServiceAuth.privateKey
        ? servicePrivateKeySecretRef(host.id)
        : (host.sshAuth == null && host.identityId == null
              ? hostPasswordSecretRef(host.id)
              : null);
    final hasSavedCredentials =
        host.identityId != null ||
        host.sshAuth != null ||
        (secretRef != null && _knownPresentSecretRefs.contains(secretRef));
    return {
      'id': host.id,
      'name': host.name,
      'hostname': host.hostname,
      'port': host.port,
      'username': host.username,
      'isGateway': isGateway,
      'gatewayId': host.gatewayId,
      'gatewayType': host.gatewayType.name,
      'identityId': host.identityId,
      'sshAuth': host.sshAuth?.name,
      'sshAgentFingerprint': host.sshAgentFingerprint,
      'pageClientId': host.pageClientId,
      'pageServerFingerprint': host.pageServerFingerprint,
      'secretRef': secretRef,
      'serviceType': host.serviceType.name,
      'moshEnabled': host.moshEnabled,
      'x11Enabled': x11Enabled,
      'proxyConfigJson': jsonEncode(host.proxyConfig.toJson()),
      'tags': host.tags,
      'hasSavedCredentials': hasSavedCredentials ? true : null,
      'note': '',
      'folderId': host.folderId,
      'sortOrder': host.sortOrder,
    };
  }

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
    return [
      for (final s in _sessions.sessions)
        {
          'id': s.id,
          'title': s.host.name,
          'kind': s.kind.name,
          'phase': s.phase.name,
          'hostId': s.host.id,
          'isLocalShell': s.isLocalShell,
          'moshEnabled': s.host.moshEnabled,
          'isVnc': s.host.isVnc,
          'isX11Forwarding': s.isX11Forwarding,
          'x11Active': s.x11Active,
          'x11Status': s.x11Status?.name,
          'needsProxyCleanup': _sessions.proxyNeedsCleanup(s.id),
          'proxySummary': _proxySummaryFor(s),
          'hostname': s.host.hostname,
          'port': s.host.port,
          'username': s.loginUsername ?? s.host.username,
          'protocol': s.host.serviceType.name,
          'viaGateway': s.host.gatewayId != null,
          'active': s.id == activeId,
          'supportsOps': isReadySshSession(s),
          'supportsExec':
              isReadySshSession(s) && s.engineSession is SshExecSource,
          'supportsFileOps':
              isReadySshSession(s) && s.engineSession is RemoteFileOpsSource,
          'supportsRemoteCode':
              remoteCodeOn &&
              isReadySshSession(s) &&
              s.engineSession is RemoteCodeQuerySource &&
              s.engineSession is RemoteFileOpsSource,
        },
    ];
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
