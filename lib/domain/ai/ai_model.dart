import '../mcp/mcp_models.dart';

enum AiApiFormat {
  openai,
  openaiResponses,
  anthropic,
  gemini;

  String get label => switch (this) {
    openai => 'OpenAI Chat Completions',
    openaiResponses => 'OpenAI Responses',
    anthropic => 'Anthropic Messages',
    gemini => 'Gemini',
  };
}

enum GeminiApiKeyHeader {
  xGoogApiKey('x-goog-api-key'),
  bearer('Authorization: Bearer');

  const GeminiApiKeyHeader(this.label);
  final String label;
}

enum AiReasoningEffort {
  auto,
  none,
  minimal,
  low,
  medium,
  high,
  xhigh,
  max;

  String get label => switch (this) {
    auto => '自动',
    none => '关闭思考',
    minimal => '极低',
    low => '低',
    medium => '中',
    high => '高',
    xhigh => '极高',
    max => '最高',
  };
}

enum AgentAccessMode {
  requestApproval('请求批准'),
  approveWrites('只读自动'),
  fullAccess('完全访问');

  const AgentAccessMode(this.label);
  final String label;
}

/// 服务商返回的模型能力。仅将名称和输入上限随模型目录缓存。
class AiAvailableModel {
  const AiAvailableModel(
    this.id, {
    this.maxOutputTokens,
    this.maxInputTokens,
    this.supportsCompaction,
    this.efforts,
    this.adaptiveThinking,
    this.budgetThinking,
  });
  final String id;
  final int? maxOutputTokens;
  final int? maxInputTokens;
  final bool? supportsCompaction;
  // null 表示兼容 API 未提供能力信息，空集合表示明确不支持 effort。
  final Set<AiReasoningEffort>? efforts;
  final bool? adaptiveThinking;
  final bool? budgetThinking;

  static Map<String, int> inputLimits(Iterable<AiAvailableModel> models) => {
    for (final model in models)
      if (model.maxInputTokens case final int limit when limit > 0)
        model.id: limit,
  };

  bool get usesThinkingBudget =>
      adaptiveThinking == false && budgetThinking == true;

  List<AiReasoningEffort> reasoningOptions(AiApiFormat format) {
    if (format == AiApiFormat.gemini) return const [AiReasoningEffort.auto];
    final options = format == AiApiFormat.anthropic
        ? [
            AiReasoningEffort.low,
            AiReasoningEffort.medium,
            AiReasoningEffort.high,
            if (!usesThinkingBudget) ...[
              AiReasoningEffort.xhigh,
              AiReasoningEffort.max,
            ],
          ]
        : AiReasoningEffort.values.skip(1);
    return [
      AiReasoningEffort.auto,
      if (usesThinkingBudget) ...[
        if (maxOutputTokens != null && maxOutputTokens! > 1024) ...options,
      ] else
        for (final option in options)
          if (efforts == null || efforts!.contains(option)) option,
    ];
  }
}

/// 仅保存非敏感配置；API Key 经 secretRef 存入 SecretStore。
class AiModelConfig {
  const AiModelConfig({
    required this.id,
    required this.name,
    required this.format,
    required this.baseUrl,
    required this.model,
    required this.secretRef,
    this.geminiApiKeyHeader = GeminiApiKeyHeader.xGoogApiKey,
    this.cachedModels = const [],
    this.cachedInputLimits = const {},
  });

  final String id;
  final String name;
  final AiApiFormat format;
  final String baseUrl;
  final String model;
  final String secretRef;
  final GeminiApiKeyHeader geminiApiKeyHeader;

  /// 最近一次从服务商拉取并缓存的可用模型 ID 列表（仅非敏感名称）。
  final List<String> cachedModels;
  final Map<String, int> cachedInputLimits;

  static List<String> normalizeModelIds(Iterable<String> values) {
    final ids = <String>{for (final value in values) value.trim()}..remove('');
    return List.unmodifiable(ids);
  }

