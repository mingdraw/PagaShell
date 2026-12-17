import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/forward/global_port_forward_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/domain/entities/forward_port.dart';
import 'package:pagashell/domain/entities/global_port_forward_config.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/repositories/known_host_repository.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/infrastructure/db/in_memory_folder_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_tree_repository.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';

import '../support/in_memory_settings_repository.dart';

class _FakeForwardSession implements SshEngineSession, PortForwardSession {
  bool closed = false;
  List<ForwardPort> startedPorts = const [];
  final events = StreamController<PortForwardEvent>();

  @override
  Stream<PortForwardEvent> startPortForwards(List<ForwardPort> ports) async* {
    startedPorts = List.unmodifiable(ports);
    events.add(const PortForwardEvent(kind: 'ready'));
    await for (final event in events.stream) {
      yield event;
    }
  }

  @override
  void write(String data) {}

  @override
  void resizeTerminal(int width, int height) {}

  @override
  Future<List<SftpDirEntry>> listDir(String path) async => const [];

  @override
  Future<String> canonicalize(String path) async => path;

  @override
  Stream<SftpTransferProgress> download(String remotePath, String localPath) =>
      const Stream.empty();

  @override
  Stream<SftpTransferProgress> upload(String localPath, String remotePath) =>
      const Stream.empty();

  @override
  Future<void> createDir(String path) async {}

  @override
  Future<void> rename(String oldPath, String newPath) async {}

  @override
  Future<void> remove(String path, {required bool isDir}) async {}

  @override
  Future<void> close() async {
    closed = true;
    if (!events.isClosed) unawaited(events.close());
  }
}

class _FakeForwardEngine implements SshEngine {
  final sessions = <String, _FakeForwardSession>{};
  final gatewaysUsed = <String, SshGateway?>{};
  final connectGates = <String, Completer<void>>{};
  final hostKeys = <String, SshHostKey>{};

  @override
  Future<SshEngineSession> connect(
    Host host,
    SshCredentials credentials, {
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
  }) async {
    gatewaysUsed[host.id] = gateway;
    final gate = connectGates[host.id];
    if (gate != null) await gate.future;
    final key = hostKeys[host.id];
    if (key != null && verifyHostKey != null) {
      final ok = await verifyHostKey(key);
      if (!ok) throw const SshEngineException('已取消连接');
    }
    final session = _FakeForwardSession();
    sessions[host.id] = session;
    return session;
  }
}

class _FakeKnownHosts implements KnownHostRepository {
  SshHostKey? stored;

  @override
  Future<List<SshHostKey>> listAll() async => [?stored];

  @override
  Future<SshHostKey?> find(
    String hostname,
    int port, {
    ServerIdentityProtocol protocol = ServerIdentityProtocol.ssh,
  }) async =>
      stored != null &&
          stored!.hostname == hostname &&
          stored!.port == port &&
          stored!.protocol == protocol
      ? stored
      : null;

  @override
  Future<bool> trustIfAbsent(SshHostKey key) async {
    if (stored != null) return false;
    stored = key;
    return true;
  }

  @override
  Future<bool> removeIfMatches(SshHostKey key) async {
    if (stored == null || !stored!.matches(key)) return false;
    stored = null;
    return true;
  }
}

const _svcDb = Host(
  id: 'svc-db',
  name: '生产数据库机',
  hostname: '10.0.0.10',
  username: 'ops',
  gatewayId: 'gw-jump',
);

const _svcApp = Host(
  id: 'svc-app',
  name: '测试应用机',
  hostname: '10.0.0.20',
  username: 'ops',
);

const _svcRdp = Host(
  id: 'svc-rdp',
  name: 'Windows 运维机',
  hostname: '10.0.0.30',
  port: 3389,
  username: 'admin',
  serviceType: ServiceType.rdp,
);

const _jumpGateway = Host(
  id: 'gw-jump',
  name: '内网跳板网关',
  hostname: 'jump.example.test',
  username: 'jump',
);

