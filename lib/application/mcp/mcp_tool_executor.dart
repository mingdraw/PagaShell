import 'dart:async';
import 'dart:convert';

import '../../domain/ai/agent_skill.dart';
import '../../domain/ai/ai_catalog.dart'
    show OpsTool, mcpInstructions, operationDefinitions;
import '../../domain/ai/command_classifier.dart';
import '../../domain/mcp/mcp_models.dart';
import '../../domain/mcp/mcp_server_transport.dart';
import '../../domain/repositories/known_host_repository.dart';
import '../../domain/ssh/agent_ops.dart';
import '../../domain/ssh/server_status.dart';
import '../ai/remote_code_schema.dart';
import '../ai/remote_code_tools.dart';
import '../ai/ssh_ops_tools.dart';
import '../gateways/gateway_controller.dart';
import '../hosts/host_controller.dart';
import '../hosts/saved_host_connection.dart';
import '../identities/identity_controller.dart';
import '../rdp/desktop_tools.dart';
import '../session/session.dart';
import '../session/session_controller.dart';

typedef _ToolOutcome = ({McpToolResult result, String note, bool denied});

_ToolOutcome _toolError(String text, String note, {bool denied = false}) => (
  result: McpToolResult(text: text, isError: true),
  note: note,
  denied: denied,
);

_ToolOutcome _fileFailure(RemoteFileOpsException error, String path) =>
    _toolError(
      encodeRemoteFileToolError(error, path),
      '${error.error.name}: $path',
      denied: error.error == RemoteFileError.sensitive,
    );

_ToolOutcome _toolJson(Map<String, Object?> data, String note) =>
    (result: McpToolResult(text: jsonEncode(data)), note: note, denied: false);

// Only classify explicit policy codes. A batch with any real error is a failure.
bool _remoteCodeDenied(Map<String, Object?> data) {
  const denied = {
    'disabled_or_disconnected',
    'invalid_or_protected_path',
    'invalid_or_protected_root',
    'invalid_command_or_credentials',
    'sensitive',
  };
  if (data['error'] != 'some_files_unavailable') {
    return denied.contains(data['error']);
  }
  final files = data['files'];
  if (files is! List) return false;
  var blocked = false;
  for (final file in files) {
    if (file is! Map) return false;
    if (!file.containsKey('error')) continue;
    if (!denied.contains(file['error'])) return false;
    blocked = true;
  }
  return blocked;
}

/// 将 MCP 工具、资源和提示词映射到 PagaShell 的实时会话与运维能力。
///
/// 绝不向外部 MCP 客户端暴露密码、私钥、口令、API Key 或主机备注。
class McpToolExecutor implements McpServerDelegate {
  McpToolExecutor({
    required this.sessions,
    required this.hosts,
    required this.gateways,
    required this.identities,
    required this.accessMode,
    required this.onAudit,
    this.knownHosts,
    this.remoteCode,
    this.desktop,
    this.serverVersion = '1.0.0',
  });

  final SessionController sessions;
  final HostController hosts;
  final GatewayController gateways;
  final IdentityController identities;
  final KnownHostRepository? knownHosts;
  final RemoteCodeTools? remoteCode;
  final DesktopTools? desktop;
  final _desktopClients = Expando<Object>();
  int _codeGeneration = 0;

  @override
  void invalidatePendingCodeRequests() {
    _codeGeneration++;
    remoteCode?.revokeMcp();
  }

  final McpAccessMode Function() accessMode;
  SshExecOutput _backgroundOutput = SshExecOutput();

  void resetBackgroundSsh() {
    _backgroundOutput = SshExecOutput();
    unawaited(sessions.closeBackgroundSsh(owner: this));
  }

  final void Function(McpAuditEntry entry) onAudit;

  @override
  String get serverName => 'pagashell';

  @override
  final String serverVersion;

  @override
  String get instructions => mcpInstructions(
    remoteCode: remoteCode?.enabled.value == true,
    desktop: desktop?.enabled.value == true,
  );

  @override
  List<McpToolDefinition> listTools() => operationDefinitions(
    readOnly: accessMode() == McpAccessMode.readOnly,
    remoteCode: remoteCode?.enabled.value == true,
    desktop: desktop?.enabled.value == true,
  );