  /// Agent 切换模型，保留当前 API 配置与缓存模型目录。
  AiModelConfig withModel(String value) => _copy(value, cachedModels);

  AiModelConfig withCachedModels(
    Iterable<String> models, {
    Map<String, int>? inputLimits,
  }) {
    final ids = normalizeModelIds(models);
    return _copy(model, ids, _limits(ids, inputLimits ?? cachedInputLimits));
  }

  static Map<String, int> _limits(List<String> ids, Object? raw) => raw is Map
      ? Map.unmodifiable({
          for (final id in ids)
            if (raw[id] case final int limit when limit > 0) id: limit,
        })
      : const {};

  AiModelConfig _copy(
    String model,
    List<String> models, [
    Map<String, int>? limits,
  ]) => AiModelConfig(
    id: id,
    name: name,
    format: format,
    baseUrl: baseUrl,
    model: model,
    secretRef: secretRef,
    geminiApiKeyHeader: geminiApiKeyHeader,
    cachedModels: models,
    cachedInputLimits: limits ?? cachedInputLimits,
  );

  /// 接受服务根地址、带版本的地址或完整接口地址。
  Uri get endpoint => requestEndpoint();

  Uri requestEndpoint({bool stream = false}) => switch (format) {
    AiApiFormat.openai => _endpoint(baseUrl, format, '/chat/completions'),
    AiApiFormat.openaiResponses => _endpoint(baseUrl, format, '/responses'),
    AiApiFormat.anthropic => _endpoint(baseUrl, format, '/messages'),
    AiApiFormat.gemini => _geminiEndpoint(stream),
  };

  Uri _geminiEndpoint(bool stream) {
    final directory = modelsUri;
    final id = normalizeModelId(format, model);
    final method = stream ? 'streamGenerateContent' : 'generateContent';
    return directory.replace(
      pathSegments: [...directory.pathSegments, '$id:$method'],
      queryParameters: stream ? const {'alt': 'sse'} : null,
    );
  }

  Uri get modelsUri => modelsEndpoint(baseUrl, format: format);

  static Uri modelsEndpoint(String baseUrl, {required AiApiFormat format}) =>
      _endpoint(baseUrl, format, '/models');

  static String normalizeModelId(AiApiFormat format, String value) {
    final id = value.trim();
    return format == AiApiFormat.gemini && id.startsWith('models/')
        ? id.substring('models/'.length)
        : id;
  }

  /// Gemini 使用独立的 Key。切换到其他协议或地址时不转发已保存的 Key。
  bool allowsSavedKey(AiApiFormat draftFormat, String draftUrl) {
    if (format != AiApiFormat.gemini && draftFormat != AiApiFormat.gemini) {
      return true;
    }
    return format == draftFormat &&
        validateEndpoint(draftUrl) == null &&
        modelsUri == modelsEndpoint(draftUrl, format: draftFormat);
  }

  static Uri _endpoint(String baseUrl, AiApiFormat format, String suffix) {
    final uri = Uri.parse(baseUrl.trim());
    var path = uri.path.replaceFirst(RegExp(r'/+$'), '');
    if (format == AiApiFormat.gemini) {
      path = path.replaceFirst(
        RegExp(r'/models/[^/]+:(?:generateContent|streamGenerateContent)$'),
        '',
      );
    }
    for (final known in [
      '/chat/completions',
      '/responses',
      '/messages',
      '/models',
    ]) {
      if (path.endsWith(known)) {
        path = path.substring(0, path.length - known.length);
        break;
      }
    }
    final version = format == AiApiFormat.gemini ? '/v1beta' : '/v1';
    return uri.replace(path: '${path.isEmpty ? version : path}$suffix');
  }

