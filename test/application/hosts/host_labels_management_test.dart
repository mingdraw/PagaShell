import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/host_label_catalog.dart';
import 'package:pagashell/infrastructure/db/in_memory_folder_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_tree_repository.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';

void main() {
  late InMemoryHostRepository hostRepo;
  late InMemorySecretStore secretStore;
  late HostController controller;

  setUp(() {
    hostRepo = InMemoryHostRepository();
    secretStore = InMemorySecretStore();
    controller = HostController(
      repository: hostRepo,
      secretStore: secretStore,
      treeRepository: InMemoryHostTreeRepository(
        folders: InMemoryFolderRepository(),
        hosts: hostRepo,
      ),
    );
    controller.onInit();
  });

  tearDown(() => controller.onClose());

  test('统计标签使用计数、汇总全库已知标签与正在使用的色标集合', () async {
    await controller.save(
      const Host(
        id: 'h1',
        name: 'web-1',
        hostname: '10.0.0.1',
        tags: ['prod', 'aliyun'],
        colorValue: 0xFFDC2626,
      ),
    );
    await controller.save(
      const Host(
        id: 'h2',
        name: 'db-1',
        hostname: '10.0.0.2',
        tags: ['prod', 'prod'],
        colorValue: 0x1214B8A6,
      ),
    );
    await pumpEventQueue();

    expect(controller.tagUsageCounts(), {'prod': 2, 'aliyun': 1});
    expect(controller.usedColorValues(), {0xFFDC2626, 0xFF14B8A6});

    final catalog = HostLabelCatalog(
      tags: const [
        HostTagMeta(name: 'staging', colorValue: 0xFFEA580C),
        HostTagMeta(name: 'prod', colorValue: 0xFFDC2626),
      ],
    );
    expect(controller.knownTags(catalog), ['staging', 'prod', 'aliyun']);
  });

  test('全库重命名标签（支持合并去重并保序）与全库删除标签不触碰凭据', () async {
    await controller.save(
      const Host(
        id: 'h1',
        name: 'web-1',
        hostname: '10.0.0.1',
        tags: ['prd', 'aliyun', 'prod'],
      ),
    );
    await controller.savePassword('h1', 'keep-secret-1');
    await controller.save(
      const Host(
        id: 'h2',
        name: 'web-2',
        hostname: '10.0.0.2',
        tags: ['prd', 'k8s'],
      ),
    );
    await controller.save(
      const Host(id: 'h3', name: 'web-3', hostname: '10.0.0.3', tags: ['dev']),
    );

    final renamedCount = await controller.renameTagAcrossHosts('prd', 'prod');
    expect(renamedCount, 2);
    expect((await controller.findSaved('h1'))!.tags, ['prod', 'aliyun']);
    expect((await controller.findSaved('h2'))!.tags, ['prod', 'k8s']);
    expect((await controller.findSaved('h3'))!.tags, ['dev']);
    expect(await controller.passwordOf('h1'), 'keep-secret-1');

    final removedCount = await controller.removeTagAcrossHosts('prod');
    expect(removedCount, 2);
    expect((await controller.findSaved('h1'))!.tags, ['aliyun']);
    expect((await controller.findSaved('h2'))!.tags, ['k8s']);
  });

  test('批量替换或清除服务色标，以及就地更新标签色标时保留既有凭据', () async {
    await controller.save(
      const Host(
        id: 'h1',
        name: 'node-1',
        hostname: '10.0.1.1',
        colorValue: 0xFF14B8A6,
        tags: ['edge'],
      ),
    );
    await controller.save(
      const Host(
        id: 'h2',
        name: 'node-2',
        hostname: '10.0.1.2',
        colorValue: 0xFFDC2626,
      ),
    );
    await controller.savePassword('h1', 'node-1-pass');

    // 替换自定义色标
    expect(await controller.replaceColorAcrossHosts(0xFF14B8A6, 0xFF06B6D4), 1);
    expect((await controller.findSaved('h1'))!.colorValue, 0xFF06B6D4);
    expect((await controller.findSaved('h2'))!.colorValue, 0xFFDC2626);

    // 清除色标到 null
    expect(await controller.replaceColorAcrossHosts(0xFF06B6D4, null), 1);
    expect((await controller.findSaved('h1'))!.colorValue, isNull);

    // 就地更新单台服务标签与色标
    final updated = await controller.updateHostLabels(
      'h1',
      tags: [' prod ', 'gpu', 'prod'],
      colorValue: 0xFF2563EB,
      updateColor: true,
    );
    expect(updated!.tags, ['prod', 'gpu']);
    expect(updated.colorValue, 0xFF2563EB);
    expect(await controller.passwordOf('h1'), 'node-1-pass');

    // 就地清除色标
    final cleared = await controller.updateHostLabels(
      'h1',
      colorValue: null,
      updateColor: true,
    );
    expect(cleared!.tags, ['prod', 'gpu']);
    expect(cleared.colorValue, isNull);
    expect(await controller.passwordOf('h1'), 'node-1-pass');
  });
}
