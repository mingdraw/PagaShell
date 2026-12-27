import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/gateways/gateway_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/identities/identity_controller.dart';
import 'package:pagashell/application/identities/public_key_deploy_controller.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/application/tray/system_tray_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/identity.dart';
import 'package:pagashell/domain/entities/proxy_config.dart';
import 'package:pagashell/domain/repositories/known_host_repository.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/domain/ssh/ssh_public_key.dart';
import 'package:pagashell/infrastructure/db/in_memory_folder_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_tree_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_identity_repository.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';

import '../../support/fake_private_key_validator.dart';
import '../../support/fake_system_tray.dart';
import '../../support/in_memory_binding.dart';
import '../../support/in_memory_settings_repository.dart';

class _InMemoryKnownHostRepository implements KnownHostRepository {
  final Map<String, SshHostKey> _keys = {};

  String _keyOf(String hostname, int port, ServerIdentityProtocol protocol) =>
      '${protocol.name}:$hostname:$port';

  @override
  Future<List<SshHostKey>> listAll() async => _keys.values.toList();

  @override
  Future<SshHostKey?> find(
    String hostname,
    int port, {
    ServerIdentityProtocol protocol = ServerIdentityProtocol.ssh,
  }) async => _keys[_keyOf(hostname, port, protocol)];

  @override
  Future<bool> trustIfAbsent(SshHostKey key) async {
    final id = _keyOf(key.hostname, key.port, key.protocol);
    final existing = _keys[id];
    if (existing != null) {
      return existing.matches(key);
    }
    _keys[id] = key;
    return true;
  }

  @override
  Future<bool> removeIfMatches(SshHostKey key) async {
    final id = _keyOf(key.hostname, key.port, key.protocol);
    final existing = _keys[id];
    if (existing == null || !existing.matches(key)) return false;
    _keys.remove(id);
    return true;
  }
}

class _RecordedConnect {
  const _RecordedConnect({
    required this.host,
    required this.credentials,
    required this.gateway,
    required this.session,
  });

  final Host host;
  final SshCredentials credentials;
  final SshGateway? gateway;
  final SshEngineSession session;
}

class _FakeBaseSession implements SshEngineSession {
  bool closed = false;

  @override
  Future<String> canonicalize(String path) async => path;

  @override
  Future<void> close() async {
    closed = true;
  }

  @override
  Future<void> createDir(String path) async {}

  @override
  Stream<SftpTransferProgress> download(String remotePath, String localPath) =>
      const Stream.empty();

  @override
  Future<List<SftpDirEntry>> listDir(String path) async => const [];

  @override
  Future<void> remove(String path, {required bool isDir}) async {}

  @override
  Future<void> rename(String oldPath, String newPath) async {}

  @override
  void resizeTerminal(int width, int height) {}

  @override
  Stream<SftpTransferProgress> upload(String localPath, String remotePath) =>
      const Stream.empty();

  @override
  void write(String data) {}
}

class _FakeDeploySession extends _FakeBaseSession
    implements PublicKeyDeploySession {
  _FakeDeploySession({
    this.onDeploy,
    this.onListRemoteKeys,
    this.onGenerateRemoteKey,
  });

  final Future<PublicKeyDeployStatus> Function(String publicKey)? onDeploy;
  final Future<List<RemotePublicKeyEntry>> Function()? onListRemoteKeys;
  final Future<RemotePublicKeyEntry> Function(
    SshKeyAlgorithm algorithm,
    String? fileName,
    String comment,
  )?
  onGenerateRemoteKey;

  final List<String> deployedKeys = [];

  @override
  Future<PublicKeyDeployStatus> deployPublicKey(String publicKey) async {
    deployedKeys.add(publicKey);
    if (onDeploy != null) {
      return onDeploy!(publicKey);
    }
    return PublicKeyDeployStatus.deployed;
  }

  @override
  Future<List<RemotePublicKeyEntry>> listRemotePublicKeys() async {
    if (onListRemoteKeys != null) {
      return onListRemoteKeys!();
    }
    return const [];
  }

  @override
  Future<RemotePublicKeyEntry> generateRemoteKeyPair({
    required SshKeyAlgorithm algorithm,
    String? fileName,
    String comment = '',
  }) async {
    if (onGenerateRemoteKey != null) {
      return onGenerateRemoteKey!(algorithm, fileName, comment);
    }
    final name = fileName ?? algorithm.defaultFileName;
    return RemotePublicKeyEntry(
      fileName: '$name.pub',
      remotePath: '~/.ssh/$name.pub',
      publicKeyOpenSsh:
          'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIRemoteGenerated $comment'
              .trim(),
      fingerprintSha256: 'SHA256:remoteGenFp',
      algorithm: algorithm.label,
      comment: comment,
    );
  }
}

typedef _ConnectHandler = Future<SshEngineSession> Function(
  Host host,
  SshCredentials credentials,
  HostKeyVerifier? verifyHostKey,
  Future<void>? cancelled,
  SshGateway? gateway,
);

class _FakeSshEngine implements SshEngine {
  _ConnectHandler? onConnect;
  final List<_RecordedConnect> connects = [];

  @override
  Future<SshEngineSession> connect(
    Host host,
    SshCredentials credentials, {
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
  }) async {
    final handler = onConnect;
    if (handler != null) {
      final session = await handler(
        host,
        credentials,
        verifyHostKey,
        cancelled,
        gateway,
      );
      connects.add(
        _RecordedConnect(
          host: host,
          credentials: credentials,
          gateway: gateway,
          session: session,
        ),
      );
      return session;
    }

    if (verifyHostKey != null) {
      final trusted = await verifyHostKey(
        SshHostKey(
          hostname: host.hostname,
          port: host.port,
          keyType: 'ssh-ed25519',
          fingerprint: 'SHA256:fp-${host.hostname}-${host.port}',
        ),
      );
      if (!trusted) {
        throw const SshEngineException('主机密钥未获信任，已取消连接');
      }
    }

    final session = _FakeDeploySession();
    connects.add(
      _RecordedConnect(
        host: host,
        credentials: credentials,
        gateway: gateway,
        session: session,
      ),
    );
    return session;
  }
}

