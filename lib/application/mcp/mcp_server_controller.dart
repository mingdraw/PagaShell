import 'dart:async';
import 'dart:convert';

import 'package:get/get.dart';

import '../../domain/daemon/daemon_client.dart';
import '../../domain/entities/host.dart';
import '../../domain/entities/identity.dart';
import '../../domain/gateways/gateway_chain.dart';
import '../../domain/mcp/mcp_models.dart';
import '../../domain/mcp/mcp_server_transport.dart';
import '../../domain/repositories/known_host_repository.dart';
import '../../domain/vault/secret_store.dart';
import '../ai/ai_settings_controller.dart';
import '../ai/remote_code_tools.dart';
import '../daemon/host_secret_callback.dart';
import '../gateways/gateway_controller.dart';
import '../hosts/host_controller.dart';
import '../identities/identity_controller.dart';
import '../session/session_controller.dart';
import 'mcp_tool_executor.dart';

/// 本地 MCP 服务生命周期与状态控制器。
///
/// 负责按 `AiSettings.mcp` 自动启停回环监听、串行处理端口/权限/令牌变更，
/// 并在运行内存中维护最近 50 条脱敏调用审计日志。
class McpServerController extends GetxController implements ProjectMcpHost {
  McpServerController({
    required this._aiSettings,
    required SessionController sessions,
    required HostController hosts,
    required GatewayController gateways,
    required IdentityController identities,
    required this._serverFactory,
    this._remoteCode,
    KnownHostRepository? knownHosts,
    this.autoStart = true,
    this._daemon,
    this.handleResolveHostSecrets = true,
  }) : _hosts = hosts,
       _gateways = gateways,
       _identities = identities {
    _executor = McpToolExecutor(
      sessions: sessions,
      hosts: hosts,
      gateways: gateways,
      identities: identities,
      knownHosts: knownHosts,
      remoteCode: _remoteCode,
      accessMode: () => _aiSettings.state.value.mcp.accessMode,
      onAudit: _daemon != null ? _ignoreAudit : _recordAudit,
    );
  }

  static const maxAuditEntries = 50;

  static void _ignoreAudit(McpAuditEntry _) {}

  final AiSettingsController _aiSettings;
  final HostController _hosts;
  final GatewayController _gateways;
  final IdentityController _identities;
  final McpServerFactory _serverFactory;
  final RemoteCodeTools? _remoteCode;
  final DaemonClient? _daemon;
  final bool handleResolveHostSecrets;
  Worker? _codeWorker;
  final bool autoStart;
  late final McpToolExecutor _executor;

  final running = false.obs;
  final busy = false.obs;
  final boundPort = RxnInt();
  final statusError = RxnString();
  final activeClients = 0.obs;
  final token = RxnString();
  final auditLogs = <McpAuditEntry>[].obs;

  McpServerHandle? _handle;
  bool _closing = false;
  StreamSubscription<int>? _clientCountSubscription;
  StreamSubscription<DaemonEvent>? _daemonEventsSub;
  StreamSubscription<DaemonCallback>? _daemonCallbacksSub;
  Future<void> _pending = Future<void>.value();
  late final Future<void> ready = _initialize();

  McpServerConfig get config => _aiSettings.state.value.mcp;

  @override
  String get endpointUrl =>
      'http://${McpServerConfig.loopbackHost}:${boundPort.value ?? config.port}${McpServerConfig.mcpPath}';

  /// 项目可以单独使用回环端口，不会启动运维工具或读取运维令牌。
  @override
  Future<McpServerHandle> registerProject({
    required String token,
    required McpServerDelegate delegate,
  }) => _queue(() async {
    await _aiSettings.ready;
    if (_aiSettings.loadFailed.value) {
      throw const McpServerException('无法启动本地 MCP 服务，请检查端口设置后重试');
    }
    return _register(config.port, token, delegate);
  });

  Future<McpServerHandle> _register(
    int port,
    String token,
    McpServerDelegate delegate,
  ) async {
    const closed = McpServerException('MCP 服务控制器已关闭');
    if (_closing || isClosed) throw closed;
    final handle = await _serverFactory.start(
      port: port,
      token: token,
      delegate: delegate,
    );
    if (_closing || isClosed) {
      await handle.close();
      throw closed;
    }
    return handle;
  }

