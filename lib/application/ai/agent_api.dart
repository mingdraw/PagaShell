part of 'agent_controller.dart';

class _AgentApiState {
  final loadingModels = false.obs;
  final models =
      <(String, String), ({AiAvailableModel info, int? lastLimit})>{}.obs;
  String? scope;
  ({String scope, Future<List<String>> future})? modelsFetch;
  AgentStreamReader? activeStream;
  final unsupportedCompaction = <(String, String)>{};
  final unsupportedOptions = <(String, String), Set<String>>{};
}

extension _AgentApiOperations on AgentController {
  Future<AgentReply> _request(
    AiModelConfig model,
    String key,
    String system,
    List<AgentTurn> turns, {
    AgentCallTrace? trace,
    int? anthropicMaxTokens,
    AiReasoningEffort effort = AiReasoningEffort.auto,
    AiAvailableModel? capabilities,
    String? anthropicScope,
    String? terminalSnapshot,
    List<Map<String, Object>>? projectTools,
    void Function(String text, bool reasoning)? onDelta,
  }) async {
    final scope = _capabilityScope(model);
    final disabled = _api.unsupportedOptions[scope] ?? <String>{};
    var sendReasoning =
        effort != AiReasoningEffort.none &&
        !disabled.contains('reasoning_content');
    final replaying = turns.firstOrNull?.canReplaySummary(model) == true;
    final hints = <String, Object>{};
    if (onDelta != null) {
      final name = model.model.toLowerCase().split('/').last;
      if (sendReasoning &&
          model.format == AiApiFormat.openai &&
          const {
            'api.z.ai',
            'open.bigmodel.cn',
          }.contains(model.endpoint.host) &&
          RegExp(r'^glm-(4\.7|5)([.-]|$)').hasMatch(name)) {
        // Keep GLM's original reasoning across turns on the standard API too.
        hints['thinking'] = const {'type': 'enabled', 'clear_thinking': false};
      }
      if (model.format == AiApiFormat.anthropic &&
          (model.endpoint.host == 'api.anthropic.com' ||
              name.startsWith('claude-'))) {
        hints['cache_control'] = const {'type': 'ephemeral'};
      }
      if ((model.format == AiApiFormat.openai ||
              model.format == AiApiFormat.openaiResponses) &&
          (model.endpoint.host == 'api.openai.com' ||
              name.startsWith('gpt-'))) {
        hints['prompt_cache_key'] = projectTools == null
            ? 'pagashell-agent'
            : 'pagashell-project';
      }
    }
    if (model.format == AiApiFormat.openai &&
        onDelta != null &&
        _connect is AppConnect) {
      hints['stream_options'] = const {'include_usage': true};
    }
    hints.removeWhere((name, _) => disabled.contains(name));
    Map<String, Object> body({bool stream = false}) {
      final payload = AgentApiCodec.request(
        model,
        system,
        turns,
        anthropicMaxTokens: anthropicMaxTokens,
        effort: effort,
        capabilities: capabilities,
        anthropicScope: anthropicScope,
        stream: stream,
        remoteCode: _codeAvailable,
        projectTools: projectTools,
        terminalSnapshot: terminalSnapshot,
        includeChatReasoning: sendReasoning,
      );
      payload.addAll(hints);
      if (!stream) payload.remove('stream_options');
      trace?.request(
        model.requestEndpoint(stream: stream),
        payload,
        stream: stream,
      );
      return payload;
    }

    final endpoint = model.endpoint.toString();
    final headers = _headers(
      model.format,
      key,
      geminiApiKeyHeader: model.geminiApiKeyHeader,
    );
    if (replaying && model.format == AiApiFormat.anthropic) {
      headers['anthropic-beta'] = _compactBeta;
    }
    final geminiScope = model.format == AiApiFormat.gemini
        ? AgentApiCodec.geminiScope(model)
        : null;
    Future<Response<dynamic>> buffered() => _connect
        .post<dynamic>(
          endpoint,
          body(),
          contentType: 'application/json',
          headers: headers,
        )
        .timeout(const Duration(seconds: 120));
    final reader = onDelta != null && _connect is AppConnect
        ? AgentStreamReader()
        : null;
    if (reader != null) _api.activeStream = reader;
    try {
      Future<Response<dynamic>> send() => reader == null
          ? buffered()
          : _connect.httpClient.post<dynamic>(
              model.requestEndpoint(stream: true).toString(),
              body: body(stream: true),
              contentType: 'application/json',
              headers: {
                ...headers,
                'Accept': 'text/event-stream, application/json',
              },
              responseInterceptor: (request, _, raw) async {
                if (reader.cancelled) {
                  await raw.listen((_) {}).cancel();
                  return const Response<dynamic>(statusCode: 499);
                }
                final type = raw.headers
                    .value('content-type')
                    ?.split(';')
                    .first
                    .trim();
                if (type?.toLowerCase() != 'text/event-stream') return null;
                if (raw.statusCode < 200 || raw.statusCode >= 300) {
                  await raw.listen((_) {}).cancel();
                  return Response<dynamic>(statusCode: raw.statusCode);
                }
                return Response<dynamic>(
                  request: request,
                  statusCode: raw.statusCode,
                  bodyBytes: raw,
                  headers: const {'content-type': 'text/event-stream'},
                );
              },
            );
      // Unknown fields are sometimes rejected by otherwise compatible gateways.
      // Retry only a rejected request, never a partial reply or a timed-out POST.
      var streaming = reader != null;
      late Response<dynamic> response;
      while (true) {
        response = await (streaming ? send() : buffered());
        trace?.response(response.statusCode, response.body);
        if (reader?.cancelled == true) break;
        final status = response.statusCode;
        final rejectedRequest = status == 400 || status == 422;
        final error = rejectedRequest
            ? jsonEncode(response.body).toLowerCase()
            : '';
        if (rejectedRequest) {
          final rejected = <String>{
            for (final option in hints.keys)
              if (error.contains(option) ||
                  (option == 'stream_options' &&
                      error.contains('include_usage')))
                option,
            if (sendReasoning &&
                model.format == AiApiFormat.openai &&
                error.contains('reasoning_content') &&
                RegExp(
                  'unsupported|not supported|not permitted|unknown|extra inputs|unrecognized',
                ).hasMatch(error) &&
                turns.any((t) => t.chatReasoning != null))
              'reasoning_content',
          };
          if (rejected.isNotEmpty) {
            hints.removeWhere((name, _) => rejected.contains(name));
            if (rejected.contains('reasoning_content')) {
              sendReasoning = false;
              hints.remove('thinking');
            }
            (_api.unsupportedOptions[scope] ??= {}).addAll(rejected);
            continue;
          }
        }
        // Some gateways expose only the buffered Gemini route.
        if (streaming &&
            (RegExp(r'\bstream(?:ing)?\b').hasMatch(error) ||
                (model.format == AiApiFormat.gemini &&
                    (status == 404 || status == 405 || status == 501)))) {
          streaming = false;
          hints.remove('stream_options');
          continue;
        }
        break;
      }
      if (onDelta != null &&
          const {400, 413, 422}.contains(response.statusCode)) {
        final detail = jsonEncode(response.body);
        if (replaying &&
            RegExp(
              r'compaction|compact-2026|encrypted_content|invalid_encrypted|invalid[_ ]signature',
              caseSensitive: false,
            ).hasMatch(detail)) {
          throw const _ContextRejected(invalidSummary: true);
        }
        if (response.statusCode == 413 ||
            RegExp(
              r'context[_ ](length|window)|too many (input )?tokens|input is too long|prompt (is )?too long|输入.*过长|上下文.*(超|过长)',
              caseSensitive: false,
            ).hasMatch(detail)) {
          throw const _ContextRejected();
        }
      }
      _checkReplyStatus(model, response, anthropicMaxTokens, effort);
      final bytes = response.bodyBytes;
      if (reader != null &&
          bytes != null &&
          response.headers?['content-type'] == 'text/event-stream') {
        return await reader.read(
          model.format,
          bytes,
          responsesScope: AgentApiCodec.responsesScope(model),
          anthropicScope: anthropicScope,
          geminiScope: geminiScope,
          onDelta: (text, reasoning) {
            trace?.delta(text, reasoning);
            onDelta!(text, reasoning);
          },
          onResult: trace == null
              ? null
              : (body) => trace.response(response.statusCode, body),
          onStreamError: trace?.streamError,
        );
      }
      return AgentApiCodec.parse(
        model.format,
        response.body,
        responsesScope: AgentApiCodec.responsesScope(model),
        anthropicScope: anthropicScope,
        geminiScope: geminiScope,
      );
    } finally {
      if (identical(_api.activeStream, reader)) _api.activeStream = null;
    }
  }