Future<
  ({
    GlobalPortForwardController controller,
    HostController hosts,
    _FakeForwardEngine engine,
    InMemorySettingsRepository settings,
    _FakeKnownHosts knownHosts,
  })
>
_setup({
  List<Host> initialServices = const [],
  GlobalPortForwardConfig? savedConfig,
}) async {
  final settings = InMemorySettingsRepository(
    globalPortForwardConfig: savedConfig,
  );
  final secretStore = InMemorySecretStore();
  final hostRepo = InMemoryHostRepository();
  final folderRepo = InMemoryFolderRepository();
  final treeRepo = InMemoryHostTreeRepository(
    folders: folderRepo,
    hosts: hostRepo,
  );
  for (final host in initialServices) {
    await hostRepo.upsert(host);
  }
  final hosts = HostController(
    repository: hostRepo,
    moshAllowed: true.obs,
    secretStore: secretStore,
    treeRepository: treeRepo,
  );
  hosts.onInit();
  await Future<void>.delayed(Duration.zero);

  final engine = _FakeForwardEngine();
  final knownHosts = _FakeKnownHosts();
  final controller = GlobalPortForwardController(
    engine: engine,
    settingsRepository: settings,
    hosts: hosts,
    knownHosts: knownHosts,
  );
  hosts.checkRemoval = controller.checkServiceRemoval;
  hosts.hasActiveForwarding = controller.isServiceAlive;
  hosts.addHostRemovingHandler(controller.handleServiceRemoving);
  controller.onResolveTarget = (host) async => (
    host: host,
    credentials: const SshCredentials.password('secret'),
    gateway: host.gatewayId == _jumpGateway.id
        ? const SshGateway(
            host: _jumpGateway,
            credentials: SshCredentials.password('gw-secret'),
          )
        : null,
  );
  controller.onInit();
  await controller.ready;
  await controller.configSaved;
  return (
    controller: controller,
    hosts: hosts,
    engine: engine,
    settings: settings,
    knownHosts: knownHosts,
  );
}