  @override
  List<McpResourceDefinition> listResources() => [
    const McpResourceDefinition(
      uri: 'pagashell://sessions',
      name: 'Open PagaShell Sessions',
      description: 'Open sessions with session_id and capabilities. For RDP/VNC screenshots look for supportsDesktop. No credentials.',
      mimeType: 'application/json',
    ),
    const McpResourceDefinition(
      uri: 'pagashell://hosts',
      name: 'Saved SSH Hosts',
      description:
          'Saved SSH host inventory in PagaShell (no credentials or notes).',
      mimeType: 'application/json',
    ),
    for (final skill in AgentSkill.builtIn)
      McpResourceDefinition(
        uri: 'pagashell://skills/${skill.id}',
        name: skill.title,
        description: skill.description,
        mimeType: 'text/markdown',
      ),
  ];

  @override
  Future<McpResourceContent?> readResource(String uri) async {
    if (uri == 'pagashell://sessions') {
      return McpResourceContent(
        uri: uri,
        mimeType: 'application/json',
        text: jsonEncode({'sessions': _sessionSummaries()}),
      );
    }
    if (uri == 'pagashell://hosts') {
      return McpResourceContent(
        uri: uri,
        mimeType: 'application/json',
        text: jsonEncode({'hosts': await _hostSummaries()}),
      );
    }
    const skillPrefix = 'pagashell://skills/';
    if (uri.startsWith(skillPrefix)) {
      final id = uri.substring(skillPrefix.length);
      final skill = AgentSkill.named(id);
      if (skill == null) return null;
      return McpResourceContent(
        uri: uri,
        mimeType: 'text/markdown',
        text: skill.instructions,
      );
    }
    return null;
  }

  @override
  List<McpPromptDefinition> listPrompts() => [
    for (final skill in AgentSkill.builtIn)
      McpPromptDefinition(
        name: 'ops_${skill.id}',
        description: skill.description,
        arguments: const [
          McpPromptArgument(
            name: 'target',
            description: 'Optional host name or session_id to focus on.',
          ),
        ],
      ),
  ];

  @override
  Future<McpPromptResult?> getPrompt(
    String name,
    Map<String, String> arguments,
  ) async {
    const prefix = 'ops_';
    if (!name.startsWith(prefix)) return null;
    final id = name.substring(prefix.length);
    final skill = AgentSkill.named(id);
    if (skill == null) return null;
    final target = arguments['target']?.trim();
    final targetLine = target == null || target.isEmpty
        ? ''
        : '\n\nTarget host or session: ${scrubAgentOutput(target)}';
    return McpPromptResult(
      description: skill.description,
      messages: [
        McpPromptMessage(
          role: 'user',
          text:
              'Follow this PagaShell operations playbook using the available PagaShell MCP tools.\n\n'
              '${skill.instructions}$targetLine',
        ),
      ],
    );
  }

  @override
  Future<McpToolResult> callTool(
    String name,
    Map<String, dynamic> arguments, {
    McpToolSession? clientSession,
  }) async {
    final call = await callToolWithAudit(
      name,
      arguments,
      clientSession: clientSession,
    );
    onAudit(call.audit);
    return call.result;
  }

