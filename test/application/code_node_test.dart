import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/daemon/daemon_sync_service.dart';
import 'package:pagashell/application/gateways/gateway_controller.dart';
import 'package:pagashell/application/projects/code_node_init.dart';
import 'package:pagashell/application/projects/code_projects_controller.dart';
import 'package:pagashell/domain/daemon/daemon_client.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/projects/code_node.dart';
import 'package:pagashell/domain/projects/code_project.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/vault/secret_store.dart';
import 'package:pagashell/infrastructure/db/app_database.dart';
import 'package:pagashell/infrastructure/db/drift_code_node_repository.dart';
import 'package:pagashell/infrastructure/db/drift_code_project_repository.dart';
import 'package:pagashell/infrastructure/db/drift_known_host_repository.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';

import '../support/code_project_fixture.dart';
import '../support/in_memory_binding.dart';
import '../support/in_memory_daemon_client.dart';

const _id = 'node_0123456789abcdefg';
const _node = CodeNode(
  id: _id,
  name: 'Office',
  mode: CodeNodeMode.direct,
  hostname: 'Office.LAN',
);
const _page = Host(
  id: 'page',
  name: 'Page',
  hostname: 'relay.test',
  port: 7443,
  gatewayType: GatewayType.page,
  pageClientId: 'office',
);
CodeProject _project(String name) => CodeProject(
  id: CodeProject.randomId(),
  name: name,
  nodeId: _id,
  address: _node.address(),
  selector: name,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(Get.reset);

  test('init 解析保留端口和网关标识，忽略指纹、通配地址，拒绝重复令牌', () {
    final token = 'pc_${'c' * 64}';
    final raw =
        'Listen : [::]:9555\r\nRelay : [2001:db8::4]:7443 (client_id: office)\r\n'
        'Fingerprint : SHA256:unused\r\nAccess Token: $token (shown once)';
    final init = CodeNodeInit.parse(raw)!;
    expect(init.hostname, isEmpty);
    expect(init.port, 9555);
    expect(init.relay, (
      hostname: '2001:db8::4',
      port: 7443,
      clientId: 'office',
    ));
    expect(init.token, token);
    expect(init.toString(), isNot(contains(token)));
    expect(CodeNodeInit.parse('$raw\nAccess Token: $token'), isNull);
    expect(
      CodeNodeInit.parse('Listen : localhost:70000\nAccess Token: $token'),
      isNull,
    );
    expect(
      CodeNodeInit.parse('Listen : 127.0.0.1:9443\nAccess Token: bad'),
      isNull,
    );
  });

  test('节点端点区分直连、SSH 回环、不同 Page 客户端与不同网关', () {
    expect(_node.knownHostEndpoint(), (hostname: 'office.lan', port: 9443));
    const ssh = Host(id: 'via', name: 'Jump', hostname: 'gateway.test');
    const loop = CodeNode(
      id: _id,
      name: 'Jump',
      hostname: '::1',
      mode: CodeNodeMode.direct,
      gatewayId: 'via',
    );
    expect(loop.knownHostEndpoint(ssh), (hostname: 'ssh-via/--1', port: 9443));
    const reverse = CodeNode(
      id: _id,
      name: 'Relay',
      mode: CodeNodeMode.pageReverse,
      gatewayId: 'page',
    );
    expect(reverse.knownHostEndpoint(_page), (
      hostname: 'office@relay.test',
      port: 7443,
    ));
    const forward = CodeNode(
      id: _id,
      name: 'LAN',
      mode: CodeNodeMode.pageForward,
      hostname: '127.0.0.1',
      gatewayId: 'page',
    );
    expect(forward.knownHostEndpoint(_page), (
      hostname: 'office/127.0.0.1',
      port: 9443,
    ));
    expect(
      forward.knownHostEndpoint(_page.copyWith(pageClientId: 'other')).hostname,
      'other/127.0.0.1',
    );
    expect(
      () => reverse.knownHostEndpoint(ssh),
      throwsA(isA<ProjectException>()),
    );
    expect(
      () => CodeNode.fromJson({..._node.toJson(), 'token': 'no'}),
      throwsFormatException,
    );
    for (final host in [
      '127.0.0.1:2',
      'https://host',
      'a/host',
      'user@host',
      'host\nname',
    ]) {
      expect(CodeNode.validHostname(host), isFalse);
    }
  });

  test('可信主机保留 Page 客户端 ID 大小写，移除单条记录互不影响', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final hosts = DriftKnownHostRepository(db);
    SshHostKey key(String id) => SshHostKey(
      hostname: '$id@relay.test',
      port: 7443,
      protocol: ServerIdentityProtocol.pagacode,
      keyType: 'PagaCode TLS',
      fingerprint: 'leaf',
    );
    expect(await hosts.trustIfAbsent(key('Work')), isTrue);
    expect(await hosts.trustIfAbsent(key('work')), isTrue);
    expect(await hosts.removeIfMatches(key('Work')), isTrue);
    expect((await hosts.listAll()).single.hostname, 'work@relay.test');
  });

  test('旧项目保留原 ID 和 SSH 绑定，节点元数据与保险库分开', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final nodes = DriftCodeNodeRepository(db);
    final projects = DriftCodeProjectRepository(db);
    final id = CodeProject.randomId();
    await db
        .into(db.appSettings)
        .insert(
          AppSettingsCompanion.insert(
            key: DriftCodeProjectRepository.key,
            value: jsonEncode([
              {
                'id': id,
                'name': 'demo',
                'hostId': 'host',
                'address': 'dev@host',
                'selector': 'demo',
                'access': 'view',
                'writable': false,
                'run': false,
              },
            ]),
          ),
        );
    final old = (await projects.read()).single;
    expect(old.backend, CodeProjectBackend.ssh);
    expect(old.id, id);
    expect(old.nodeId, isEmpty);
    expect(old.hostId, 'host');
    await nodes.save([_node]);
    await projects.save([old, _project('api')]);
    expect((await projects.read()).last.nodeId, _id);
    expect((await nodes.read()).single.toJson(), _node.toJson());
    final settings = await db.select(db.appSettings).get();
    expect(settings.map((r) => r.value).join(), isNot(contains('token')));
    expect(
      settings.map((r) => r.value).join(),
      isNot(contains('pagacode.node.')),
    );
    await expectLater(nodes.save([_node, _node]), throwsFormatException);
    expect(await nodes.read(), hasLength(1));
  });

  test('轮换和编辑节点先断开绑定的两个项目，保留无关项目，拒绝误删并清除令牌', () async {
    final fx = ProjectFixture();
    addTearDown(fx.dispose);
    await fx.workspace.ready;
    final w = fx.workspace;
    for (final token in [null, '', 'bad token', 'bad\n']) {
      await expectLater(
        w.saveNode(_node, newToken: token),
        throwsA(isA<ProjectException>()),
      );
    }
    await w.saveNode(_node, newToken: 'initial');
    final p1 = _project('api'), p2 = _project('web');
    final ssh = fx.project();
    for (final p in [p1, p2, ssh]) {
      await w.save(p);
      await w.forAgent(p);
    }
    await expectLater(
      w.removeNode(_node),
      throwsA(
        isA<ProjectException>().having(
          (e) => e.code,
          'code',
          'code_node_in_use',
        ),
      ),
    );
    const changed = CodeNode(
      id: _id,
      name: 'Home',
      mode: CodeNodeMode.direct,
      hostname: 'home.lan',
      port: 9543,
    );
    await w.saveNode(changed, newToken: '');
    expect(w.clients.keys, [ssh.id]);
    expect(await fx.secrets.read(changed.secretRef), 'initial');
    expect(
      fx.repo.list.take(2).every((p) => p.address == changed.address()),
      isTrue,
    );
    for (final p in w.boundProjects(_id)) {
      await w.forAgent(p);
    }
    await w.saveNode(changed, newToken: 'rotated');
    expect(w.clients.keys, [ssh.id]);
    expect(await fx.secrets.read(changed.secretRef), 'rotated');
    fx.nodeRepo.failSave = true;
    await expectLater(
      w.saveNode(_node, newToken: 'rejected'),
      throwsA(isA<ProjectException>()),
    );
    expect(await fx.secrets.read(changed.secretRef), 'rotated');
    expect(w.nodes.single, changed);
    fx.nodeRepo.failSave = false;
    for (final p in w.boundProjects(_id).toList()) {
      await w.remove(p);
    }
    await w.removeNode(changed);
    expect(await fx.secrets.read(changed.secretRef), isNull);
    expect(fx.nodeRepo.list, isEmpty);
    expect(fx.repo.list.single, ssh);
  });

  test('完整快照、懒加载和删除只通过 sync.secrets 传送节点与跳板链凭据', () async {
    final secrets = InMemorySecretStore();
    final daemon = InMemoryDaemonClient();
    await daemon.connect();
    InMemoryBinding(daemon: daemon, secretStore: secrets).dependencies();
    final sync = Get.find<DaemonSyncService>();
    await sync.ready;
    final w = Get.find<CodeProjectsController>();
    final gateways = Get.find<GatewayController>();
    await gateways.save(_page);
    await gateways.savePassword('page', 'page-credential');
    const ssh = Host(
      id: 'via',
      name: 'SSH',
      hostname: 'jump.test',
      gatewayId: 'page',
    );
    await gateways.save(ssh);
    await gateways.savePassword('via', 'ssh-credential');
    const node = CodeNode(
      id: _id,
      name: 'Jump',
      mode: CodeNodeMode.direct,
      hostname: '127.0.0.1',
      gatewayId: 'via',
    );
    await w.saveNode(node, newToken: 'private-node-credential');
    await sync.syncSnapshotNow();
    final snapshot = daemon.requests
        .lastWhere((r) => r.method == 'sync.snapshot')
        .params;
    expect((snapshot['settings'] as Map)['codeNodes'], [node.toDaemonJson()]);
    for (final r in daemon.requests.where((r) => r.method != 'sync.secrets')) {
      expect(jsonEncode(r.params), isNot(contains('private-node-credential')));
    }
    Map<String, dynamic> latest() =>
        daemon.requests
                .lastWhere((r) => r.method == 'sync.secrets')
                .params['entries']
            as Map<String, dynamic>;
    expect(latest(), containsPair('sec-host-page', 'page-credential'));
    expect(latest(), containsPair('sec-host-via', 'ssh-credential'));
    expect(latest(), containsPair(node.secretRef, 'private-node-credential'));
    await secrets.put(node.secretRef, 'changed-in-vault');
    await daemon.sendCallback(42, 'ui.resolve_code_node_secrets', {
      'nodeId': _id,
    });
    for (
      var i = 0;
      i < 50 && !daemon.callbackReplies.any((r) => r.id == 42);
      i++
    ) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(daemon.callbackReplies.firstWhere((r) => r.id == 42).result, {
      'ok': true,
    });
    expect(latest()[node.secretRef], 'changed-in-vault');
    await w.removeNode(node);
    await sync.syncSnapshotNow();
    final updates = <String, dynamic>{};
    for (final r in daemon.requests.where((r) => r.method == 'sync.secrets')) {
      updates.addAll(r.params['entries'] as Map<String, dynamic>);
    }
    expect(updates, containsPair(node.secretRef, null));
    expect(updates, containsPair(hostPasswordSecretRef('page'), null));
    expect(updates, containsPair(hostPasswordSecretRef('via'), null));
  });

  test('撤销令牌的 IPC 失败会自动重试，不依赖完整快照', () async {
    final secrets = InMemorySecretStore();
    var failures = 0;
    var revoked = false;
    final daemon = InMemoryDaemonClient(
      onRequest: (method, params) async {
        if (method == 'sync.secrets') {
          final entries = params['entries'] as Map;
          if (entries.containsKey(_node.secretRef) &&
              entries[_node.secretRef] == null) {
            if (failures++ == 0) {
              throw const DaemonException('offline', 'offline');
            }
            revoked = true;
          }
        }
        return {'ok': true};
      },
    );
    await daemon.connect();
    InMemoryBinding(daemon: daemon, secretStore: secrets).dependencies();
    final sync = Get.find<DaemonSyncService>();
    await sync.ready;
    final w = Get.find<CodeProjectsController>();
    await w.saveNode(_node, newToken: 'before');
    await sync.syncSnapshotNow();
    // 删除保险库中的令牌，不触发节点元数据变更或主动同步。
    await Get.find<SecretStore>().delete(_node.secretRef);
    for (var i = 0; i < 50 && !revoked; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    expect(failures, greaterThanOrEqualTo(2));
    expect(revoked, isTrue);
  });

  test('节点测试只提交节点 ID，可以在添加项目前独立核验指纹', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final known = DriftKnownHostRepository(db);
    final fx = ProjectFixture();
    addTearDown(fx.dispose);
    late InMemoryDaemonClient daemon;
    daemon = InMemoryDaemonClient(
      onRequest: (method, params) async {
        if (method != 'projects.verify_node') return {'ok': true};
        expect(params, {'nodeId': _id});
        await daemon.sendCallback(1, 'ssh.host_key_review', {
          'protocol': 'pagacode',
          'projectId': 'node:$_id',
          'hostId': _id,
          'hostname': 'office.lan',
          'port': 9443,
          'keyType': 'PagaCode TLS',
          'fingerprint': 'new-leaf',
        });
        for (var i = 0; i < 50 && daemon.callbackReplies.isEmpty; i++) {
          await Future<void>.delayed(Duration.zero);
        }
        return {'verified': daemon.callbackReplies.single.result?['approved']};
      },
    );
    addTearDown(daemon.dispose);
    await daemon.connect();
    final w = CodeProjectsController(
      enabled: true.obs,
      sessions: fx.sessions,
      connector: fx,
      repository: fx.repo,
      nodeRepository: fx.nodeRepo,
      secretStore: fx.secrets,
      knownHosts: known,
      daemon: daemon,
    )..onStart();
    addTearDown(w.onClose);
    await w.saveNode(_node, newToken: 'dummy');
    await w.testNode(_node, trust: (r) async => !r.hasChanged);
    expect(w.clients, isEmpty);
    expect(w.projects, isEmpty);
    expect(
      (await known.find(
        'office.lan',
        9443,
        protocol: ServerIdentityProtocol.pagacode,
      ))?.fingerprint,
      'new-leaf',
    );
  });

  test('节点指纹独立于同地址的 SSH 记录，变更后即使返回同意也不会覆盖', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final known = DriftKnownHostRepository(db);
    await known.trustIfAbsent(
      const SshHostKey(
        hostname: 'office.lan',
        port: 9443,
        keyType: 'ssh-ed25519',
        fingerprint: 'ssh',
      ),
    );
    final fx = ProjectFixture();
    addTearDown(fx.dispose);
    final p = _project('api');
    var count = 0;
    late InMemoryDaemonClient daemon;
    daemon = InMemoryDaemonClient(
      onRequest: (method, params) async {
        if (method != 'projects.connect') return {'ok': true};
        final attempt = ++count;
        await daemon.sendCallback(attempt, 'ssh.host_key_review', {
          'protocol': 'pagacode',
          'projectId': p.id,
          'hostId': _id,
          'hostname': 'office.lan',
          'port': 9443,
          'keyType': 'PagaCode TLS',
          'fingerprint': 'node-$attempt',
          'changed': attempt > 1,
          if (attempt > 1) 'previousFingerprint': 'node-1',
        });
        for (
          var i = 0;
          i < 50 && daemon.callbackReplies.length < attempt;
          i++
        ) {
          await Future<void>.delayed(Duration.zero);
        }
        if (daemon.callbackReplies.last.result?['approved'] != true) {
          throw const DaemonException('pagacode_cert_changed', 'blocked');
        }
        return {'ok': true};
      },
    );
    await daemon.connect();
    final w = CodeProjectsController(
      enabled: true.obs,
      sessions: fx.sessions,
      connector: fx,
      repository: fx.repo,
      nodeRepository: fx.nodeRepo,
      secretStore: fx.secrets,
      knownHosts: known,
      daemon: daemon,
    )..onStart();
    addTearDown(w.onClose);
    await w.saveNode(_node, newToken: 'dummy');
    await w.save(p);
    final changes = <bool>[];
    Future<bool> approve(HostKeyReview r) async {
      changes.add(r.hasChanged);
      return true;
    }

    await w.connect(p, trust: approve);
    await w.disconnect(p.id);
    await expectLater(
      w.connect(p, trust: approve),
      throwsA(
        isA<ProjectException>().having(
          (e) => e.code,
          'code',
          'pagacode_cert_changed',
        ),
      ),
    );
    expect(changes, [false, true]);
    expect((await known.find('office.lan', 9443))?.fingerprint, 'ssh');
    expect(
      (await known.find(
        'office.lan',
        9443,
        protocol: ServerIdentityProtocol.pagacode,
      ))?.fingerprint,
      'node-1',
    );
  });
}
