import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/identities/identity_controller.dart';
import 'package:pagashell/domain/entities/connection_configuration.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/identity.dart';
import 'package:pagashell/infrastructure/db/app_database.dart';
import 'package:pagashell/infrastructure/db/drift_configuration_repository.dart';
import 'package:pagashell/infrastructure/db/drift_host_repository.dart';
import 'package:pagashell/infrastructure/db/drift_identity_repository.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';

void main() {
  test('schema 23 升级保留 SSH 服务，Mosh 共享 SSH 凭证并往返 UDP 设置', () async {
    final directory = await Directory.systemTemp.createTemp('mosh-schema-');
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/db.sqlite');
    final old = AppDatabase.forTesting(NativeDatabase(file));
    const ssh = Host(
      id: 'first',
      name: 'SSH',
      hostname: 'ssh.test',
      identityId: 'credential',
    );
    const identity = Identity(
      id: 'credential',
      name: 'Ops',
      username: 'dev',
      authType: AuthType.agent,
    );
    await DriftHostRepository(old).upsert(ssh);
    await DriftIdentityRepository(old).upsert(identity);
    await old.customStatement('ALTER TABLE hosts DROP COLUMN mosh_enabled');
    await old.customStatement('ALTER TABLE hosts DROP COLUMN mosh_udp_ports');
    await old.customStatement('PRAGMA user_version = 23');
    await old.close();

    final db = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(db.close);
    final hosts = DriftHostRepository(db);
    final previous = (await hosts.getAll()).single;
    expect(previous.isSsh, isTrue);
    expect(previous.moshEnabled, isFalse);
    expect(previous.supportsSshChannels, isTrue);
    expect(previous.identityId, identity.id);
    expect(previous.moshUdpPorts, isNull);
    const mobile = Host(
      id: 'second',
      name: 'Mosh',
      hostname: 'mobile.test',
      port: 2200,
      moshEnabled: true,
      identityId: 'credential',
      moshUdpPorts: '60005:60012',
    );
    await hosts.upsert(mobile);
    final saved = ConnectionConfiguration(
      services: await hosts.getAll(),
      identities: await DriftIdentityRepository(db).getAll(),
    );
    final json = saved.toJson();
    expect(json['version'], 8);
    final restored = ConnectionConfiguration.fromJson(json);
    final mosh = restored.services.singleWhere((h) => h.moshEnabled);
    expect(mosh.port, 2200);
    expect(mosh.moshUdpPorts, mobile.moshUdpPorts);
    expect(mosh.identityId, identity.id);
    expect(mosh.isSsh, isTrue);
    expect(mosh.supportsSshChannels, isFalse);
    final plain = mosh.copyWith(moshEnabled: false);
    expect(plain.moshUdpPorts, isNull);
    expect(plain.supportsSshChannels, isTrue);
    expect(plain.identityId, identity.id);
    expect(restored.identities.single.serviceType, ServiceType.ssh);
    Identity credential(AuthType auth) =>
        Identity(id: 'id', name: 'name', username: 'dev', authType: auth);
    for (final auth in [
      AuthType.password,
      AuthType.privateKey,
      AuthType.agent,
    ]) {
      expect(credential(auth).supports(mosh.serviceType), isTrue);
    }
    expect(
      credential(AuthType.password)
          .copyWith(serviceType: ServiceType.rdp)
          .supports(mosh.serviceType),
      isFalse,
    );
    final own = mosh.copyWith(
      identityId: null,
      sshAuth: SshServiceAuth.privateKey,
      moshUdpPorts: null,
    );
    await hosts.upsert(own);
    final updated = (await hosts.getAll()).singleWhere((h) => h.moshEnabled);
    expect(updated.moshUdpPorts, isNull);
    expect(updated.sshAuth, SshServiceAuth.privateKey);
  });

  test('仅启用 Mosh 的 SSH 服务导出开关，自动分配端口时也能正确导入', () {
    const host = Host(id: 'm', name: 'Ops', hostname: 'mobile.test');
    final json = ConnectionConfiguration(services: [host]).toJson();
    expect(json['version'], 5);
    Map<String, Object?> record(Map<String, Object?> config) =>
        (config['services']! as List).single as Map<String, Object?>;
    expect(record(json), isNot(contains('moshEnabled')));
    final exported = ConnectionConfiguration(
      services: [host.copyWith(moshEnabled: true)],
    ).toJson();
    expect(exported['version'], 8);
    expect(record(exported)['serviceType'], 'ssh');
    expect(record(exported)['moshEnabled'], isTrue);
    expect(record(exported), isNot(contains('moshUdpPorts')));
    final restored = ConnectionConfiguration.fromJson(exported);
    expect(restored.services.single.moshEnabled, isTrue);
    expect(restored.services.single.moshUdpPorts, isNull);
    for (final value in ['true', 1, null]) {
      record(exported)['moshEnabled'] = value;
      expect(
        () => ConnectionConfiguration.fromJson(exported),
        throwsA(isA<ConfigurationException>()),
      );
    }
  });

  test('Mosh 配置拒绝无效端口、网关、非 SSH 凭证和其他类型误带 UDP 字段', () {
    const host = Host(
      id: 'm',
      name: 'Mobile',
      hostname: 'host.test',
      moshEnabled: true,
    );
    expect(host.port, 22);
    for (final port in ['1', '60001', '1:65535']) {
      expect(host.copyWith(moshUdpPorts: port).hasValidServiceAuth, isTrue);
    }
    for (final invalid in [
      for (final port in [
        '',
        '0',
        '-1',
        '1:',
        '12:8',
        '1:65536',
        '99;id',
        '80\n',
      ])
        host.copyWith(moshUdpPorts: port),
      host.copyWith(gatewayId: 'jump'),
      host.copyWith(gatewayType: GatewayType.page),
      host.copyWith(moshEnabled: false, moshUdpPorts: '60001'),
      host.copyWith(serviceType: ServiceType.telnet),
      host.copyWith(serviceType: ServiceType.rdp),
    ]) {
      expect(invalid.hasValidServiceAuth, isFalse);
      expect(
        ConnectionConfiguration(services: [invalid]).validate,
        throwsA(isA<ConfigurationException>()),
      );
    }
    for (final type in [ServiceType.rdp, ServiceType.telnet]) {
      expect(
        ConnectionConfiguration(
          services: [host.copyWith(identityId: 'id')],
          identities: [
            Identity(
              id: 'id',
              name: 'name',
              username: 'user',
              authType: AuthType.password,
              serviceType: type,
            ),
          ],
        ).validate,
        throwsA(isA<ConfigurationException>()),
      );
    }
  });

  test('schema 22 升级后保留已有凭证绑定并可保存服务自身认证', () async {
    final directory = await Directory.systemTemp.createTemp(
      'service-auth-schema-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/db.sqlite');
    final old = AppDatabase.forTesting(NativeDatabase(file));
    const host = Host(
      id: 'service',
      name: 'Saved service',
      hostname: 'service.test',
      identityId: 'existing-identity',
    );
    await DriftHostRepository(old).upsert(host);
    await old.customStatement('ALTER TABLE hosts DROP COLUMN ssh_auth');
    await old.customStatement(
      'ALTER TABLE hosts DROP COLUMN ssh_agent_fingerprint',
    );
    await old.customStatement('PRAGMA user_version = 22');
    await old.close();

    final upgraded = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(upgraded.close);
    final repository = DriftHostRepository(upgraded);
    final existing = (await repository.getAll()).single;
    expect(existing.identityId, host.identityId);
    expect(existing.sshAuth, isNull);
    const fingerprint = 'SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
    await repository.upsert(
      existing.copyWith(
        identityId: null,
        sshAuth: SshServiceAuth.agent,
        sshAgentFingerprint: fingerprint,
      ),
    );
    final saved = (await repository.getAll()).single;
    expect(saved.identityId, isNull);
    expect(saved.sshAuth, SshServiceAuth.agent);
    expect(saved.sshAgentFingerprint, fingerprint);
  });

  test('schema 21 升级添加 Agent 指纹列并保留原凭证', () async {
    final directory = await Directory.systemTemp.createTemp(
      'ssh-agent-schema-',
    );
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/db.sqlite');
    final old = AppDatabase.forTesting(NativeDatabase(file));
    const password = Identity(
      id: 'password',
      name: 'Existing',
      username: 'operator',
      authType: AuthType.password,
      secretRef: 'secret-ref',
    );
    await DriftIdentityRepository(old).upsert(password);
    await old.customStatement(
      'ALTER TABLE identities DROP COLUMN agent_fingerprint',
    );
    await old.customStatement('PRAGMA user_version = 21');
    await old.close();

    final upgraded = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(upgraded.close);
    final repository = DriftIdentityRepository(upgraded);
    final existing = (await repository.getAll()).single;
    expect(existing.authType, AuthType.password);
    expect(existing.secretRef, password.secretRef);
    expect(existing.agentFingerprint, isNull);

    const agent = Identity(
      id: 'an-agent',
      name: 'Agent key',
      username: 'operator',
      authType: AuthType.agent,
      agentFingerprint: 'SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
    );
    await repository.upsert(agent);
    final saved = (await repository.getAll()).singleWhere(
      (i) => i.id == agent.id,
    );
    expect(saved.agentFingerprint, agent.agentFingerprint);
    expect(saved.secretRef, isNull);
  });

  test('schema 13 升级保留旧凭证，RDP 域写入重开后保留并可清空', () async {
    final directory = await Directory.systemTemp.createTemp('rdp-domain-');
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/db.sqlite');
    final old = AppDatabase.forTesting(NativeDatabase(file));
    await DriftIdentityRepository(old).upsert(
      const Identity(
        id: 'rdp',
        name: 'Windows',
        username: 'operator',
        authType: AuthType.password,
        serviceType: ServiceType.rdp,
        secretRef: 'sec-rdp',
      ),
    );
    await old.customStatement('ALTER TABLE identities DROP COLUMN rdp_domain');
    await old.customStatement('PRAGMA user_version = 13');
    await old.close();

    final upgraded = AppDatabase.forTesting(NativeDatabase(file));
    final repository = DriftIdentityRepository(upgraded);
    final existing = (await repository.getAll()).single;
    expect(existing.username, 'operator');
    expect(existing.serviceType, ServiceType.rdp);
    expect(existing.secretRef, 'sec-rdp');
    expect(existing.rdpDomain, isNull);
    await repository.upsert(existing.copyWith(rdpDomain: 'CORP'));
    await upgraded.close();

    final reopened = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(reopened.close);
    final savedRepository = DriftIdentityRepository(reopened);
    final saved = (await savedRepository.getAll()).single;
    expect(saved.rdpDomain, 'CORP');
    await savedRepository.upsert(saved.copyWith(name: 'Renamed'));
    expect((await savedRepository.getAll()).single.rdpDomain, 'CORP');
    await savedRepository.upsert(saved.copyWith(rdpDomain: null));
    expect((await savedRepository.getAll()).single.rdpDomain, isNull);
  });

  test('schema 10 迁移按绑定拆分共享凭证，保留原密文引用及独立凭证', () async {
    final directory = await Directory.systemTemp.createTemp('vnc-migration-');
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/db.sqlite');
    final old = AppDatabase.forTesting(NativeDatabase(file));
    final identities = DriftIdentityRepository(old);
    for (final id in ['shared', 'rdp-only', 'unused']) {
      await identities.upsert(
        Identity(
          id: id,
          name: id,
          username: 'user',
          authType: AuthType.password,
          secretRef: 'sec-$id',
        ),
      );
    }
    final hosts = DriftHostRepository(old);
    await hosts.upsert(
      const Host(
        id: 'ssh',
        name: 'SSH',
        hostname: 'ssh.test',
        identityId: 'shared',
      ),
    );
    await hosts.upsert(
      const Host(
        id: 'rdp',
        name: 'RDP',
        hostname: 'rdp.test',
        identityId: 'shared',
        serviceType: ServiceType.rdp,
      ),
    );
    await hosts.upsert(
      const Host(
        id: 'rdp2',
        name: 'RDP2',
        hostname: 'rdp2.test',
        identityId: 'rdp-only',
        serviceType: ServiceType.rdp,
      ),
    );
    await old.customStatement(
      'ALTER TABLE identities DROP COLUMN service_type',
    );
    await old.customStatement(
      'ALTER TABLE hosts DROP COLUMN proxy_config_json',
    );
    await old.customStatement('ALTER TABLE identities DROP COLUMN rdp_domain');
    await old.customStatement('PRAGMA user_version = 10');
    await old.close();
    final db = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(db.close);
    final saved = await DriftIdentityRepository(db).getAll();
    expect(saved.length, 4);
    expect(saved.every((i) => i.rdpDomain == null), isTrue);
    expect(
      saved.singleWhere((i) => i.id == 'shared').serviceType,
      ServiceType.ssh,
    );
    expect(
      saved.singleWhere((i) => i.id == 'rdp-only').serviceType,
      ServiceType.rdp,
    );
    expect(
      saved.singleWhere((i) => i.id == 'unused').serviceType,
      ServiceType.ssh,
    );
    final clone = saved.singleWhere((i) => i.id.startsWith('shared-'));
    expect(clone.serviceType, ServiceType.rdp);
    expect(clone.secretRef, 'sec-shared');
    expect(
      (await DriftHostRepository(
        db,
      ).getAll()).singleWhere((h) => h.id == 'rdp').identityId,
      clone.id,
    );

    final vault = InMemorySecretStore();
    await vault.put('sec-shared', 'original');
    final controller = IdentityController(
      repository: DriftIdentityRepository(db),
      secretStore: vault,
    );
    controller.identities.assignAll(saved);
    await controller.updateIdentity(
      id: clone.id,
      name: clone.name,
      username: clone.username,
      password: 'new-password',
    );
    final updated = (await DriftIdentityRepository(
      db,
    ).getAll()).singleWhere((i) => i.id == clone.id);
    expect(updated.secretRef, isNot('sec-shared'));
    expect(await vault.read('sec-shared'), 'original');
    expect(await vault.read(updated.secretRef!), 'new-password');
  });

  test('删除共享旧密文的一个凭证不会删除另一条仍使用的密文', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final repository = DriftIdentityRepository(db);
    for (final id in ['a', 'b']) {
      await repository.upsert(
        Identity(
          id: id,
          name: id,
          username: 'user',
          authType: AuthType.password,
          secretRef: 'shared',
        ),
      );
    }
    final vault = InMemorySecretStore();
    await vault.put('shared', 'original');
    final controller = IdentityController(
      repository: repository,
      secretStore: vault,
    );
    await controller.remove('a');
    expect(await vault.read('shared'), 'original');
    await controller.remove('b');
    expect(await vault.read('shared'), isNull);
  });

  test('旧版配置拆分共享 SSH/RDP 凭证，VNC 配置和密文跨设备往返', () async {
    final legacy = ConnectionConfiguration(
      identities: const [
        Identity(
          id: 'i',
          name: 'Login',
          username: 'user',
          authType: AuthType.password,
        ),
      ],
      services: const [
        Host(id: 'ssh', name: 'SSH', hostname: 'ssh', identityId: 'i'),
        Host(
          id: 'rdp',
          name: 'RDP',
          hostname: 'rdp',
          identityId: 'i',
          serviceType: ServiceType.rdp,
        ),
      ],
      identitySecrets: const {'i': 'original'},
    ).toJson();
    legacy['version'] = 1;
    final migrated = ConnectionConfiguration.fromJson(
      Map<String, dynamic>.from(legacy),
    );
    expect(migrated.identities.map((i) => i.serviceType).toSet(), {
      ServiceType.ssh,
      ServiceType.rdp,
    });
    expect(migrated.identitySecrets.values, everyElement('original'));
    expect(
      migrated.services[0].identityId,
      isNot(migrated.services[1].identityId),
    );

    const config = ConnectionConfiguration(
      identities: [
        Identity(
          id: 'v',
          name: 'VNC login',
          username: '',
          authType: AuthType.password,
          serviceType: ServiceType.vnc,
        ),
      ],
      services: [
        Host(
          id: 'vnc',
          name: 'VNC',
          hostname: 'vnc.test',
          port: 5900,
          serviceType: ServiceType.vnc,
          identityId: 'v',
        ),
      ],
      identitySecrets: {'v': 'test-vnc-password'},
    );
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final vault = InMemorySecretStore();
    final repository = DriftConfigurationRepository(db, vault);
    await repository.merge(
      ConnectionConfiguration.fromJson(
        Map<String, dynamic>.from(config.toJson()),
      ),
    );
    expect((await repository.read()).toJson(), config.toJson());
    expect(
      (await DriftIdentityRepository(
        db,
      ).getAll()).single.supports(ServiceType.ssh),
      isFalse,
    );
    final invalid = config.toJson();
    (invalid['identities']! as List<Map<String, Object?>>)
            .single['serviceType'] =
        'ssh';
    expect(
      () =>
          ConnectionConfiguration.fromJson(Map<String, dynamic>.from(invalid)),
      throwsA(isA<ConfigurationException>()),
    );
  });
}