void main() {
  tearDown(Get.reset);

  test('默认保持空白状态，仅允许加入 SSH 服务并自动过滤远程桌面服务', () async {
    final env = await _setup(initialServices: const [_svcDb, _svcRdp]);
    addTearDown(env.controller.onClose);

    expect(env.controller.orderedServices, isEmpty);
    expect(env.controller.availableServicesToAdd.map((h) => h.id), ['svc-db']);
    expect(env.controller.canAddService('svc-db'), isTrue);
    expect(env.controller.canAddService('svc-rdp'), isFalse);

    await expectLater(
      () => env.controller.addService('svc-rdp'),
      throwsA(
        isA<SshEngineException>().having(
          (e) => e.message,
          'message',
          '远程桌面服务不支持 SSH 文件传输或端口转发',
        ),
      ),
    );
    expect(env.controller.orderedServices, isEmpty);
  });

  test('切换 Mosh 前须先停止转发，隐藏的映射切回 SSH 后仍可使用', () async {
    final env = await _setup(initialServices: const [_svcApp]);
    final forward = env.controller;
    addTearDown(forward.onClose);
    final mobile = _svcApp.copyWith(moshEnabled: true);
    final id = mobile.id;
    const ports = [ForwardPort.local(localPort: 18081, targetPort: 8081)];
    await forward.addService(id, ports: ports);
    await forward.startService(id);
    await Future<void>.delayed(Duration.zero);
    await expectLater(env.hosts.save(mobile), throwsStateError);
    expect(forward.runningServiceCount, 1);
    expect((await env.hosts.findSaved(id))!.moshEnabled, isFalse);
    await forward.stopService(id);

    await env.hosts.save(mobile);
    await Future<void>.delayed(Duration.zero);
    expect(forward.canAddService(id), isFalse);
    expect(forward.orderedServices, isEmpty);
    expect(forward.availableServicesToAdd, isEmpty);
    expect(forward.portsOf(id), ports);
    final blocked = throwsA(
      isA<SshEngineException>().having(
        (error) => error.message,
        'message',
        SshEngineException.moshChannelsMessage,
      ),
    );
    await expectLater(forward.addService(id), blocked);
    await expectLater(forward.startService(id), blocked);
    await expectLater(forward.updateServicePorts(id, const []), blocked);
    expect(forward.portsOf(id), ports);

    await env.hosts.save(_svcApp);
    await Future<void>.delayed(Duration.zero);
    expect(forward.orderedServices.single.id, id);
    await forward.startService(id);
    await Future<void>.delayed(Duration.zero);
    expect(env.engine.sessions[id]!.startedPorts, ports);
    await forward.stopService(id);
  });

  test('等待凭证期间切换至 Mosh，旧的转发请求不能启动 SSH', () async {
    final env = await _setup(initialServices: const [_svcApp]);
    final forward = env.controller;
    addTearDown(forward.onClose);
    await forward.addService(
      _svcApp.id,
      ports: const [ForwardPort.local(localPort: 18081, targetPort: 8081)],
    );
    await expectLater(
      forward.startService(
        _svcApp.id,
        resolveTarget: (host) async {
          await env.hosts.save(host.copyWith(moshEnabled: true));
          await Future<void>.delayed(Duration.zero);
          return (
            host: host,
            credentials: const SshCredentials.agent(),
            gateway: null,
          );
        },
      ),
      throwsA(isA<SshEngineException>()),
    );
    expect(env.engine.sessions, isEmpty);
    expect(forward.isServiceAlive(_svcApp.id), isFalse);
  });

  test('端口转发中心独立保存映射、assignAll 刷新不清空配置、移出服务不影响侧栏', () async {
    final env = await _setup(initialServices: const [_svcApp]);
    addTearDown(env.controller.onClose);

    await env.controller.addService('svc-app');
    const ports = [
      ForwardPort.local(
        localPort: 15432,
        targetHost: '10.0.2.5',
        targetPort: 5432,
      ),
    ];
    await env.controller.updateServicePorts('svc-app', ports);
    expect(env.controller.portsOf('svc-app'), ports);

    // 模拟数据库 watchAll 触发 RxList.assignAll（先 clear 再 addAll），配置必须保留。
    env.hosts.hosts.assignAll(const [_svcApp]);
    await env.controller.configSaved;
    expect(env.controller.orderedServices.map((h) => h.id), ['svc-app']);
    expect(env.controller.portsOf('svc-app'), ports);
    expect(env.settings.globalPortForwardConfig!.portsFor('svc-app'), ports);

    await env.controller.removeService('svc-app');
    expect(env.controller.orderedServices, isEmpty);
    expect(env.hosts.hosts.map((h) => h.id), ['svc-app']);
  });

  test('多服务独立启停、经跳板网关穿透、运行中禁止移出、跨服务冲突拦截、异常恢复与删除服务前清理', () async {
    final env = await _setup(
      initialServices: const [_svcDb, _svcApp],
      savedConfig: const GlobalPortForwardConfig(
        services: [
          GlobalPortForwardServiceEntry(
            hostId: 'svc-db',
            ports: [
              ForwardPort.local(
                localPort: 13306,
                targetHost: '10.0.1.2',
                targetPort: 3306,
              ),
              ForwardPort.local(
                localPort: 16379,
                targetHost: '10.0.1.3',
                targetPort: 6379,
              ),
            ],
          ),
        ],
      ),
    );
    addTearDown(env.controller.onClose);

    await env.controller.addService('svc-app');
    await env.controller.updateServicePorts('svc-app', const [
      ForwardPort.local(localPort: 13306, targetPort: 3306),
      ForwardPort.local(localPort: 18080, targetPort: 8080),
    ]);
    expect(env.controller.conflictingLocalPortCount, 1);

    // 启动经跳板网关连接的 svc-db。
    await env.controller.startService('svc-db');
    await Future<void>.delayed(Duration.zero);
    expect(
      env.controller.runtimeOf('svc-db').phase,
      PortForwardServicePhase.ready,
    );
    expect(env.engine.gatewaysUsed['svc-db']?.host.id, _jumpGateway.id);
    expect(env.controller.runningServiceCount, 1);
    expect(env.controller.runningMappingCount, 2);

    // 运行中的服务不允许直接移出端口转发中心。
    await expectLater(
      () => env.controller.removeService('svc-db'),
      throwsA(
        isA<StateError>().having((e) => e.message, 'message', '请先停止端口转发后再移出服务'),
      ),
    );
    expect(env.controller.orderedServices.map((h) => h.id), [
      'svc-db',
      'svc-app',
    ]);
    expect(env.controller.runningServiceCount, 1);

    // 另一服务启用了与运行中服务相同的 13306 端口，启动前应被精准拦截。
    await expectLater(
      () => env.controller.startService('svc-app'),
      throwsA(
        isA<SshEngineException>().having(
          (e) => e.message,
          'message',
          contains('13306'),
        ),
      ),
    );

    // 改掉冲突端口后可并行独立启动。
    await env.controller.updateServicePorts('svc-app', const [
      ForwardPort.local(localPort: 23306, targetPort: 3306),
    ]);
    await env.controller.startService('svc-app');
    await Future<void>.delayed(Duration.zero);
    expect(env.engine.gatewaysUsed['svc-app'], isNull);
    expect(env.controller.runningServiceCount, 2);
    expect(env.controller.runningMappingCount, 3);

    // 单端口目标连接失败与恢复。
    env.engine.sessions['svc-db']!.events.add(
      const PortForwardEvent(
        kind: 'connectionError',
        direction: ForwardPortDirection.local,
        listenPort: 13306,
        message: 'connection refused',
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(
      env.controller
          .runtimeOf('svc-db')
          .hasPortError(ForwardPortDirection.local, 13306),
      isTrue,
    );
    env.engine.sessions['svc-db']!.events.add(
      const PortForwardEvent(
        kind: 'connectionRecovered',
        direction: ForwardPortDirection.local,
        listenPort: 13306,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(env.controller.runtimeOf('svc-db').hasPortLevelError, isFalse);

    // 侧栏不能绕过启用中的服务保护。停止后再删除，清理中心配置。
    final dbSession = env.engine.sessions['svc-db']!;
    await expectLater(env.hosts.remove('svc-db'), throwsStateError);
    expect(dbSession.closed, isFalse);
    expect(await env.hosts.findSaved('svc-db'), isNotNull);
    await env.controller.stopService('svc-db');
    await env.hosts.remove('svc-db');
    expect(dbSession.closed, isTrue);
    expect(env.controller.orderedServices.map((h) => h.id), ['svc-app']);

    await env.controller.shutdownForExit();
    expect(env.engine.sessions['svc-app']!.closed, isTrue);
    expect(env.controller.runningServiceCount, 0);
  });

  test('文件夹包含转发中的服务时，前面的空闲服务也不删除', () async {
    final env = await _setup(
      initialServices: [
        _svcApp.copyWith(folderId: 'folder'),
        _svcDb.copyWith(folderId: 'folder'),
      ],
    );
    addTearDown(env.controller.onClose);
    await env.controller.addService(
      'svc-db',
      ports: const [ForwardPort.local(localPort: 13306, targetPort: 3306)],
    );
    await env.controller.startService('svc-db');
    await expectLater(env.hosts.removeInFolders({'folder'}), throwsStateError);
    expect(await env.hosts.findSaved('svc-app'), isNotNull);
    expect(await env.hosts.findSaved('svc-db'), isNotNull);
    expect(env.engine.sessions['svc-db']!.closed, isFalse);
    await env.controller.shutdownForExit();
  });

  test('准备连接期间重新保存的映射和新出现的端口冲突在启动前生效', () async {
    final env = await _setup(initialServices: const [_svcDb, _svcApp]);
    final controller = env.controller;
    addTearDown(controller.onClose);
    const original = [ForwardPort.local(localPort: 13306, targetPort: 3306)];
    const updated = [ForwardPort.local(localPort: 23306, targetPort: 3306)];
    await controller.addService(_svcApp.id, ports: original);
    await controller.addService(_svcDb.id, ports: updated);
    final preparing = Completer<void>();
    final resume = Completer<void>();
    final first = controller.startService(
      _svcApp.id,
      resolveTarget: (host) async {
        preparing.complete();
        await resume.future;
        return controller.onResolveTarget!(host);
      },
    );
    await preparing.future;
    await controller.updateServicePorts(_svcApp.id, updated);
    resume.complete();
    await first;
    await Future<void>.delayed(Duration.zero);
    expect(env.engine.sessions[_svcApp.id]!.startedPorts, updated);
    expect(controller.runtimeOf(_svcApp.id).activePorts, updated);
    await controller.stopService(_svcApp.id);

    // 另一服务在凭据解析期间先启动并占用了同一个本地端口。
    await expectLater(
      controller.startService(
        _svcDb.id,
        resolveTarget: (host) async {
          await controller.startService(_svcApp.id);
          return controller.onResolveTarget!(host);
        },
      ),
      throwsA(
        isA<SshEngineException>().having(
          (e) => e.message,
          'message',
          contains('23306'),
        ),
      ),
    );
    expect(env.engine.sessions, isNot(contains(_svcDb.id)));
    await controller.shutdownForExit();
  });

  test('连接中取消会释放迟到句柄，SSH 主机指纹变更可清除并重试', () async {
    final env = await _setup(
      initialServices: const [_svcDb],
      savedConfig: const GlobalPortForwardConfig(
        services: [
          GlobalPortForwardServiceEntry(
            hostId: 'svc-db',
            ports: [ForwardPort.local(localPort: 13306, targetPort: 3306)],
          ),
        ],
      ),
    );
    addTearDown(env.controller.onClose);

    // 1. 连接中取消：迟到连接完成后必须立即 close。
    final gate = Completer<void>();
    env.engine.connectGates['svc-db'] = gate;
    final starting = env.controller.startService('svc-db');
    await Future<void>.delayed(Duration.zero);
    expect(
      env.controller.runtimeOf('svc-db').phase,
      PortForwardServicePhase.connecting,
    );
    final stopping = env.controller.stopService('svc-db');
    gate.complete();
    await Future.wait([starting, stopping]);
    expect(env.engine.sessions['svc-db']!.closed, isTrue);
    expect(
      env.controller.runtimeOf('svc-db').phase,
      PortForwardServicePhase.stopped,
    );

    // 2. 主机指纹变更 -> 拒绝并记录 hostKeyFailure -> 清除并重试成功。
    env.engine.connectGates.remove('svc-db');
    env.knownHosts.stored = const SshHostKey(
      hostname: '10.0.0.10',
      port: 22,
      keyType: 'ssh-ed25519',
      fingerprint: 'SHA256:old-fingerprint',
    );
    env.engine.hostKeys['svc-db'] = const SshHostKey(
      hostname: '10.0.0.10',
      port: 22,
      keyType: 'ssh-ed25519',
      fingerprint: 'SHA256:new-fingerprint',
    );
    await env.controller.startService(
      'svc-db',
      reviewHostKey: (_, _) async => true,
    );
    expect(
      env.controller.runtimeOf('svc-db').phase,
      PortForwardServicePhase.failed,
    );
    expect(
      env.controller.runtimeOf('svc-db').hostKeyFailure?.hasChanged,
      isTrue,
    );

    await env.controller.clearHostKeyAndRetry(
      'svc-db',
      reviewHostKey: (_, _) async => true,
    );
    await Future<void>.delayed(Duration.zero);
    expect(
      env.controller.runtimeOf('svc-db').phase,
      PortForwardServicePhase.ready,
    );
    expect(env.knownHosts.stored?.fingerprint, 'SHA256:new-fingerprint');
  });

  test('单例端口转发中心页签关闭后保持后台转发运行', () async {
    final env = await _setup(
      initialServices: const [_svcDb],
      savedConfig: const GlobalPortForwardConfig(
        services: [
          GlobalPortForwardServiceEntry(
            hostId: 'svc-db',
            ports: [ForwardPort.local(localPort: 13306, targetPort: 3306)],
          ),
        ],
      ),
    );
    addTearDown(env.controller.onClose);

    final sessions = SessionController(engine: env.engine);
    final tabId = sessions.openGlobalPortForward();
    expect(tabId, SessionController.globalPortForwardSessionId);
    await env.controller.startService('svc-db');
    await Future<void>.delayed(Duration.zero);
    expect(env.controller.runningServiceCount, 1);

    await sessions.close(tabId);
    expect(sessions.sessions, isEmpty);
    expect(env.controller.runningServiceCount, 1);
    expect(env.engine.sessions['svc-db']!.closed, isFalse);
  });

  test('混合本地与远程端口转发独立统计、互不冲突且按方向区分错误与恢复', () async {
    final env = await _setup(
      initialServices: const [_svcDb, _svcApp],
      savedConfig: const GlobalPortForwardConfig(
        services: [
          GlobalPortForwardServiceEntry(
            hostId: 'svc-db',
            ports: [
              ForwardPort.local(localPort: 8080, targetPort: 80),
              ForwardPort.remote(remotePort: 8080, targetPort: 3000),
            ],
          ),
          GlobalPortForwardServiceEntry(
            hostId: 'svc-app',
            ports: [ForwardPort.remote(remotePort: 8080, targetPort: 4000)],
          ),
        ],
      ),
    );
    addTearDown(env.controller.onClose);

    // 远程端口与本地端口或另一服务的远程端口同号均不触发本地冲突。
    expect(env.controller.conflictingLocalPortCount, 0);

    await env.controller.startService('svc-db');
    await env.controller.startService('svc-app');
    await Future<void>.delayed(Duration.zero);
    expect(env.controller.runningServiceCount, 2);
    expect(env.controller.runningMappingCount, 3);
    expect(env.controller.runningLocalMappingCount, 1);
    expect(env.controller.runningRemoteMappingCount, 2);

    // 远程转发异常不影响同端口号的本地规则。
    final session = env.engine.sessions['svc-db']!;
    session.events.add(
      const PortForwardEvent(
        kind: 'connectionError',
        direction: ForwardPortDirection.remote,
        listenPort: 8080,
        message: 'connection refused',
      ),
    );
    await Future<void>.delayed(Duration.zero);
    final runtime = env.controller.runtimeOf('svc-db');
    expect(
      runtime.portErrors[(ForwardPortDirection.remote, 8080)],
      '远程端口 8080 的本地目标连接失败：connection refused',
    );
    expect(runtime.hasPortError(ForwardPortDirection.remote, 8080), isTrue);
    expect(runtime.hasPortError(ForwardPortDirection.local, 8080), isFalse);

    // 同号本地规则再出现故障，两个错误需要同时保留。
    session.events.add(
      const PortForwardEvent(
        kind: 'connectionError',
        direction: ForwardPortDirection.local,
        listenPort: 8080,
        message: 'channel refused',
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(env.controller.runtimeOf('svc-db').portErrors, {
      (ForwardPortDirection.local, 8080): '本地端口 8080 的目标连接失败：channel refused',
      (ForwardPortDirection.remote, 8080):
          '远程端口 8080 的本地目标连接失败：connection refused',
    });

    // 后失败的本地规则恢复后，远程规则仍异常，整张服务卡仍处于部分异常。
    session.events.add(
      const PortForwardEvent(
        kind: 'connectionRecovered',
        direction: ForwardPortDirection.local,
        listenPort: 8080,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(env.controller.runtimeOf('svc-db').portErrors.keys, [
      (ForwardPortDirection.remote, 8080),
    ]);
    expect(env.controller.errorPortServiceCount, 1);

    // 同方向同端口的恢复事件清除错误。
    session.events.add(
      const PortForwardEvent(
        kind: 'connectionRecovered',
        direction: ForwardPortDirection.remote,
        listenPort: 8080,
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(env.controller.runtimeOf('svc-db').portErrors, isEmpty);
    expect(env.controller.errorPortServiceCount, 0);

    await env.controller.shutdownForExit();
  });
}