  void _checkReplyStatus(
    AiModelConfig model,
    Response<dynamic> response,
    int? anthropicMaxTokens,
    AiReasoningEffort effort,
  ) {
    if (!response.isOk ||
        response.statusCode == null ||
        response.statusCode! < 200 ||
        response.statusCode! >= 300) {
      if (model.format == AiApiFormat.anthropic &&
          anthropicMaxTokens == null &&
          (response.statusCode == 400 || response.statusCode == 422) &&
          jsonEncode(response.body).contains('max_tokens')) {
        throw const AgentApiException('无法读取 Anthropic 模型输出上限，请检查服务商的模型接口');
      }
      if (effort != AiReasoningEffort.auto &&
          (response.statusCode == 400 || response.statusCode == 422) &&
          RegExp(
            r'reasoning|effort|thinking|budget_tokens',
            caseSensitive: false,
          ).hasMatch(jsonEncode(response.body))) {
        throw const AgentApiException('当前模型不支持所选思考强度，请选择自动或其他强度');
      }
      throw AgentApiException(switch (response.statusCode) {
        401 || 403 => 'AI API 认证失败，请检查 API Key',
        429 => 'AI API 请求受限，请稍后重试',
        400 || 404 || 422 => 'AI API 拒绝请求，请检查地址、模型和工具调用支持',
        _ => 'AI API 连接失败，请检查网络或服务状态',
      });
    }
  }