  /// 转发给本地服务时由它统一记录，保留本次调用的拒绝判定。
  Future<({McpToolResult result, McpAuditEntry audit})> callToolWithAudit(
    String name,
    Map<String, dynamic> arguments, {
    McpToolSession? clientSession,
    int? desktopClientId,
    int? desktopCallbackId,
    DesktopCheck? desktopActive,
    Future<bool> Function()? verifyDesktopRequest,
    DesktopOpenRequest? desktopOpen,
  }) async {
    final stopwatch = Stopwatch()..start();
    final operation = OpsTool.named(name);
    String? targetLabel;

    ({McpToolResult result, McpAuditEntry audit}) finish(
      McpToolResult result, {
      McpAuditStatus? overrideStatus,
      String? note,
    }) {
      final status =
          overrideStatus ??
          (result.isError ? McpAuditStatus.error : McpAuditStatus.success);
      final summary = scrubAgentOutput(
        truncateToolOutput(
          note ?? (result.isError ? result.text : 'ok'),
          maxChars: 160,
        ),
      );
      return (
        result: result,
        audit: McpAuditEntry(
          timestamp: DateTime.now(),
          toolName: name,
          target: targetLabel == null ? null : scrubAgentOutput(targetLabel),
          status: status,
          durationMs: stopwatch.elapsedMilliseconds,
          summary: summary,
        ),
      );
    }

    try {
      if (DesktopTool.named(name) case final tool?) {
        final tools = desktop;
        final mode = accessMode();
        bool active() =>
            clientSession?.active != false &&
            desktopActive?.call() != false &&
            mode == accessMode();
        if (tools == null ||
            !active() ||
            (desktopClientId == null && clientSession == null)) {
          return finish(
            const McpToolResult(
              text: 'Desktop client unavailable.',
              isError: true,
            ),
            overrideStatus: McpAuditStatus.denied,
          );
        }
        // Only identities assigned by the transport may own a grant.
        final identity = desktopClientId ?? _localClient(clientSession!, tools);
        final id = arguments['session_id'];
        final target = id is String ? sessions.sessionById(id) : null;
        targetLabel = target?.title;
        final response = await tools.call(
          tool,
          arguments,
          target: target,
          caller: (mcp: true, identity: identity),
          canControl: mode == McpAccessMode.fullAccess,
          valid: active,
          verifyRequest: verifyDesktopRequest,
          callbackId: desktopCallbackId,
        );
        final data = {
          ...response.data,
          if (response.image != null) ...response.text.fields,
        };
        return finish(
          McpToolResult(
            text: jsonEncode(data),
            structuredContent: data,
            imagePng: response.image,
            isError: response.isError,
          ),
          overrideStatus: response.denied ? McpAuditStatus.denied : null,
          note: response.data['error'] as String? ?? 'ok',
        );
      }
      final codeTool = RemoteCodeTool.named(name);
      if (codeTool != null) {
        final tools = remoteCode;
        final generation = _codeGeneration;
        bool allowed() =>
            generation == _codeGeneration &&
            clientSession?.active != false &&
            codeTool.allowedInMcp(
              readOnly: accessMode() == McpAccessMode.readOnly,
            );
        if (tools == null || !tools.enabled.value || !allowed()) {
          final reason = tools?.enabled.value != true
              ? 'Remote code development is disabled.'
              : 'MCP server is in read-only mode.';
          return finish(
            McpToolResult(text: reason, isError: true),
            overrideStatus: McpAuditStatus.denied,
            note: reason,
          );
        }
        final resolved = _resolveReadySshSession(arguments['session_id']);
        if (resolved.error != null) {
          return finish(
            McpToolResult(text: resolved.error!, isError: true),
            note: 'SSH session unavailable',
          );
        }
        final target = resolved.session!;
        targetLabel = '${target.title} · ${target.address}';
        final data = await tools.run(
          codeTool,
          arguments,
          target,
          mcp: true,
          authorized: allowed,
        );
        final failed =
            data.containsKey('error') || data['completionKnown'] == false;
        final denied = _remoteCodeDenied(data);
        return finish(
          McpToolResult(
            text: jsonEncode(data),
            structuredContent: data,
            isError: failed,
          ),
          overrideStatus: denied ? McpAuditStatus.denied : null,
          note: denied
              ? 'remote code operation denied'
              : failed
              ? 'remote code operation failed'
              : 'ok',
        );
      }
      // Direct calls must pass the same exposure policy as tools/list before
      // any host resolution, connection or file operation.
      if (operation == null || !OpsTool.forMcp.contains(operation)) {
        return finish(
          McpToolResult(text: 'Unknown tool: $name', isError: true),
        );
      }
      if (!operation.allowedInMcp(
        readOnly: accessMode() == McpAccessMode.readOnly,
      )) {
        return finish(
          McpToolResult(
            text: 'MCP server is in read-only mode. $name is disabled.',
            isError: true,
          ),
          overrideStatus: McpAuditStatus.denied,
          note: 'blocked by read-only mode',
        );
      }
      switch (operation) {
        case OpsTool.listSessions:
          final list = _sessionSummaries();
          return finish(
            McpToolResult(text: jsonEncode({'sessions': list})),
            note: '${list.length} session(s)',
          );

        case OpsTool.listHosts:
          final query = arguments['query'];
          final includeAll = arguments['include_all'] == true;
          final list = await _hostSummaries(
            query: query is String ? query : null,
            includeAll: includeAll,
          );
          return finish(
            McpToolResult(text: jsonEncode({'hosts': list})),
            note: includeAll
                ? '${list.length} service(s)'
                : '${list.length} SSH host(s)',
          );

        case OpsTool.openService:
        case OpsTool.connectHost:
          final outcome = await _openService(
            arguments,
            sshOnly: operation == OpsTool.connectHost,
            desktopOpen: operation == OpsTool.openService ? desktopOpen : null,
          );
          targetLabel = outcome.target;
          return finish(
            outcome.result,
            overrideStatus: outcome.denied ? McpAuditStatus.denied : null,
            note: outcome.note,
          );

        case OpsTool.skill:
          final id = arguments['id'];
          final skill = AgentSkill.named(id);
          if (skill == null) {
            return finish(
              const McpToolResult(text: 'Unknown skill.', isError: true),
            );
          }
          targetLabel = skill.id;
          return finish(
            McpToolResult(text: skill.instructions),
            note: skill.title,
          );

        default:
          break;
      }

      final command = operation == OpsTool.exec || operation == OpsTool.send;
      final byHost =
          arguments.containsKey('host_id') &&
          (command || operation == OpsTool.terminal);
      if (byHost && command) {
        final denial = _commandDenial(arguments);
        if (denial != null) {
          return finish(
            denial.result,
            overrideStatus: McpAuditStatus.denied,
            note: denial.note,
          );
        }
      }
      final resolved = byHost
          ? await _connectOperationTarget(arguments)
          : _resolveReadySshSession(arguments['session_id']);
      if (resolved.error != null) {
        return finish(
          McpToolResult(text: resolved.error!, isError: true),
          overrideStatus: resolved.denied ? McpAuditStatus.denied : null,
          note: resolved.note,
        );
      }
      final target = resolved.session!;
      targetLabel = '${target.title} · ${target.address}';
      switch (operation) {
        case OpsTool.status:
          final source = target.engineSession;
          if (source is! ServerStatusSource) {
            return finish(
              const McpToolResult(
                text: 'Selected SSH session does not support server status.',
                isError: true,
              ),
            );
          }
          final sample = await (source as ServerStatusSource)
              .readServerStatus()
              .timeout(const Duration(seconds: 20));
          return finish(
            McpToolResult(
              text: jsonEncode(formatServerStatusSnapshot(target.id, sample)),
            ),
            note: sample.systemLabel,
          );

        case OpsTool.terminal:
          final lines = boundedInt(arguments['lines'], 120, 1, 200);
          final output = _backgroundOutput.read(
            _liveSession(target),
            lines: lines,
          );
          return finish(
            McpToolResult(text: jsonEncode(output)),
            note: 'background SSH',
          );

        case OpsTool.exec:
        case OpsTool.readFile:
        case OpsTool.edit:
        case OpsTool.rollback:
        case OpsTool.send:
          final execute = switch (operation) {
            OpsTool.exec || OpsTool.send => _execSshCommand,
            OpsTool.edit => _editRemoteFile,
            OpsTool.rollback => _rollbackRemoteFile,
            _ => _readRemoteFile,
          };
          final outcome = await execute(arguments, target);
          return finish(
            outcome.result,
            overrideStatus: outcome.denied ? McpAuditStatus.denied : null,
            note: outcome.note,
          );
        default:
          final outcome = await runSshInspectionTool(
            operation,
            arguments,
            target,
            resolveLiveSession: () => _liveSession(target),
          ).timeout(const Duration(seconds: 20));
          if (outcome.error != null) {
            return finish(McpToolResult(text: outcome.error!, isError: true));
          }
          return finish(
            McpToolResult(text: outcome.json!),
            note: operation == OpsTool.listDir && arguments['path'] is String
                ? arguments['path'] as String
                : 'ok',
          );
      }
    } on TimeoutException {
      return finish(
        const McpToolResult(
          text: 'Operation timed out. Check connection and remote state before retrying.',
          isError: true,
        ),
        note: 'timeout',
      );
    } on Object {
      return finish(
        const McpToolResult(
          text: 'Tool unavailable or failed. No diagnostic details containing credentials are exposed.',
          isError: true,
        ),
        note: 'failed',
      );
    } finally {
      if (operation != null &&
          OpsTool.forMcp.contains(operation) &&
          (operation.writes || operation == OpsTool.exec)) {
        remoteCode?.invalidate();
      }
    }
  }

