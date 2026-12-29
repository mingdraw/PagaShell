import 'dart:async';

import 'package:get/get.dart';

import '../../domain/ai/ai_catalog.dart' show OpsTool;
import '../../domain/daemon/daemon_client.dart';
import '../../domain/mcp/mcp_models.dart';
import '../../domain/mcp/mcp_server_transport.dart';
import '../../domain/repositories/known_host_repository.dart';
import '../../src/serial_queue.dart';
import '../ai/ai_settings_controller.dart';
import '../ai/remote_code_tools.dart';
import '../gateways/gateway_controller.dart';
import '../hosts/host_controller.dart';
import '../identities/identity_controller.dart';
import '../rdp/desktop_tools.dart';
import '../session/session_controller.dart';
import 'mcp_tool_executor.dart';

/// 同步运维命令的访问权限、交互式会话回调和最近 50 条脱敏调用记录。
class McpServerController extends GetxController {
  McpServerController({
    required this._aiSettings,
    required SessionController sessions,
    required HostController hosts,
    required GatewayController gateways,
    required IdentityController identities,
    this._remoteCode,
    this._desktop,
    KnownHostRepository? knownHosts,
    this._daemon,
    this.syncUiSessions,
  }) {
    _executor = McpToolExecutor(
      sessions: sessions,
      hosts: hosts,
      gateways: gateways,
      identities: identities,
      knownHosts: knownHosts,
      remoteCode: _remoteCode,
      desktop: _desktop,
      accessMode: () => _aiSettings.state.value.mcp.accessMode,
      onAudit: _recordAudit,
    );
  }

  static const maxAuditEntries = 50;

  final AiSettingsController _aiSettings;
  final RemoteCodeTools? _remoteCode;
  final DesktopTools? _desktop;
  final DaemonClient? _daemon;
  Future<void> Function()? syncUiSessions;
  Worker? _codeWorker;
  Worker? _desktopWorker;
  final _desktopOpens = <int, DesktopOpenRequest>{};
  late final McpToolExecutor _executor;

  final busy = false.obs;
  final auditLogs = <McpAuditEntry>[].obs;

  bool _closing = false;
  StreamSubscription<DaemonEvent>? _daemonEventsSub;
  StreamSubscription<DaemonCallback>? _daemonCallbacksSub;
  final _changes = SerialQueue();
  late final Future<void> ready = _initialize();