  @override
  void onInit() {
    super.onInit();
    if (_daemon case final daemon?) {
      _daemonEventsSub = daemon.events.listen(_handleDaemonEvent);
      _daemonCallbacksSub = daemon.callbacks.listen(
        (callback) => unawaited(_handleDaemonCallback(daemon, callback)),
      );
    }
    if (_remoteCode case final tools?) {
      _codeWorker = ever(tools.enabled, (enabled) {
        if (_daemon case final daemon?) {
          unawaited(
            daemon
                .request('mcp.set_remote_code_enabled', {'enabled': enabled})
                .catchError((Object _) => const <String, dynamic>{}),
          );
          return;
        }
        _executor.invalidatePendingCodeRequests();
        _handle?.notifyToolsListChanged();
      });
    }
    unawaited(ready);
  }

  @override
  void onClose() {
    _closing = true;
    _codeWorker?.dispose();
    token.value = null;
    if (_daemon != null) {
      final eventsCancel = _daemonEventsSub?.cancel();
      final callbacksCancel = _daemonCallbacksSub?.cancel();
      _daemonEventsSub = null;
      _daemonCallbacksSub = null;
      if (eventsCancel != null) unawaited(eventsCancel);
      if (callbacksCancel != null) unawaited(callbacksCancel);
      super.onClose();
      return;
    }
    final closing = _clientCountSubscription?.cancel();
    _clientCountSubscription = null;
    if (closing != null) unawaited(closing);
    unawaited(_shutdownHandle());
    super.onClose();
  }

  Future<void> _initialize() async {
    await _aiSettings.ready;
    if (isClosed || _aiSettings.loadFailed.value) return;
    if (_daemon case final daemon?) {
      try {
        final status = await daemon.request('mcp.status');
        if (isClosed) return;
        _applyDaemonState(status);
        if (_remoteCode case final tools?) {
          unawaited(
            daemon
                .request('mcp.set_remote_code_enabled', {
                  'enabled': tools.enabled.value,
                })
                .catchError((Object _) => const <String, dynamic>{}),
          );
        }
        if (running.value) {
          await _loadSavedTokenLocked();
          return;
        }
      } on Object {
        // Hydrate failure leaves local state defaults; autoStart may still retry.
      }
      if (autoStart && config.enabled && !isClosed) {
        try {
          await _queue(() => _startServerLocked(config.port));
        } on Object {
          // 启动失败时保留 statusError 供设置页展示。
        }
      }
      return;
    }
    if (autoStart && config.enabled && !isClosed) {
      try {
        await _queue(() => _startServerLocked(config.port));
      } on Object {
        // 启动失败时保留 statusError 供设置页展示。
      }
    }
  }

  /// The settings page can show the stored token without generating a new one.
  /// A disabled service does not open the credentials vault when the app starts.
  Future<void> loadSavedToken() async {
    await ready;
    if (isClosed || token.value != null || _aiSettings.loadFailed.value) return;
    try {
      await _queue(_loadSavedTokenLocked);
    } on Object {
      // Opening settings remains available even if the vault is locked.
    }
  }

  Future<void> _loadSavedTokenLocked() async {
    if (token.value != null) return;
    final saved = await _aiSettings.readMcpToken();
    if (!isClosed && saved != null) token.value = saved;
  }