  Session? _liveSession(Session target) => sessions.boundSession(target);

  Iterable<Session> get _operationSessions sync* {
    yield* sessions.sessions;
    yield* sessions.backgroundSshSessions(this);
  }

  Future<OpenSavedHostOutcome> _connectOperationTarget(
    Map<String, dynamic> arguments,
  ) async {
    final id = arguments['session_id'];
    final hostId = arguments['host_id'];
    if (hostId is! String ||
        hostId.trim().isEmpty ||
        (id != null && id != '')) {
      return const OpenSavedHostOutcome(
        error: 'Specify either one exact host_id or a session_id.',
      );
    }
    return openSavedHostSession(
      sessions: sessions,
      hosts: hosts,
      gateways: gateways,
      identities: identities,
      hostId: hostId,
      sshOnly: true,
      backgroundSshOwner: this,
    );
  }

  OpenSavedHostOutcome _resolveReadySshSession(Object? rawId) {
    if (rawId != null && rawId is! String) {
      return const OpenSavedHostOutcome(error: 'Invalid SSH session_id.');
    }
    if (rawId is String && rawId.trim().isNotEmpty) {
      final id = rawId.trim();
      final match = _operationSessions.where((s) => s.id == id).firstOrNull;
      if (!isReadySshSession(match)) {
        return OpenSavedHostOutcome(
          error:
              'No ready SSH session with session_id "$id". Call list_sessions or connect_host first.',
        );
      }
      return OpenSavedHostOutcome(session: match);
    }
    final readySsh = _operationSessions.where(isReadySshSession).toList();
    if (readySsh.length == 1) {
      return OpenSavedHostOutcome(session: readySsh.single);
    }
    if (readySsh.isEmpty) {
      return const OpenSavedHostOutcome(
        error: 'No ready SSH session is currently open. Call list_hosts and connect_host, or open an SSH session in PagaShell first.',
      );
    }
    final available = readySsh
        .map((session) => '${session.id} (${session.host.name})')
        .join(', ');
    return OpenSavedHostOutcome(
      error:
          'Multiple ready SSH sessions are open ($available). Specify session_id explicitly.',
    );
  }