  static String? validateEndpoint(String value) {
    final uri = Uri.tryParse(value.trim());
    if (uri == null ||
        !uri.hasAuthority ||
        uri.host.isEmpty ||
        !const ['http', 'https'].contains(uri.scheme) ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      return '请输入有效的 API 地址，不含账号、查询参数或片段';
    }
    // 本机代理允许 HTTP；远程模型的凭据必须经 TLS 传输。
    if (uri.scheme == 'http' &&
        !const ['localhost', '127.0.0.1', '::1'].contains(uri.host)) {
      return '远程 API 地址必须使用 HTTPS';
    }
    return null;
  }

  Map<String, Object> toJson() => {
    'id': id,
    'name': name,
    'format': format.name,
    'baseUrl': baseUrl,
    'model': model,
    'secretRef': secretRef,
    if (format == AiApiFormat.gemini)
      'geminiApiKeyHeader': geminiApiKeyHeader.name,
    if (cachedModels.isNotEmpty) 'cachedModels': cachedModels,
    if (cachedInputLimits.isNotEmpty) 'cachedInputLimits': cachedInputLimits,
  };

  static AiModelConfig? fromJson(Object? value) {
    if (value is! Map<String, dynamic>) return null;
    final format = AiApiFormat.values
        .where((f) => f.name == value['format'])
        .firstOrNull;
    for (final key in ['id', 'name', 'baseUrl', 'model', 'secretRef']) {
      if (value[key] is! String || (value[key] as String).trim().isEmpty) {
        return null;
      }
    }
    if (format == null ||
        validateEndpoint(value['baseUrl'] as String) != null) {
      return null;
    }
    final model = normalizeModelId(format, value['model'] as String);
    if (model.isEmpty) return null;
    final rawCached = value['cachedModels'];
    final cached = rawCached is List
        ? normalizeModelIds(rawCached.whereType<String>())
        : const <String>[];
    return AiModelConfig(
      id: value['id'] as String,
      name: value['name'] as String,
      format: format,
      baseUrl: value['baseUrl'] as String,
      model: model,
      secretRef: value['secretRef'] as String,
      geminiApiKeyHeader:
          GeminiApiKeyHeader.values
              .where((header) => header.name == value['geminiApiKeyHeader'])
              .firstOrNull ??
          GeminiApiKeyHeader.xGoogApiKey,
      cachedModels: cached,
      cachedInputLimits: _limits(cached, value['cachedInputLimits']),
    );
  }
}

class const AiSettings({
  final List<AiModelConfig> models = const [],
  final String? selectedModelId,
  final bool panelVisible = false,
  final double panelWidth = 360,
  final List<String> pendingSecretDeletes = const [],
  final AiReasoningEffort reasoningEffort = AiReasoningEffort.auto,
  final AgentAccessMode accessMode = AgentAccessMode.requestApproval,
  final bool useSshTerminal = true,
  final McpServerConfig mcp = const McpServerConfig(),
}) {
  AiModelConfig? get selectedModel =>
      models.where((m) => m.id == selectedModelId).firstOrNull ??
      models.firstOrNull;

  // 兼容旧多配置存储，直接编辑原先选中的 API，保留其他密钥引用。
  AiModelConfig? get apiConfig => selectedModel;

  AiSettings copyWith({
    List<AiModelConfig>? models,
    String? selectedModelId,
    bool? panelVisible,
    double? panelWidth,
    List<String>? pendingSecretDeletes,
    AiReasoningEffort? reasoningEffort,
    AgentAccessMode? accessMode,
    bool? useSshTerminal,
    McpServerConfig? mcp,
  }) => AiSettings(
    models: models ?? this.models,
    selectedModelId: selectedModelId ?? this.selectedModelId,
    panelVisible: panelVisible ?? this.panelVisible,
    panelWidth: panelWidth ?? this.panelWidth,
    pendingSecretDeletes: pendingSecretDeletes ?? this.pendingSecretDeletes,
    reasoningEffort: reasoningEffort ?? this.reasoningEffort,
    accessMode: accessMode ?? this.accessMode,
    useSshTerminal: useSshTerminal ?? this.useSshTerminal,
    mcp: mcp ?? this.mcp,
  );
}
