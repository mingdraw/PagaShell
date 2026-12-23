import 'dart:convert';

import '../projects/code_project.dart';

enum McpAccessMode {
  fullAccess('完全放行'),
  readOnly('只读模式');

  const McpAccessMode(this.label);

  final String label;
}

/// 无令牌接入使用独立的权限选择，旧 HTTP 配置不会自动授予同一账号下的程序写权限。
class McpServerConfig {
  const McpServerConfig({this.accessMode = McpAccessMode.readOnly});

  final McpAccessMode accessMode;

  Map<String, Object?> toJson() => {'accessMode': accessMode.name};

  static McpServerConfig fromJson(Object? value) {
    if (value is! Map<String, dynamic> ||
        value.containsKey('enabled') ||
        value.containsKey('port') ||
        value.containsKey('tokenSecretRef')) {
      return const McpServerConfig();
    }
    return McpServerConfig(
      accessMode: value['accessMode'] == McpAccessMode.fullAccess.name
          ? McpAccessMode.fullAccess
          : McpAccessMode.readOnly,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is McpServerConfig && other.accessMode == accessMode;

  @override
  int get hashCode => accessMode.hashCode;
}

/// 命令与参数分开传递，不经过 shell。路径中的反斜线、空格和引号按配置格式转义。
class McpCommand {
  const McpCommand.operations(this.executable)
    : projectId = null,
      name = 'pagashell';
  McpCommand.project(this.executable, CodeProject project)
    : projectId = project.id,
      name = project.clientName {
    project.validate();
  }

  final String executable;
  final String? projectId;

  final String name;
  List<String> get arguments => ['--mcp-stdio', ?projectId];

  String get codexToml =>
      '[mcp_servers.$name]\n'
      'command = ${jsonEncode(executable)}\n'
      'args = ${jsonEncode(arguments)}\n';

  String get clientJson => _json(includeType: true);

  /// Antigravity 和 Claude 根据 command 识别本机 stdio 服务。
  String get stdioJson => _json(includeType: false);

  String _json({required bool includeType}) =>
      const JsonEncoder.withIndent('  ').convert({
        'mcpServers': {
          name: {
            if (includeType) 'type': 'stdio',
            'command': executable,
            'args': arguments,
          },
        },
      });
}

enum McpAuditStatus { success, denied, error }

/// 单次外部 MCP 工具调用的脱敏摘要，完整日志由守护进程滚动保存。
class McpAuditEntry {
  const McpAuditEntry({
    required this.timestamp,
    required this.toolName,
    required this.status,
    required this.durationMs,
    this.target,
    this.summary = '',
  });

  final DateTime timestamp;
  final String toolName;
  final String? target;
  final McpAuditStatus status;
  final int durationMs;
  final String summary;
}
