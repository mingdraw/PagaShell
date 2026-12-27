import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/domain/entities/folder.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/vault/secret_store.dart';
import 'package:pagashell/infrastructure/db/in_memory_folder_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_tree_repository.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';

const _web = Host(id: 'h1', name: 'web-01', hostname: '10.0.0.5');
const _db = Host(id: 'h2', name: 'db-01', hostname: '10.0.0.6', tags: ['prod']);

class _RecordingStore extends InMemorySecretStore {
  final writes = <String>[];
  String? failRef;

  @override
  Future<void> delete(String ref) async {
    writes.add('delete $ref');
    await super.delete(ref);
    if (ref == failRef) throw StateError('platform delete failed');
  }

  @override
  Future<void> put(String ref, String secret) async {
    writes.add('put $ref');
    if (ref == failRef) throw StateError('platform put failed');
    await super.put(ref, secret);
  }
}

void main() {
  group('HostController', () {
    late InMemoryHostRepository repo;
    late InMemoryFolderRepository folders;
    late InMemorySecretStore secretStore;
    late HostController controller;

    setUp(() async {
      repo = InMemoryHostRepository();
      folders = InMemoryFolderRepository();
      await folders.upsert(const Folder(id: 'f1', name: '生产'));
      secretStore = InMemorySecretStore();
      controller = HostController(
        repository: repo,
        secretStore: secretStore,
        treeRepository: InMemoryHostTreeRepository(
          folders: folders,
          hosts: repo,
        ),
      )..onInit();
    });

    tearDown(() {
      controller.onClose();
      repo.dispose();
      folders.dispose();
    });

    Future<void> pump() => Future<void>.delayed(Duration.zero);

    test('跳过相同密码，第二项先删后报错时逆序恢复，单项恢复失败不影响其他项', () async {
      final store = _RecordingStore();
      final hosts = HostController(
        repository: repo,
        treeRepository: InMemoryHostTreeRepository(
          folders: folders,
          hosts: repo,
        ),
        secretStore: store,
      );
      final password = hostPasswordSecretRef(_web.id);
      final key = servicePrivateKeySecretRef(_web.id);
      await store.put(password, 'test');
      await store.put(key, 'test-key');
      store.writes.clear();
      await hosts.saveWithServiceAuth(_web, previous: _web, password: 'test');
      expect(store.writes, isEmpty);
      await repo.upsert(_web.copyWith(sshAuth: SshServiceAuth.privateKey));
      store.failRef = key;
      await expectLater(
        hosts.remove(_web.id),
        throwsA(
          isA<SecretStoreException>().having(
            (e) => e.message,
            '提示',
            '无法恢复服务登录信息，请解锁钥匙串后重试',
          ),
        ),
      );
      expect(store.writes, [
        'delete $password',
        'delete $key',
        'put $key',
        'put $password',
      ]);
      expect(await hosts.passwordOf(_web.id), 'test');
      expect(await hosts.findSaved(_web.id), isNotNull);
    });

    test('save 后列表更新且按名称排序', () async {
      await controller.save(_web);
      await controller.save(_db);
      await pump();

      expect(controller.sorted.map((h) => h.name), ['db-01', 'web-01']);
    });

    test('排序与 ID 索引复用到列表变更，立即识别同一 ID 替换和删除', () {
      controller.hosts.addAll([_web, _db]);
      final before = controller.sorted;
      expect(controller.sorted, same(before));
      expect(controller.byId('h1'), same(_web));
      expect(() => before.clear(), throwsUnsupportedError);
      final renamed = _web.copyWith(name: 'api', hostname: 'new.test');
      controller.hosts[0] = renamed;
      expect(controller.sorted.first, same(renamed));
      expect(controller.byId('h1'), same(renamed));
      expect(before.last, same(_web));
      controller.hosts.removeAt(0);
      expect(controller.byId('h1'), isNull);
      expect(controller.sorted.single, same(_db));
    });

    test('重复通知复用排序，保留同标识字段更新和对本地列表的校正', () async {
      await repo.upsert(_web);
      await pump();
      final sorted = controller.sorted;
      await repo.upsert(_web);
      await pump();
      expect(controller.sorted, same(sorted));
      final changed = _web.copyWith(note: 'changed');
      await repo.upsert(changed);
      await pump();
      expect(controller.sorted.single.note, 'changed');
      controller.hosts.clear();
      await repo.upsert(changed);
      await pump();
      expect(controller.sorted.single, same(changed));
    });

    test('搜索词过滤名称与标签', () async {
      await controller.save(_web);
      await controller.save(_db);
      await pump();

      controller.searchQuery.value = 'prod';
      expect(controller.filtered.single.id, _db.id);

      controller.searchQuery.value = 'web';
      expect(controller.filtered.single.id, _web.id);

      controller.searchQuery.value = '';
      expect(controller.filtered.length, 2);
    });

    test('同级下重名主机被拒绝，不同文件夹与编辑自身允许', () async {
      await controller.save(_web);
      await pump();

      // 根级已有 web-01，再存同名同级主机 → 拒绝。
      await expectLater(
        controller.save(
          const Host(id: 'h9', name: 'web-01', hostname: '9.9.9.9'),
        ),
        throwsArgumentError,
      );
      // 同名但在其他文件夹 → 允许。
      await controller.save(
        const Host(
          id: 'h10',
          name: 'web-01',
          hostname: '9.9.9.9',
          folderId: 'f1',
        ),
      );
      // 编辑自身（名称不变）→ 允许。
      await controller.save(_web.copyWith(note: 'updated'));
      await pump();

      expect(controller.hosts.length, 2);
    });

    test('remove 后从列表消失', () async {
      await controller.save(_web);
      await pump();
      await controller.remove(_web.id);
      await pump();

      expect(controller.hosts, isEmpty);
    });

    test('moveToFolder 移动主机，目标同级重名时拒绝', () async {
      await controller.save(_web);
      await pump();

      await controller.moveToFolder(_web.id, 'f1');
      await pump();
      expect(controller.hosts.single.folderId, 'f1');

      // 已在目标层级 → 无操作不报错。
      await controller.moveToFolder(_web.id, 'f1');

      // 根级再建同名主机，移入 f1 与已有 web-01 冲突 → 拒绝。
      await controller.save(
        const Host(id: 'h9', name: 'web-01', hostname: '9.9.9.9'),
      );
      await pump();
      await expectLater(
        controller.moveToFolder('h9', 'f1'),
        throwsArgumentError,
      );
    });

    test('主机自有密码：保存/读取/清除', () async {
      expect(await controller.passwordOf(_web.id), isNull);

      await controller.savePassword(_web.id, 's3cret');
      expect(await controller.passwordOf(_web.id), 's3cret');

      await controller.clearPassword(_web.id);
      expect(await controller.passwordOf(_web.id), isNull);
    });

    test('删除主机时一并清除其自有密码', () async {
      await controller.save(_web);
      await controller.savePassword(_web.id, 's3cret');
      await pump();

      await controller.remove(_web.id);

      expect(await controller.passwordOf(_web.id), isNull);
    });
  });
}
