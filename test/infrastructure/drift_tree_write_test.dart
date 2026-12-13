import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart'
    show
        ApplyInterceptor,
        BatchedStatements,
        QueryExecutor,
        QueryInterceptor,
        Value,
        Variable;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/entities/folder.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/host_tree_item.dart';
import 'package:pagashell/domain/entities/identity.dart';
import 'package:pagashell/domain/entities/identity_tree_item.dart';
import 'package:pagashell/domain/entities/proxy_config.dart';
import 'package:pagashell/domain/entities/rdp_drive_mapping.dart';
import 'package:pagashell/domain/gateways/gateway_chain.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/infrastructure/db/app_database.dart';
import 'package:pagashell/infrastructure/db/drift_host_tree_repository.dart';
import 'package:pagashell/infrastructure/db/drift_identity_tree_repository.dart';

class _Writes extends QueryInterceptor {
  int reads = 0;
  int rows = 0;
  int batches = 0;
  late String lastQuery;
  late List<Object?> lastArgs;

  void reset() => reads = rows = batches = 0;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final result = await super.runSelect(executor, statement, args);
    lastQuery = statement;
    lastArgs = args;
    reads++;
    rows += result.length;
    return result;
  }

  @override
  Future<void> runBatched(
    QueryExecutor executor,
    BatchedStatements statements,
  ) {
    batches++;
    return super.runBatched(executor, statements);
  }
}

HostsCompanion _row(
  String id,
  int order, {
  bool gateway = false,
  String? via,
  String? folder,
  String type = 'ssh',
}) => HostsCompanion.insert(
  id: id,
  name: id,
  hostname: 'host-$id',
  sortOrder: Value(order),
  isGateway: Value(gateway),
  gatewayId: Value(via),
  folderId: Value(folder),
  gatewayType: Value(type),
);