  Map<String, String> _headers(
    AiApiFormat format,
    String key, {
    required GeminiApiKeyHeader geminiApiKeyHeader,
  }) => switch (format) {
    AiApiFormat.anthropic => {
      'x-api-key': key,
      'anthropic-version': '2023-06-01',
    },
    AiApiFormat.gemini
        when geminiApiKeyHeader == GeminiApiKeyHeader.xGoogApiKey =>
      {'x-goog-api-key': key},
    _ => {'Authorization': 'Bearer $key'},
  };

  (String, String) _capabilityScope(AiModelConfig model) =>
      (_providerScope(model), model.model);

  void _rememberModels(AiModelConfig api, Iterable<AiAvailableModel> models) {
    final namespace = _providerScope(api);
    _api.models.value = {
      for (final entry in _api.models.entries)
        if (entry.key.$1 != namespace) entry.key: entry.value,
      for (final model in models)
        (namespace, model.id): (info: model, lastLimit: model.maxOutputTokens),
    };
  }

  Future<Map<String, dynamic>> _getModelData(
    Uri uri,
    AiApiFormat format,
    String key, {
    GeminiApiKeyHeader geminiApiKeyHeader = GeminiApiKeyHeader.xGoogApiKey,
  }) async {
    try {
      final response = await _connect
          .get<dynamic>(
            uri.toString(),
            headers: _headers(
              format,
              key,
              geminiApiKeyHeader: geminiApiKeyHeader,
            ),
          )
          .timeout(const Duration(seconds: 30));
      if (!response.isOk ||
          response.statusCode == null ||
          response.statusCode! < 200 ||
          response.statusCode! >= 300) {
        throw AgentApiException(switch (response.statusCode) {
          401 || 403 => 'AI API 认证失败，请检查 API Key',
          429 => 'AI API 请求受限，请稍后重试',
          _ => '模型列表获取失败，请检查 API 地址或手动填写模型 ID',
        });
      }
      final body = response.body;
      return (body is String ? jsonDecode(body) : body) as Map<String, dynamic>;
    } on AgentApiException {
      rethrow;
    } on Object {
      throw const AgentApiException('模型列表获取失败，请检查 API 地址或手动填写模型 ID');
    }
  }

