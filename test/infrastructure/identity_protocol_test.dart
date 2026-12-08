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
