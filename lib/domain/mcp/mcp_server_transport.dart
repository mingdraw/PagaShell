class McpServerException implements Exception {
  const McpServerException(this.message);

  final String message;

  @override
  String toString() => message;
}

class McpToolAnnotations {
  const McpToolAnnotations({
    required this.readOnlyHint,
    required this.destructiveHint,
    required this.idempotentHint,
    required this.openWorldHint,
  });

  final bool readOnlyHint;
  final bool destructiveHint;
  final bool idempotentHint;
  final bool openWorldHint;

  Map<String, Object> toJson() => {
    'readOnlyHint': readOnlyHint,
    'destructiveHint': destructiveHint,
    'idempotentHint': idempotentHint,
    'openWorldHint': openWorldHint,
  };
}

class McpToolDefinition {
  const McpToolDefinition({
    required this.name,
    required this.description,
    required this.inputSchema,
    required this.annotations,
  });

  final String name;
  final String description;
  final Map<String, Object?> inputSchema;
  final McpToolAnnotations annotations;

  Map<String, Object?> toJson() => {
    'name': name,
    'description': description,
    'inputSchema': inputSchema,
    'annotations': annotations.toJson(),
  };
}

class McpToolResult {
  const McpToolResult({
    required this.text,
    this.isError = false,
    this.structuredContent,
  });

  final String text;
  final bool isError;
  final Map<String, Object?>? structuredContent;
}

class McpResourceDefinition {
  const McpResourceDefinition({
    required this.uri,
    required this.name,
    required this.description,
    required this.mimeType,
  });

  final String uri;
  final String name;
  final String description;
  final String mimeType;

  Map<String, Object> toJson() => {
    'uri': uri,
    'name': name,
    'description': description,
    'mimeType': mimeType,
  };
}

class McpResourceContent {
  const McpResourceContent({
    required this.uri,
    required this.mimeType,
    required this.text,
  });

  final String uri;
  final String mimeType;
  final String text;

  Map<String, Object> toJson() => {
    'uri': uri,
    'mimeType': mimeType,
    'text': text,
  };
}

class McpPromptArgument {
  const McpPromptArgument({
    required this.name,
    required this.description,
    this.required = false,
  });

  final String name;
  final String description;
  final bool required;

  Map<String, Object> toJson() => {
    'name': name,
    'description': description,
    'required': required,
  };
}

class McpPromptDefinition {
  const McpPromptDefinition({
    required this.name,
    required this.description,
    this.arguments = const [],
  });

  final String name;
  final String description;
  final List<McpPromptArgument> arguments;

  Map<String, Object> toJson() => {
    'name': name,
    'description': description,
    if (arguments.isNotEmpty)
      'arguments': arguments.map((arg) => arg.toJson()).toList(),
  };
}

class McpPromptMessage {
  const McpPromptMessage({required this.role, required this.text});

  final String role;
  final String text;

  Map<String, Object> toJson() => {
    'role': role,
    'content': {'type': 'text', 'text': text},
  };
}

class McpPromptResult {
  const McpPromptResult({required this.description, required this.messages});

  final String description;
  final List<McpPromptMessage> messages;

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

/// 同一个回环监听器上的一份授权。会话、通知和工具均按授权隔离。
abstract interface class McpServerHandle {
  int get port;
  int get activeSessionCount;
  Stream<int> get activeSessionCountStream;

  void updateToken(String token);
  void notifyToolsListChanged();
  Future<void> close();
}

/// 每个实例只管理一个回环监听器。最后一份授权关闭时释放端口。
abstract interface class McpServerFactory {
  Future<McpServerHandle> start({
    required int port,
    required String token,
    required McpServerDelegate delegate,
  });

  /// 新端口绑定成功后才保存配置。绑定或保存失败时保留原监听。
  Future<void> changePort(int port, Future<void> Function() save);
}

/// 项目只需要共用地址和注册自己的工具，不接触运维令牌或执行器。
abstract interface class ProjectMcpHost {
  String get endpointUrl;
  Future<McpServerHandle> registerProject({
    required String token,
    required McpServerDelegate delegate,
  });
}