  Object _localClient(McpToolSession client, DesktopTools tools) {
    if (_desktopClients[client] case final existing?) return existing;
    final identity = Object();
    _desktopClients[client] = identity;
    client.onClose(() => tools.revoke((mcp: true, identity: identity)));
    return identity;
  }

  List<Map<String, Object?>> _sessionSummaries() {
    final activeId = sessions.activeSessionId.value;
    final summaries = <Map<String, Object?>>[];
    for (final session in _operationSessions) {
      final ready = isReadySshSession(session);
      final engine = session.engineSession;
      final fileOps = ready && engine is RemoteFileOpsSource;
      summaries.add({
        'session_id': session.id,
        'host_id': session.host.id,
        'name': session.host.name,
        'hostname': session.host.hostname,
        'port': session.host.port,
        'username': session.loginUsername,
        'protocol': session.host.serviceType.name,
        'tab': session.kind.name,
        'phase': session.phase.name,
        'viaGateway': session.host.gatewayId != null,
        'active': session.id == activeId,
        'supportsOps': ready,
        if (desktop?.enabled.value == true &&
            session.kind == SessionKind.remoteDesktop &&
            session.phase == SessionPhase.ready &&
            session.desktopSession != null)
          'supportsDesktop': true,
        if (remoteCode?.enabled.value == true)
          'supportsRemoteCode': fileOps && engine is RemoteCodeQuerySource,
        'supportsExec': ready && engine is SshExecSource,
        'supportsFileOps': fileOps,
      });
    }
    return summaries;
  }

