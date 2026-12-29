import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals, mapEquals, setEquals;
import 'package:get/get.dart';

import '../../domain/ai/ai_model.dart';
import '../../domain/mcp/mcp_models.dart';
import '../../domain/repositories/ai_settings_repository.dart';
import '../../domain/vault/secret_store.dart';
import '../../src/serial_queue.dart';
import '../settings/settings_load_error.dart';
import '../settings/src/stored_settings.dart';

class const AiSettingsException(final String message) implements Exception {
  @override
  String toString() => message;
}

class AiSettingsController({
  required final AiSettingsRepository _repository,
  required final SecretStore _secretStore,
}) extends GetxController {
  final state = const AiSettings().obs;
  final isLoaded = false.obs;
  final loadFailed = false.obs;
  final loadError = Rxn<SettingsLoadError>();
  late final Future<void> ready = _load();
  final _writes = SerialQueue();

  @override
  void onInit() {
    super.onInit();
    unawaited(ready);
  }

  Future<void> _load() async {
    try {
      final saved = await _repository.read();
      if (!isClosed) {
        state.value = saved;
        loadError.value = null;
      }
    } on Object catch (error) {
      if (!isClosed) {
        loadFailed.value = true;
        loadError.value = SettingsLoadError.from(error);
      }
    }
    if (!isClosed) isLoaded.value = true;
  }

  Future<void> reload() => _queue(() async {
    try {
      final saved = await _repository.read();
      state.value = saved;
      loadFailed.value = false;
      loadError.value = null;
      await _cleanSecrets();
    } on Object catch (error) {
      if (!isClosed) loadError.value = SettingsLoadError.from(error);
      rethrow;
    }
  }, allowFailedLoad: true);

  Future<void> _queue(
    Future<void> Function() action, {
    bool allowFailedLoad = false,
  }) => _writes.run(() async {
    await ready;
    if (isClosed) return;
    if (loadFailed.value && !allowFailedLoad) {
      throw const AiSettingsException('AI 设置读取失败，请重试');
    }
    try {
      await action();
    } on AiSettingsException {
      rethrow;
    } on Object {
      throw const AiSettingsException('AI 设置保存失败，请重试');
    }
  });

  Future<void> saveModel({
    String? id,
    required String name,
    required AiApiFormat format,
    required String baseUrl,
    required String model,
    String? apiKey,
    GeminiApiKeyHeader? geminiApiKeyHeader,
    List<String>? cachedModels,
    Map<String, int>? cachedInputLimits,
    Map<String, AiAvailableModel>? cachedReasoning,
  }) => _queue(
    () => _saveModel(
      id: id,
      name: name,
      format: format,
      baseUrl: baseUrl,
      model: model,
      apiKey: apiKey,
      geminiApiKeyHeader: geminiApiKeyHeader,
      cachedModels: cachedModels,
      cachedInputLimits: cachedInputLimits,
      cachedReasoning: cachedReasoning,
    ),
  );

  Future<void> saveApi({
    required AiApiFormat format,
    required String baseUrl,
    required String defaultModel,
    String? apiKey,
    GeminiApiKeyHeader? geminiApiKeyHeader,
    List<String>? cachedModels,
    Map<String, int>? cachedInputLimits,
    Map<String, AiAvailableModel>? cachedReasoning,
  }) => _queue(
    () => _saveModel(
      id: state.value.apiConfig?.id,
      name: format.label,
      format: format,
      baseUrl: baseUrl,
      model: defaultModel,
      apiKey: apiKey,
      geminiApiKeyHeader: geminiApiKeyHeader,
      cachedModels: cachedModels,
      cachedInputLimits: cachedInputLimits,
      cachedReasoning: cachedReasoning,
    ),
  );

  Future<void> _saveModel({
    String? id,
    required String name,
    required AiApiFormat format,
    required String baseUrl,
    required String model,
    String? apiKey,
    GeminiApiKeyHeader? geminiApiKeyHeader,
    List<String>? cachedModels,
    Map<String, int>? cachedInputLimits,
    Map<String, AiAvailableModel>? cachedReasoning,
  }) async {
    final old = state.value.models.where((m) => m.id == id).firstOrNull;
    final endpointError = AiModelConfig.validateEndpoint(baseUrl);
    if (endpointError != null) throw AiSettingsException(endpointError);
    final modelId = AiModelConfig.normalizeModelId(format, model);
    if (name.trim().isEmpty || modelId.isEmpty) {
      throw const AiSettingsException('请填写有效的模型配置');
    }
    if (id != null && old == null) throw const AiSettingsException('模型配置已不存在');
    final key = apiKey?.trim() ?? '';
    final replacingKey = key.isNotEmpty;
    if (!replacingKey && !(old?.allowsSavedKey(format, baseUrl) ?? false)) {
      throw const AiSettingsException('请输入 API Key');
    }
    final ref = replacingKey ? 'ai-api-${newSettingsId()}' : old!.secretRef;
    final keyHeader = format == AiApiFormat.gemini
        ? geminiApiKeyHeader ??
              old?.geminiApiKeyHeader ??
              GeminiApiKeyHeader.xGoogApiKey
        : GeminiApiKeyHeader.xGoogApiKey;
    final sameProvider =
        old != null &&
        !replacingKey &&
        old.format == format &&
        old.geminiApiKeyHeader == keyHeader &&
        old.modelsUri == AiModelConfig.modelsEndpoint(baseUrl, format: format);
    final config =
        AiModelConfig(
          id: old?.id ?? newSettingsId(),
          name: name.trim(),
          format: format,
          baseUrl: baseUrl.trim(),
          model: modelId,
          secretRef: ref,
          geminiApiKeyHeader: keyHeader,
        ).withCachedModels(
          cachedModels ?? (sameProvider ? old.cachedModels : const []),
          inputLimits:
              cachedInputLimits ??
              (sameProvider ? old.cachedInputLimits : const {}),
          reasoning:
              cachedReasoning ??
              (sameProvider ? old.cachedReasoning : const {}),
        );
    if (replacingKey) {
      // 先记录新引用再写密文，异常退出后也可以恢复清理。
      await _commit(
        state.value.copyWith(
          pendingSecretDeletes: [...state.value.pendingSecretDeletes, ref],
        ),
      );
    }
    try {
      if (replacingKey) await _secretStore.put(ref, key);
      final current = state.value;
      final models = [...current.models];
      if (old == null) {
        models.add(config);
      } else {
        models[models.indexOf(old)] = config;
      }
      await _commit(
        current.copyWith(
          models: List.unmodifiable(models),
          selectedModelId: current.selectedModel?.id ?? config.id,
          pendingSecretDeletes: [
            ...current.pendingSecretDeletes.where((pending) => pending != ref),
            if (replacingKey && old != null) old.secretRef,
          ],
        ),
      );
    } on Object {
      if (replacingKey) await _cleanSecrets();
      rethrow;
    }
    await _cleanSecrets();
  }

  Future<void> removeModel(String id) => _queue(() async {
    final old = state.value.models.where((m) => m.id == id).firstOrNull;
    if (old == null) return;
    final models = state.value.models.where((m) => m.id != id).toList();
    await _commit(
      state.value.copyWith(
        models: List.unmodifiable(models),
        selectedModelId: state.value.selectedModelId == id
            ? models.firstOrNull?.id
            : null,
        pendingSecretDeletes: [
          ...state.value.pendingSecretDeletes,
          old.secretRef,
        ],
      ),
    );
    await _cleanSecrets();
  });

  Future<void> selectModel(String id) => _queue(() async {
    if (!state.value.models.any((m) => m.id == id)) return;
    await _commit(state.value.copyWith(selectedModelId: id));
  });

  /// 切换当前 API 配置所使用的模型 ID，并保留原有密钥与缓存模型目录。
  Future<void> setActiveModelId(String modelId) => _queue(() async {
    final current = state.value.apiConfig;
    if (current == null) return;
    final normalized = AiModelConfig.normalizeModelId(current.format, modelId);
    if (normalized.isEmpty || current.model == normalized) return;
    final models = [...state.value.models];
    final index = models.indexOf(current);
    if (index < 0) return;
    models[index] = current.withModel(normalized);
    await _commit(state.value.copyWith(models: List.unmodifiable(models)));
  });

  /// 更新指定 API 配置的本地缓存模型列表，避免每次切换重复请求服务商。
  Future<void> updateCachedModels(
    String configId,
    Iterable<String> cachedModels, {
    Map<String, int>? inputLimits,
    Map<String, AiAvailableModel>? reasoning,
    AiModelConfig? source,
  }) => _queue(() async {
    final current = state.value.models;
    final index = current.indexWhere((m) => m.id == configId);
    if (index < 0) return;
    final previous = current[index];
    if (source != null &&
        (source.secretRef != previous.secretRef ||
            source.format != previous.format ||
            source.modelsUri != previous.modelsUri ||
            source.geminiApiKeyHeader != previous.geminiApiKeyHeader)) {
      return;
    }
    final updated = previous.withCachedModels(
      cachedModels,
      inputLimits: inputLimits,
      reasoning: reasoning,
    );
    if (listEquals(previous.cachedModels, updated.cachedModels) &&
        mapEquals(previous.cachedInputLimits, updated.cachedInputLimits) &&
        previous.cachedReasoning.length == updated.cachedReasoning.length &&
        updated.cachedReasoning.values.every((info) {
          final old = previous.cachedReasoning[info.id];
          return old != null &&
              old.supportsVision == info.supportsVision &&
              old.budgetThinking == info.budgetThinking &&
              old.adaptiveThinking == info.adaptiveThinking &&
              (!info.usesThinkingBudget ||
                  old.maxOutputTokens == info.maxOutputTokens) &&
              setEquals(old.efforts, info.efforts);
        })) {
      return;
    }
    final models = [...current]..[index] = updated;
    await _commit(state.value.copyWith(models: List.unmodifiable(models)));
  });

  Future<void> setPanel({bool? visible, double? width}) => _queue(() async {
    await _commit(
      state.value.copyWith(
        panelVisible: visible,
        panelWidth: width?.clamp(300, 640),
      ),
    );
  });

  Future<void> setAgentModes({
    required AiReasoningEffort reasoningEffort,
    required AgentAccessMode accessMode,
  }) => _queue(
    () => _commit(
      state.value.copyWith(
        reasoningEffort: reasoningEffort,
        accessMode: accessMode,
      ),
    ),
  );

  Future<void> setUseSshTerminal(bool enabled) =>
      _queue(() => _commit(state.value.copyWith(useSshTerminal: enabled)));

  Future<void> saveMcpConfig({required McpAccessMode accessMode}) => _queue(
    () => _commit(
      state.value.copyWith(mcp: McpServerConfig(accessMode: accessMode)),
    ),
  );

  Future<void> _commit(AiSettings next) async {
    await _repository.save(next);
    if (!isClosed) state.value = next;
  }

  Future<void> _cleanSecrets() => cleanPendingSecrets(
    _secretStore,
    state.value.pendingSecretDeletes,
    inUse: (ref) => state.value.models.any((model) => model.secretRef == ref),
    save: (refs) => _commit(state.value.copyWith(pendingSecretDeletes: refs)),
  );
}
