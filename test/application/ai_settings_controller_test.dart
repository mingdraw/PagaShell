import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/application/ai/ai_settings_controller.dart';
import 'package:pagashell/application/settings/settings_load_error.dart';
import 'package:pagashell/domain/ai/ai_model.dart';
import 'package:pagashell/infrastructure/db/app_database.dart';
import 'package:pagashell/infrastructure/db/drift_ai_settings_repository.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';

import '../support/in_memory_ai_settings_repository.dart';

class _Store extends InMemorySecretStore {
  bool failDelete = false;
  @override
  Future<void> delete(String ref) async {
    if (failDelete) throw StateError('delete');
    await super.delete(ref);
  }
}

class _CommitFailureRepository extends InMemoryAiSettingsRepository {
  bool failModelCommit = false;
  @override
  Future<void> save(AiSettings settings) async {
    if (failModelCommit &&
        settings.models.isNotEmpty &&
        settings.models.first.secretRef != value.models.first.secretRef) {
      throw StateError('model commit failed');
    }
    await super.save(settings);
  }
}

void main() {
  Future<void> save(
    AiSettingsController controller, {
    String? id,
    String? key = 'test-secret',
    String name = 'Provider',
  }) => controller.saveModel(
    id: id,
    name: name,
    format: AiApiFormat.openai,
    baseUrl: 'https://provider.test/v1',
    model: 'my-model',
    apiKey: key,
  );

  test('模型配置仅含密文引用，空 Key 保留，替换删除旧 Key', () async {
    final repository = InMemoryAiSettingsRepository();
    final store = _Store();
    final controller = AiSettingsController(
      repository: repository,
      secretStore: store,
    );
    await save(controller);
    final first = controller.state.value.selectedModel!;
    expect(jsonEncode(first.toJson()), isNot(contains('test-secret')));
    expect(await store.read(first.secretRef), 'test-secret');
    await save(controller, id: first.id, key: '', name: 'Renamed');
    expect(controller.state.value.selectedModel!.secretRef, first.secretRef);
    await save(controller, id: first.id, key: 'replacement');
    final replaced = controller.state.value.selectedModel!;
    expect(replaced.secretRef, isNot(first.secretRef));
    expect(await store.read(first.secretRef), isNull);
    expect(await store.read(replaced.secretRef), 'replacement');
    await controller.removeModel(first.id);
    expect(controller.state.value.models, isEmpty);
    expect(await store.read(replaced.secretRef), isNull);
  });

  test('模型目录保留各自的输入上限，同名刷新可更新，替换 Key 清空旧数据', () async {
    final controller = AiSettingsController(
      repository: InMemoryAiSettingsRepository(),
      secretStore: _Store(),
    );
    addTearDown(controller.onClose);
    await save(controller);
    final first = controller.state.value.selectedModel!;
    final ids = ['my-model', 'other'];
    await controller.updateCachedModels(
      first.id,
      ids,
      inputLimits: {'my-model': 64000, 'other': 128000, 'missing': 5000},
    );
    await controller.setActiveModelId('other');
    final selected = controller.state.value.selectedModel!;
    expect(selected.cachedInputLimits, {'my-model': 64000, 'other': 128000});
    final restored = AiModelConfig.fromJson(
      jsonDecode(jsonEncode(selected.toJson())),
    );
    expect(restored!.cachedInputLimits, selected.cachedInputLimits);
    await controller.updateCachedModels(
      first.id,
      ids,
      inputLimits: {'my-model': 0, 'other': 160000},
    );
    await save(controller, id: first.id, key: '');
    expect(controller.state.value.selectedModel!.cachedInputLimits, {
      'other': 160000,
    });
    await save(controller, id: first.id, key: 'new-key');
    expect(controller.state.value.selectedModel!.cachedInputLimits, isEmpty);
    expect(AiModelConfig.fromJson(first.toJson())!.cachedInputLimits, isEmpty);
  });

  test('同名模型只刷新思考能力也会保存，旧 Key 的迟到结果被丢弃', () async {
    final controller = AiSettingsController(
      repository: InMemoryAiSettingsRepository(),
      secretStore: _Store(),
    );
    addTearDown(controller.onClose);
    await save(controller);
    final source = controller.state.value.apiConfig!;
    await controller.updateCachedModels(
      source.id,
      ['my-model'],
      inputLimits: {'my-model': 64000},
    );
    Future<void> cache(Set<AiReasoningEffort> levels) =>
        controller.updateCachedModels(
          source.id,
          ['my-model'],
          reasoning: AiAvailableModel.reasoningCache([
            AiAvailableModel('my-model', efforts: levels),
            const AiAvailableModel('removed', efforts: {}),
          ]),
          source: source,
        );
    await cache({AiReasoningEffort.low});
    expect(controller.state.value.apiConfig!.cachedReasoning.keys, [
      'my-model',
    ]);
    await cache({AiReasoningEffort.high});
    final refreshed = controller.state.value.apiConfig!;
    expect(refreshed.catalogModel('my-model').efforts, {
      AiReasoningEffort.high,
    });
    expect(refreshed.catalogModel('my-model').maxInputTokens, 64000);
    final restored = AiModelConfig.fromJson(
      jsonDecode(jsonEncode(refreshed.toJson())),
    )!.catalogModel('my-model');
    expect(restored.maxInputTokens, 64000);
    expect(restored.efforts, {AiReasoningEffort.high});
    await cache({AiReasoningEffort.high});
    expect(controller.state.value.apiConfig, same(refreshed));
    await cache({});
    await save(controller, id: source.id, key: '');
    final sameProvider = controller.state.value.apiConfig!;
    expect(sameProvider.catalogModel('my-model').efforts, isEmpty);
    await save(controller, id: source.id, key: 'rotated-key');
    await cache({AiReasoningEffort.low});
    expect(controller.state.value.apiConfig!.cachedReasoning, isEmpty);
    expect(controller.state.value.apiConfig!.cachedModels, isEmpty);
  });

  test('元数据保存失败保留原模型和密文', () async {
    final repository = InMemoryAiSettingsRepository();
    final store = _Store();
    final controller = AiSettingsController(
      repository: repository,
      secretStore: store,
    );
    await save(controller);
    final old = controller.state.value.selectedModel!;
    repository.failSave = true;
    await expectLater(
      save(controller, id: old.id, key: 'new-secret'),
      throwsA(isA<AiSettingsException>()),
    );
    expect(controller.state.value.selectedModel, same(old));
    expect(await store.read(old.secretRef), 'test-secret');
    repository.failSave = false;
    await save(controller, id: old.id, key: '', name: 'Recovered');
    expect(controller.state.value.selectedModel!.name, 'Recovered');
  });

  test('直接 API 设置沿用旧选中配置，保留其他配置及密钥，默认模型独立保存', () async {
    final repository = InMemoryAiSettingsRepository();
    final store = _Store();
    final controller = AiSettingsController(
      repository: repository,
      secretStore: store,
    );
    addTearDown(controller.onClose);
    await save(controller, name: 'First');
    final first = controller.state.value.apiConfig!;
    await save(controller, name: 'Second', key: 'second-key');
    final second = controller.state.value.models.last;
    await controller.selectModel(second.id);
    await controller.saveApi(
      format: AiApiFormat.openaiResponses,
      baseUrl: 'https://updated.test/v1',
      defaultModel: 'new-default',
      apiKey: '',
    );
    final current = controller.state.value.apiConfig!;
    expect(current.id, second.id);
    expect(current.secretRef, second.secretRef);
    expect(current.model, 'new-default');
    expect(current.format, AiApiFormat.openaiResponses);
    expect(controller.state.value.models.first, same(first));
    expect(await store.read(first.secretRef), 'test-secret');
    expect(await store.read(current.secretRef), 'second-key');
    expect(
      jsonEncode(repository.value.models.map((m) => m.toJson()).toList()),
      isNot(contains('second-key')),
    );
  });

  test('密文删除失败保存待删引用并可恢复清理，不删除仍使用的 Key', () async {
    final repository = InMemoryAiSettingsRepository();
    final store = _Store();
    final controller = AiSettingsController(
      repository: repository,
      secretStore: store,
    );
    await save(controller);
    final old = controller.state.value.selectedModel!;
    store.failDelete = true;
    await controller.removeModel(old.id);
    expect(repository.value.pendingSecretDeletes, [old.secretRef]);
    expect(await store.read(old.secretRef), 'test-secret');
    store.failDelete = false;
    await controller.reload();
    expect(await store.read(old.secretRef), isNull);
    expect(repository.value.pendingSecretDeletes, isEmpty);
  });

  test('新密钥写入后模型提交与回滚删除同时失败，重建控制器后仍可清理', () async {
    final repository = _CommitFailureRepository();
    final store = _Store();
    final controller = AiSettingsController(
      repository: repository,
      secretStore: store,
    );
    await save(controller);
    final old = controller.state.value.selectedModel!;
    repository.failModelCommit = true;
    store.failDelete = true;
    await expectLater(
      save(controller, id: old.id, key: 'new-secret'),
      throwsA(isA<AiSettingsException>()),
    );
    expect(repository.value.selectedModel!.secretRef, old.secretRef);
    final abandonedRef = repository.value.pendingSecretDeletes.single;
    expect(abandonedRef, isNot(old.secretRef));
    expect(await store.read(abandonedRef), 'new-secret');
    final restarted = AiSettingsController(
      repository: repository,
      secretStore: store,
    );
    await restarted.ready;
    store.failDelete = false;
    await restarted.reload();
    expect(await store.read(abandonedRef), isNull);
    expect(await store.read(old.secretRef), 'test-secret');
    expect(repository.value.pendingSecretDeletes, isEmpty);
  });

  test('SSH 执行方式、模型选择、面板显隐宽度并发提交不丢失', () async {
    final repository = InMemoryAiSettingsRepository();
    final controller = AiSettingsController(
      repository: repository,
      secretStore: _Store(),
    );
    await save(controller);
    await save(controller, name: 'Second');
    final id = controller.state.value.models.last.id;
    await Future.wait([
      controller.selectModel(id),
      controller.setUseSshTerminal(false),
      controller.setPanel(visible: true),
      controller.setPanel(width: 999),
      controller.setAgentModes(
        reasoningEffort: AiReasoningEffort.high,
        accessMode: AgentAccessMode.fullAccess,
      ),
    ]);
    expect(repository.value.selectedModel?.id, id);
    expect(repository.value.panelVisible, isTrue);
    expect(repository.value.panelWidth, 640);
    expect(repository.value.useSshTerminal, isFalse);
    expect(repository.value.reasoningEffort, AiReasoningEffort.high);
    expect(repository.value.accessMode, AgentAccessMode.fullAccess);
    await controller.removeModel(id);
    expect(repository.value.selectedModel?.name, 'Provider');
    expect(repository.value.useSshTerminal, isFalse);
    repository.failSave = true;
    await expectLater(
      controller.setUseSshTerminal(true),
      throwsA(isA<AiSettingsException>()),
    );
    expect(controller.state.value.useSshTerminal, isFalse);
  });

  test('读取失败阻止默认配置覆盖，记录脱敏失败原因，重试后清除并可继续保存', () async {
    final repository = InMemoryAiSettingsRepository()..failRead = true;
    final controller = AiSettingsController(
      repository: repository,
      secretStore: _Store(),
    );
    await controller.ready;
    expect(controller.loadFailed.value, isTrue);
    expect(controller.loadError.value?.key, '内部错误（@type）');
    await expectLater(save(controller), throwsA(isA<AiSettingsException>()));
    expect(repository.value.models, isEmpty);
    repository.failRead = false;
    await controller.reload();
    expect(controller.loadFailed.value, isFalse);
    expect(controller.loadError.value, isNull);
    await save(controller);
    expect(repository.value.models, hasLength(1));
  });

  test('SettingsLoadError 正确分类常见数据库异常且不泄露路径与敏感信息', () {
    expect(
      SettingsLoadError.from(const FormatException('raw secret')).key,
      '本地配置格式无效',
    );
    expect(
      SettingsLoadError.from(
        StateError('SqliteException(5): database is locked'),
      ).key,
      '本地数据库正被占用',
    );
    expect(
      SettingsLoadError.from(
        StateError(
          r'SqliteException(14): unable to open database file C:\Users\alice\Documents\pagashell.sqlite',
        ),
      ).key,
      '无法打开本地数据库文件',
    );
    final code = SettingsLoadError.from(
      StateError('SqliteException(1): duplicate column name: rdp_domain'),
    );
    expect(code.key, '本地数据库错误（SQLite @code）');
    expect(code.params, {'code': '1'});
    expect(
      SettingsLoadError.from(
        ArgumentError('Failed to load dynamic library sqlite3.dll'),
      ).key,
      '本地 SQLite 运行库不可用',
    );
  });

  test('设置关闭 SQLite 再打开后恢复，API Key 不出现在数据库内容中', () async {
    final directory = await Directory.systemTemp.createTemp('pagashell-ai-');
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/settings.sqlite');
    final db = AppDatabase.forTesting(NativeDatabase(file));
    final controller = AiSettingsController(
      repository: DriftAiSettingsRepository(db),
      secretStore: _Store(),
    );
    await save(controller);
    await controller.setPanel(visible: true, width: 430);
    await controller.updateCachedModels(
      controller.state.value.apiConfig!.id,
      ['my-model', 'fixed', 'legacy', 'unknown'],
      inputLimits: {'my-model': 128000},
      reasoning: AiAvailableModel.reasoningCache(const [
        AiAvailableModel(
          'my-model',
          efforts: {AiReasoningEffort.high, AiReasoningEffort.xhigh},
        ),
        AiAvailableModel('fixed', efforts: {}),
        AiAvailableModel(
          'legacy',
          adaptiveThinking: false,
          budgetThinking: true,
          maxOutputTokens: 16000,
        ),
        AiAvailableModel('unknown'),
      ]),
    );
    await controller.setAgentModes(
      reasoningEffort: AiReasoningEffort.xhigh,
      accessMode: AgentAccessMode.fullAccess,
    );
    final rows = await db.select(db.appSettings).get();
    expect(rows.single.value, isNot(contains('test-secret')));
    await db.close();
    final reopened = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(reopened.close);
    final saved = await DriftAiSettingsRepository(reopened).read();
    expect(saved.selectedModel!.model, 'my-model');
    final model = saved.selectedModel!;
    expect(model.catalogModel('my-model').maxInputTokens, 128000);
    expect(model.catalogModel('my-model').reasoningOptions(model.format), [
      AiReasoningEffort.auto,
      AiReasoningEffort.high,
      AiReasoningEffort.xhigh,
    ]);
    expect(model.catalogModel('fixed').efforts, isEmpty);
    expect(model.catalogModel('unknown').efforts, isNull);
    expect(model.catalogModel('legacy').usesThinkingBudget, isTrue);
    expect(model.catalogModel('legacy').maxOutputTokens, 16000);
    expect(saved.panelVisible, isTrue);
    expect(saved.panelWidth, 430);
    expect(saved.reasoningEffort, AiReasoningEffort.xhigh);
    expect(saved.accessMode, AgentAccessMode.fullAccess);
  });

  test('旧配置和无效模式回退为自动思考与请求批准', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    for (final modes in [
      <String, Object?>{},
      {'reasoningEffort': 'unknown', 'accessMode': 'unrestricted'},
    ]) {
      await db
          .into(db.appSettings)
          .insertOnConflictUpdate(
            AppSettingsCompanion.insert(
              key: DriftAiSettingsRepository.settingsKey,
              value: jsonEncode({'models': <Object?>[], ...modes}),
            ),
          );
      final saved = await DriftAiSettingsRepository(db).read();
      expect(saved.reasoningEffort, AiReasoningEffort.auto);
      expect(saved.accessMode, AgentAccessMode.requestApproval);
    }
  });

  test('旧版多模型配置按原顺序读取，拒绝非相邻的重复 ID', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final repo = DriftAiSettingsRepository(db);
    final models = [
      for (final id in ['z', 'b', 'a'])
        AiModelConfig(
          id: id,
          name: id,
          model: id,
          format: AiApiFormat.openai,
          baseUrl: 'https://example.test',
          secretRef: 'ref-$id',
        ),
    ];
    await repo.save(AiSettings(models: models));
    final saved = await repo.read();
    expect(saved.models.map((model) => model.id), ['z', 'b', 'a']);
    expect(saved.apiConfig!.id, 'z');
    await repo.save(AiSettings(models: [...models, models.first]));
    await expectLater(repo.read(), throwsFormatException);
  });

  test('损坏 AI 配置读取报错并保留原文', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    await db
        .into(db.appSettings)
        .insertOnConflictUpdate(
          AppSettingsCompanion.insert(key: 'ai_settings', value: '{broken'),
        );
    await expectLater(
      DriftAiSettingsRepository(db).read(),
      throwsFormatException,
    );
    expect((await db.select(db.appSettings).get()).single.value, '{broken');
  });

  test('协议正确规范根地址、版本、路径前缀和完整接口及模型列表地址', () {
    AiModelConfig config(AiApiFormat format, String url) => AiModelConfig(
      id: 'm',
      name: 'm',
      format: format,
      baseUrl: url,
      model: 'm',
      secretRef: 'ref',
    );
    for (final format in AiApiFormat.values) {
      final suffix = switch (format) {
        AiApiFormat.openai => '/chat/completions',
        AiApiFormat.openaiResponses => '/responses',
        AiApiFormat.anthropic => '/messages',
        AiApiFormat.gemini => '/models/m:generateContent',
      };
      final defaultVersion = format == AiApiFormat.gemini ? 'v1beta' : 'v1';
      expect(
        config(format, 'https://p.test').endpoint.toString(),
        'https://p.test/$defaultVersion$suffix',
      );
      expect(
        config(format, 'https://p.test/v1/').endpoint.toString(),
        'https://p.test/v1$suffix',
      );
      expect(
        config(format, 'https://p.test/custom/v1$suffix/').endpoint.toString(),
        'https://p.test/custom/v1$suffix',
      );
      expect(
        AiModelConfig.modelsEndpoint(
          'https://p.test/custom/v1$suffix/',
          format: format,
        ).toString(),
        'https://p.test/custom/v1/models',
      );
      for (final oldSuffix in [
        '/messages',
        '/chat/completions',
        '/responses',
      ]) {
        expect(
          config(
            format,
            'https://p.test/custom/v1$oldSuffix',
          ).endpoint.toString(),
          'https://p.test/custom/v1$suffix',
        );
      }
    }
    final gateway = config(
      AiApiFormat.gemini,
      'https://p.test/gemini/v1beta/models/previous:streamGenerateContent/',
    ).withModel('models/shared-model:free');
    expect(
      gateway.endpoint.toString(),
      'https://p.test/gemini/v1beta/models/shared-model:free:generateContent',
    );
    expect(
      gateway.requestEndpoint(stream: true).toString(),
      'https://p.test/gemini/v1beta/models/shared-model:free:streamGenerateContent?alt=sse',
    );
    expect(AiModelConfig.validateEndpoint('http://localhost:3000/v1'), isNull);
    for (final url in [
      'file:///tmp/key',
      'https://user:pass@p.test',
      'https://p.test/v1?key=secret',
      'http://remote.test',
      '',
    ]) {
      expect(AiModelConfig.validateEndpoint(url), isNotNull);
    }
  });

  test('存量最大输出配置可读取但不再保存，Responses 协议可往返', () {
    for (final format in AiApiFormat.values) {
      final model = AiModelConfig.fromJson({
        'id': 'old',
        'name': 'old',
        'format': format.name,
        'baseUrl': 'https://p.test/v1',
        'model': 'custom-model',
        'secretRef': 'ref',
        'maxTokens': 1024,
      });
      expect(model, isNotNull);
      expect(model!.format, format);
      expect(model.toJson(), isNot(contains('maxTokens')));
      expect(AiModelConfig.fromJson(model.toJson())!.format, format);
    }
  });

  test('Gemini 兼容网关保存鉴权方式，切换服务时不复用旧 Key', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final repo = DriftAiSettingsRepository(db);
    final controller = AiSettingsController(
      repository: repo,
      secretStore: _Store(),
    );
    addTearDown(controller.onClose);
    await controller.saveApi(
      format: AiApiFormat.openai,
      baseUrl: 'https://old.test/v1',
      defaultModel: 'old-model',
      apiKey: 'old-key',
    );
    Future<void> saveGemini(String url, {String? key}) => controller.saveApi(
      format: AiApiFormat.gemini,
      baseUrl: url,
      defaultModel: 'models/relay-model',
      apiKey: key,
      geminiApiKeyHeader: GeminiApiKeyHeader.bearer,
    );
    const url = 'https://relay.test/gemini/v1beta';
    await expectLater(saveGemini(url), throwsA(isA<AiSettingsException>()));
    await saveGemini(url, key: 'relay-key');
    final stored = (await repo.read()).apiConfig!;
    expect(stored.format, AiApiFormat.gemini);
    expect(stored.model, 'relay-model');
    expect(stored.geminiApiKeyHeader, GeminiApiKeyHeader.bearer);
    expect(stored.toJson().values, isNot(contains('relay-key')));
    await saveGemini('$url/models');
    expect((await repo.read()).apiConfig!.secretRef, stored.secretRef);
    await expectLater(
      saveGemini('https://other.test/v1beta'),
      throwsA(isA<AiSettingsException>()),
    );
  });

  test('缓存模型列表可持久往返，切换模型保留缓存，更换服务商清空旧缓存', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final repo = DriftAiSettingsRepository(db);
    final store = _Store();
    final controller = AiSettingsController(
      repository: repo,
      secretStore: store,
    );
    addTearDown(controller.onClose);

    await controller.saveApi(
      format: AiApiFormat.openai,
      baseUrl: 'https://provider.test/v1',
      defaultModel: 'model-a',
      apiKey: 'secret-1',
      cachedModels: const ['model-a', 'model-b', 'model-a'],
    );
    expect(controller.state.value.apiConfig!.cachedModels, const [
      'model-a',
      'model-b',
    ]);

    await controller.setActiveModelId('model-b');
    expect(controller.state.value.apiConfig!.model, 'model-b');
    expect(controller.state.value.apiConfig!.cachedModels, const [
      'model-a',
      'model-b',
    ]);

    await controller.updateCachedModels(
      controller.state.value.apiConfig!.id,
      const ['model-b', 'model-c'],
    );
    final reloaded = await repo.read();
    expect(reloaded.apiConfig!.model, 'model-b');
    expect(reloaded.apiConfig!.cachedModels, const ['model-b', 'model-c']);
    final before = controller.state.value;
    await controller.updateCachedModels(before.apiConfig!.id, const [
      ' model-b ',
      '',
      'model-c',
      'model-b',
    ]);
    expect(controller.state.value, same(before));

    // 仅更换服务商地址且未传入新列表时清空旧服务商的缓存。
    await controller.saveApi(
      format: AiApiFormat.openai,
      baseUrl: 'https://another.test/v1',
      defaultModel: 'other-model',
    );
    expect(controller.state.value.apiConfig!.cachedModels, isEmpty);
  });
}