  /// 读取服务商模型目录；编辑时留空的 Key 从保险库读取。
  Future<List<AiAvailableModel>> _fetchModels({
    required AiApiFormat format,
    required String baseUrl,
    String? apiKey,
    String? modelConfigId,
    GeminiApiKeyHeader? geminiApiKeyHeader,
  }) async {
    final invalid = AiModelConfig.validateEndpoint(baseUrl);
    if (invalid != null) throw AgentApiException(invalid);
    try {
      final enteredKey = apiKey?.trim();
      var key = enteredKey;
      AiModelConfig? saved;
      if (modelConfigId != null) {
        await _settings.ready;
        saved = _settings.state.value.models
            .where((model) => model.id == modelConfigId)
            .firstOrNull;
        if ((key == null || key.isEmpty) &&
            saved != null &&
            saved.allowsSavedKey(format, baseUrl)) {
          key = await _secretStore.read(saved.secretRef);
        }
      }
      if (key == null || key.trim().isEmpty) {
        throw const AgentApiException('请输入 API Key');
      }
      final endpoint = AiModelConfig.modelsEndpoint(baseUrl, format: format);
      final gemini = format == AiApiFormat.gemini;
      final keyHeader =
          geminiApiKeyHeader ??
          saved?.geminiApiKeyHeader ??
          GeminiApiKeyHeader.xGoogApiKey;
      final models = <String, AiAvailableModel>{};
      final cursors = <String>{};
      String? after;
      for (var page = 0; page < 100; page++) {
        final query = {
          if (format == AiApiFormat.anthropic) 'limit': '1000',
          (gemini ? 'pageToken' : 'after_id'): ?after,
        };
        final data = await _getModelData(
          query.isEmpty ? endpoint : endpoint.replace(queryParameters: query),
          format,
          key,
          geminiApiKeyHeader: keyHeader,
        );
        final items = gemini
            ? data['models'] ?? const <Object>[]
            : data['data'];
        if (items is! List) throw const FormatException();
        for (final item in items) {
          if (item is! Map<String, dynamic>) throw const FormatException();
          if (gemini) {
            final methods = item['supportedGenerationMethods'];
            if (methods is List && !methods.contains('generateContent')) {
              continue;
            }
            final id = AiModelConfig.normalizeModelId(
              format,
              item['name'] as String,
            );
            if (id.isEmpty) throw const FormatException();
            final limit = item['outputTokenLimit'];
            models[id] = AiAvailableModel(
              id,
              maxOutputTokens: limit is int && limit > 0 ? limit : null,
              maxInputTokens: _inputLimit(item),
            );
          } else {
            final id = item['id'] as String;
            if (id.trim().isEmpty) throw const FormatException();
            models[id] = _modelInfo(item);
          }
        }
        final cursor = data[gemini ? 'nextPageToken' : 'last_id'];
        final hasMore = gemini
            ? cursor != null && cursor != ''
            : data['has_more'] == true;
        if (!hasMore) {
          // 未保存表单的目录不污染运行配置；替换 Key 后缓存也相互隔离。
          if (!isClosed &&
              saved != null &&
              (enteredKey == null || enteredKey.isEmpty) &&
              saved.format == format &&
              saved.modelsUri == endpoint &&
              (!gemini || saved.geminiApiKeyHeader == keyHeader) &&
              _settings.state.value.models.any(
                (model) => identical(model, saved),
              )) {
            _rememberModels(saved, models.values);
          }
          return models.values.toList()..sort((a, b) => a.id.compareTo(b.id));
        }
        if (cursor is! String || cursor.isEmpty || !cursors.add(cursor)) {
          throw const FormatException();
        }
        after = cursor;
      }
      throw const FormatException();
    } on AgentApiException {
      rethrow;
    } on Object {
      throw const AgentApiException('模型列表获取失败，请检查 API 地址或手动填写模型 ID');
    }
  }

  int? _inputLimit(Map<String, dynamic> data) {
    for (final field in const [
      'inputTokenLimit',
      'max_input_tokens',
      'context_length',
      'context_window',
      'context_window_size',
      'max_context_length',
    ]) {
      final value = data[field];
      final n = value is String ? int.tryParse(value) : value;
      if (n is int && n > 0) return n;
    }
    return null;
  }