void main() {
  const samplePublicKey =
      'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestPublicKeyMaterial root@pagashell';

  group('PublicKeyDeployController', () {
    late InMemoryHostRepository hostRepo;
    late InMemoryFolderRepository hostFolders;
    late InMemoryHostTreeRepository hostTree;
    late InMemoryHostRepository gatewayRepo;
    late InMemoryFolderRepository gatewayFolders;
    late InMemoryHostTreeRepository gatewayTree;
    late InMemoryIdentityRepository identityRepo;
    late InMemorySecretStore secrets;
    late FakePrivateKeyValidator validator;
    late _InMemoryKnownHostRepository knownHosts;
    late _FakeSshEngine engine;
    late HostController hosts;
    late GatewayController gateways;
    late IdentityController identities;
    late PublicKeyDeployController controller;

    setUp(() {
      hostRepo = InMemoryHostRepository();
      hostFolders = InMemoryFolderRepository();
      hostTree = InMemoryHostTreeRepository(
        folders: hostFolders,
        hosts: hostRepo,
      );
      gatewayRepo = InMemoryHostRepository(gateways: true);
      gatewayFolders = InMemoryFolderRepository();
      gatewayTree = InMemoryHostTreeRepository(
        folders: gatewayFolders,
        hosts: gatewayRepo,
      );
      identityRepo = InMemoryIdentityRepository(
        services: hostRepo,
        gateways: gatewayRepo,
      );
      secrets = InMemorySecretStore();
      validator = FakePrivateKeyValidator();
      knownHosts = _InMemoryKnownHostRepository();
      engine = _FakeSshEngine();

      hosts = HostController(
        repository: hostRepo,
        secretStore: secrets,
        treeRepository: hostTree,
      )..onInit();
      gateways = GatewayController(
        repository: gatewayRepo,
        secretStore: secrets,
        treeRepository: gatewayTree,
        services: hostRepo,
      )..onInit();
      identities = IdentityController(
        repository: identityRepo,
        secretStore: secrets,
        privateKeyValidator: validator,
      )..onInit();
      controller = PublicKeyDeployController(
        engine: engine,
        hosts: hosts,
        gateways: gateways,
        identities: identities,
        knownHosts: knownHosts,
      );
    });

    tearDown(() {
      hosts.onClose();
      gateways.onClose();
      identities.onClose();
      hostRepo.dispose();
      hostFolders.dispose();
      gatewayRepo.dispose();
      gatewayFolders.dispose();
      identityRepo.dispose();
    });

    Future<void> pump() => Future<void>.delayed(Duration.zero);

    Future<void> trustHost(Host host, {String? fingerprint}) async {
      await knownHosts.trustIfAbsent(
        SshHostKey(
          hostname: host.hostname,
          port: host.port,
          keyType: 'ssh-ed25519',
          fingerprint: fingerprint ?? 'SHA256:fp-${host.hostname}-${host.port}',
        ),
      );
    }

    test('Mode 1: 部署公钥支持 deployed 与 alreadyPresent，并在结束后关闭所有临时会话', () async {
      const host1 = Host(
        id: 'h1',
        name: 'Web 1',
        hostname: '10.0.0.1',
        username: 'root',
      );
      const host2 = Host(
        id: 'h2',
        name: 'Web 2',
        hostname: '10.0.0.2',
        username: 'ubuntu',
      );
      await hosts.save(host1);
      await hosts.save(host2);
      await hosts.savePassword(host1.id, 'pw1');
      await hosts.savePassword(host2.id, 'pw2');
      await trustHost(host1);
      await trustHost(host2);

      final createdSessions = <_FakeDeploySession>[];
      engine.onConnect =
          (host, creds, verifyHostKey, cancelled, gateway) async {
            final session = _FakeDeploySession(
              onDeploy: (_) async => host.id == 'h1'
                  ? PublicKeyDeployStatus.deployed
                  : PublicKeyDeployStatus.alreadyPresent,
            );
            createdSessions.add(session);
            return session;
          };

      final phasesByHost = <String, List<TargetDeployPhase>>{};
      final results = await controller.deployPublicKey(
        publicKeyOpenSsh: '  $samplePublicKey  ',
        targets: [host1, host2],
        onTargetUpdate: (update) {
          (phasesByHost[update.host.id] ??= []).add(update.phase);
        },
      );

      expect(results, hasLength(2));
      expect(results[0].phase, TargetDeployPhase.deployed);
      expect(results[0].deployStatus, PublicKeyDeployStatus.deployed);
      expect(results[0].isSuccess, isTrue);
      expect(results[0].isFinished, isTrue);
      expect(results[0].effectiveUsername, 'root');
      expect(results[1].phase, TargetDeployPhase.alreadyPresent);
      expect(results[1].deployStatus, PublicKeyDeployStatus.alreadyPresent);
      expect(results[1].isSuccess, isTrue);
      expect(results[1].effectiveUsername, 'ubuntu');

      expect(phasesByHost['h1'], [
        TargetDeployPhase.connecting,
        TargetDeployPhase.deploying,
        TargetDeployPhase.deployed,
      ]);
      expect(phasesByHost['h2'], [
        TargetDeployPhase.connecting,
        TargetDeployPhase.deploying,
        TargetDeployPhase.alreadyPresent,
      ]);
      expect(createdSessions, hasLength(2));
      expect(createdSessions.every((s) => s.closed), isTrue);
      expect(createdSessions[0].deployedKeys, [samplePublicKey]);
    });

    test('Mode 1: verifyKeyLogin 通过后切换目标服务至私钥凭证、保留其他字段并清除旧主机密码', () async {
      final localKey = await identities.saveWithPrivateKey(
        name: 'Ops Ed25519',
        username: 'ops',
        privateKey: 'LOCAL_PRIVATE_KEY',
        passphrase: 'key-pass',
      );
      await pump();

      const firstHost = Host(
        id: 'prod-0',
        name: 'Prod 0',
        hostname: '10.1.0.9',
      );
      await hosts.save(firstHost);
      const target = Host(
        id: 'prod-1',
        name: 'Prod 1',
        hostname: '10.1.0.10',
        port: 2200,
        username: 'ops',
        note: 'keep-note',
        tags: ['prod', 'blue'],
        colorValue: 0xFF336699,
        proxyConfig: ProxyConfig(socks5Port: 1088),
      );
      await hosts.save(target);
      final savedBefore = (await hosts.findSaved(target.id))!;
      expect(savedBefore.sortOrder, 1);
      await hosts.savePassword(target.id, 'old-host-password');
      await trustHost(target);

      final sessions = <_FakeDeploySession>[];
      engine.onConnect =
          (host, creds, verifyHostKey, cancelled, gateway) async {
            if (verifyHostKey != null) {
              final ok = await verifyHostKey(
                SshHostKey(
                  hostname: host.hostname,
                  port: host.port,
                  keyType: 'ssh-ed25519',
                  fingerprint: 'SHA256:fp-${host.hostname}-${host.port}',
                ),
              );
              expect(ok, isTrue);
            }
            // 首次部署会话必须已关闭，验证连接才是全新的独立连接。
            if (sessions.isNotEmpty) {
              expect(sessions.first.closed, isTrue);
            }
            final session = _FakeDeploySession();
            sessions.add(session);
            return session;
          };

      final phases = <TargetDeployPhase>[];
      final results = await controller.deployPublicKey(
        publicKeyOpenSsh: samplePublicKey,
        targets: [target],
        localIdentityToBind: localKey,
        verifyKeyLogin: true,
        switchTargetToIdentity: true,
        onTargetUpdate: (update) => phases.add(update.phase),
      );

      final result = results.single;
      expect(result.phase, TargetDeployPhase.deployed);
      expect(result.verificationPassed, isTrue);
      expect(result.verificationError, isNull);
      expect(result.switchedToIdentity, isTrue);
      expect(result.switchError, isNull);
      expect(result.needsRetry, isFalse);
      expect(phases, [
        TargetDeployPhase.connecting,
        TargetDeployPhase.deploying,
        TargetDeployPhase.verifying,
        TargetDeployPhase.switchingIdentity,
        TargetDeployPhase.deployed,
      ]);

      // 第二次连接为私钥验证，使用所选私钥凭证的用户名与私钥口令。
      expect(engine.connects, hasLength(2));
      expect(engine.connects[0].credentials.authType, AuthType.password);
      expect(engine.connects[1].credentials.authType, AuthType.privateKey);
      expect(engine.connects[1].credentials.privateKey, 'LOCAL_PRIVATE_KEY');
      expect(engine.connects[1].credentials.passphrase, 'key-pass');
      expect(engine.connects[1].credentials.username, 'ops');
      expect(sessions.every((s) => s.closed), isTrue);

      // 主机配置切换到新私钥凭证，所有其他字段完好保留，旧密码已清除。
      final updated = (await hosts.findSaved(target.id))!;
      expect(updated.identityId, localKey.id);
      expect(updated.name, target.name);
      expect(updated.hostname, target.hostname);
      expect(updated.port, target.port);
      expect(updated.username, target.username);
      expect(updated.note, target.note);
      expect(updated.tags, target.tags);
      expect(updated.colorValue, savedBefore.colorValue);
      expect(updated.sortOrder, savedBefore.sortOrder);
      expect(updated.proxyConfig.socks5Port, 1088);
      expect(await hosts.passwordOf(target.id), isNull);
    });

    test('Mode 1 安全保护: verifyKeyLogin 失败时禁止切换目标凭证并保留原主机密码', () async {
      final localKey = await identities.saveWithPrivateKey(
        name: 'Ubuntu Key',
        username: 'ubuntu',
        privateKey: 'UBUNTU_PRIVATE_KEY',
      );
      await pump();

      const target = Host(
        id: 'mismatch-host',
        name: 'Root Host',
        hostname: '10.1.0.20',
        username: 'root',
      );
      await hosts.save(target);
      await hosts.savePassword(target.id, 'root-password');
      await trustHost(target);

      expect(controller.effectiveUsernameOf(target), 'root');
      expect(localKey.username, isNot(controller.effectiveUsernameOf(target)));

      final verifyUsernames = <String?>[];
      engine.onConnect =
          (host, creds, verifyHostKey, cancelled, gateway) async {
            if (creds.authType == AuthType.privateKey) {
              verifyUsernames.add(creds.username);
              throw const SshEngineException('公钥认证失败');
            }
            return _FakeDeploySession();
          };

      final results = await controller.deployPublicKey(
        publicKeyOpenSsh: samplePublicKey,
        targets: [target],
        localIdentityToBind: localKey,
        verifyKeyLogin: true,
        switchTargetToIdentity: true,
      );

      final result = results.single;
      expect(result.phase, TargetDeployPhase.deployed);
      expect(result.deployStatus, PublicKeyDeployStatus.deployed);
      expect(result.verificationPassed, isFalse);
      expect(result.verificationError, '公钥认证失败');
      expect(result.switchedToIdentity, isFalse);
      expect(result.needsRetry, isTrue);

      // 启用切换时验证使用 localIdentityToBind.username（ubuntu），因此能够拦截用户名不匹配。
      expect(verifyUsernames, ['ubuntu']);

      // 目标服务未被切换，原主机密码保持不动。
      final untouched = (await hosts.findSaved(target.id))!;
      expect(untouched.identityId, isNull);
      expect(await hosts.passwordOf(target.id), 'root-password');
    });

    test('Mode 1: 仅验证免密且不切换凭证时，使用目标服务的当前生效用户名进行验证', () async {
      final existingIdentity = await identities.saveWithPassword(
        name: 'Existing Deploy',
        username: 'deploy',
        password: 'deploy-password',
      );
      final localKey = await identities.saveWithPrivateKey(
        name: 'Local Root Key',
        username: 'root',
        privateKey: 'ROOT_KEY',
      );
      await pump();

      final target = Host(
        id: 'bound-host',
        name: 'App Server',
        hostname: '10.1.0.30',
        username: 'fallback-user',
        identityId: existingIdentity.id,
      );
      await hosts.save(target);
      await trustHost(target);

      expect(controller.effectiveUsernameOf(target), 'deploy');

      final results = await controller.deployPublicKey(
        publicKeyOpenSsh: samplePublicKey,
        targets: [target],
        localIdentityToBind: localKey,
        verifyKeyLogin: true,
        switchTargetToIdentity: false,
      );

      expect(results.single.verificationPassed, isTrue);
      expect(results.single.switchedToIdentity, isFalse);
      expect(results.single.effectiveUsername, 'deploy');
      expect(engine.connects, hasLength(2));
      expect(engine.connects[1].credentials.username, 'deploy');
    });

    test('Mode 2: 读取与生成源服务远端公钥，部署到多目标时隔离单目标失败并关闭全部会话', () async {
      const sourceA = Host(
        id: 'src-a',
        name: 'Bastion A',
        hostname: '10.2.0.1',
        username: 'ops',
      );
      const targetB1 = Host(
        id: 'dst-b1',
        name: 'Node B1',
        hostname: '10.2.0.11',
        username: 'root',
      );
      const targetB2 = Host(
        id: 'dst-b2',
        name: 'Node B2',
        hostname: '10.2.0.12',
        username: 'root',
      );
      const desktopTarget = Host(
        id: 'rdp-1',
        name: 'Win Box',
        hostname: '10.2.0.99',
        port: 3389,
        serviceType: ServiceType.rdp,
      );
      for (final h in [sourceA, targetB1, targetB2, desktopTarget]) {
        await hosts.save(h);
        await hosts.savePassword(h.id, 'pw-${h.id}');
        await trustHost(h);
      }

      const remoteEntry = RemotePublicKeyEntry(
        fileName: 'id_ed25519.pub',
        remotePath: '/home/ops/.ssh/id_ed25519.pub',
        publicKeyOpenSsh: samplePublicKey,
        fingerprintSha256: 'SHA256:remoteAKey',
        algorithm: 'Ed25519',
        comment: 'ops@bastion-a',
      );

      final openedSessions = <_FakeDeploySession>[];
      engine
          .onConnect = (host, creds, verifyHostKey, cancelled, gateway) async {
        if (host.id == 'dst-b1') {
          throw const SshEngineException('连接超时');
        }
        final session = _FakeDeploySession(
          onListRemoteKeys: () async => [remoteEntry],
          onGenerateRemoteKey: (algorithm, fileName, comment) async =>
              RemotePublicKeyEntry(
                fileName: '${fileName ?? algorithm.defaultFileName}.pub',
                remotePath:
                    '/home/ops/.ssh/${fileName ?? algorithm.defaultFileName}.pub',
                publicKeyOpenSsh: samplePublicKey,
                fingerprintSha256: 'SHA256:newRemoteKey',
                algorithm: algorithm.label,
                comment: comment,
              ),
          onDeploy: (_) async => PublicKeyDeployStatus.deployed,
        );
        openedSessions.add(session);
        return session;
      };

      final listed = await controller.listRemotePublicKeys(sourceA);
      expect(listed, [remoteEntry]);

      final generated = await controller.generateRemoteKeyPair(
        sourceA,
        algorithm: SshKeyAlgorithm.ecdsaP256,
        fileName: '  ci_deploy  ',
        comment: '  ci@bastion-a  ',
      );
      expect(generated.fileName, 'ci_deploy.pub');
      expect(generated.algorithm, 'ECDSA P-256');
      expect(generated.comment, 'ci@bastion-a');

      // 桌面服务不允许作为源服务读取或生成密钥。
      await expectLater(
        controller.listRemotePublicKeys(desktopTarget),
        throwsA(
          isA<SshEngineException>().having(
            (e) => e.message,
            'message',
            '远程桌面服务不支持 SSH 免密部署',
          ),
        ),
      );
      await expectLater(
        controller.generateRemoteKeyPair(
          desktopTarget,
          algorithm: SshKeyAlgorithm.ed25519,
        ),
        throwsA(isA<SshEngineException>()),
      );

      final results = await controller.deployPublicKey(
        publicKeyOpenSsh: generated.publicKeyOpenSsh,
        targets: [targetB1, desktopTarget, targetB2],
      );

      expect(results, hasLength(3));
      expect(results[0].phase, TargetDeployPhase.failed);
      expect(results[0].errorMessage, '连接超时');
      expect(results[1].phase, TargetDeployPhase.failed);
      expect(results[1].errorMessage, '远程桌面服务不支持 SSH 免密部署');
      expect(results[2].phase, TargetDeployPhase.deployed);
      expect(results[2].isSuccess, isTrue);
      expect(openedSessions.every((s) => s.closed), isTrue);
    });

    test('支持多级 SSH 跳板与 Page -> SSH Jump -> Target 网关链路', () async {
      const pageGateway = Host(
        id: 'gw-page',
        name: 'Page Edge',
        hostname: 'page.example.com',
        port: 443,
        gatewayType: GatewayType.page,
        pageClientId: 'edge-1',
      );
      const jump1 = Host(
        id: 'gw-jump1',
        name: 'Jump 1',
        hostname: 'jump1.internal',
        username: 'jump1',
        gatewayId: 'gw-page',
      );
      const jump2 = Host(
        id: 'gw-jump2',
        name: 'Jump 2',
        hostname: 'jump2.internal',
        username: 'jump2',
        gatewayId: 'gw-jump1',
      );
      const target = Host(
        id: 'target-deep',
        name: 'Deep Target',
        hostname: '10.9.9.9',
        username: 'app',
        gatewayId: 'gw-jump2',
      );

      await gateways.save(pageGateway);
      await gateways.savePassword(pageGateway.id, 'page-secret-token');
      await gateways.save(jump1);
      await gateways.savePassword(jump1.id, 'jump1-pw');
      await gateways.save(jump2);
      // jump2 不保存密码，通过 promptCredentials 提供。
      await hosts.save(target);
      await hosts.savePassword(target.id, 'target-pw');
      await trustHost(target);

      final promptedHosts = <(String, bool)>[];
      final results = await controller.deployPublicKey(
        publicKeyOpenSsh: samplePublicKey,
        targets: [target],
        promptCredentials: (host, {required bool isGateway}) async {
          promptedHosts.add((host.id, isGateway));
          return const SshCredentials.password('prompted-jump2-pw');
        },
      );

      expect(results.single.phase, TargetDeployPhase.deployed);
      expect(promptedHosts, [('gw-jump2', true)]);

      final gateway = engine.connects.single.gateway;
      expect(gateway, isNotNull);
      final chain = gateway!.chain;
      expect(chain.map((hop) => hop.host.id), [
        'gw-page',
        'gw-jump1',
        'gw-jump2',
      ]);
      expect(chain[0].host.gatewayType, GatewayType.page);
      expect(chain[0].credentials.password, 'page-secret-token');
      expect(chain[1].credentials.password, 'jump1-pw');
      expect(chain[2].credentials.password, 'prompted-jump2-pw');
    });

    test('主机指纹核验：首次确认保存信任、拒绝时阻止、已变更指纹绝不绕过或静默覆盖', () async {
      const unknownHost = Host(
        id: 'unknown',
        name: 'Unknown',
        hostname: '10.3.0.1',
        username: 'root',
      );
      const changedHost = Host(
        id: 'changed',
        name: 'Changed',
        hostname: '10.3.0.2',
        username: 'root',
      );
      await hosts.save(unknownHost);
      await hosts.save(changedHost);
      await hosts.savePassword(unknownHost.id, 'pw');
      await hosts.savePassword(changedHost.id, 'pw');

      // 预设 changedHost 的可信旧指纹。
      await trustHost(changedHost, fingerprint: 'SHA256:oldTrustedFingerprint');

      engine.onConnect =
          (host, creds, verifyHostKey, cancelled, gateway) async {
            final presented = SshHostKey(
              hostname: host.hostname,
              port: host.port,
              keyType: 'ssh-ed25519',
              fingerprint: host.id == 'changed'
                  ? 'SHA256:ATTACKER_CHANGED_FINGERPRINT'
                  : 'SHA256:newUnknownFingerprint',
            );
            final ok = await verifyHostKey!(presented);
            if (!ok) {
              throw const SshEngineException('主机密钥未获信任，已取消连接');
            }
            return _FakeDeploySession();
          };

      // 1. 无确认回调时，未知指纹被安全拒绝。
      final withoutPrompt = await controller.deployPublicKey(
        publicKeyOpenSsh: samplePublicKey,
        targets: [unknownHost],
      );
      expect(withoutPrompt.single.phase, TargetDeployPhase.failed);
      expect(withoutPrompt.single.errorMessage, contains('主机指纹尚未信任'));
      expect(
        await knownHosts.find(unknownHost.hostname, unknownHost.port),
        isNull,
      );

      // 2. 用户拒绝未知指纹时阻止连接且不持久化。
      final declined = await controller.deployPublicKey(
        publicKeyOpenSsh: samplePublicKey,
        targets: [unknownHost],
        confirmHostKey: (review) async {
          expect(review.hasChanged, isFalse);
          return false;
        },
      );
      expect(declined.single.phase, TargetDeployPhase.failed);
      expect(
        await knownHosts.find(unknownHost.hostname, unknownHost.port),
        isNull,
      );

      // 3. 用户信任未知指纹后写入 KnownHostRepository，再次连接不再弹窗。
      var promptCount = 0;
      final accepted = await controller.deployPublicKey(
        publicKeyOpenSsh: samplePublicKey,
        targets: [unknownHost],
        confirmHostKey: (review) async {
          promptCount++;
          return true;
        },
      );
      expect(accepted.single.phase, TargetDeployPhase.deployed);
      expect(promptCount, 1);
      expect(
        (await knownHosts.find(
          unknownHost.hostname,
          unknownHost.port,
        ))?.fingerprint,
        'SHA256:newUnknownFingerprint',
      );

      final secondRun = await controller.deployPublicKey(
        publicKeyOpenSsh: samplePublicKey,
        targets: [unknownHost],
        confirmHostKey: (review) async {
          promptCount++;
          return true;
        },
      );
      expect(secondRun.single.phase, TargetDeployPhase.deployed);
      expect(promptCount, 1);

      // 4. 指纹已变更：即便回调误返回 true，仍必须拒绝且绝不覆盖旧指纹。
      HostKeyReview? changedReview;
      final changedResult = await controller.deployPublicKey(
        publicKeyOpenSsh: samplePublicKey,
        targets: [changedHost],
        confirmHostKey: (review) async {
          changedReview = review;
          return true;
        },
      );
      expect(changedReview, isNotNull);
      expect(changedReview!.hasChanged, isTrue);
      expect(changedResult.single.phase, TargetDeployPhase.failed);
      expect(changedResult.single.errorMessage, contains('主机指纹已变更'));
      expect(
        (await knownHosts.find(
          changedHost.hostname,
          changedHost.port,
        ))?.fingerprint,
        'SHA256:oldTrustedFingerprint',
      );
    });

    test('无 KnownHostRepository 且无确认回调时拒绝连接；有确认回调时复用同指纹并拦截变更', () async {
      final noRepoController = PublicKeyDeployController(
        engine: engine,
        hosts: hosts,
        gateways: gateways,
        identities: identities,
      );
      final localKey = await identities.saveWithPrivateKey(
        name: 'key',
        username: 'root',
        privateKey: 'PRIVATE_KEY',
      );
      await pump();

      const host = Host(
        id: 'ephemeral',
        name: 'Ephemeral',
        hostname: '10.4.0.1',
        username: 'root',
      );
      await hosts.save(host);
      await hosts.savePassword(host.id, 'pw');

      final blocked = await noRepoController.deployPublicKey(
        publicKeyOpenSsh: samplePublicKey,
        targets: [host],
      );
      expect(blocked.single.phase, TargetDeployPhase.failed);

      var confirms = 0;
      final verified = await noRepoController.deployPublicKey(
        publicKeyOpenSsh: samplePublicKey,
        targets: [host],
        localIdentityToBind: localKey,
        verifyKeyLogin: true,
        confirmHostKey: (_) async {
          confirms++;
          return true;
        },
      );
      expect(verified.single.phase, TargetDeployPhase.deployed);
      expect(verified.single.verificationPassed, isTrue);
      expect(confirms, 1);
    });

    test('源服务首次确认期间其他连接保存了不同指纹，拒绝读取并保留已保存的记录', () async {
      const source = Host(
        id: 'source',
        name: 'Source',
        hostname: 'source.example',
      );
      await hosts.savePassword(source.id, 'pw');
      await expectLater(
        controller.listRemotePublicKeys(
          source,
          confirmHostKey: (review) async {
            expect(review.trusted, isNull);
            await trustHost(source, fingerprint: 'SHA256:other');
            return true;
          },
        ),
        throwsA(isA<HostKeyChangedException>()),
      );
      expect(engine.connects, isEmpty);
      expect((await knownHosts.listAll()).single.fingerprint, 'SHA256:other');
    });

    test('验证连接返回前取消，保留部署状态并关闭两个会话，不记录验证成功或切换凭证', () async {
      const target = Host(
        id: 'verify',
        name: 'Verify',
        hostname: 'verify.example',
      );
      await hosts.save(target);
      await hosts.savePassword(target.id, 'pw');
      final identity = await identities.saveWithPrivateKey(
        name: 'key',
        username: 'user',
        privateKey: 'PRIVATE_KEY',
      );
      final first = _FakeDeploySession();
      final second = _FakeBaseSession();
      engine.onConnect = (_, credentials, _, _, _) async {
        if (credentials.authType != AuthType.privateKey) return first;
        controller.cancelActiveDeploy();
        return second;
      };
      final phases = <TargetDeployPhase>[];
      final result = (await controller.deployPublicKey(
        publicKeyOpenSsh: samplePublicKey,
        targets: [target],
        localIdentityToBind: identity,
        verifyKeyLogin: true,
        switchTargetToIdentity: true,
        onTargetUpdate: (update) => phases.add(update.phase),
      )).single;
      expect(phases, [
        TargetDeployPhase.connecting,
        TargetDeployPhase.deploying,
        TargetDeployPhase.verifying,
        TargetDeployPhase.cancelled,
      ]);
      expect(result.deployStatus, PublicKeyDeployStatus.deployed);
      expect(result.verificationPassed, isNull);
      expect(result.switchedToIdentity, isFalse);
      expect(await hosts.passwordOf(target.id), 'pw');
      expect(first.closed && second.closed, isTrue);
    });

    test('支持在部署途中取消：已完成目标保留结果，未开始目标标记为 cancelled 且不再建连', () async {
      const h1 = Host(id: 'c1', name: 'C1', hostname: '10.5.0.1');
      const h2 = Host(id: 'c2', name: 'C2', hostname: '10.5.0.2');
      const h3 = Host(id: 'c3', name: 'C3', hostname: '10.5.0.3');
      for (final h in [h1, h2, h3]) {
        await hosts.save(h);
        await hosts.savePassword(h.id, 'pw');
        await trustHost(h);
      }

      final cancel = Completer<void>();
      final connectedHostIds = <String>[];
      engine.onConnect =
          (host, creds, verifyHostKey, cancelled, gateway) async {
            connectedHostIds.add(host.id);
            return _FakeDeploySession(
              onDeploy: (_) async {
                if (host.id == 'c1') {
                  return PublicKeyDeployStatus.deployed;
                }
                cancel.complete();
                await Future<void>.microtask(() {});
                return PublicKeyDeployStatus.deployed;
              },
            );
          };

      final results = await controller.deployPublicKey(
        publicKeyOpenSsh: samplePublicKey,
        targets: [h1, h2, h3],
        cancelled: cancel.future,
      );

      expect(results.map((r) => r.phase), [
        TargetDeployPhase.deployed,
        TargetDeployPhase.cancelled,
        TargetDeployPhase.cancelled,
      ]);
      expect(connectedHostIds, ['c1', 'c2']);
    });

    test('预先取消的部署请求直接将全部目标标记为 cancelled，不触发任何连接', () async {
      const h1 = Host(id: 'pc1', name: 'PC1', hostname: '10.5.1.1');
      const h2 = Host(id: 'pc2', name: 'PC2', hostname: '10.5.1.2');
      final cancel = Completer<void>()..complete();

      final results = await controller.deployPublicKey(
        publicKeyOpenSsh: samplePublicKey,
        targets: [h1, h2],
        cancelled: cancel.future,
      );

      expect(results.map((r) => r.phase), [
        TargetDeployPhase.cancelled,
        TargetDeployPhase.cancelled,
      ]);
      expect(engine.connects, isEmpty);
    });

    test('无已保存凭据时：无回调报错、回调取消仅跳过当前目标、Page 令牌缺失给出明确提示', () async {
      const noCredHost = Host(id: 'nc1', name: 'NoCred', hostname: '10.8.0.1');
      const savedHost = Host(id: 'nc2', name: 'Saved', hostname: '10.8.0.2');
      const pageNoToken = Host(
        id: 'gw-page-empty',
        name: 'Page Missing Token',
        hostname: 'page.invalid',
        port: 443,
        gatewayType: GatewayType.page,
        pageClientId: 'edge-empty',
      );
      const viaBadPage = Host(
        id: 'nc3',
        name: 'Via Page',
        hostname: '10.8.0.3',
        gatewayId: 'gw-page-empty',
      );
      await gateways.save(pageNoToken);
      for (final h in [noCredHost, savedHost, viaBadPage]) {
        await hosts.save(h);
        await trustHost(h);
      }
      await hosts.savePassword(savedHost.id, 'saved-pw');
      await hosts.savePassword(viaBadPage.id, 'target-pw');

      final noPromptResults = await controller.deployPublicKey(
        publicKeyOpenSsh: samplePublicKey,
        targets: [noCredHost, viaBadPage],
      );
      expect(noPromptResults[0].phase, TargetDeployPhase.failed);
      expect(noPromptResults[0].errorMessage, '未找到已保存的登录凭据，请先配置密码或绑定凭证');
      expect(noPromptResults[1].phase, TargetDeployPhase.failed);
      expect(noPromptResults[1].errorMessage, 'Page 访问令牌未保存，请编辑网关');

      final partialPromptResults = await controller.deployPublicKey(
        publicKeyOpenSsh: samplePublicKey,
        targets: [noCredHost, savedHost],
        promptCredentials: (host, {required bool isGateway}) async => null,
      );
      expect(partialPromptResults[0].phase, TargetDeployPhase.cancelled);
      expect(partialPromptResults[1].phase, TargetDeployPhase.deployed);
    });

    test('Mode 1: 未开启验证但开启切换时，部署成功后直接切换凭证并清除旧密码', () async {
      final localKey = await identities.saveWithPrivateKey(
        name: 'Direct Switch Key',
        username: 'root',
        privateKey: 'DIRECT_KEY',
      );
      await pump();

      const target = Host(
        id: 'direct-switch',
        name: 'Direct Switch',
        hostname: '10.8.1.1',
        username: 'root',
      );
      await hosts.save(target);
      await hosts.savePassword(target.id, 'legacy-pw');
      await trustHost(target);

      final results = await controller.deployPublicKey(
        publicKeyOpenSsh: samplePublicKey,
        targets: [target],
        localIdentityToBind: localKey,
        verifyKeyLogin: false,
        switchTargetToIdentity: true,
      );

      expect(results.single.phase, TargetDeployPhase.deployed);
      expect(results.single.verificationPassed, isNull);
      expect(results.single.switchedToIdentity, isTrue);
      expect(engine.connects, hasLength(1));
      expect((await hosts.findSaved(target.id))?.identityId, localKey.id);
      expect(await hosts.passwordOf(target.id), isNull);
    });

    test('引擎会话不支持 PublicKeyDeploySession 时关闭会话并返回清晰错误', () async {
      const host = Host(id: 'plain', name: 'Plain', hostname: '10.6.0.1');
      await hosts.save(host);
      await hosts.savePassword(host.id, 'pw');
      await trustHost(host);

      final plainSession = _FakeBaseSession();
      engine.onConnect = (h, c, v, cancelled, g) async => plainSession;

      final results = await controller.deployPublicKey(
        publicKeyOpenSsh: samplePublicKey,
        targets: [host],
      );

      expect(results.single.phase, TargetDeployPhase.failed);
      expect(results.single.errorMessage, '当前引擎不支持免密部署操作');
      expect(plainSession.closed, isTrue);
    });

    test('拒绝空公钥与包含换行或空字节的公钥', () async {
      const host = Host(id: 'h', name: 'H', hostname: '10.7.0.1');
      for (final badKey in [
        '   ',
        'ssh-ed25519 AAAA\nssh-ed25519 BBBB',
        'ssh-ed25519 AAAA\r',
        'ssh-ed25519 AAAA\x00',
      ]) {
        await expectLater(
          controller.deployPublicKey(publicKeyOpenSsh: badKey, targets: [host]),
          throwsA(isA<SshEngineException>()),
        );
      }
      expect(engine.connects, isEmpty);
    });

    test('buildTrustVerifyCommand 正确剥离 .pub、进行 POSIX 转义且绝不弱化主机指纹校验', () async {
      final identity = await identities.saveWithPassword(
        name: 'deploy-user',
        username: 'deploy',
        password: 'pw',
      );
      await pump();

      final standardTarget = Host(
        id: 't1',
        name: 'Standard',
        hostname: '10.0.0.2',
        port: 22,
        username: 'root',
        identityId: identity.id,
      );
      final cmd1 = controller.buildTrustVerifyCommand(
        target: standardTarget,
        remoteKeyFileName: 'id_ed25519.pub',
      );
      expect(cmd1, 'ssh -i ~/.ssh/id_ed25519 deploy@10.0.0.2');
      expect(cmd1, isNot(contains('StrictHostKeyChecking')));
      expect(cmd1, isNot(contains('UserKnownHostsFile')));

      const customPortTarget = Host(
        id: 't2',
        name: 'Custom Port',
        hostname: 'prod.example.com',
        port: 2222,
        username: 'root',
      );
      final cmd2 = controller.buildTrustVerifyCommand(
        target: customPortTarget,
        targetUsername: 'ubuntu',
        remoteKeyFileName: 'ops_key',
      );
      expect(cmd2, 'ssh -i ~/.ssh/ops_key -p 2222 ubuntu@prod.example.com');

      final cmdNoKey = controller.buildTrustVerifyCommand(
        target: customPortTarget,
      );
      expect(cmdNoKey, 'ssh -p 2222 root@prod.example.com');

      // 含空格、单引号、分号、命令替换和前导短横线时必须严格单引号转义并防止选项注入。
      const hostileTarget = Host(
        id: 't3',
        name: 'Hostile',
        hostname: r'10.0.0.3;$(id)',
        port: 22,
        username: "-oProxyCommand='evil'",
      );
      final cmdEscaped = controller.buildTrustVerifyCommand(
        target: hostileTarget,
        remoteKeyFileName: "my key's;id.pub",
      );
      expect(
        cmdEscaped,
        r"ssh -i ~/.ssh/'my key'\''s;id' -- '-oProxyCommand='\''evil'\''@10.0.0.3;$(id)'",
      );
      expect(cmdEscaped, isNot(contains('StrictHostKeyChecking')));
      expect(cmdEscaped, isNot(contains('UserKnownHostsFile')));
    });

    test('SessionKind.publicKeyDeploy 单例页签行为、排除策略、关闭不干扰终端且不进托盘活动会话', () async {
      final sessions = SessionController(engine: engine);
      addTearDown(sessions.onClose);

      const terminalHost = Host(
        id: 'term-host',
        name: 'Term Host',
        hostname: '10.10.0.1',
        username: 'root',
      );
      const terminalSession = Session(
        id: 'ssn-term-1',
        host: terminalHost,
        phase: SessionPhase.ready,
      );
      sessions.sessions.add(terminalSession);
      sessions.activate(terminalSession.id);

      final deployTabId = sessions.openGlobalPublicKeyDeploy();
      expect(deployTabId, SessionController.globalPublicKeyDeploySessionId);
      final deploySession = sessions.activeSession!;
      expect(deploySession.kind, SessionKind.publicKeyDeploy);
      expect(deploySession.kind.isInteractiveTerminal, isFalse);
      expect(deploySession.kind.usesGatewayEndpoint, isFalse);
      expect(deploySession.phase, SessionPhase.closed);
      expect(deploySession.title, '免密部署');
      expect(deploySession.address, isEmpty);
      expect(
        const Session(
          id: SessionController.settingsSessionId,
          host: Host(
            id: SessionController.settingsSessionId,
            name: '设置',
            hostname: '127.0.0.1',
          ),
          kind: SessionKind.settings,
          phase: SessionPhase.closed,
        ).address,
        isEmpty,
      );

      expect(sessions.recentHostIds, isEmpty);
      expect(sessions.hostActivity(deployTabId, gateway: false), (
        active: false,
        count: 0,
        ready: false,
        connecting: false,
      ));
      expect(sessions.canSplitTerminal(deployTabId), isFalse);
      expect(sessions.canRetry(deployTabId), isFalse);
      expect(sessions.canReconnect(deployTabId), isFalse);
      expect(await sessions.duplicateSession(deployTabId), isNull);

      await expectLater(
        sessions.open(
          terminalHost,
          const SshCredentials.password('pw'),
          kind: SessionKind.publicKeyDeploy,
        ),
        throwsArgumentError,
      );

      // 切回终端后再打开免密部署中心应复用单例并重新激活。
      sessions.activate(terminalSession.id);
      expect(sessions.openGlobalPublicKeyDeploy(), deployTabId);
      expect(sessions.activeSessionId.value, deployTabId);
      expect(
        sessions.sessions
            .where((s) => s.kind == SessionKind.publicKeyDeploy)
            .length,
        1,
      );

      // 托盘状态中必须排除 publicKeyDeploy（即便假设为存活状态也不计入活动会话）。
      final settings = SettingsController(
        repository: InMemorySettingsRepository(),
        secretStore: secrets,
      );
      addTearDown(settings.onClose);
      final tray = SystemTrayController(
        tray: FakeSystemTray(),
        settings: settings,
        sessions: sessions,
      );
      addTearDown(tray.onClose);
      sessions.sessions.add(
        const Session(
          id: 'synthetic-live-deploy',
          host: Host(id: 'synthetic', name: '免密部署', hostname: ''),
          kind: SessionKind.publicKeyDeploy,
          phase: SessionPhase.ready,
        ),
      );
      final trayState = tray.buildTrayState();
      expect(trayState.tooltip, contains('会话 1'));
      final activeSubmenu = trayState.items.firstWhere(
        (item) => item.label.contains('活动会话'),
      );
      expect(activeSubmenu.children, hasLength(1));
      expect(activeSubmenu.children.single.id, 'session.focus:ssn-term-1');
      sessions.sessions.removeWhere((s) => s.id == 'synthetic-live-deploy');

      // 关闭免密部署中心无需确认，且不会影响其他正在运行的终端会话。
      await sessions.requestTabClose([
        deployTabId,
      ], confirm: (_) async => fail('免密部署中心标签无需关闭确认'));
      expect(sessions.sessions.map((s) => s.id), [terminalSession.id]);
      expect(sessions.activeSessionId.value, terminalSession.id);

      // 关闭后可再次打开。
      expect(sessions.openGlobalPublicKeyDeploy(), deployTabId);
      expect(sessions.activeSessionId.value, deployTabId);
    });

    test('openDeployCenter 支持预设切换、重复触发递增版本与消费预设', () async {
      final sessions = SessionController(engine: engine);
      addTearDown(sessions.onClose);
      final wired = PublicKeyDeployController(
        engine: engine,
        hosts: hosts,
        gateways: gateways,
        identities: identities,
        knownHosts: knownHosts,
        sessions: sessions,
      );
      addTearDown(wired.onClose);

      const identity = Identity(
        id: 'id-1',
        name: 'Ops Key',
        username: 'ops',
        authType: AuthType.privateKey,
      );
      const sourceHost = Host(
        id: 'src-1',
        name: 'Bastion',
        hostname: '10.0.0.10',
        username: 'ops',
      );

      final firstId = wired.openDeployCenter(initialIdentity: identity);
      expect(firstId, SessionController.globalPublicKeyDeploySessionId);
      expect(
        sessions.activeSessionId.value,
        SessionController.globalPublicKeyDeploySessionId,
      );
      expect(
        wired.activePreset.value,
        const PublicKeyDeployPreset(
          mode: PublicKeySourceMode.localIdentity,
          identityId: 'id-1',
        ),
      );
      expect(wired.presetVersion.value, 1);

      // 重复点击同一凭证仍递增 presetVersion 以触发界面重聚焦。
      wired.openDeployCenter(initialIdentity: identity);
      expect(wired.presetVersion.value, 2);

      wired.openDeployCenter(initialSourceHost: sourceHost);
      expect(
        wired.activePreset.value,
        const PublicKeyDeployPreset(
          mode: PublicKeySourceMode.remoteHost,
          sourceHostId: 'src-1',
        ),
      );
      expect(wired.presetVersion.value, 3);

      final consumed = wired.consumeActivePreset();
      expect(consumed?.sourceHostId, 'src-1');
      expect(wired.activePreset.value, isNull);

      // 无参数打开（如顶栏按钮）不会留下陈旧预设，也不会递增 presetVersion。
      wired.openDeployCenter(initialIdentity: identity);
      expect(wired.presetVersion.value, 4);
      wired.openDeployCenter();
      expect(wired.activePreset.value, isNull);
      expect(wired.presetVersion.value, 4);
    });

    test('响应式运行状态、并发保护、cancelActiveDeploy、跨页签保留、重试合并与清理', () async {
      final sessions = SessionController(engine: engine);
      addTearDown(sessions.onClose);
      final wired = PublicKeyDeployController(
        engine: engine,
        hosts: hosts,
        gateways: gateways,
        identities: identities,
        knownHosts: knownHosts,
        sessions: sessions,
      );
      addTearDown(wired.onClose);

      final localKey = await identities.saveWithPrivateKey(
        name: 'Deploy Key',
        username: 'ops',
        privateKey: 'PRIVATE_KEY_BODY',
      );
      await pump();

      const h1 = Host(id: 'r1', name: 'R1', hostname: '10.11.0.1');
      const h2 = Host(id: 'r2', name: 'R2', hostname: '10.11.0.2');
      const h3 = Host(id: 'r3', name: 'R3', hostname: '10.11.0.3');
      for (final h in [h1, h2, h3]) {
        await hosts.save(h);
        await hosts.savePassword(h.id, 'pw');
        await trustHost(h);
      }

      final h1Started = Completer<void>();
      final allowH1Finish = Completer<void>();
      var failH2 = true;
      engine.onConnect =
          (host, creds, verifyHostKey, cancelled, gateway) async {
            if (host.id == 'r1') {
              if (!h1Started.isCompleted) h1Started.complete();
              await allowH1Finish.future;
              return _FakeDeploySession();
            }
            if (host.id == 'r2' && failH2) {
              throw const SshEngineException('网络不可达');
            }
            if (host.id == 'r3' && creds.authType == AuthType.privateKey) {
              throw const SshEngineException('公钥认证失败');
            }
            return _FakeDeploySession();
          };

      wired.openDeployCenter(initialIdentity: localKey);
      final runFuture = wired.deployPublicKey(
        publicKeyOpenSsh: samplePublicKey,
        targets: [h1, h2, h3],
        localIdentityToBind: localKey,
        sourceMode: PublicKeySourceMode.localIdentity,
        verifyKeyLogin: true,
        switchTargetToIdentity: false,
      );

      await h1Started.future;
      expect(wired.isDeploying.value, isTrue);
      expect(wired.totalRunTargetCount, 3);
      expect(wired.completedRunTargetCount, 0);
      expect(wired.hasActiveRunResults, isTrue);
      expect(wired.activeRunResults['r2']?.phase, TargetDeployPhase.pending);
      expect(wired.activeRunResults['r3']?.phase, TargetDeployPhase.pending);

      // 部署进行中 clearActiveRunResults 为无操作，且拒绝并发重叠部署。
      wired.clearActiveRunResults();
      expect(wired.activeRunResults, hasLength(3));
      await expectLater(
        wired.deployPublicKey(publicKeyOpenSsh: samplePublicKey, targets: [h1]),
        throwsA(
          isA<SshEngineException>().having(
            (e) => e.message,
            'message',
            '已有正在进行的免密部署任务，请等待完成或先取消',
          ),
        ),
      );
      expect(wired.isDeploying.value, isTrue);

      // 关闭页签后继续运行并在完成后保留结果。
      await sessions.close(SessionController.globalPublicKeyDeploySessionId);
      allowH1Finish.complete();
      await runFuture;

      expect(wired.isDeploying.value, isFalse);
      expect(wired.totalRunTargetCount, 3);
      expect(wired.completedRunTargetCount, 3);
      // r1: 成功且验证通过；r2: 失败；r3: 部署成功但验证失败（计入 failedRunTargetCount，不计入 succeeded）。
      expect(wired.succeededRunTargetCount, 1);
      expect(wired.failedRunTargetCount, 2);
      expect(wired.cancelledRunTargetCount, 0);
      expect(wired.retryableRunTargetCount, 2);
      expect(wired.deployedRunTargetCount, 1);
      expect(wired.existingRunTargetCount, 0);
      expect(wired.activeRunTargetIds, orderedEquals(['r1', 'r2', 'r3']));
      expect(() => wired.activeRunResults.clear(), throwsUnsupportedError);
      expect(
        wired.matchesActiveRun(
          mode: PublicKeySourceMode.localIdentity,
          identityId: localKey.id,
          publicKeyOpenSsh: samplePublicKey,
        ),
        isTrue,
      );
      expect(
        wired.matchesActiveRun(
          mode: PublicKeySourceMode.remoteHost,
          sourceHostId: 'r1',
        ),
        isFalse,
      );

      // 重新打开页签时状态完好保留。
      wired.openDeployCenter();
      expect(wired.activeRunResults, hasLength(3));

      // retainPreviousResults: true 重试失败项 r2 时，保留 r1 与 r3 的结果并更新 r2。
      failH2 = false;
      await wired.deployPublicKey(
        publicKeyOpenSsh: samplePublicKey,
        targets: [h2],
        localIdentityToBind: localKey,
        sourceMode: PublicKeySourceMode.localIdentity,
        retainPreviousResults: true,
        onTargetUpdate: (update) {
          expect(wired.activeRunTargetIds, orderedEquals(['r1', 'r2', 'r3']));
          expect(wired.completedRunTargetCount, update.isFinished ? 3 : 2);
          expect(wired.failedRunTargetCount, 1);
          expect(wired.retryableRunTargetCount, 1);
        },
      );
      expect(wired.totalRunTargetCount, 3);
      expect(wired.succeededRunTargetCount, 2);
      expect(wired.failedRunTargetCount, 1);
      expect(wired.activeRunResults['r2']?.phase, TargetDeployPhase.deployed);

      // 删除目标主机清理对应结果；清空后归零。
      await wired.handleHostRemoved('r3');
      expect(wired.totalRunTargetCount, 2);
      expect(wired.completedRunTargetCount, 2);
      expect(wired.retryableRunTargetCount, 0);
      expect(wired.failedRunTargetCount, 0);
      expect(wired.succeededRunTargetCount, 2);

      wired.clearActiveRunResults();
      expect(wired.hasActiveRunResults, isFalse);
      expect(wired.totalRunTargetCount, 0);
      expect(wired.completedRunTargetCount, 0);
      expect(wired.succeededRunTargetCount, 0);
      expect(wired.activeRunMode.value, isNull);
      expect(wired.activeRunPublicKey.value, isNull);
      expect(wired.activeRunIdentityId.value, isNull);
      expect(wired.activeRunSourceHostId.value, isNull);
      expect(wired.activeRunRemoteKeyFileName.value, isNull);
    });

    test('重复目标只统计最后状态，保留结果重试一次发布所有待处理目标', () async {
      const a = Host(id: 'a', name: 'A', hostname: 'a.test');
      const b = Host(id: 'b', name: 'B', hostname: 'b.test');
      const c = Host(id: 'c', name: 'C', hostname: 'c.test');
      final result = await controller.deployPublicKey(
        publicKeyOpenSsh: samplePublicKey,
        targets: [a, b, a],
        cancelled: Future<void>.value(),
      );
      expect(result, hasLength(3));
      expect(controller.activeRunTargetIds, orderedEquals(['a', 'b']));
      expect(controller.completedRunTargetCount, 2);
      expect(controller.cancelledRunTargetCount, 2);
      expect(controller.retryableRunTargetCount, 2);
      await controller.deployPublicKey(
        publicKeyOpenSsh: samplePublicKey,
        targets: [b, c],
        cancelled: Future<void>.value(),
        retainPreviousResults: true,
        onTargetUpdate: (update) {
          expect(controller.activeRunTargetIds, orderedEquals(['a', 'b', 'c']));
          if (update.host.id == 'b') {
            expect(
              controller.activeRunResults['c']?.phase,
              TargetDeployPhase.pending,
            );
            expect(controller.completedRunTargetCount, 2);
          }
        },
      );
      expect(controller.completedRunTargetCount, 3);
      expect(controller.cancelledRunTargetCount, 3);
      expect(controller.retryableRunTargetCount, 3);
      await controller.handleHostRemoved('a');
      expect(controller.activeRunTargetIds, orderedEquals(['b', 'c']));
      expect(controller.cancelledRunTargetCount, 2);
    });

    test('cancelActiveDeploy 可在任意位置立即取消进行中的部署任务', () async {
      const h1 = Host(id: 'ca1', name: 'CA1', hostname: '10.12.0.1');
      const h2 = Host(id: 'ca2', name: 'CA2', hostname: '10.12.0.2');
      for (final h in [h1, h2]) {
        await hosts.save(h);
        await hosts.savePassword(h.id, 'pw');
        await trustHost(h);
      }

      final connectedH1 = Completer<void>();
      engine.onConnect =
          (host, creds, verifyHostKey, cancelled, gateway) async {
            if (host.id == 'ca1') {
              connectedH1.complete();
              await cancelled;
              throw const SshEngineException('连接已取消');
            }
            return _FakeDeploySession();
          };

      final future = controller.deployPublicKey(
        publicKeyOpenSsh: samplePublicKey,
        targets: [h1, h2],
        sourceMode: PublicKeySourceMode.remoteHost,
        sourceHostId: 'src-host',
        remoteKeyFileName: 'id_ed25519.pub',
      );

      await connectedH1.future;
      expect(controller.isDeploying.value, isTrue);
      expect(controller.activeRunSourceHostId.value, 'src-host');
      expect(controller.activeRunRemoteKeyFileName.value, 'id_ed25519.pub');

      controller.cancelActiveDeploy();
      final results = await future;

      expect(controller.isDeploying.value, isFalse);
      expect(results.map((r) => r.phase), [
        TargetDeployPhase.cancelled,
        TargetDeployPhase.cancelled,
      ]);
      expect(controller.cancelledRunTargetCount, 2);
      expect(controller.failedRunTargetCount, 0);
      expect(controller.retryableRunTargetCount, 2);

      // 删除源主机时清空整次 Mode 2 缓存结果。
      await controller.handleHostRemoved('src-host');
      expect(controller.hasActiveRunResults, isFalse);
    });

    test('InMemoryBinding 将 SessionController 与主机删除清理正确装配到免密部署控制器', () async {
      Get.reset();
      addTearDown(Get.reset);
      InMemoryBinding().dependencies();

      final deploy = Get.find<PublicKeyDeployController>();
      final sessions = Get.find<SessionController>();
      final hostCtrl = Get.find<HostController>();

      const source = Host(
        id: 'wired-src',
        name: 'Wired Source',
        hostname: '10.13.0.1',
      );
      await hostCtrl.save(source);
      await pump();

      final tabId = deploy.openDeployCenter(initialSourceHost: source);
      expect(tabId, SessionController.globalPublicKeyDeploySessionId);
      expect(sessions.activeSession?.kind, SessionKind.publicKeyDeploy);
      expect(deploy.activePreset.value?.sourceHostId, 'wired-src');

      await hostCtrl.remove(source.id);
      expect(deploy.activePreset.value, isNull);
    });

    test('matchesActiveRun 拒绝空或缺失的来源 ID，避免 null == null 误判匹配', () async {
      const target = Host(id: 'm1', name: 'M1', hostname: '10.14.0.1');
      await hosts.save(target);
      await hosts.savePassword(target.id, 'pw');
      await trustHost(target);

      // Mode 1 且未传入 localIdentityToBind（activeRunIdentityId == null）。
      await controller.deployPublicKey(
        publicKeyOpenSsh: samplePublicKey,
        targets: [target],
        sourceMode: PublicKeySourceMode.localIdentity,
      );
      expect(controller.activeRunIdentityId.value, isNull);
      expect(
        controller.matchesActiveRun(
          mode: PublicKeySourceMode.localIdentity,
          identityId: null,
        ),
        isFalse,
      );
      expect(
        controller.matchesActiveRun(
          mode: PublicKeySourceMode.localIdentity,
          identityId: '',
        ),
        isFalse,
      );

      // Mode 2 且未传入 sourceHostId（activeRunSourceHostId == null）。
      await controller.deployPublicKey(
        publicKeyOpenSsh: samplePublicKey,
        targets: [target],
        sourceMode: PublicKeySourceMode.remoteHost,
      );
      expect(controller.activeRunSourceHostId.value, isNull);
      expect(
        controller.matchesActiveRun(
          mode: PublicKeySourceMode.remoteHost,
          sourceHostId: null,
        ),
        isFalse,
      );
      expect(
        controller.matchesActiveRun(
          mode: PublicKeySourceMode.remoteHost,
          sourceHostId: '',
        ),
        isFalse,
      );

      // Mode 2 传入合法 sourceHostId 时仅精确匹配该源主机。
      await controller.deployPublicKey(
        publicKeyOpenSsh: samplePublicKey,
        targets: [target],
        sourceMode: PublicKeySourceMode.remoteHost,
        sourceHostId: 'src-valid',
      );
      expect(
        controller.matchesActiveRun(
          mode: PublicKeySourceMode.remoteHost,
          sourceHostId: 'src-valid',
        ),
        isTrue,
      );
      expect(
        controller.matchesActiveRun(
          mode: PublicKeySourceMode.remoteHost,
          sourceHostId: null,
        ),
        isFalse,
      );
    });
  });
}