  Future<List<Map<String, Object?>>> _hostSummaries({
    String? query,
    bool includeAll = false,
  }) => listSavedHostSummaries(
    hosts: hosts,
    sessions: sessions,
    backgroundSshOwner: this,
    knownHosts: knownHosts,
    query: query,
    includeAll: includeAll,
    desktopEnabled: desktop?.enabled.value == true,
  );

  Future<({McpToolResult result, String? target, String note, bool denied})>
  _openService(
    Map<String, dynamic> arguments, {
    required bool sshOnly,
    DesktopOpenRequest? desktopOpen,
  }) async {
    const invalidKind = (
      result: McpToolResult(
        text: 'Invalid kind. Use terminal, fileTransfer, or remoteDesktop.',
        isError: true,
      ),
      target: null,
      note: 'invalid kind',
      denied: false,
    );
    final rawKind = sshOnly ? null : arguments['kind'];
    if (rawKind != null && rawKind is! String) return invalidKind;
    final rawHostId = arguments['host_id'];
    final rawName = arguments['name'];
    final hostId = rawHostId is String ? rawHostId.trim() : '';
    final name = rawName is String ? rawName.trim() : '';
    // SFTP tools use the same background SSH transport as exec.
    final fileTransfer = rawKind is String && rawKind.trim() == 'fileTransfer';
    final OpenSavedHostOutcome outcome;
    try {
      outcome = await openSavedHostSession(
        sessions: sessions,
        hosts: hosts,
        gateways: gateways,
        identities: identities,
        hostId: hostId,
        name: name,
        kindName: fileTransfer ? null : rawKind as String?,
        reuseExisting: arguments['reuse_existing'] != false,
        sshOnly: sshOnly || fileTransfer,
        requireTrustedHostKey: sshOnly || fileTransfer,
        backgroundSshOwner: this,
        desktopOpen: desktopOpen,
      );
    } on ArgumentError {
      if (sshOnly) rethrow;
      return invalidKind;
    }
    final host = outcome.host;
    final target = host == null
        ? (hostId.isNotEmpty ? hostId : (name.isNotEmpty ? name : null))
        : '${host.name} · ${host.address}';
    if (!outcome.ok) {
      final fallback = sshOnly
          ? 'SSH connection failed.'
          : 'Failed to open service.';
      return (
        result: McpToolResult(
          text: outcome.hostKeyRejected
              ? jsonEncode({
                  if (!sshOnly) 'opened': false,
                  'connected': false,
                  if (host != null) 'host_id': host.id,
                  'error': outcome.error,
                  'code': 'host_key_verification_failed',
                })
              : outcome.error ?? fallback,
          isError: true,
        ),
        target: target,
        note: outcome.note,
        denied: outcome.denied,
      );
    }

    final session = outcome.session!;
    final pending = !sshOnly && outcome.pendingHostKey;
    final data = {
      if (!sshOnly) ...{'opened': true, 'ready': !pending},
      'session_id': session.id,
      'host_id': host!.id,
      if (host.supportsSshChannels) 'sshExecution': 'background',
      'name': host.name,
      'hostname': host.hostname,
      'port': host.port,
      if (!pending) 'username': session.loginUsername,
      if (sshOnly) ...{
        'reused': outcome.reused,
        'phase': session.phase.name,
      } else ...{
        'protocol': host.serviceType.name,
        if (host.isDesktop)
          'supportsDesktop':
              !pending &&
              desktop?.enabled.value == true &&
              session.desktopSession != null,
        if (!pending && host.moshEnabled) 'moshEnabled': true,
        'kind': fileTransfer
            ? SessionKind.fileTransfer.name
            : session.kind.name,
        'phase': session.phase.name,
        'reused': outcome.reused,
        if (pending)
          'note': 'Session tab opened in PagaShell and is waiting for the user to confirm the host key fingerprint.'
        else
          'supportsOps': isReadySshSession(session),
      },
    };
    return (
      result: McpToolResult(text: jsonEncode(data)),
      target: target,
      note: outcome.note,
      denied: false,
    );
  }

