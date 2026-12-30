part of 'agent_controller.dart';

class _AgentApiState {
  final loadingModels = false.obs;
  final models = <(String, String), AiAvailableModel>{}.obs;
  String? scope;
  ({String scope, Future<List<String>> future})? modelsFetch;
  AgentStreamReader? activeStream;
  final unsupportedCompaction = <(String, String)>{};
  final unsupportedOptions = <(String, String), Set<String>>{};
  // Transport acceptance only. It must never override a text-only catalog.
  final acceptedDesktopImages = <(String, String)>{};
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
    Map<AgentTurn, _DesktopImage> observations = const {},
    _DesktopTask? desktopTask,
    List<Map<String, Object>>? projectTools,
    void Function(String text, bool reasoning)? onDelta,
  }) async {
    final guards = <DesktopCheck>[];
    if (desktopTask != null) {
      turns = desktopTask.forModel(turns, observations, guards);
      turns = desktopTask.withReadings(turns, observations);
    }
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
    void checkSharing() {
      if ((observations.isNotEmpty || guards.isNotEmpty) &&
          (!_desktopAvailable ||
              !_sameDesktopModel(model) ||
              guards.any((check) => !check()) ||
              observations.values.any((o) => !o.allowed()))) {
        throw const AgentApiException('桌面共享已停止，请重新查看目标会话');
      }
    }

    Map<String, Object> body({required bool stream}) {
      checkSharing();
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
        desktop: _desktopAvailable && onDelta != null,
        desktopOnly: _desktopOnly && onDelta != null,
        singleDesktop: _tools.activeTargets.length == 1,
        desktopImages: observations.map(
          (turn, observation) => MapEntry(turn, observation.data),
        ),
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
    final reader = onDelta != null && _connect is AppConnect
        ? AgentStreamReader()
        : null;
    if (reader != null) _api.activeStream = reader;
    try {
      Future<Response<dynamic>> send(bool stream) async {
        final payload = body(stream: stream);
        final Object data = observations.isNotEmpty && _connect is AppConnect
            ? await encodeDesktopPayload(payload)
            : payload;
        checkSharing();
        if (!stream || reader == null) {
          return _connect
              .post<dynamic>(
                endpoint,
                data,
                contentType: 'application/json',
                headers: headers,
              )
              .timeout(const Duration(seconds: 120));
        }
        return _connect.httpClient.post<dynamic>(
          model.requestEndpoint(stream: true).toString(),
          body: data,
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
      }

      // Unknown fields are sometimes rejected by otherwise compatible gateways.
      // Retry only a rejected request, never a partial reply or a timed-out POST.
      var streaming = reader != null;
      late Response<dynamic> response;
      while (true) {
        response = await send(streaming);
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
      if (observations.isNotEmpty &&
          (response.statusCode == 415 ||
              (const {400, 422}.contains(response.statusCode) &&
                  RegExp(
                    r'image|vision|multimodal|inline[_ ]?data|图片|图像|多模态',
                    caseSensitive: false,
                  ).hasMatch(jsonEncode(response.body))))) {
        throw AgentController._imageRejected;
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

  void _rememberModels(
    AiModelConfig api,
    Map<String, AiAvailableModel> models,
  ) {
    final namespace = _providerScope(api);
    // An ID-only refresh must not erase known restrictions for this account.
    // Explicit empty effort lists still override previous capabilities.
    models.updateAll((id, info) {
      final previous = _api.models[(namespace, id)] ?? api.cachedReasoning[id];
      if (previous != null) return info.withFallback(previous);
      if (info.maxInputTokens == null &&
          api.cachedInputLimits.containsKey(id)) {
        return info.withFallback(api.catalogModel(id));
      }
      return info;
    });
    _api.models.value = {
      for (final entry in _api.models.entries)
        if (entry.key.$1 != namespace) entry.key: entry.value,
      for (final model in models.values) (namespace, model.id): model,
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
          }
          final id = AiModelConfig.normalizeModelId(
            format,
            item[gemini ? 'name' : 'id'] as String,
          );
          if (id.isEmpty) throw const FormatException();
          models[id] = _modelInfo(id, item, format).withFallback(models[id]);
        }
        final cursor = data[gemini ? 'nextPageToken' : 'last_id'];
        final hasMore = gemini
            ? cursor != null && cursor != ''
            : data['has_more'] == true;
        if (!hasMore) {
          // 未保存表单的目录不污染运行配置；替换 Key 后缓存也相互隔离。
          if (models.isNotEmpty &&
              !isClosed &&
              saved != null &&
              (enteredKey == null || enteredKey.isEmpty) &&
              saved.format == format &&
              saved.modelsUri == endpoint &&
              (!gemini || saved.geminiApiKeyHeader == keyHeader) &&
              _settings.state.value.models.any(
                (model) => identical(model, saved),
              )) {
            _rememberModels(saved, models);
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

  AiAvailableModel _modelInfo(
    String id,
    Map<String, dynamic> data,
    AiApiFormat format,
  ) {
    final capabilities = data['capabilities'];
    final thinking =
        (capabilities is Map ? capabilities['thinking'] : null) ??
        data['thinking'];
    final types = thinking is Map ? thinking['types'] : null;
    final limit =
        data['max_tokens'] ??
        data['outputTokenLimit'] ??
        data['max_output_tokens'];
    final compact = capabilities is Map ? capabilities['compaction'] : null;
    final disabled = _supported(thinking) == false;
    final parameters = data['supported_parameters'];
    bool? messagesType(String type) {
      if (format != AiApiFormat.anthropic) return null;
      if (disabled) return false;
      return types is Map ? _supported(types[type]) : null;
    }

    // Only Chat uses thinking as an on/off switch. Messages uses the
    // similarly named thinking.types for a token budget.
    final toggle =
        format == AiApiFormat.openai &&
        ((types is Map &&
                _supported(types['enabled']) == true &&
                _supported(types['disabled']) == true) ||
            (parameters is List &&
                parameters.contains('thinking') &&
                !parameters.contains('reasoning') &&
                !parameters.contains('reasoning_effort')));
    return AiAvailableModel(
      id,
      maxOutputTokens: limit is int && limit > 0 ? limit : null,
      maxInputTokens: _inputLimit(data),
      supportsCompaction: _supported(compact),
      supportsVision: _imageInput(data),
      efforts:
          _readEfforts(data) ??
          (disabled
              ? const {}
              : toggle
              ? const {AiReasoningEffort.none, AiReasoningEffort.enabled}
              : null),
      adaptiveThinking: messagesType('adaptive'),
      budgetThinking: messagesType('enabled'),
    );
  }

  bool? _supported(Object? value) => switch (value) {
    final bool flag => flag,
    {'supported': final bool flag} => flag,
    _ => null,
  };

  // Only input modalities are authoritative. An image generation endpoint
  // may produce images while accepting text alone.
  bool? _imageInput(Map<String, dynamic> data) {
    final capabilities = data['capabilities'];
    final architecture = data['architecture'];
    final sources = [
      data,
      if (capabilities is Map) capabilities,
      if (architecture is Map) architecture,
    ];
    for (final source in sources) {
      for (final key in const [
        'supports_image_input',
        'supportsImageInput',
        'image_input',
        'supports_vision',
        'supportsVision',
        'vision',
      ]) {
        if (_supported(source[key]) case final flag?) return flag;
      }
    }
    bool? inputs(Object? raw) {
      if (raw is Map) return _supported(raw['image']);
      if (raw is! List) return null;
      final types = raw
          .whereType<String>()
          .map((v) => v.trim().toLowerCase())
          .toSet();
      const images = {'image', 'images', 'vision', 'image_url', 'input_image'};
      const others = {'text', 'audio', 'video', 'file', 'input_text'};
      if (types.any(images.contains)) return true;
      return types.isNotEmpty &&
              raw.every((item) => item is String) &&
              types.every(others.contains)
          ? false
          : null;
    }

    for (final source in sources) {
      final modalities = source['modalities'];
      final supported =
          inputs(source['input_modalities']) ??
          inputs(source['inputModalities']) ??
          (modalities is Map ? inputs(modalities['input']) : null);
      if (supported != null) return supported;
      // An undirected list cannot reliably rule out image input.
      if (inputs(modalities) == true) return true;
    }
    if (architecture is Map && architecture['modality'] is String) {
      final parts = (architecture['modality'] as String).split('->');
      if (parts.length == 2) return inputs(parts.first.split('+'));
    }
    return capabilities is List && inputs(capabilities) == true ? true : null;
  }

  // Gateways expose either an enum, a list of {effort: ...} objects, or
  // Anthropic-style capability flags. A missing list differs from an empty one.
  Set<AiReasoningEffort>? _readEfforts(Map<String, dynamic> data) {
    Set<AiReasoningEffort>? parse(Object? raw) {
      if (raw == null) return null;
      if (_supported(raw) == false) return const {};
      if (raw is Map) {
        for (final key in const [
          'levels',
          'supported_levels',
          'supported_efforts',
          'efforts',
          'values',
          'enum',
          'supported',
          'effort',
        ]) {
          final nested = raw[key];
          if (nested is List || nested is Map) {
            final parsed = parse(nested);
            if (parsed != null) return parsed;
          }
        }
        final flags = {
          for (final effort in AiReasoningEffort.values.skip(1))
            effort: ?_supported(raw[effort.name]),
        };
        if (flags.isEmpty) return null;
        return Set.unmodifiable(flags.keys.where((key) => flags[key]!));
      }
      if (raw is! List) return null;
      final names = <String>{};
      for (final item in raw) {
        final value = item is Map
            ? item['effort'] ?? item['level'] ?? item['value']
            : item;
        if (value is String && _supported(item) != false) {
          names.add(switch (value.trim().toLowerCase()) {
            'off' || 'disabled' => 'none',
            'on' => 'enabled',
            final name => name,
          });
        }
      }
      return Set.unmodifiable(
        AiReasoningEffort.values
            .skip(1)
            .where((effort) => names.contains(effort.name)),
      );
    }

    for (final source in [data['capabilities'], data]) {
      if (source is! Map) continue;
      for (final field in const [
        'supported_reasoning_efforts',
        'supportedReasoningEfforts',
        'supported_reasoning_levels',
        'supportedReasoningLevels',
        'reasoning_levels',
        'reasoningLevels',
        'reasoning_efforts',
        'reasoningEfforts',
        'reasoning_effort',
        'reasoningEffort',
        'supported_thinking_levels',
        'supportedThinkingLevels',
        'thinkingLevels',
        'thinking_levels',
        'efforts',
        'effort',
        'reasoning',
        'thinking',
      ]) {
        final result = parse(source[field]);
        if (result != null) return result;
      }
      if (source['supports_reasoning'] == false ||
          source['supportsReasoning'] == false ||
          source['supports_thinking'] == false ||
          source['supportsThinking'] == false) {
        return const {};
      }
    }
    final parameters = data['supported_parameters'];
    if (parameters is List &&
        !parameters.any(
          const {
            'reasoning',
            'reasoning_effort',
            'thinking',
            'thinking_level',
          }.contains,
        )) {
      return const {};
    }
    return null;
  }

  Future<int?> _anthropicMaxTokens(
    AiModelConfig model,
    String key, {
    bool cache = true,
  }) async {
    if (model.format != AiApiFormat.anthropic) return null;
    final endpoint = model.modelsUri;
    final scope = _capabilityScope(model);
    final cached = cache ? _modelCapabilities(model).maxOutputTokens : null;
    if (cached != null) return cached;
    try {
      final data = await _getModelData(
        endpoint.replace(pathSegments: [...endpoint.pathSegments, model.model]),
        model.format,
        key,
      );
      final info = _modelInfo(model.model, data, model.format);
      if (cache) {
        // 迟到的详情可能只有输出上限，不应抹掉目录中声明的思考档位。
        _api.models[scope] = info.withFallback(_modelCapabilities(model));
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
      final info = models.where((item) => item.id == model.model).firstOrNull;
      if (!cache) return info?.maxOutputTokens;
      if (info != null) {
        _api.models[scope] = info.withFallback(_modelCapabilities(model));
      }
    } on AgentApiException catch (error) {
      if (error.message == 'AI API 认证失败，请检查 API Key' ||
          error.message == 'AI API 请求受限，请稍后重试') {
        rethrow;
      }
    }
    return cache ? _modelCapabilities(model).maxOutputTokens : null;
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