  AiAvailableModel _modelInfo(Map<String, dynamic> data) {
    final capabilities = data['capabilities'];
    final effort = capabilities is Map ? capabilities['effort'] : null;
    final thinking = capabilities is Map ? capabilities['thinking'] : null;
    final types = thinking is Map ? thinking['types'] : null;
    bool? supported(Object? item) => item is Map && item['supported'] is bool
        ? item['supported'] as bool
        : null;
    final limit = data['max_tokens'];
    final compact = capabilities is Map ? capabilities['compaction'] : null;
    return AiAvailableModel(
      data['id'] as String,
      maxOutputTokens: limit is int && limit > 0 ? limit : null,
      maxInputTokens: _inputLimit(data),
      supportsCompaction: compact is bool ? compact : supported(compact),
      efforts: effort is Map
          ? {
              if (effort['supported'] != false)
                for (final value in AiReasoningEffort.values.skip(1))
                  if (supported(effort[value.name]) == true) value,
            }
          : null,
      adaptiveThinking: supported(thinking) == false
          ? false
          : types is Map
          ? supported(types['adaptive'])
          : null,
      budgetThinking: supported(thinking) == false
          ? false
          : types is Map
          ? supported(types['enabled'])
          : null,
    );
  }

  Future<int?> _anthropicMaxTokens(
    AiModelConfig model,
    String key, {
    bool cache = true,
  }) async {
    if (model.format != AiApiFormat.anthropic) return null;
    final endpoint = model.modelsUri;
    final scope = _capabilityScope(model);
    final cached = cache ? _api.models[scope]?.lastLimit : null;
    if (cached != null) return cached;
    try {
      final data = await _getModelData(
        endpoint.replace(pathSegments: [...endpoint.pathSegments, model.model]),
        model.format,
        key,
      );
      final info = _modelInfo({...data, 'id': model.model});
      if (cache) {
        // 详情可能晚于并行的目录请求返回，缺失字段不能抹掉已知的输出上限。
        _api.models[scope] = (
          info: info,
          lastLimit: info.maxOutputTokens ?? _api.models[scope]?.lastLimit,
        );
      }
      if (info.maxOutputTokens != null) return info.maxOutputTokens;
    } on AgentApiException catch (error) {
      if (error.message == 'AI API 认证失败，请检查 API Key' ||
          error.message == 'AI API 请求受限，请稍后重试') {
        rethrow;
      }
    }
    // 有些兼容服务仅提供列表，或由服务端默认输出上限；目录失败不阻止手输模型。
    try {
      final models = await fetchModels(
        format: model.format,
        baseUrl: model.baseUrl,
        apiKey: key,
      );
      if (cache) _rememberModels(model, models);
      return models
          .where((item) => item.id == model.model)
          .firstOrNull
          ?.maxOutputTokens;
    } on AgentApiException catch (error) {
      if (error.message == 'AI API 认证失败，请检查 API Key' ||
          error.message == 'AI API 请求受限，请稍后重试') {
        rethrow;
      }
    }
    return cache ? _api.models[scope]?.lastLimit : null;
  }

  Future<void> _testConnection(AiModelConfig model, {String? apiKey}) async {
    try {
      final endpointError = AiModelConfig.validateEndpoint(model.baseUrl);
      if (endpointError != null) throw AgentApiException(endpointError);
      if (AiModelConfig.normalizeModelId(model.format, model.model).isEmpty) {
        throw const AgentApiException('请输入模型 ID');
      }
      var key = apiKey?.trim();
      if (key == null || key.isEmpty) {
        await _settings.ready;
        final saved = _settings.state.value.models
            .where((config) => config.secretRef == model.secretRef)
            .firstOrNull;
        if (saved == null ||
            !saved.allowsSavedKey(model.format, model.baseUrl)) {
          throw const AgentApiException('请输入 API Key');
        }
        key = await _secretStore.read(saved.secretRef);
        if (key == null || key.trim().isEmpty) {
          throw const AgentApiException('API Key 不可用，请在设置中重新保存');
        }
      }
      final limit = await _anthropicMaxTokens(model, key, cache: false);
      await _request(model, key, 'Reply briefly with OK. Do not call tools.', [
        const AgentTurn('user', 'Connection test.'),
      ], anthropicMaxTokens: limit);
    } on AgentApiException {
      rethrow;
    } on Object {
      throw const AgentApiException('AI API 连接失败，请检查网络或服务状态');
    }
  }
}