  Future<T> _queue<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _pending = _pending.then((_) async {
      if (_closing || isClosed) {
        completer.completeError(const McpServerException('MCP 服务控制器已关闭'));
        return;
      }
      busy.value = true;
      try {
        final result = await action();
        if (!completer.isCompleted) completer.complete(result);
      } on Object catch (error, stackTrace) {
        if (!completer.isCompleted) completer.completeError(error, stackTrace);
      } finally {
        if (!isClosed) busy.value = false;
      }
    });
    return completer.future;
  }

  Future<void> setEnabled(bool enabled) => _queue(() async {
    await _aiSettings.ready;
    if (enabled) {
      statusError.value = null;
      await _startServerLocked(config.port);
      try {
        await _aiSettings.saveMcpConfig(enabled: true);
      } on Object {
        await _shutdownHandle();
        rethrow;
      }
    } else {
      statusError.value = null;
      await _shutdownHandle();
      await _aiSettings.saveMcpConfig(enabled: false);
    }
  });

  Future<void> updatePort(int port) => _queue(() async {
    await _aiSettings.ready;
    if (port < McpServerConfig.minPort || port > McpServerConfig.maxPort) {
      throw const McpServerException('请输入 1024–65535 之间的有效端口号');
    }
    if (port == config.port && (!config.enabled || running.value)) return;
    statusError.value = null;
    if (_daemon case final daemon?) {
      final previousPort = boundPort.value ?? config.port;
      final wasRunning = running.value;
      try {
        if (wasRunning) {
          final status = await daemon.request('mcp.change_port', {
            'port': port,
          });
          _applyDaemonState(status);
        }
        try {
          await _aiSettings.saveMcpConfig(port: port);
        } on Object {
          if (wasRunning) {
            try {
              final rolled = await daemon.request('mcp.change_port', {
                'port': previousPort,
              });
              _applyDaemonState(rolled);
            } on Object {
              // Ignore rollback errors if daemon is already unavailable.
            }
          }
          rethrow;
        }
      } on DaemonException catch (error) {
        statusError.value = error.message;
        throw McpServerException(error.message);
      }
      return;
    }
    try {
      await _serverFactory.changePort(
        port,
        () => _aiSettings.saveMcpConfig(port: port),
      );
      if (running.value) boundPort.value = port;
    } on McpServerException catch (error) {
      statusError.value = error.message;
      rethrow;
    }
  });

  Future<void> setAccessMode(McpAccessMode mode) => _queue(() async {
    await _aiSettings.ready;
    final previousMode = config.accessMode;
    if (previousMode == mode) return;
    if (_daemon case final daemon?) {
      try {
        final status = await daemon.request('mcp.set_access_mode', {
          'accessMode': mode.name,
        });
        try {
          await _aiSettings.saveMcpConfig(accessMode: mode);
        } on Object {
          try {
            final rolled = await daemon.request('mcp.set_access_mode', {
              'accessMode': previousMode.name,
            });
            if (!isClosed) _applyDaemonState(rolled);
          } on Object {
            // Ignore rollback errors if daemon is already unavailable.
          }
          rethrow;
        }
        if (!isClosed) {
          _applyDaemonState(status);
          statusError.value = null;
        }
      } on DaemonException catch (error) {
        if (!isClosed) statusError.value = error.message;
        throw McpServerException(error.message);
      }
      return;
    }
    await _aiSettings.saveMcpConfig(accessMode: mode);
    _executor.invalidatePendingCodeRequests();
    _handle?.notifyToolsListChanged();
  });

  /// 确保已存在有效令牌并返回明文（仅用于界面复制与启动鉴权，不写入普通存储或日志）。
  Future<String> ensureToken() => _queue(_ensureTokenLocked);

  /// 立即轮换 Bearer 令牌，旧令牌即刻失效，无需重启监听。
  Future<String> rotateToken() => _queue(() async {
    await _aiSettings.ready;
    final nextToken = await _aiSettings.ensureMcpToken(rotate: true);
    if (!isClosed) token.value = nextToken;
    if (_daemon case final daemon?) {
      try {
        final status = await daemon.request('mcp.update_token', {
          'token': nextToken,
        });
        if (!isClosed) _applyDaemonState(status);
      } on DaemonException catch (error) {
        statusError.value = error.message;
        throw McpServerException(error.message);
      }
      return nextToken;
    }
    _executor.invalidatePendingCodeRequests();
    _handle?.updateToken(nextToken);
    return nextToken;
  });

  void clearAuditLogs() {
    auditLogs.clear();
    if (_daemon case final daemon?) {
      unawaited(
        daemon
            .request('mcp.clear_audit')
            .catchError((Object _) => const <String, dynamic>{}),
      );
    }
  }

  /// 应用退出前停止本地 MCP 监听并释放端口。
  Future<void> stopForExit() => _queue(() async {
    await _shutdownHandle();
    if (!isClosed) token.value = null;
  });

  Future<String> _ensureTokenLocked() async {
    final ensured = await _aiSettings.ensureMcpToken();
    if (!isClosed && !_closing) token.value = ensured;
    return ensured;
  }

  Future<void> _startServerLocked(int port) async {
    if (_daemon case final daemon?) {
      if (running.value && boundPort.value == port) return;
      final activeToken = await _ensureTokenLocked();
      try {
        final status = await daemon.request('mcp.start', {
          'port': port,
          'token': activeToken,
          'accessMode': config.accessMode.name,
          if (_remoteCode case final tools?)
            'remoteCodeEnabled': tools.enabled.value,
        });
        if (_closing || isClosed) return;
        _applyDaemonState(status);
        statusError.value = null;
      } on DaemonException catch (error) {
        statusError.value = error.message;
        throw McpServerException(error.message);
      } on Object {
        const failure = McpServerException('无法启动本地 MCP 服务，请检查端口设置后重试');
        statusError.value = failure.message;
        throw failure;
      }
      return;
    }
    if (_handle != null && _handle!.port == port && running.value) return;
    final activeToken = await _ensureTokenLocked();
    await _shutdownHandle();
    try {
      final handle = await _register(port, activeToken, _executor);
      if (_closing || isClosed) {
        await handle.close();
        throw const McpServerException('MCP 服务控制器已关闭');
      }
      _bindHandle(handle);
      statusError.value = null;
    } on McpServerException catch (error) {
      statusError.value = error.message;
      rethrow;
    } on Object {
      const failure = McpServerException('无法启动本地 MCP 服务，请检查端口设置后重试');
      statusError.value = failure.message;
      throw failure;
    }
  }

  void _bindHandle(McpServerHandle handle) {
    _handle = handle;
    running.value = true;
    boundPort.value = handle.port;
    activeClients.value = handle.activeSessionCount;
    _clientCountSubscription = handle.activeSessionCountStream.listen((count) {
      if (!isClosed) activeClients.value = count;
    });
  }

  Future<void> _shutdownHandle() async {
    if (_daemon case final daemon?) {
      final wasRunning = running.value;
      try {
        await daemon.request('mcp.stop');
        if (!isClosed) {
          running.value = false;
          boundPort.value = null;
          activeClients.value = 0;
          statusError.value = null;
        }
      } on DaemonException catch (error) {
        if (!wasRunning && error.code == 'daemon_disconnected') {
          if (!isClosed) {
            running.value = false;
            boundPort.value = null;
            activeClients.value = 0;
          }
          return;
        }
        if (!isClosed) statusError.value = error.message;
        throw McpServerException(error.message);
      }
      return;
    }
    _executor.invalidatePendingCodeRequests();
    final handle = _handle;
    final sub = _clientCountSubscription;
    _handle = null;
    _clientCountSubscription = null;
    if (!isClosed) {
      running.value = false;
      boundPort.value = null;
      activeClients.value = 0;
    }
    await sub?.cancel();
    await handle?.close();
  }

  void _handleDaemonEvent(DaemonEvent event) {
    if (isClosed) return;
    switch (event.event) {
      case 'mcp.state':
        _applyDaemonState(event.data);
      case 'mcp.audit':
        if (_auditFromJson(event.data) case final entry?) {
          _recordAudit(entry);
        }
      case 'mcp.persisted_enabled':
        final desired = event.data['enabled'];
        if (desired is bool && desired != config.enabled) {
          unawaited(
            _aiSettings
                .saveMcpConfig(enabled: desired)
                .catchError((Object _) {}),
          );
        }
    }
  }

  Future<void> _handleDaemonCallback(
    DaemonClient daemon,
    DaemonCallback callback,
  ) async {
    switch (callback.method) {
      case 'ui.mcp_ops_call':
        final tool = callback.params['tool'];
        final rawArgs = callback.params['arguments'];
        if (tool is! String || rawArgs is! Map) {
          await daemon.replyCallback(
            callback.id,
            errorCode: 'invalid_params',
            errorMessage: '无效工具调用参数',
          );
          return;
        }
        try {
          final args = Map<String, dynamic>.from(rawArgs);
          final res = await _executor.callTool(tool, args);
          await daemon.replyCallback(
            callback.id,
            result: {
              'text': res.text,
              'isError': res.isError,
              if (res.structuredContent != null)
                'structuredContent': res.structuredContent,
            },
          );
        } on Object catch (error) {
          await daemon.replyCallback(
            callback.id,
            errorCode: 'ui_ops_failed',
            errorMessage: error.toString(),
          );
        }
      case 'ui.resolve_host_secrets':
        if (!handleResolveHostSecrets) return;
        await replyHostSecrets(daemon, callback, resolveAndSyncHostSecrets);
    }
  }

  /// 从本地保险库解析主机及跳板链路凭据并同步到守护进程内存。
  Future<void> resolveAndSyncHostSecrets(String hostId) async {
    final daemon = _daemon;
    if (daemon == null) return;
    final host = await _hosts.findSaved(hostId);
    if (host == null) return;
    final entries = <String, String?>{};
    await _collectHostSecretEntries(host, _hosts, entries);
    if (host.gatewayId case final gwId?) {
      final nodes = await _gateways.loadChainNodes(gwId);
      final chain = resolveGatewayChainById(gwId, nodes);
      for (final hop in chain) {
        if (hop.gatewayType == GatewayType.page) {
          final token = await _gateways.passwordOf(hop.id);
          if (token != null && token.isNotEmpty) {
            entries[hostPasswordSecretRef(hop.id)] = token;
          }
        } else {
          await _collectHostSecretEntries(hop, _gateways, entries);
        }
      }
    }
    if (entries.isNotEmpty) {
      await daemon.request('sync.secrets', {'entries': entries});
    }
  }

  Future<void> _collectHostSecretEntries(
    Host host,
    HostController directory,
    Map<String, String?> out,
  ) async {
    if (host.identityId case final id?) {
      final identity = await _identities.findSaved(id);
      final ref = identity?.secretRef;
      if (identity == null || ref == null || ref.isEmpty) return;
      final creds = await _identities.credentialsOf(identity);
      if (creds == null) return;
      if (identity.authType == AuthType.password && creds.password != null) {
        out[ref] = creds.password;
      } else if (identity.authType == AuthType.privateKey &&
          creds.privateKey != null) {
        out[ref] = jsonEncode({
          'version': 1,
          'privateKey': creds.privateKey,
          'passphrase': creds.passphrase,
        });
      }
      return;
    }
    switch (host.sshAuth) {
      case SshServiceAuth.privateKey:
        final creds = await directory.credentialsOf(host);
        if (creds?.privateKey case final key?) {
          out[servicePrivateKeySecretRef(host.id)] = jsonEncode({
            'version': 1,
            'privateKey': key,
            'passphrase': creds?.passphrase,
          });
        }
      case null:
        final pw = await directory.passwordOf(host.id);
        if (pw != null) out[hostPasswordSecretRef(host.id)] = pw;
      case SshServiceAuth.agent:
        break;
    }
  }

  void _applyDaemonState(Map<String, dynamic> data) {
    if (isClosed) return;
    final isRunning = data['running'] == true;
    running.value = isRunning;
    final portVal = data['port'];
    boundPort.value = isRunning && portVal is num ? portVal.toInt() : null;
    final clientsVal = data['activeClients'];
    if (clientsVal is num) activeClients.value = clientsVal.toInt();
    statusError.value = data['statusError'] as String?;
    final auditsRaw = data['auditLogs'];
    if (auditsRaw is List<dynamic>) {
      auditLogs.assignAll([
        for (final item in auditsRaw)
          if (item is Map<String, dynamic>) ?_auditFromJson(item),
      ]);
    }
  }

  static McpAuditEntry? _auditFromJson(Map<String, dynamic> raw) {
    final toolName = raw['toolName'];
    final statusName = raw['status'];
    if (toolName is! String || statusName is! String) return null;
    final status =
        McpAuditStatus.values.where((s) => s.name == statusName).firstOrNull ??
        McpAuditStatus.error;
    final tsMs = raw['timestampMs'];
    final duration = raw['durationMs'];
    return McpAuditEntry(
      timestamp: tsMs is num
          ? DateTime.fromMillisecondsSinceEpoch(tsMs.toInt())
          : DateTime.now(),
      toolName: toolName,
      target: raw['target'] as String?,
      status: status,
      durationMs: duration is num ? duration.toInt() : 0,
      summary: raw['summary'] as String? ?? '',
    );
  }

  void _recordAudit(McpAuditEntry entry) {
    if (isClosed) return;
    auditLogs.insert(0, entry);
    if (auditLogs.length > maxAuditEntries) {
      auditLogs.removeRange(maxAuditEntries, auditLogs.length);
    }
  }
}
