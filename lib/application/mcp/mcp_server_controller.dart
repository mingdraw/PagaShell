import 'dart:async';

import 'package:get/get.dart';

import '../../domain/mcp/mcp_models.dart';
import '../../domain/mcp/mcp_server_transport.dart';
import '../../domain/repositories/known_host_repository.dart';
import '../ai/ai_settings_controller.dart';
import '../ai/remote_code_tools.dart';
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
  }) {
    _executor = McpToolExecutor(
      sessions: sessions,
      hosts: hosts,
      gateways: gateways,
      identities: identities,
      knownHosts: knownHosts,
      remoteCode: _remoteCode,
      accessMode: () => _aiSettings.state.value.mcp.accessMode,
      onAudit: _recordAudit,
    );
  }

  static const maxAuditEntries = 50;

  final AiSettingsController _aiSettings;
  final McpServerFactory _serverFactory;
  final RemoteCodeTools? _remoteCode;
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
    if (_remoteCode case final tools?) {
      _codeWorker = ever(tools.enabled, (_) {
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
    final closing = _clientCountSubscription?.cancel();
    _clientCountSubscription = null;
    if (closing != null) unawaited(closing);
    unawaited(_shutdownHandle());
    super.onClose();
  }

  Future<void> _initialize() async {
    await _aiSettings.ready;
    if (isClosed || _aiSettings.loadFailed.value) return;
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
      await _queue(() async {
        if (token.value != null) return;
        final saved = await _aiSettings.readMcpToken();
        if (!isClosed && saved != null) token.value = saved;
      });
    } on Object {
      // Opening settings remains available even if the vault is locked.
    }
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
    if (config.accessMode == mode) return;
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
    _executor.invalidatePendingCodeRequests();
    if (!isClosed) token.value = nextToken;
    _handle?.updateToken(nextToken);
    return nextToken;
  });

  void clearAuditLogs() {
    auditLogs.clear();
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

  void _recordAudit(McpAuditEntry entry) {
    if (isClosed) return;
    auditLogs.insert(0, entry);
    if (auditLogs.length > maxAuditEntries) {
      auditLogs.removeRange(maxAuditEntries, auditLogs.length);
    }
  }
}
