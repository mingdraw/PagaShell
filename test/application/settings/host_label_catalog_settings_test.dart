import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/domain/entities/host_label_catalog.dart';
import 'package:pagashell/infrastructure/db/app_database.dart';
import 'package:pagashell/infrastructure/db/drift_settings_repository.dart';

import '../../support/in_memory_settings_repository.dart';

class _FailingSaveSettingsRepository extends InMemorySettingsRepository {
  _FailingSaveSettingsRepository({super.hostLabelCatalog});

  @override
  Future<void> saveHostLabelCatalog(HostLabelCatalog catalog) async {
    throw StateError('disk full');
  }
}

void main() {
  group('SettingsController hostLabelCatalog', () {
    test('启动读取并在增删改色标库与标签库后正确落盘（Drift & InMemory）', () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final repository = DriftSettingsRepository(db);

      final controller = SettingsController(repository: repository);
      await controller.ready;
      expect(controller.hostLabelCatalog.value, const HostLabelCatalog.empty());

      await controller.addCustomHostColor(0xFF14B8A6);
      await controller.ensureHostTagsRegistered(const ['prod', 'gpu']);
      await controller.setHostTagColor('prod', 0xFF14B8A6);
      await controller.renameHostTagInCatalog('gpu', 'cuda');
      await controller.updateCustomHostColor(0xFF14B8A6, 0xFF06B6D4);

      expect(controller.hostLabelCatalog.value.customColors, [0xFF06B6D4]);
      expect(controller.hostLabelCatalog.value.tagColorOf('prod'), 0xFF06B6D4);
      expect(
        controller.hostLabelCatalog.value.tags.map((e) => e.name).toList(),
        ['prod', 'cuda'],
      );

      // 通过新建控制器从同一 Drift 数据库重新加载验证持久化
      final reloaded = SettingsController(repository: repository);
      await reloaded.ready;
      expect(
        reloaded.hostLabelCatalog.value,
        controller.hostLabelCatalog.value,
      );

      // 删除自定义色标自动清理标签引用，删除标签从库中移除
      await reloaded.removeCustomHostColor(0xFF06B6D4);
      expect(reloaded.hostLabelCatalog.value.customColors, isEmpty);
      expect(reloaded.hostLabelCatalog.value.tagColorOf('prod'), isNull);
      await reloaded.removeHostTagFromCatalog('cuda');
      expect(reloaded.hostLabelCatalog.value.tags.map((e) => e.name).toList(), [
        'prod',
      ]);
    });

    test('仓库写入失败时回滚内存状态并向外抛出异常', () async {
      final initial = HostLabelCatalog(
        customColors: const [0xFF14B8A6],
        tags: const [HostTagMeta(name: 'prod', colorValue: 0xFF14B8A6)],
      );
      final repo = _FailingSaveSettingsRepository(hostLabelCatalog: initial);
      final controller = SettingsController(repository: repo);
      await controller.ready;

      await expectLater(
        controller.addCustomHostColor(0xFFEC4899),
        throwsA(isA<StateError>()),
      );
      expect(controller.hostLabelCatalog.value, initial);
    });
  });
}
