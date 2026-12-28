import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/identity.dart';
import 'package:pagashell/domain/entities/identity_tree_item.dart';
import 'package:pagashell/domain/entities/proxy_config.dart';
import 'package:pagashell/infrastructure/db/app_database.dart';
import 'package:pagashell/infrastructure/db/drift_host_repository.dart';
import 'package:pagashell/infrastructure/db/drift_identity_tree_repository.dart';

const _one = Host(id: 'a', name: '服务', hostname: 'a.test', tags: ['old']);
const _two = Host(id: 'b', name: '另一台', hostname: 'b.test');
const _via = Host(id: 'g', name: '跳板', hostname: 'g.test');

StreamIterator<List<T>> _watch<T>(Stream<List<T>> stream) {
  final result = StreamIterator(stream);
  addTearDown(result.cancel);
  return result;
}

Future<List<T>> _next<T>(StreamIterator<List<T>> it) async {
  expect(await it.moveNext().timeout(const Duration(seconds: 5)), isTrue);
  return it.current;
}

void main() {
  late AppDatabase db;
  late DriftHostRepository services;
  late DriftHostRepository gateways;
  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    services = DriftHostRepository(db);
    gateways = DriftHostRepository(db, gateways: true);
    await services.upsert(_one);
    await services.upsert(_two);
    await gateways.upsert(_via);
  });

  test('服务、网关和直接查表的订阅都能收到更新，旧快照独立', () async {
    final hosts = _watch(services.watchAll());
    final via = _watch(gateways.watchAll());
    final raw = _watch(db.select(db.hosts).watch());
    final before = await _next(hosts);
    final gateway = (await _next(via)).single;
    expect(await _next(raw), hasLength(3));
    final keep = before.last;
    expect(() => before.first.tags.clear(), throwsUnsupportedError);
    before.removeLast();
    const proxy = ProxyConfig(socks5Enabled: true, socks5Port: 1099);
    await services.upsert(
      _one.copyWith(
        hostname: 'new.test',
        note: '编辑',
        tags: ['new'],
        proxyConfig: proxy,
      ),
    );
    final after = await _next(hosts);
    expect(after.first.hostname, 'new.test');
    expect(after.first.note, '编辑');
    expect(after.first.tags, ['new']);
    expect(after.first.proxyConfig.toJson(), proxy.toJson());
    expect(after.last, same(keep));
    expect(before.single.hostname, 'a.test');
    expect((await _next(via)).single, same(gateway));
    expect((await _next(raw)).first.hostname, 'new.test');
    await gateways.upsert(_via.copyWith(name: '改名'));
    expect((await _next(hosts)).first, same(after.first));
    expect((await _next(via)).single.name, '改名');
  });

  test('后台快照复用已确认的服务行，订阅者和后续修改都不能改写旧快照', () async {
    expect((await services.readHostSnapshot()).map((h) => h.id), ['a', 'b']);
    final hosts = _watch(services.watchAll());
    final before = await _next(hosts);
    await services.upsert(_one.copyWith(name: '改名'));
    final published = await _next(hosts);
    final renamed = published.first;
    published.clear();
    final saved = await services.readHostSnapshot();
    expect(saved.first, same(renamed));
    expect(saved.last, same(before.last));
    expect((await gateways.readHostSnapshot()).single.id, 'g');

    await services.upsert(_one.copyWith(name: '再改名'));
    // 订阅暂停时也要看到已提交的版本。
    expect((await services.readHostSnapshot()).first.name, '再改名');
    expect((await _next(hosts)).first.name, '再改名');
    expect(saved.first.name, '改名');
    await db.customStatement("UPDATE hosts SET note='direct' WHERE id='b'");
    expect((await services.readHostSnapshot()).last.note, 'direct');
  });

  test('无法核对编辑记录时仍能读取主表，主表错误照常上报', () async {
    final hosts = _watch(services.watchAll());
    await _next(hosts);
    await services.upsert(_one.copyWith(name: '改名'));
    final published = await _next(hosts);
    expect((await services.readHostSnapshot()).first, same(published.first));
    await db.customStatement('DROP TABLE temp.directory_edits');
    await db.customStatement("UPDATE hosts SET name='direct' WHERE id='a'");
    expect((await services.readHostSnapshot()).first.name, 'direct');
    await db.customStatement("UPDATE hosts SET proxy_config_json='invalid'");
    await expectLater(services.readHostSnapshot(), throwsFormatException);
  });

  test('事务外的后台读取与回滚交错时不能拿到事务内发布的增量', () async {
    final outside = Zone.current;
    late Future<List<Host>> pending;
    await expectLater(
      db.transaction(() async {
        final hosts = StreamIterator(services.watchAll());
        try {
          await _next(hosts);
          await services.upsert(_one.copyWith(name: '未提交'));
          final rows = await _next(hosts);
          expect(rows.first.name, '未提交');
          expect((await services.readHostSnapshot()).first, same(rows.first));
          // 模拟在数据库事务之外注册的后台同步任务同时开始读取。
          pending = outside.run(services.readHostSnapshot);
          await Future<void>.delayed(Duration.zero);
          throw StateError('rollback');
        } finally {
          await hosts.cancel();
        }
      }),
      throwsStateError,
    );
    expect((await pending).first.name, _one.name);
    expect((await services.readHostSnapshot()).first.name, _one.name);
  });

  test('标签批次只更新变化字段，超过记录窗口仍发布完整快照', () async {
    for (var i = 0; i < 18; i++) {
      await services.upsert(Host(id: 'h$i', name: 'h$i', hostname: 'h.test'));
    }
    final hosts = _watch(services.watchAll());
    final before = await _next(hosts);
    await db.customStatement(
      "CREATE TRIGGER reject_color BEFORE UPDATE OF color_value ON hosts BEGIN SELECT RAISE(ABORT, 'color'); END",
    );
    expect(
      await services.updateLabels(
        (labels) =>
            labels.tags.isEmpty ? null : (tags: ['renamed'], colorValue: null),
      ),
      1,
    );
    final tagged = await _next(hosts);
    expect(tagged.first.tags, ['renamed']);
    expect(tagged.last, same(before.last));
    await db.customStatement('DROP TRIGGER reject_color');
    await db.customStatement(
      "CREATE TRIGGER reject_tags BEFORE UPDATE OF tags ON hosts BEGIN SELECT RAISE(ABORT, 'tags'); END",
    );
    expect(
      await services.updateLabels(
        (labels) => (tags: labels.tags, colorValue: 7),
      ),
      20,
    );
    expect(
      await _next(hosts),
      everyElement(isA<Host>().having((h) => h.colorValue, 'color', 7)),
    );
    await db.customStatement('DROP TRIGGER reject_tags');
    await services.updateLabels((labels) => (tags: ['both'], colorValue: null));
    expect(
      (await _next(hosts))
          .every((h) => h.colorValue == null && h.tags.single == 'both'),
      isTrue,
    );
    expect((await gateways.getAll()).single.tags, isEmpty);
  });

  test('嵌套事务撤销不泄漏半成品，直接修改和同事务内的多次保存不丢失', () async {
    final hosts = _watch(services.watchAll());
    await _next(hosts);
    final pending = _next(hosts);
    await db.transaction(() async {
      await expectLater(
        db.transaction(() async {
          await services.upsert(_two.copyWith(note: 'rollback'));
          throw StateError('rollback');
        }),
        throwsStateError,
      );
      await db.customStatement("UPDATE hosts SET note='direct' WHERE id='b'");
      await services.upsert(_one.copyWith(note: 'first'));
      await services.upsert(_one.copyWith(note: 'last'));
    });
    expect((await pending).map((h) => h.note), ['last', 'direct']);
    await db.customStatement("UPDATE hosts SET note='manual' WHERE id='b'");
    db.markTablesUpdated([db.hosts]);
    expect((await _next(hosts)).last.note, 'manual');
    await services.remove('a');
    expect((await _next(hosts)).single.id, 'b');
    await services.upsert(_one);
    expect((await _next(hosts)).map((h) => h.id), ['b', 'a']);
  });

  test('侧栏设置新增和更新不影响目录，混入未记录的更改仍须重查', () async {
    final hosts = _watch(services.watchAll());
    final before = await _next(hosts);
    Future<void> saveWidth(int width) => db
        .into(db.appSettings)
        .insertOnConflictUpdate(
          AppSettingsCompanion.insert(
            key: 'sidebar_state',
            value: '{"width":$width}',
          ),
        );
    await saveWidth(200);
    await services.upsert(_one.copyWith(note: 'first'));
    expect((await _next(hosts)).last, same(before.last));
    await db.transaction(() async {
      await services.upsert(_one.copyWith(note: 'second'));
      await saveWidth(240);
    });
    final second = await _next(hosts);
    expect(second.first.note, 'second');
    expect(second.last, same(before.last));
    await db.customStatement('PRAGMA recursive_triggers = ON');
    await db.transaction(() async {
      await db.customStatement("UPDATE hosts SET note='direct' WHERE id='b'");
      await db.customStatement(
        "INSERT OR REPLACE INTO app_settings VALUES ('sidebar_state', '{}')",
      );
      await services.upsert(_one.copyWith(note: 'third'));
    });
    expect((await _next(hosts)).map((h) => h.note), ['third', 'direct']);
  });

  test('触发器修改了另一行时不可只刷新原主键', () async {
    final hosts = _watch(services.watchAll());
    await _next(hosts);
    await db.customStatement("""
      CREATE TRIGGER also_update AFTER UPDATE ON hosts WHEN NEW.id='a'
      BEGIN UPDATE hosts SET note='also updated' WHERE id='b'; END
    """);
    await services.upsert(_one.copyWith(note: 'main'));
    expect((await _next(hosts)).map((h) => h.note), ['main', 'also updated']);
  });

  test('分组改变、隐藏网关重新启用、换 ID 和订阅暂停后按数据库顺序恢复', () async {
    final stream = services.watchAll();
    final hosts = _watch(stream);
    final via = _watch(gateways.watchAll());
    await _next(hosts);
    await _next(via);
    await (db.update(db.hosts)..where((h) => h.id.equals('a'))).write(
      const HostsCompanion(isGateway: Value(true), gatewayType: Value('rdp')),
    );
    expect((await _next(hosts)).single.id, 'b');
    expect((await _next(via)).single.id, 'g');
    await gateways.upsert(_one);
    expect((await _next(via)).map((h) => h.id), ['a', 'g']);
    for (var i = 0; i < 20; i++) {
      await services.upsert(_two.copyWith(name: 'edit-$i'));
    }
    expect((await _next(hosts)).single.name, 'edit-19');
    final second = _watch(stream);
    expect((await _next(second)).single.name, 'edit-19');
    await (db.update(db.hosts)..where((h) => h.id.equals('b'))).write(
      const HostsCompanion(id: Value('c')),
    );
    expect((await _next(hosts)).single.id, 'c');
    await hosts.cancel();
    expect((await _next(second)).single.id, 'c');
    await second.cancel();
    expect((await stream.first).single.id, 'c');
  });

  test('凭证按顺序重排，16 条以内复用无关记录，越界和删除都能重读', () async {
    final keys = DriftIdentityTreeRepository(db);
    await db.batch((batch) {
      for (var i = 0; i < 20; i++) {
        batch.insert(
          db.identities,
          IdentitiesCompanion.insert(
            id: 'k$i',
            name: 'k$i',
            username: 'user',
            secretRef: Value('ref$i'),
            sortOrder: Value(i),
          ),
        );
      }
    });
    final changes = _watch<Identity>(keys.identities.watchAll());
    final original = await _next(changes);
    Future<void> move(int n, int before) => keys.move(
      IdentityTreeItem.identity('k$n'),
      IdentityTreePlacement(
        parentId: null,
        anchor: IdentityTreeItem.identity('k$before'),
      ),
    );
    await move(15, 0);
    final one = await _next(changes);
    expect(one[15].sortOrder, 0);
    expect(one[14].sortOrder, 15);
    expect(one.last, same(original.last));
    await move(16, 15);
    final two = await _next(changes);
    expect(two[16].sortOrder, 0);
    expect(two[15].sortOrder, 1);
    expect(two[14].sortOrder, 16);
    await keys.identities.upsert(two[1].copyWith(username: 'changed'));
    final edited = await _next(changes);
    expect(edited[1].secretRef, 'ref1');
    expect(edited[1].username, 'changed');
    expect(edited.last, same(two.last));
    await keys.identities.remove('k1');
    expect((await _next(changes)).map((k) => k.id), isNot(contains('k1')));
  });

  test('订阅读取错误后可恢复，后续更新不会继续沿用错误前的快照', () async {
    final start = Completer<void>();
    final failure = Completer<Object>();
    final repaired = Completer<List<Host>>();
    final sub = services.watchAll().listen((value) {
      if (!start.isCompleted) {
        start.complete();
      } else if (!repaired.isCompleted) {
        repaired.complete(value);
      }
    }, onError: (Object e) => failure.complete(e));
    addTearDown(sub.cancel);
    await start.future;
    await (db.update(db.hosts)..where((h) => h.id.equals('a'))).write(
      const HostsCompanion(proxyConfigJson: Value('{"httpPort":0}')),
    );
    expect(await failure.future, isStateError);
    await services.upsert(_one.copyWith(note: 'fixed'));
    expect((await repaired.future).first.note, 'fixed');
  });

  test('另一个连接已提交的更新与本连接的小批次同时可见', () async {
    final root = await Directory.systemTemp.createTemp('paga-watch-');
    addTearDown(() => root.delete(recursive: true));
    final file = File('${root.path}/metadata.db');
    final previous = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
    addTearDown(
      () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = previous,
    );
    final first = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(first.close);
    final second = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(second.close);
    final local = DriftHostRepository(first);
    await local.upsert(_one);
    await local.upsert(_two);
    final hosts = _watch(local.watchAll());
    await _next(hosts);
    await local.upsert(_one.copyWith(name: '改名'));
    final published = await _next(hosts);
    expect((await local.readHostSnapshot()).first, same(published.first));
    await DriftHostRepository(second).upsert(_two.copyWith(note: 'external'));
    expect((await local.readHostSnapshot()).last.note, 'external');
    await local.upsert(_one.copyWith(note: 'local'));
    expect((await _next(hosts)).map((h) => h.note), ['local', 'external']);
    final schema = await first
        .customSelect(
          "SELECT name FROM sqlite_master WHERE name='directory_edits'",
        )
        .get();
    expect(schema, isEmpty);
  });
}