void main() {
  late AppDatabase db;
  late _Writes stats;
  late DriftHostTreeRepository services;
  late DriftHostTreeRepository gateways;
  late DriftIdentityTreeRepository keys;
  setUp(() {
    stats = _Writes();
    db = AppDatabase.forTesting(NativeDatabase.memory().interceptWith(stats));
    services = DriftHostTreeRepository(db);
    gateways = DriftHostTreeRepository(db, gateways: true);
    keys = DriftIdentityTreeRepository(db);
  });
  tearDown(() => db.close());

  test('重排只读一次当前树，批量修改位置，保留连接和凭证字段', () async {
    await db.batch((batch) {
      for (var i = 0; i < 100; i++) {
        batch.insert(
          db.hosts,
          _row(
            'g$i',
            i,
            gateway: true,
            via: i == 0 ? null : 'g0',
            type: i == 0 ? 'page' : 'ssh',
          ),
        );
        batch.insert(db.hosts, _row('s$i', i, via: 'g$i'));
        batch.insert(
          db.identities,
          IdentitiesCompanion.insert(
            id: 'k$i',
            name: 'k$i',
            username: 'u$i',
            secretRef: Value('ref$i'),
            sortOrder: Value(i),
          ),
        );
      }
    });
    await db.customStatement('''
      CREATE TRIGGER guard_host BEFORE UPDATE OF hostname, gateway_id, proxy_config_json, identity_id ON hosts
      BEGIN SELECT RAISE(ABORT, 'changed connection'); END
    ''');
    await db.customStatement('''
      CREATE TRIGGER guard_identity BEFORE UPDATE OF secret_ref, username ON identities
      BEGIN SELECT RAISE(ABORT, 'changed identity'); END
    ''');
    for (final (tree, prefix) in [(services, 's'), (gateways, 'g')]) {
      stats.reset();
      await tree.move(
        HostTreeItem.host('${prefix}99'),
        HostTreePlacement(
          parentId: null,
          anchor: HostTreeItem.host('${prefix}0'),
        ),
      );
      expect(stats.reads, lessThanOrEqualTo(prefix == 's' ? 3 : 2));
      expect(stats.batches, 1);
      final moved = await tree.hosts.getById('${prefix}99');
      expect(moved!.sortOrder, 0);
      expect(moved.gatewayId, prefix == 's' ? 'g99' : 'g0');
    }
    stats.reset();
    await keys.move(
      const IdentityTreeItem.identity('k0'),
      const IdentityTreePlacement(parentId: null),
    );
    expect(stats.reads, lessThanOrEqualTo(2));
    expect(stats.batches, 1);
    final first = await keys.identities.getById('k0');
    expect(first!.sortOrder, 99);
    expect(first.secretRef, 'ref0');
    stats.reset();
    await keys.move(
      const IdentityTreeItem.identity('k0'),
      const IdentityTreePlacement(parentId: null),
    );
    expect(stats.batches, 0);
  });

  test('跨目录移动只取两组同级和引用的网关，删除目录后处理同名项', () async {
    await services.folders.upsert(const Folder(id: 'hidden', name: '隐藏'));
    await services.folders.upsert(
      const Folder(id: 'target', name: '目标', sortOrder: 1),
    );
    await db.batch((batch) {
      for (var n = 0; n < 128; n++) {
        batch.insert(db.hosts, _row('h$n', n, folder: 'hidden'));
        batch.insert(db.hosts, _row('g$n', n, gateway: true));
      }
      batch.insert(db.hosts, _row('m', 2, via: 'g7'));
      batch.insert(db.hosts, _row('a', 3));
      batch.insert(db.hosts, _row('b', 3));
      batch.insert(
        db.hosts,
        _row('t', 0, folder: 'target').copyWith(name: const Value('a')),
      );
      batch.insert(db.hosts, _row('retired', 0, gateway: true, type: 'rdp'));
    });
    const into = HostTreePlacement(
      parentId: 'target',
      anchor: HostTreeItem.host('t'),
    );
    await expectLater(
      services.move(const HostTreeItem.host('a'), into),
      throwsArgumentError,
    );
    await expectLater(
      services.move(const HostTreeItem.host('g7'), into),
      throwsArgumentError,
    );
    stats.reset();
    await services.move(const HostTreeItem.host('m'), into);
    expect(stats.reads, lessThanOrEqualTo(3));
    expect(stats.rows, lessThanOrEqualTo(7));
    Future<void> check(
      String id,
      String? folder,
      int order,
      String name,
    ) async {
      final host = (await services.hosts.getById(id))!;
      expect((host.folderId, host.sortOrder, host.name), (folder, order, name));
    }

    await check('a', null, 2, 'a');
    await check('b', null, 3, 'b');
    await check('m', 'target', 0, 'm');
    await check('t', 'target', 1, 'a');

    stats.reset();
    await services.removeFolder('target');
    expect(stats.rows, lessThanOrEqualTo(7));
    await check('m', null, 4, 'm');
    await check('t', null, 5, 'a (2)');
    await check('h99', 'hidden', 99, 'h99');
    expect((await services.hosts.getById('m'))!.gatewayId, 'g7');
    expect((await services.folders.getAll()).single.id, 'hidden');
  });

  test('移动凭证和整组目录时保留祖先、混排顺序与密文引用', () async {
    for (final folder in const [
      Folder(id: 'outer', name: '外层'),
      Folder(id: 'nested', name: '内层', parentId: 'outer'),
      Folder(id: 'hidden', name: '其他', sortOrder: 1),
    ]) {
      await keys.folders.upsert(folder);
    }
    await db.batch((batch) {
      for (var n = 0; n < 128; n++) {
        batch.insert(
          db.identities,
          IdentitiesCompanion.insert(
            id: 'k$n',
            name: 'k$n',
            username: 'user',
            folderId: Value(n == 0 ? 'nested' : 'hidden'),
            secretRef: Value('ref$n'),
            sortOrder: Value(n == 0 ? 0 : n - 1),
          ),
        );
      }
    });
    await expectLater(
      keys.move(
        const IdentityTreeItem.folder('outer'),
        const IdentityTreePlacement(parentId: 'nested'),
      ),
      throwsArgumentError,
    );
    stats.reset();
    await keys.move(
      const IdentityTreeItem.identity('k0'),
      const IdentityTreePlacement(
        parentId: null,
        anchor: IdentityTreeItem.folder('hidden'),
      ),
    );
    expect(stats.rows, lessThanOrEqualTo(4));
    final key = (await keys.identities.getById('k0'))!;
    expect((key.folderId, key.sortOrder, key.secretRef), (null, 1, 'ref0'));
    stats.reset();
    await keys.move(
      const IdentityTreeItem.folder('nested'),
      const IdentityTreePlacement(
        parentId: null,
        anchor: IdentityTreeItem.identity('k0'),
      ),
    );
    expect(stats.rows, lessThanOrEqualTo(4));
    final folders = {for (final f in await keys.folders.getAll()) f.id: f};
    expect(folders['nested']!.parentId, isNull);
    expect(folders['nested']!.sortOrder, 1);
    expect(folders['hidden']!.sortOrder, 3);
    expect((await keys.identities.getById('k0'))!.sortOrder, 2);
    expect((await keys.identities.getById('k1'))!.folderId, 'hidden');
  });

  test('大量不同上级仍校验每个引用，失效时不写入任何位置', () async {
    await db.batch((batch) {
      for (var n = 0; n < 1001; n++) {
        batch.insert(db.hosts, _row('s$n', n, via: 'g$n'));
        if (n != 999) batch.insert(db.hosts, _row('g$n', n, gateway: true));
      }
    });
    Future<void> reorder() => services.move(
      const HostTreeItem.host('s1000'),
      const HostTreePlacement(parentId: null, anchor: HostTreeItem.host('s0')),
    );
    stats.reset();
    await expectLater(reorder(), throwsStateError);
    expect(stats.batches, 0);
    expect((await services.hosts.getById('s0'))!.sortOrder, 0);
    await db.into(db.hosts).insert(_row('g999', 999, gateway: true));
    await reorder();
    expect((await services.hosts.getById('s1000'))!.sortOrder, 0);
    expect((await services.hosts.getById('s999'))!.sortOrder, 1000);
  });

  test('默认、历史和自定义代理及远程桌面映射均可读回', () async {
    const defaults = ProxyConfig();
    const custom = ProxyConfig(
      mode: ProxyMode.rule,
      socks5Enabled: true,
      socks5Port: 1088,
      rules: [
        ProxyRule(type: ProxyRuleType.domainSuffix, value: 'example.test'),
      ],
    );
    const rdp = Host(
      id: 'desktop',
      name: 'desktop',
      hostname: 'example.test',
      serviceType: ServiceType.rdp,
      rdpDomain: 'WORK',
    );
    await services.saveHost(rdp);
    final row = await db.select(db.hosts).getSingle();
    expect(row.proxyConfigJson, jsonEncode(defaults.toJson()));
    expect(row.rdpDriveMappingsJson, '[]');
    await db.into(db.hosts).insert(_row('empty', 1));
    await db
        .into(db.hosts)
        .insert(
          _row('legacy', 2).copyWith(
            proxyConfigJson: const Value('{"mode":"direct","httpPort":8088}'),
          ),
        );
    final hosts = {for (final h in await services.hosts.getAll()) h.id: h};
    expect(hosts['empty']!.proxyConfig.toJson(), defaults.toJson());
    expect(hosts['desktop']!.proxyConfig.toJson(), defaults.toJson());
    expect(hosts['desktop']!.rdpDriveMappings, isEmpty);
    expect(hosts['legacy']!.proxyConfig.mode, ProxyMode.rule);
    expect(hosts['legacy']!.proxyConfig.httpPort, 8088);
    const drive = RdpDriveMapping(name: 'work', localPath: '/work');
    await services.saveHost(
      rdp.copyWith(proxyConfig: custom, rdpDriveMappings: const [drive]),
    );
    final saved = (await services.hosts.getById('desktop'))!;
    expect(saved.proxyConfig.toJson(), custom.toJson());
    expect(saved.rdpDomain, 'WORK');
    expect(saved.rdpDriveMappings.single.toJson(), drive.toJson());
  });

  test('连接只读上级链，保存校验按索引计算跨目录子孙深度，删除优先提示服务', () async {
    await db.batch((b) {
      b.insert(db.hosts, _row('p', 0, gateway: true, type: 'page'));
      b.insert(db.hosts, _row('g', 1, gateway: true, via: 'p'));
      b.insert(db.hosts, _row('other', 2, gateway: true));
      for (var i = 0; i < 256; i++) {
        b.insert(
          db.hosts,
          _row('c$i', i, gateway: true, via: 'g', folder: 'f'),
        );
        b.insert(db.hosts, _row('s$i', i, via: 'g'));
      }
      b.insert(db.hosts, _row('nested', 3, gateway: true, via: 'c255'));
      b.insert(db.hosts, _row('leaf', 4, gateway: true, via: 'nested'));
      b.insert(
        db.hosts,
        _row('retired', 5, gateway: true, via: 'leaf', type: 'rdp'),
      );
      b.insert(db.hosts, _row('direct', 6, via: 'leaf'));
    });
    final repo = gateways.hosts;
    stats.reset();
    final nodes = await repo.gatewayNodes('leaf');
    expect(stats.reads, 1);
    expect(stats.rows, 5);
    expect(resolveGatewayChainById('leaf', nodes).map((g) => g.id), [
      'p',
      'g',
      'c255',
      'nested',
      'leaf',
    ]);
    expect(nodes['p']!.gatewayType, GatewayType.page);
    final gateway = nodes['g']!;
    stats.reset();
    await repo.checkGatewayParent(gateway);
    expect(stats.reads, 1);
    expect(stats.rows, 1);
    final plan = await db
        .customSelect(
          'EXPLAIN QUERY PLAN ${stats.lastQuery}',
          variables: [for (final a in stats.lastArgs) Variable(a! as String)],
        )
        .get();
    expect(
      plan.map((r) => r.read<String>('detail')),
      contains(
        allOf(
          contains('SEARCH'),
          contains('hosts_by_gateway'),
          contains('gateway_id=?'),
        ),
      ),
    );
    await expectLater(
      repo.upsert(
        nodes['p']!.copyWith(gatewayType: GatewayType.ssh, gatewayId: 'other'),
      ),
      throwsA(
        isA<StateError>().having((e) => e.message, 'depth', contains('5 级')),
      ),
    );
    expect((await repo.getById('p'))!.gatewayId, isNull);
    stats.reset();
    expect(await services.hosts.usesGateway('g'), isTrue);
    expect(await repo.usesGateway('g'), isTrue);
    expect(stats.rows, 2);
    await expectLater(
      repo.remove('g'),
      throwsA(
        isA<StateError>().having((e) => e.message, 'reference', contains('服务')),
      ),
    );
    expect(await repo.usesGateway('leaf'), isFalse);
    await services.hosts.remove('direct');
    await expectLater(repo.remove('leaf'), throwsStateError);
  });

  test('旧库环路可修复，服务和停用网关不能作为上级，缺失与循环优先于超长', () async {
    await db.batch((b) {
      b.insert(db.hosts, _row('s', 0));
      b.insert(db.hosts, _row('off', 1, gateway: true, type: 'rdp'));
      b.insert(db.hosts, _row('ok', 2, gateway: true));
      for (var i = 0; i < 7; i++) {
        b.insert(
          db.hosts,
          _row('g$i', i, gateway: true, via: 'g${(i + 1) % 7}'),
        );
      }
      b.insert(db.hosts, _row('a', 10, gateway: true, via: 'b'));
      b.insert(db.hosts, _row('b', 11, gateway: true, via: 'a'));
    });
    final repo = gateways.hosts;
    final cycle = await repo.gatewayNodes('g0');
    expect(cycle, hasLength(7));
    expect(
      () => resolveGatewayChainById('g0', cycle),
      throwsA(
        isA<SshEngineException>().having(
          (e) => e.message,
          'cycle',
          contains('循环'),
        ),
      ),
    );
    final tail = cycle['g6']!;
    for (final id in ['s', 'off', 'missing']) {
      await db
          .into(db.hosts)
          .insertOnConflictUpdate(_row('g6', 6, gateway: true, via: id));
      final dangling = await repo.gatewayNodes('g0');
      expect(dangling.containsKey(id), isFalse);
      expect(
        () => resolveGatewayChainById('g0', dangling),
        throwsA(
          isA<SshEngineException>().having(
            (e) => e.message,
            'missing',
            contains('上级网关已不存在'),
          ),
        ),
      );
      await expectLater(
        repo.upsert(tail.copyWith(gatewayId: id)),
        throwsStateError,
      );
    }
    final a = (await repo.gatewayNodes('a'))['a']!;
    await repo.upsert(a.copyWith(gatewayId: 'ok'));
    final fixed = await repo.gatewayNodes('b');
    expect(resolveGatewayChainById('b', fixed).map((g) => g.id), [
      'ok',
      'a',
      'b',
    ]);
  });

  test('单项保存只读取必要的同级记录，检查重名、原顺序和混合末尾', () async {
    await db.batch((batch) {
      for (var i = 0; i < 100; i++) {
        batch.insert(db.hosts, _row('s$i', i));
        batch.insert(
          db.identities,
          IdentitiesCompanion.insert(
            id: 'k$i',
            name: 'k$i',
            username: 'u',
            sortOrder: Value(i),
          ),
        );
      }
      batch.insert(db.hosts, _row('other', 1000, gateway: true));
      batch.insert(db.hosts, _row('retired', 2000, gateway: true, type: 'rdp'));
    });
    const item = Host(id: 's1', name: '改名', hostname: 'one', sortOrder: -1);
    stats.reset();
    await services.saveHost(item);
    expect(stats.rows, 1);
    expect((await services.hosts.getById('s1'))!.sortOrder, 1);
    await expectLater(
      services.saveHost(item.copyWith(name: 's7')),
      throwsArgumentError,
    );
    await expectLater(
      services.saveHost(
        const Host(id: 'other', name: 'same-id', hostname: 'test'),
      ),
      throwsStateError,
    );
    final folder = await services.saveFolder(
      const Folder(id: 's1', name: '改名'),
    );
    expect(folder.sortOrder, 100);
    final group = await gateways.saveFolder(
      const Folder(id: 'group', name: 'group'),
    );
    expect(group.sortOrder, 1001);
    await services.saveHost(item.copyWith(folderId: 's1', name: 's7'));
    expect((await services.hosts.getById('s1'))!.sortOrder, 0);
    await services.saveHost(item);
    expect((await services.hosts.getById('s1'))!.sortOrder, 101);
    const key = Identity(
      id: 'k7',
      name: 'K7',
      username: 'u',
      authType: AuthType.password,
    );
    stats.reset();
    expect((await keys.saveIdentity(key)).sortOrder, 7);
    expect(stats.rows, 1);
    await expectLater(
      keys.saveIdentity(key.copyWith(name: 'k2')),
      throwsArgumentError,
    );
    expect((await keys.saveFolder(folder)).sortOrder, 100);
  });

  test('批次最后一条写入失败后回滚，订阅只看到重试成功后的完整顺序', () async {
    await db.batch((batch) {
      for (var i = 0; i < 3; i++) {
        batch.insert(db.hosts, _row('s$i', i));
      }
    });
    await db.customStatement('''
      CREATE TRIGGER reject_last BEFORE UPDATE ON hosts WHEN OLD.id = 's1'
      BEGIN SELECT RAISE(ABORT, 'last row failed'); END
    ''');
    final updates = StreamIterator(services.hosts.watchAll());
    addTearDown(updates.cancel);
    expect(await updates.moveNext(), isTrue);
    final next = updates.moveNext();
    Future<void> move() => services.move(
      const HostTreeItem.host('s2'),
      const HostTreePlacement(parentId: null, anchor: HostTreeItem.host('s0')),
    );

    await expectLater(move(), throwsA(isA<Exception>()));
    List<String> order(List<Host> rows) =>
        (rows.toList()..sort((a, b) => a.sortOrder.compareTo(b.sortOrder)))
            .map((h) => h.id)
            .toList();
    expect(order(await services.hosts.getAll()), ['s0', 's1', 's2']);
    await db.customStatement('DROP TRIGGER reject_last');
    await move();
    expect(await next, isTrue);
    expect(order(updates.current), ['s2', 's0', 's1']);
  });

  test('无效引用、代理或认证使整次重排回滚，停用网关不可用', () async {
    await db
        .into(db.hosts)
        .insert(_row('retired', 0, gateway: true, type: 'rdp'));
    await db.into(db.hosts).insert(_row('ok', 0));
    for (final invalid in [
      _row('bad', 1, via: 'retired'),
      _row('bad', 1, via: 'missing'),
      _row('bad', 1).copyWith(proxyConfigJson: const Value('{"httpPort":0}')),
      _row('bad', 1).copyWith(sshAgentFingerprint: const Value('bad')),
    ]) {
      await db.into(db.hosts).insert(invalid);
      await expectLater(
        services.move(
          const HostTreeItem.host('ok'),
          const HostTreePlacement(parentId: null),
        ),
        throwsStateError,
      );
      expect((await services.hosts.getById('ok'))!.sortOrder, 0);
      final rows = await db.select(db.hosts).get();
      expect(rows.singleWhere((row) => row.id == 'bad').sortOrder, 1);
      await services.hosts.remove('bad');
    }
  });

  test('损坏的网关链路不影响其他分组，仍校验 Page、环路和子孙深度', () async {
    await gateways.folders.upsert(
      const Folder(id: 'f', name: 'f', sortOrder: 3),
    );
    await db.batch((batch) {
      batch.insert(db.hosts, _row('root', 0, gateway: true));
      batch.insert(db.hosts, _row('child', 1, gateway: true, via: 'root'));
      batch.insert(db.hosts, _row('ok', 2, gateway: true, via: 'root'));
      for (var i = 1; i <= 4; i++) {
        batch.insert(
          db.hosts,
          _row(
            'leaf$i',
            i - 1,
            gateway: true,
            via: i == 1 ? 'child' : 'leaf${i - 1}',
            folder: 'f',
          ),
        );
      }
    });
    const end = HostTreePlacement(parentId: null);
    await expectLater(
      gateways.move(const HostTreeItem.host('child'), end),
      throwsA(
        isA<StateError>().having((e) => e.message, 'depth', contains('5 级')),
      ),
    );
    await db
        .into(db.hosts)
        .insertOnConflictUpdate(
          _row('child', 1, gateway: true, via: 'root', type: 'page'),
        );
    await expectLater(
      gateways.move(const HostTreeItem.host('child'), end),
      throwsA(
        isA<StateError>().having((e) => e.message, 'type', contains('Page')),
      ),
    );
    await db
        .into(db.hosts)
        .insertOnConflictUpdate(_row('child', 1, gateway: true, via: 'leaf1'));
    await expectLater(
      gateways.move(const HostTreeItem.host('child'), end),
      throwsA(
        isA<StateError>().having((e) => e.message, 'cycle', contains('循环')),
      ),
    );
    await gateways.move(
      const HostTreeItem.host('ok'),
      const HostTreePlacement(parentId: 'f'),
    );
    expect((await gateways.hosts.getById('ok'))!.folderId, 'f');
  });
}
