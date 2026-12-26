import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/application/gateways/gateway_controller.dart';
import 'package:pagashell/domain/entities/folder.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/host_tree_item.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/infrastructure/db/app_database.dart';
import 'package:pagashell/infrastructure/db/drift_folder_repository.dart';
import 'package:pagashell/infrastructure/db/drift_host_repository.dart';
import 'package:pagashell/infrastructure/db/drift_host_tree_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_folder_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_tree_repository.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';

const gateway = Host(id: 'gateway', name: 'Bastion', hostname: 'gateway.test');
const service = Host(
  id: 'service',
  name: 'Bastion',
  hostname: 'internal.test',
  gatewayId: 'gateway',
);

void main() {
  test('网关与服务分组隔离，嵌套和顺序持久化，禁止跨组拖拽', () async {
    final dir = await Directory.systemTemp.createTemp('pagashell-gateway-');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/tree.sqlite');
    final db = AppDatabase.forTesting(NativeDatabase(file));
    final tree = DriftHostTreeRepository(db, gateways: true);
    await tree.saveFolder(const Folder(id: 'outer', name: 'Outer'));
    await tree.saveFolder(
      const Folder(id: 'inner', name: 'Inner', parentId: 'outer'),
    );
    await tree.saveHost(gateway);
    await DriftHostTreeRepository(db).saveHost(service);
    await tree.move(
      const HostTreeItem.host('gateway'),
      const HostTreePlacement(parentId: 'inner'),
    );
    await tree.move(
      const HostTreeItem.folder('inner'),
      const HostTreePlacement(
        parentId: null,
        anchor: HostTreeItem.folder('outer'),
      ),
    );
    await expectLater(
      DriftHostTreeRepository(db).move(
        const HostTreeItem.host('gateway'),
        const HostTreePlacement(parentId: null),
      ),
      throwsArgumentError,
    );
    await expectLater(
      tree.move(
        const HostTreeItem.host('service'),
        const HostTreePlacement(parentId: 'outer'),
      ),
      throwsArgumentError,
    );
    await expectLater(
      tree.move(
        const HostTreeItem.folder('outer'),
        const HostTreePlacement(parentId: 'outer'),
      ),
      throwsArgumentError,
    );
    await db.close();

    final reopened = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(reopened.close);
    expect(
      (await DriftHostRepository(reopened).getAll()).single.gatewayId,
      gateway.id,
    );
    expect(
      (await DriftHostRepository(
        reopened,
        gateways: true,
      ).getAll()).single.folderId,
      'inner',
    );
    expect(await DriftFolderRepository(reopened).getAll(), isEmpty);
    final folders = await DriftFolderRepository(
      reopened,
      gateways: true,
    ).getAll();
    expect(folders.firstWhere((f) => f.id == 'inner').sortOrder, 0);
    expect(folders.firstWhere((f) => f.id == 'outer').sortOrder, 1);
    await DriftHostTreeRepository(
      reopened,
      gateways: true,
    ).removeFolder('inner');
    expect(
      (await DriftHostRepository(
        reopened,
        gateways: true,
      ).getAll()).single.folderId,
      isNull,
    );
    expect(
      (await DriftHostRepository(reopened).getAll()).single.gatewayId,
      gateway.id,
    );
  });

  test('被引用网关不能删除，解除绑定后可以删除，失效引用不能保存', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final gateways = DriftHostRepository(db, gateways: true);
    final services = DriftHostRepository(db);
    await gateways.upsert(gateway);
    await services.upsert(service);
    await expectLater(gateways.remove(gateway.id), throwsStateError);
    expect(await gateways.getAll(), hasLength(1));
    await services.upsert(service.copyWith(gatewayId: null));
    await gateways.remove(gateway.id);
    await expectLater(services.upsert(service), throwsStateError);
    expect((await services.getAll()).single.gatewayId, isNull);
    await expectLater(
      gateways.upsert(gateway.copyWith(gatewayId: 'service')),
      throwsStateError,
    );
  });

  test('旧入口误保存时不能把 Page 网关覆盖为服务', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final gateways = DriftHostRepository(db, gateways: true);
    final services = DriftHostRepository(db);
    final original = gateway.copyWith(
      gatewayType: GatewayType.page,
      pageClientId: 'site-a',
      pageServerFingerprint: 'a' * 64,
    );
    await gateways.upsert(original);
    await services.upsert(service);
    await expectLater(services.upsert(gateway), throwsStateError);
    await expectLater(
      gateways.upsert(service.copyWith(gatewayId: null)),
      throwsStateError,
    );
    final saved = (await gateways.getAll()).single;
    expect(saved.gatewayType, GatewayType.page);
    expect(saved.pageClientId, original.pageClientId);
    expect(saved.pageServerFingerprint, original.pageServerFingerprint);
    expect((await services.getAll()).single.gatewayId, saved.id);
  });

  test('已有的版本 23 数据库补建索引，保留同名服务的顺序和网关关系', () async {
    final dir = await Directory.systemTemp.createTemp('pagashell-index-');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/previous.sqlite');
    final old = AppDatabase.forTesting(NativeDatabase(file));
    try {
      await DriftHostRepository(old, gateways: true).upsert(gateway);
      final hosts = DriftHostRepository(old);
      for (final id in ['z', 'a']) {
        await hosts.upsert(
          Host(
            id: id,
            name: service.name,
            hostname: service.hostname,
            gatewayId: gateway.id,
            folderId: id,
          ),
        );
      }
      for (final name in ['hosts_by_gateway', 'host_names', 'identity_names']) {
        await old.customStatement('DROP INDEX $name');
      }
      await old.customStatement('PRAGMA user_version = 23');
    } finally {
      await old.close();
    }
    final db = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(db.close);
    final saved = await DriftHostRepository(db).getAll(name: service.name);
    expect(saved.map((h) => h.id), ['z', 'a']);
    expect(saved.map((h) => h.gatewayId), everyElement(gateway.id));
    final indexes = await db
        .customSelect("SELECT name FROM sqlite_master WHERE type = 'index'")
        .get();
    expect(
      indexes.map((row) => row.read<String>('name')),
      containsAll(['hosts_by_gateway', 'host_names', 'identity_names']),
    );
    await DriftHostRepository(db, gateways: true).upsert(
      const Host(
        id: 'child',
        name: 'Child',
        hostname: 'child.test',
        gatewayId: 'gateway',
      ),
    );
  });

  test('版本 4 升级保留服务、目录和凭证绑定，旧服务默认直连', () async {
    final dir = await Directory.systemTemp.createTemp(
      'pagashell-gateway-migration-',
    );
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/old.sqlite');
    final old = AppDatabase.forTesting(NativeDatabase(file));
    await DriftFolderRepository(old)
        .upsert(const Folder(id: 'folder', name: 'Production'));
    await DriftHostRepository(old).upsert(
      service.copyWith(
        gatewayId: null,
        folderId: 'folder',
        identityId: 'saved-identity',
      ),
    );
    await old.customStatement('DROP INDEX folders_by_group_parent_order');
    await old.customStatement('ALTER TABLE folders DROP COLUMN is_gateway');
    await old.customStatement('DROP INDEX hosts_by_gateway');
    await old.customStatement('DROP INDEX hosts_by_group_folder_order');
    await old.customStatement('ALTER TABLE hosts DROP COLUMN is_gateway');
    await old.customStatement('ALTER TABLE hosts DROP COLUMN gateway_id');
    await old.customStatement('DROP TABLE IF EXISTS forward_folders');
    await old.customStatement('ALTER TABLE hosts DROP COLUMN gateway_type');
    await old.customStatement('ALTER TABLE hosts DROP COLUMN rdp_domain');
    await old.customStatement('ALTER TABLE hosts DROP COLUMN page_client_id');
    await old.customStatement(
      'ALTER TABLE hosts DROP COLUMN page_server_fingerprint',
    );
    await old.customStatement(
      'ALTER TABLE identities DROP COLUMN service_type',
    );
    await old.customStatement(
      'ALTER TABLE hosts DROP COLUMN proxy_config_json',
    );
    await old.customStatement('ALTER TABLE identities DROP COLUMN rdp_domain');
    await old.customStatement('PRAGMA user_version = 4');
    await old.close();

    final db = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(db.close);
    final saved = (await DriftHostRepository(db).getAll()).single;
    expect(saved.gatewayId, isNull);
    expect(saved.identityId, 'saved-identity');
    expect(saved.folderId, 'folder');
    expect(
      (await DriftFolderRepository(db).getAll()).single.name,
      'Production',
    );
    expect(await DriftHostRepository(db, gateways: true).getAll(), isEmpty);
    await DriftHostRepository(db, gateways: true).upsert(gateway);
    await DriftHostRepository(db).upsert(saved.copyWith(gatewayId: gateway.id));
    expect(
      (await DriftHostRepository(db).getAll()).single.gatewayId,
      gateway.id,
    );
  });

  test('多级跳板网关持久化、约束校验与删除保护（Drift 与 InMemory）', () async {
    final dir = await Directory.systemTemp.createTemp('pagashell-chain-');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/chain.sqlite');
    final db = AppDatabase.forTesting(NativeDatabase(file));
    final driftGateways = DriftHostRepository(db, gateways: true);
    final driftServices = DriftHostRepository(db);
    final memGateways = InMemoryHostRepository(gateways: true);
    addTearDown(memGateways.dispose);

    const page = Host(
      id: 'p1',
      name: 'Page',
      hostname: 'page.test',
      port: 443,
      gatewayType: GatewayType.page,
      pageClientId: 'site-a',
      pageServerFingerprint: 'a',
    );
    const hop1 = Host(
      id: 'g1',
      name: 'Hop 1',
      hostname: 'g1.test',
      gatewayId: 'p1',
    );
    const hop2 = Host(
      id: 'g2',
      name: 'Hop 2',
      hostname: 'g2.test',
      gatewayId: 'g1',
    );

    for (final repo in [driftGateways, memGateways]) {
      await repo.upsert(page);
      await repo.upsert(hop1);
      await repo.upsert(hop2);
      // 拒绝 Page 配置上级、自引用、环路和被子网关引用时删除。
      await expectLater(
        repo.upsert(page.copyWith(gatewayId: 'g1')),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            'Page 网关不支持配置上级网关，仅可作为首跳使用',
          ),
        ),
      );
      await expectLater(
        repo.upsert(hop1.copyWith(gatewayId: 'g1')),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            '网关不能将自身设为上级网关',
          ),
        ),
      );
      await expectLater(
        repo.upsert(hop1.copyWith(gatewayId: 'g2')),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            '网关链路存在循环引用，请检查上级网关配置',
          ),
        ),
      );
      await expectLater(
        repo.remove('g1'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            '网关正在被其他网关引用，请先修改对应网关的上级网关配置',
          ),
        ),
      );
    }

    // 超 5 级拒绝。
    await driftGateways.upsert(
      const Host(id: 'g3', name: 'Hop 3', hostname: 'g3.test', gatewayId: 'g2'),
    );
    await driftGateways.upsert(
      const Host(id: 'g4', name: 'Hop 4', hostname: 'g4.test', gatewayId: 'g3'),
    );
    await expectLater(
      driftGateways.upsert(
        const Host(
          id: 'g5',
          name: 'Hop 5',
          hostname: 'g5.test',
          gatewayId: 'g4',
        ),
      ),
      throwsA(
        isA<StateError>().having((e) => e.message, 'message', '跳板网关链路最多支持 5 级'),
      ),
    );
    await driftServices.upsert(service.copyWith(gatewayId: 'g4'));
    await expectLater(
      driftGateways.remove('g4'),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          '网关正在被服务使用，请先修改服务的网关配置',
        ),
      ),
    );
    await db.close();

    // 重新打开数据库确认上级网关关系持久化保留。
    final reopened = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(reopened.close);
    final loaded = {
      for (final g in await DriftHostRepository(
        reopened,
        gateways: true,
      ).getAll())
        g.id: g,
    };
    expect(loaded['p1']!.gatewayId, isNull);
    expect(loaded['g1']!.gatewayId, 'p1');
    expect(loaded['g2']!.gatewayId, 'g1');
    expect(loaded['g4']!.gatewayId, 'g3');
  });

  test('GatewayController.removeInFolders 按子先父后删除且阻止外部网关引用', () async {
    final gateways = InMemoryHostRepository(gateways: true);
    final folders = InMemoryFolderRepository();
    final services = InMemoryHostRepository();
    final controller = GatewayController(
      repository: gateways,
      secretStore: InMemorySecretStore(),
      treeRepository: InMemoryHostTreeRepository(
        folders: folders,
        hosts: gateways,
      ),
      services: services,
    );
    addTearDown(gateways.dispose);
    addTearDown(folders.dispose);
    addTearDown(services.dispose);

    await folders.upsert(const Folder(id: 'f1', name: 'Chain'));
    await controller.save(
      const Host(id: 'p', name: 'Parent', hostname: 'p.test', folderId: 'f1'),
    );
    await controller.save(
      const Host(
        id: 'c',
        name: 'Child',
        hostname: 'c.test',
        folderId: 'f1',
        gatewayId: 'p',
      ),
    );
    await controller.save(
      const Host(
        id: 'gc',
        name: 'Grandchild',
        hostname: 'gc.test',
        folderId: 'f1',
        gatewayId: 'c',
      ),
    );
    await controller.save(
      const Host(
        id: 'ext',
        name: 'External',
        hostname: 'ext.test',
        gatewayId: 'c',
      ),
    );

    // 外部网关引用目录内网关时拒绝删除且不删任何节点。
    await expectLater(
      controller.removeInFolders({'f1'}),
      throwsA(
        isA<SshEngineException>().having(
          (e) => e.message,
          'message',
          '网关正在被其他网关引用，请先修改对应网关的上级网关配置',
        ),
      ),
    );
    expect(await gateways.getAll(), hasLength(4));

    // 移除外部网关后，同目录内的父/子/孙网关按拓扑逆序全部删除。
    await controller.remove('ext');
    await controller.removeInFolders({'f1'});
    expect(await gateways.getAll(), isEmpty);
  });
}