  Future<_ToolOutcome> _readRemoteFile(
    Map<String, dynamic> arguments,
    Session target,
  ) async {
    final path = arguments['path'];
    if (!isValidAgentPath(path)) {
      return _toolError('An absolute file path is required.', 'invalid path');
    }
    final concretePath = path! as String;
    final source = _liveSession(target)?.engineSession;
    if (source is! RemoteFileOpsSource) {
      return _toolError(
        'Remote file reading is unsupported on this session.',
        'unsupported',
      );
    }
    try {
      final snapshot = await (source as RemoteFileOpsSource)
          .readRemoteText(concretePath, useSudo: arguments['use_sudo'] == true)
          .timeout(const Duration(seconds: 20));
      return _toolJson(
        formatRemoteFilePage(
          target.id,
          concretePath,
          snapshot,
          startLine: arguments['start_line'],
          maxLines: arguments['max_lines'],
        ),
        concretePath,
      );
    } on RemoteFileOpsException catch (error) {
      return _fileFailure(error, concretePath);
    }
  }

  _ToolOutcome? _commandDenial(Map<String, dynamic> arguments) {
    final command = arguments['command'];
    final purpose = arguments['purpose'];
    if (command is! String ||
        !isValidAgentCommand(command) ||
        (purpose != null && (purpose is! String || purpose.length > 2000))) {
      return _toolError(
        'Invalid command or purpose (empty, too long, control characters, or embedded credentials/secrets are rejected). Nothing executed.',
        'invalid command',
        denied: true,
      );
    }
    final risk = classifyShellCommand(command);
    if (accessMode() == McpAccessMode.readOnly &&
        risk != AgentCommandRisk.readOnly) {
      return _toolError(
        'MCP server is in read-only mode; only allowlisted read-only commands are permitted. Nothing executed.',
        'blocked (${risk.name}): ${truncateToolOutput(command, maxChars: 80)}',
        denied: true,
      );
    }
    return null;
  }

  Future<_ToolOutcome> _execSshCommand(
    Map<String, dynamic> arguments,
    Session target,
  ) async {
    final denial = _commandDenial(arguments);
    if (denial != null) return denial;
    final command = arguments['command'] as String;
    final risk = classifyShellCommand(command);
    final source = _liveSession(target)?.engineSession;
    if (source is! SshExecSource) {
      return _toolError(
        'The selected session does not support background SSH exec.',
        'exec unsupported',
      );
    }
    final timeoutSecs = boundedInt(arguments['timeout_secs'], 60, 1, 600);
    final output = _backgroundOutput;
    output.record(target, null);
    final collected = await collectSshExec(
      source as SshExecSource,
      command,
      timeoutSecs,
    );
    if (_liveSession(target) != null) output.record(target, collected);
    final payload = {
      'session_id': target.id,
      'risk': risk.name,
      ...collected.toJson(),
      if (collected.sudoPasswordRequired) 'note': 'Noninteractive sudo requires a password. Ask the user to run this step directly in PagaShell terminal.',
      if (collected.terminal.timedOut || collected.terminal.cancelled) 'note': 'The exec channel was interrupted. A remote service or child process may still have changed state; verify before retrying.',
    };
    return (
      result: McpToolResult(
        text: jsonEncode(payload),
        isError: collected.terminal.exitCode == null,
      ),
      note:
          'exit=${collected.terminal.exitCode ?? 'unknown'} · ${truncateToolOutput(command, maxChars: 80)}',
      denied: false,
    );
  }