  McpServerConfig get config => _aiSettings.state.value.mcp;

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
        _executor.invalidatePendingCodeRequests();
        if (_daemon case final daemon?) {
          unawaited(
            daemon
                .request('mcp.set_remote_code_enabled', {'enabled': enabled})
                .catchError((Object _) => const <String, dynamic>{}),
          );
        }
      });
    }
    if (_desktop case final desktop?) {
      _desktopWorker = ever(desktop.enabled, (_) => _cancelDesktopOpens());
    }
    unawaited(ready);
  }

  void _cancelDesktopOpens() {
    final pending = _desktopOpens.values.toList();
    _desktopOpens.clear();
    for (final request in pending) {
      unawaited(request.cancel());
    }
  }

  @override
  void onClose() {
    _closing = true;
    _cancelDesktopOpens();
    _desktop?.revokeMcp();
    _desktopWorker?.dispose();
    _codeWorker?.dispose();
    _executor.resetBackgroundSsh();
    _executor.invalidatePendingCodeRequests();
    unawaited(_daemonEventsSub?.cancel());
    unawaited(_daemonCallbacksSub?.cancel());
    super.onClose();
  }

  Future<void> _initialize() async {
    await _aiSettings.ready;
    final daemon = _daemon;
    if (isClosed || daemon == null || _aiSettings.loadFailed.value) return;
    try {
      _applyDaemonState(await daemon.request('mcp.status'));
    } on DaemonException {
      // A later audit event can still populate the list after reconnecting.
    }
  }

  Future<void> setAccessMode(McpAccessMode mode) => _changes.run(() async {
    if (_closing || isClosed) {
      throw const McpServerException('MCP 服务控制器已关闭');
    }
    busy.value = true;
    try {
      await _aiSettings.ready;
      final previousMode = config.accessMode;
      if (previousMode == mode) return;
      _cancelDesktopOpens();
      _desktop?.revokeMcp();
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
          _executor.invalidatePendingCodeRequests();
          if (!isClosed) _applyDaemonState(status);
        } on DaemonException catch (error) {
          throw McpServerException(error.message);
        }
        return;
      }
      await _aiSettings.saveMcpConfig(accessMode: mode);
      _executor.invalidatePendingCodeRequests();
    } finally {
      if (!isClosed) busy.value = false;
    }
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

  void _handleDaemonEvent(DaemonEvent event) {
    if (isClosed) return;
    switch (event.event) {
      case 'daemon.disconnected':
        _cancelDesktopOpens();
        _desktop?.revokeMcp();
      case 'mcp.desktop_open_cancelled':
        if (event.data['callbackId'] case final int id) {
          unawaited(_desktopOpens.remove(id)?.cancel());
        }
      case 'mcp.desktop_revoked':
        if (event.data['clientId'] case final int id) {
          _desktop?.revoke(
            (mcp: true, identity: id),
            sessionId: event.data['sessionId'] as String?,
            callbackId: event.data['callbackId'] as int?,
          );
        }
      case 'mcp.state':
        _applyDaemonState(event.data);
      case 'mcp.audit':
        if (_auditFromJson(event.data) case final entry?) {
          _recordAudit(entry);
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
        Object? connection() => switch (daemon) {
          final DaemonConnectionIdentity client => client.connectionIdentity,
          _ => daemon,
        };
        final original = connection();
        bool active() =>
            !_closing &&
            !busy.value &&
            original != null &&
            identical(original, connection());
        Future<bool> verify({bool certificatePending = false}) async {
          if (!active()) return false;
          try {
            final state = await daemon
                .request('mcp.desktop_active', {
                  'callbackId': callback.id,
                  'tool': tool,
                  if (certificatePending) 'certificatePending': true,
                })
                .timeout(const Duration(seconds: 2));
            return state['active'] == true && active();
          } on Object {
            return false;
          }
        }
        DesktopOpenRequest? opening;
        final operation = OpsTool.named(tool);
        if (operation == OpsTool.openService &&
            callback.params['desktopOpen'] == true) {
          opening = DesktopOpenRequest(
            mcp: true,
            active: active,
            verify: verify,
            onCertificate: (session) {
              if (session != null) unawaited(verify(certificatePending: true));
            },
          );
          _desktopOpens[callback.id] = opening;
        }
        try {
          final args = Map<String, dynamic>.from(rawArgs);
          final clientId = callback.params['desktopClientId'];
          final (:result, :audit) = await _executor.callToolWithAudit(
            tool,
            args,
            desktopClientId: clientId is int && clientId > 0 ? clientId : null,
            desktopCallbackId: callback.id,
            desktopActive: active,
            verifyDesktopRequest: verify,
            desktopOpen: opening,
          );
          if ((operation == OpsTool.openService ||
                  operation == OpsTool.connectHost ||
                  args.containsKey('host_id')) &&
              !result.isError) {
            try {
              await syncUiSessions?.call();
            } on Object {
              // The operation already ran. A later session snapshot can retry
              // synchronization without asking the client to repeat the command.
            }
          }
          if (!identical(original, connection())) return;
          bool maySendImage() {
            final id = args['session_id'];
            final token = result.structuredContent?['frame_id'];
            final target = id is String
                ? _executor.sessions.sessionById(id)
                : null;
            return active() &&
                clientId is int &&
                target != null &&
                token is String &&
                _desktop?.mayShare(
                      (mcp: true, identity: clientId),
                      target,
                      token,
                    ) ==
                    true;
          }

          await daemon.replyCallback(
            callback.id,
            authorizeResult: result.imagePng == null ? null : maySendImage,
            result: {
              'text': result.text,
              'isError': result.isError,
              'auditStatus': audit.status.name,
              'imagePng': ?result.imagePng,
              if (result.structuredContent != null)
                'structuredContent': result.structuredContent,
            },
          );
        } on Object {
          if (!identical(original, connection())) return;
          await daemon.replyCallback(
            callback.id,
            errorCode: 'ui_ops_failed',
            errorMessage: '交互会话工具调用失败',
          );
        } finally {
          if (opening != null &&
              identical(_desktopOpens[callback.id], opening)) {
            _desktopOpens.remove(callback.id);
          }
        }
    }
  }

  void _applyDaemonState(Map<String, dynamic> data) {
    if (isClosed) return;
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
