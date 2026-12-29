class const McpServerException(final String message) implements Exception {
  @override
  String toString() => message;
}

class const McpToolAnnotations({
  required final bool readOnlyHint,
  required final bool destructiveHint,
  required final bool idempotentHint,
  required final bool openWorldHint,
}) {
  Map<String, Object> toJson() => {
    'readOnlyHint': readOnlyHint,
    'destructiveHint': destructiveHint,
    'idempotentHint': idempotentHint,
    'openWorldHint': openWorldHint,
  };
}

class const McpToolDefinition({
  required final String name,
  required final String description,
  required final Map<String, Object?> inputSchema,
  required final McpToolAnnotations annotations,
}) {
  Map<String, Object?> toJson() => {
    'name': name,
    'description': description,
    'inputSchema': inputSchema,
    'annotations': annotations.toJson(),
  };
}

class const McpToolResult({
  required final String text,
  final bool isError = false,
  final Map<String, Object?>? structuredContent,
  final String? imagePng,
});

class const McpResourceDefinition({
  required final String uri,
  required final String name,
  required final String description,
  required final String mimeType,
}) {
  Map<String, Object> toJson() => {
    'uri': uri,
    'name': name,
    'description': description,
    'mimeType': mimeType,
  };
}

class const McpResourceContent({
  required final String uri,
  required final String mimeType,
  required final String text,
}) {
  Map<String, Object> toJson() => {
    'uri': uri,
    'mimeType': mimeType,
    'text': text,
  };
}

class const McpPromptArgument({
  required final String name,
  required final String description,
  final bool required = false,
}) {
  Map<String, Object> toJson() => {
    'name': name,
    'description': description,
    'required': required,
  };
}

class const McpPromptDefinition({
  required final String name,
  required final String description,
  final List<McpPromptArgument> arguments = const [],
}) {
  Map<String, Object> toJson() => {
    'name': name,
    'description': description,
    if (arguments.isNotEmpty)
      'arguments': arguments.map((arg) => arg.toJson()).toList(),
  };
}

class const McpPromptMessage({
  required final String role,
  required final String text,
}) {
  Map<String, Object> toJson() => {
    'role': role,
    'content': {'type': 'text', 'text': text},
  };
}

class const McpPromptResult({
  required final String description,
  required final List<McpPromptMessage> messages,
}) {
  Map<String, Object> toJson() => {
    'description': description,
    'messages': messages.map((message) => message.toJson()).toList(),
  };
}

/// 单个客户端的会话有效期。同一授权可同时有多个独立会话。
abstract interface class McpToolSession {
  bool get active;

  /// 会话结束时同步通知。返回的函数用于在操作完成时取消订阅。
  void Function() onClose(void Function() listener);
}

/// MCP 业务能力委派接口：将协议传输层与 PagaShell 会话/运维执行解耦。
abstract interface class McpServerDelegate {
  String get serverName;
  String get serverVersion;
  String get instructions;

  /// 撤销本次授权下尚未执行的代码操作，含排队中和等待确认的请求。
  void invalidatePendingCodeRequests();

  List<McpToolDefinition> listTools();

  Future<McpToolResult> callTool(
    String name,
    Map<String, dynamic> arguments, {
    McpToolSession? clientSession,
  });

  List<McpResourceDefinition> listResources();

  Future<McpResourceContent?> readResource(String uri);

  List<McpPromptDefinition> listPrompts();

  Future<McpPromptResult?> getPrompt(
    String name,
    Map<String, String> arguments,
  );
}