  Future<_ToolOutcome> _editRemoteFile(
    Map<String, dynamic> arguments,
    Session target,
  ) async {
    final edit = RemoteFileEdit.parse(arguments);
    final expectedSha = arguments['expected_sha256'];
    if (edit == null || (expectedSha != null && expectedSha is! String)) {
      return _toolError(
        'Invalid edit parameters. Supply an absolute path, purpose, either content or exact edits, and only a supported validation_command. Nothing written.',
        'invalid edit params',
      );
    }
    final path = edit.path;
    final validation = edit.validation;
    final source = _liveSession(target)?.engineSession;
    if (source is! RemoteFileOpsSource) {
      return _toolError(
        'Remote file editing is unsupported on this session.',
        'unsupported',
      );
    }
    if (validation != null && source is! SshExecSource) {
      return _toolError(
        'Validation is not available on this connection. Nothing written.',
        'validation unsupported',
      );
    }
    final files = source as RemoteFileOpsSource;
    if (edit.parents && !edit.create) {
      return _toolError(
        'create_parent_dirs can only be used with create_if_missing.',
        'invalid parent dir flag',
      );
    }
    try {
      final original = await edit.readOriginal(
        (elevated) => files
            .readRemoteText(path, useSudo: elevated)
            .timeout(const Duration(seconds: 20)),
      );
      if (expectedSha is String &&
          expectedSha.isNotEmpty &&
          original?.sha256 != expectedSha) {
        return _toolError(
          encodeRemoteFileToolError(
            const RemoteFileOpsException(RemoteFileError.conflict),
            path,
          ),
          'sha256 conflict: $path',
        );
      }
      final change = edit.prepare(original?.text);
      if (change == null) {
        return _toolJson({
          'session_id': target.id,
          'path': path,
          'applied': false,
          'unchanged': true,
          'sha256': original?.sha256,
        }, 'unchanged: $path');
      }
      final (updated, diff) = change;
      final written = await files
          .writeRemoteText(
            path,
            updated,
            expectedSha256: original?.sha256,
            createIfMissing: edit.create,
            createParentDirs: edit.parents,
            backupSuffix: generateRemoteBackupSuffix(),
            useSudo: edit.sudo,
          )
          .timeout(const Duration(seconds: 30));

      bool? validationPassed;
      String? validationOutput;
      if (validation is String && _liveSession(target) != null) {
        final checked = await collectSshExec(
          source as SshExecSource,
          validation,
          30,
        );
        validationPassed = checked.success;
        validationOutput = checked.validationOutput;
      }

      return _toolJson({
        'session_id': target.id,
        'path': path,
        'applied': true,
        'backupPath': written.backupPath,
        'sha256': written.sha256,
        'previousSha256': original?.sha256,
        'createdNew': written.createdNew,
        'usedSudo': edit.sudo,
        'addedLines': diff.added,
        'removedLines': diff.removed,
        'diff': scrubAgentOutput(diff.toText(path, maxChars: 12000)),
        'validationPassed': validationPassed,
        'validationOutput': validationOutput,
        if (validationPassed == false) 'note': 'Validation did not pass. Do not reload the service; call rollback_remote_file with backupPath and sha256 to revert.',
      }, '$path (+${diff.added}/-${diff.removed})');
    } on InvalidRemoteEdit catch (error) {
      return _toolError(error.message, error.note, denied: error.denied);
    } on RemoteFileOpsException catch (error) {
      return _fileFailure(error, path);
    }
  }

  Future<_ToolOutcome> _rollbackRemoteFile(
    Map<String, dynamic> arguments,
    Session target,
  ) async {
    final rawPath = arguments['path'];
    final currentSha = arguments['current_sha256'];
    final backupPath = arguments['backup_path'];
    final backupSha = arguments['backup_sha256'];
    if (!isValidAgentPath(rawPath) ||
        currentSha is! String ||
        currentSha.trim().isEmpty ||
        (backupPath != null && !isValidAgentPath(backupPath)) ||
        (backupSha != null && backupSha is! String)) {
      return _toolError(
        'Invalid rollback parameters. Supply absolute path, current_sha256, and optional absolute backup_path/backup_sha256.',
        'invalid rollback params',
      );
    }
    final path = rawPath! as String;
    final source = _liveSession(target)?.engineSession;
    if (source is! RemoteFileOpsSource) {
      return _toolError(
        'Remote file rollback is unsupported on this session.',
        'unsupported',
      );
    }
    final sudo = arguments['use_sudo'] == true || isProtectedConfig(path);
    try {
      await (source as RemoteFileOpsSource)
          .restoreRemoteBackup(
            path,
            backupPath: backupPath as String?,
            currentSha256: currentSha,
            backupSha256: backupSha as String?,
            useSudo: sudo,
          )
          .timeout(const Duration(seconds: 30));
      return _toolJson({
        'session_id': target.id,
        'path': path,
        'rolledBack': true,
        'backupPath': backupPath,
      }, 'rolled back $path');
    } on RemoteFileOpsException catch (error) {
      return _fileFailure(error, path);
    }
  }
}
