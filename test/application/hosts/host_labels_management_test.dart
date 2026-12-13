import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/host_label_catalog.dart';
import 'package:pagashell/domain/entities/identity.dart';
import 'package:pagashell/infrastructure/db/app_database.dart';
import 'package:pagashell/infrastructure/db/drift_host_repository.dart';
import 'package:pagashell/infrastructure/db/drift_host_tree_repository.dart';
import 'package:pagashell/infrastructure/db/drift_identity_repository.dart';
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

  test('SQLite 和内存服务筛选沿用搜索文本规则，精确名称隔离网关', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final sql = DriftHostRepository(db);
    const rows = [
      Host(
        id: 'a',
        name: 'Node',
        hostname: 'A.test',
        username: 'OPs',
        tags: ['Alpha', 'Beta', "100%_'"],
        note: 'private',
      ),
      Host(
        id: 'b',
        name: 'Node',
        hostname: 'b.test',
        username: 'ADMIN',
        tags: ['中文', 'ÄBC'],
      ),
      Host(
        id: 'c',
        name: 'node',
        hostname: 'c.test',
        tags: ['host\u0000suffix'],
      ),
    ];
    await DriftHostRepository(
      db,
      gateways: true,
    ).upsert(const Host(id: 'gw', name: 'Node', hostname: 'A.test'));
    for (final repo in [sql, hostRepo]) {
      for (final row in rows) {
        await repo.upsert(row);
      }
      expect((await repo.getAll(name: 'Node')).map((h) => h.id), ['a', 'b']);
      for (final query in [
        'node',
        'a.test ops',
        'ops alpha',
        'alpha beta',
        '中文',
        'äbc',
        'suffix',
        '%',
        '_',
        "100%_'",
        '%nonexistent',
        'private',
        'absent',
      ]) {
        expect(
          (await repo.getAll(query: query)).map((h) => h.id),
          rows.where((h) => h.searchText.contains(query)).map((h) => h.id),
          reason: '${repo.runtimeType} $query',
        );
      }
    }
  });

  test('SQLite 按 ID 即时读取，批量改标签与色标隔离网关且失败整批回滚', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final services = DriftHostRepository(db);
    final gateways = DriftHostRepository(db, gateways: true);
    final identities = DriftIdentityRepository(db);
    final hosts = HostController(
      repository: services,
      secretStore: secretStore,
      treeRepository: DriftHostTreeRepository(db),
    );
    const identity = Identity(
      id: 'cred',
      name: 'cred',
      username: 'ops',
      authType: AuthType.password,
    );
    await identities.upsert(identity);
    await identities.upsert(identity.copyWith(username: 'updated'));
    expect((await identities.getById('cred'))!.username, 'updated');
    expect(await identities.getById('missing'), isNull);
    Host entry(String id) => Host(
      id: id,
      name: id,
      hostname: '$id.test',
      tags: [' prd ', 'prod', 'edge'],
      colorValue: 0x1214B8A6,
      identityId: 'cred',
      sortOrder: 8,
    );
    await gateways.upsert(entry('gw'));
    for (final id in ['a', 'b']) {
      await services.upsert(entry(id).copyWith(gatewayId: 'gw'));
    }
    expect(await hosts.findSaved('gw'), isNull);
    expect(await gateways.getById('a'), isNull);
    expect(await hosts.renameTagAcrossHosts('prd', '  '), 0);
    await db.customStatement('''
      CREATE TRIGGER reject_second BEFORE UPDATE OF tags ON hosts
      WHEN EXISTS (SELECT 1 FROM hosts WHERE tags = 'prod' || char(10) || 'edge')
      BEGIN SELECT RAISE(ABORT, 'test-write-failure'); END
    ''');
    await expectLater(
      hosts.renameTagAcrossHosts('prd', 'prod'),
      throwsA(isA<Exception>()),
    );
    for (final host in await hosts.loadAll()) {
      expect(host.tags, entry(host.id).tags);
    }
    await db.customStatement('DROP TRIGGER reject_second');
    expect(await hosts.renameTagAcrossHosts('prd', 'prod'), 2);
    expect(await hosts.replaceColorAcrossHosts(0xFF14B8A6, null), 2);
    expect(await hosts.removeTagAcrossHosts('prod'), 2);
    for (final id in ['a', 'b']) {
      final host = (await hosts.findSaved(id))!;
      expect(host.tags, ['edge']);
      expect(host.colorValue, isNull);
      expect(host.sortOrder, 8);
      expect(host.gatewayId, 'gw');
      expect(host.identityId, 'cred');
    }
    final gateway = (await gateways.getById('gw'))!;
    expect(gateway.tags, entry('gw').tags);
    expect(gateway.colorValue, 0x1214B8A6);
  });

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
    expect(controller.colorUsageCount(0x0014B8A6), 1);
    final prior = controller.knownTags(catalog);
    expect(controller.knownTags(catalog), same(prior));
    expect(() => prior.clear(), throwsUnsupportedError);
    expect(() => controller.tagUsageCounts().clear(), throwsUnsupportedError);
    final hosts = controller.hosts;
    final index = hosts.indexWhere((h) => h.id == 'h1');
    hosts[index] = hosts[index].copyWith(
      tags: ['  Z ', 'Z', ' ', 'b\nc'],
      colorValue: 0xFF14B8A6,
    );
    expect(controller.tagUsageCounts(), {'Z': 1, 'b c': 1, 'prod': 1});
    expect(controller.knownTags(catalog), ['staging', 'prod', 'b c', 'Z']);
    expect(controller.knownTags(catalog.withTagRemoved('staging')), [
      'prod',
      'b c',
      'Z',
    ]);
    expect(controller.colorUsageCount(0xFF14B8A6), 2);
    expect(controller.colorUsageCount(0xFFDC2626), 0);
    expect(prior, ['staging', 'prod', 'aliyun']);
    hosts.clear();
    expect(controller.hasLabels, isFalse);
    expect(controller.knownTags(catalog), ['staging', 'prod']);
    expect(controller.usedColorValues(), isEmpty);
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
