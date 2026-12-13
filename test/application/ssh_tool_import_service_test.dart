import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/configuration/ssh_tool_import_service.dart';
import 'package:pagashell/application/folders/folder_controller.dart';
import 'package:pagashell/application/gateways/gateway_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/identities/identity_controller.dart';
import 'package:pagashell/domain/entities/folder.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/import/parsers/ssh_tool_import_dispatcher.dart';
import 'package:pagashell/domain/import/ssh_tool_import.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/infrastructure/db/app_database.dart';
import 'package:pagashell/infrastructure/db/drift_folder_repository.dart';
import 'package:pagashell/infrastructure/db/drift_host_repository.dart';
import 'package:pagashell/infrastructure/db/drift_host_tree_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_folder_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_tree_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_identity_folder_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_identity_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_identity_tree_repository.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';
import 'package:path/path.dart' as p;

import '../support/in_memory_binding.dart';

class _KeyValidator implements PrivateKeyValidator, SshEngine {
  final validated = <String>[];

  @override
  Future<void> validatePrivateKey(
    String privateKey, {
    String? passphrase,
  }) async {
    validated.add(privateKey);
  }

  @override
  Future<SshEngineSession> connect(
    Host host,
    SshCredentials credentials, {
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
  }) => throw StateError('Import must never connect');
}

class _FailingHostRepository extends InMemoryHostRepository {
  _FailingHostRepository(this.shouldFail);

  final bool Function(Host host) shouldFail;

  @override
  Future<void> upsert(Host host) async {
    if (shouldFail(host)) {
      throw StateError('simulated host save failure');
    }
    await super.upsert(host);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(Get.reset);

  test('scans directories while ignoring symlinks and saves folders, keys, gateways, and opted-in passwords', () async {
    final validator = _KeyValidator();
    final binding = InMemoryBinding(sshEngine: validator)..dependencies();
    final tempDir = Directory.systemTemp.createTempSync('paga-tool-import-');
    addTearDown(() => tempDir.deleteSync(recursive: true));

    final keyFile = File(p.join(tempDir.path, 'id_ed25519'))
      ..writeAsStringSync('local-key-material');

    final sessionsDir = Directory('${tempDir.path}/xshell/Prod/Web')
      ..createSync(recursive: true);
    File('${sessionsDir.path}/web01.xsh').writeAsStringSync('''
[SessionInfo]
Description=Production Web

[CONNECTION]
Protocol=SSH2
Host=10.1.0.10
Port=22

[CONNECTION:AUTHENTICATION]
UserName=deploy
UserKey=${keyFile.path}
''');
    File('${sessionsDir.path}/ignored.txt').writeAsStringSync('not xsh');

    final readFiles = await SshToolImportService.readDirectory(
      '${tempDir.path}/xshell',
      source: SshImportSource.xshell,
    );
    expect(readFiles.map((f) => f.relativePath), ['Prod/Web/web01.xsh']);

    final hosts = Get.find<HostController>();
    final folders = Get.find<FolderController>();
    final gateways = Get.find<GatewayController>();
    final identities = Get.find<IdentityController>();

    final baseFolder = await folders.create(name: 'Migrated');
    final existingSub = await folders.create(
      name: 'Prod',
      parentId: baseFolder.id,
    );

    final service = SshToolImportService(
      hosts: hosts,
      folders: folders,
      gateways: gateways,
      identities: identities,
      home: tempDir.path,
    );

    final preview = parseSshToolImport(
      source: SshImportSource.xshell,
      files: readFiles,
      localUsername: 'tester',
    );
    final webEntry = preview.entries.single;
    final resolvedKey = await service.findKey(webEntry.endpoint!);
    expect(resolvedKey, keyFile.path);

    // Combine with an Electerm-like entry that has plaintext password, tags,
    // inline private key, and a single-hop jump host.
    final extraEntries = [
      webEntry,
      ImportedServiceEntry(
        name: 'App With Password',
        source: SshImportSource.termius,
        folderPath: const ['Prod', 'Apps'],
        note: 'Has password',
        tags: const ['prod', 'api'],
        plaintextPassword: 'super-secret-password',
        endpoint: ImportedEndpoint.tryCreate(
          alias: 'App With Password',
          hostname: '10.1.0.20',
          username: 'app',
          port: 2222,
        ),
        jump: ImportedEndpoint.tryCreate(
          alias: 'JumpBox',
          hostname: 'jump.example.com',
          username: 'bastion',
          port: 2200,
        ),
      ),
      ImportedServiceEntry(
        name: 'Skipped Duplicate',
        source: SshImportSource.termius,
        folderPath: const ['NeverCreatedFolder'],
        endpoint: ImportedEndpoint.tryCreate(
          alias: 'Skipped Duplicate',
          hostname: '10.1.0.30',
          username: 'root',
        ),
      ),
    ];

    await hosts.save(
      Host(
        id: 'existing-host',
        name: 'App With Password',
        hostname: 'old.test',
        folderId: existingSub.id,
      ),
    );

    // Save without password opt-in first, skipping nothing (Apps folder is new).
    final result = await service.save(
      selected: extraEntries.take(2),
      baseFolderId: baseFolder.id,
      preserveFolders: true,
      conflict: SshImportConflict.skip,
      approvedKeyPaths: {webEntry.endpoint!: resolvedKey!},
      importInlineKeys: true,
      importPasswords: false,
    );

    expect(result.imported, 2);
    expect(result.createdFolders, 2); // Web + Apps (Prod reused!)
    expect(result.failed, 0);

    final allHosts = await hosts.loadAll();
    final savedWeb = allHosts.singleWhere((h) => h.name == 'web01');
    final savedApp = allHosts.singleWhere(
      (h) => h.name == 'App With Password' && h.id != 'existing-host',
    );
    expect(savedWeb.note, 'Production Web');
    expect(savedWeb.identityId, isNotNull);
    expect(validator.validated, ['local-key-material']);

    // Password was NOT saved because importPasswords was false.
    expect(await hosts.passwordOf(savedApp.id), isNull);
    expect(savedApp.tags, ['prod', 'api']);
    expect(savedApp.gatewayId, isNotNull);
    expect((await gateways.loadAll()).single.hostname, 'jump.example.com');

    // Now import with importPasswords=true and conflict=rename on existing host.
    final pwdEntry = ImportedServiceEntry(
      name: 'App With Password',
      source: SshImportSource.termius,
      folderPath: const ['Prod', 'Apps'],
      plaintextPassword: 'opted-in-password',
      endpoint: ImportedEndpoint.tryCreate(
        alias: 'App With Password',
        hostname: '10.1.0.21',
        username: 'app2',
      ),
    );
    final pwdResult = await service.save(
      selected: [pwdEntry],
      baseFolderId: baseFolder.id,
      preserveFolders: true,
      conflict: SshImportConflict.rename,
      approvedKeyPaths: const {},
      importInlineKeys: false,
      importPasswords: true,
    );
    expect(pwdResult.imported, 1);
    final renamed = (await hosts.loadAll()).singleWhere(
      (h) => h.name == 'App With Password (2)',
    );
    expect(await hosts.passwordOf(renamed.id), 'opted-in-password');

    // Verify inline key import also validates and stores in SecretStore.
    final inlineEntry = ImportedServiceEntry(
      name: 'Inline Key Box',
      source: SshImportSource.electerm,
      endpoint: ImportedEndpoint.tryCreate(
        alias: 'Inline Key Box',
        hostname: '10.1.0.99',
        username: 'git',
        inlinePrivateKey: '-----BEGIN OPENSSH PRIVATE KEY-----\ninline\n-----END OPENSSH PRIVATE KEY-----',
        inlinePassphrase: 'pass',
      ),
    );
    final inlineRes = await service.save(
      selected: [inlineEntry],
      baseFolderId: null,
      preserveFolders: false,
      conflict: SshImportConflict.skip,
      approvedKeyPaths: const {},
      importInlineKeys: true,
      importPasswords: false,
    );
    expect(inlineRes.imported, 1);
    final inlineHost = (await hosts.loadAll()).singleWhere(
      (h) => h.name == 'Inline Key Box',
    );
    final inlineIdn = (await identities.findSaved(inlineHost.identityId))!;
    final rawSecret = jsonDecode(
      (await binding.secretStore.read(inlineIdn.secretRef!))!,
    ) as Map<String, Object?>;
    expect(rawSecret['passphrase'], 'pass');
  });

  test('SQLite 批量追加保留混合排序，失败后逐行重试不重复写入或占用名称', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final binding = InMemoryBinding()..dependencies();
    final rows = DriftHostRepository(db);
    final tree = DriftHostTreeRepository(db);
    await tree.saveFolder(const Folder(id: 'f', name: 'Folder'));
    final importer = SshToolImportService(
      hosts: HostController(
        repository: rows,
        treeRepository: tree,
        secretStore: binding.secretStore,
      ),
      folders: FolderController(
        folderRepository: DriftFolderRepository(db),
        hostRepository: rows,
        treeRepository: tree,
      ),
      gateways: Get.find<GatewayController>(),
      identities: Get.find<IdentityController>(),
      home: null,
    );
    Future<SshToolImportResult> save(List<String> names) => importer.save(
      selected: [
        for (final (i, name) in names.indexed)
          ImportedServiceEntry(
            name: name,
            source: SshImportSource.genericTable,
            endpoint: ImportedEndpoint(
              alias: name,
              hostname: 'host-$i',
              username: 'user',
              port: 2222,
            ),
          ),
      ],
      baseFolderId: null,
      preserveFolders: true,
      conflict: SshImportConflict.rename,
      approvedKeyPaths: const {},
      importInlineKeys: false,
      importPasswords: false,
    );
    final first = await save(['Web', 'web']);
    expect((first.imported, first.failed), (2, 0));
    await db.customStatement('''
      CREATE TRIGGER reject_one BEFORE INSERT ON hosts
      WHEN NEW.hostname = 'host-1' BEGIN SELECT RAISE(ABORT, 'test'); END
    ''');
    final second = await save(['db', 'worker', 'worker']);
    expect((second.imported, second.failed, second.skipped), (2, 1, 0));
    final all = await rows.getAll()
      ..sort((a, b) => a.sortOrder.compareTo(b.sortOrder));
    expect(all.map((h) => h.name), ['Web', 'web (2)', 'db', 'worker']);
    expect(all.map((h) => h.sortOrder), [1, 2, 3, 4]);
    expect(all.last.hostname, 'host-2');
  });

  test('skips duplicates without creating empty nested folders', () async {
    InMemoryBinding().dependencies();
    final hosts = Get.find<HostController>();
    final folders = Get.find<FolderController>();
    final gateways = Get.find<GatewayController>();
    final identities = Get.find<IdentityController>();

    final existingFolder = await folders.create(name: 'Existing');
    await hosts.save(
      const Host(
        id: 'h1',
        name: 'Web',
        hostname: 'existing.test',
        folderId: null,
      ),
    );
    await hosts.save(
      Host(
        id: 'h2',
        name: 'NestedDup',
        hostname: 'nested.test',
        folderId: existingFolder.id,
      ),
    );

    final service = SshToolImportService(
      hosts: hosts,
      folders: folders,
      gateways: gateways,
      identities: identities,
      home: null,
    );

    final result = await service.save(
      selected: [
        ImportedServiceEntry(
          name: 'NestedDup',
          source: SshImportSource.termius,
          folderPath: const ['Existing'],
          endpoint: ImportedEndpoint.tryCreate(
            alias: 'NestedDup',
            hostname: 'new.test',
            username: 'root',
          ),
        ),
      ],
      baseFolderId: null,
      preserveFolders: true,
      conflict: SshImportConflict.skip,
      approvedKeyPaths: const {},
      importInlineKeys: false,
      importPasswords: false,
    );

    expect(result.skipped, 1);
    expect(result.createdFolders, 0);
  });

  test('findKey resolves file:// URIs, env vars, literal % in non-OpenSSH, and OpenSSH tokens', () async {
    InMemoryBinding().dependencies();
    final tempDir = Directory.systemTemp.createTempSync('paga-findkey-');
    addTearDown(() => tempDir.deleteSync(recursive: true));

    final sshDir = Directory(p.join(tempDir.path, '.ssh'))..createSync();
    final normalKey = File(p.join(sshDir.path, 'id_ed25519'))
      ..writeAsStringSync('key1');
    final percentKey = File(p.join(sshDir.path, 'team%key'))
      ..writeAsStringSync('key2');
    final tokenKey = File(p.join(sshDir.path, 'ops-host.test'))
      ..writeAsStringSync('key3');

    final service = SshToolImportService(
      hosts: Get.find<HostController>(),
      folders: Get.find<FolderController>(),
      gateways: Get.find<GatewayController>(),
      identities: Get.find<IdentityController>(),
      home: tempDir.path,
    );

    final fileUriEndpoint = ImportedEndpoint.tryCreate(
      alias: 'tabby',
      hostname: 'host.test',
      username: 'ops',
      identityFiles: [normalKey.uri.toString()],
    )!;
    expect(
      await service.findKey(fileUriEndpoint, source: SshImportSource.tabby),
      normalKey.path,
    );

    final envEndpoint = ImportedEndpoint.tryCreate(
      alias: 'env',
      hostname: 'host.test',
      username: 'ops',
      identityFiles: [r'%USERPROFILE%/.ssh/id_ed25519'],
    )!;
    expect(
      await service.findKey(envEndpoint, source: SshImportSource.xshell),
      normalKey.path,
    );

    final literalPercentEndpoint = ImportedEndpoint.tryCreate(
      alias: 'percent',
      hostname: 'host.test',
      username: 'ops',
      identityFiles: [percentKey.path],
    )!;
    expect(
      await service.findKey(
        literalPercentEndpoint,
        source: SshImportSource.putty,
      ),
      percentKey.path,
    );
    expect(
      await service.findKey(
        literalPercentEndpoint,
        source: SshImportSource.openSsh,
      ),
      isNull,
    );

    final openSshTokenEndpoint = ImportedEndpoint.tryCreate(
      alias: 'tok',
      hostname: 'host.test',
      username: 'ops',
      identityFiles: ['~/.ssh/%r-%h'],
    )!;
    expect(
      await service.findKey(
        openSshTokenEndpoint,
        source: SshImportSource.openSsh,
      ),
      tokenKey.path,
    );
  });

  test('saves multi-hop chained gateways with parent-scoped deduplication and reverse-order rollback', () async {
    final validator = _KeyValidator();
    final tempDir = Directory.systemTemp.createTempSync('paga-tool-chain-');
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final hop1Key = File(p.join(tempDir.path, 'hop1.key'))
      ..writeAsStringSync('hop1-key-content');
    final hop2Key = File(p.join(tempDir.path, 'hop2.key'))
      ..writeAsStringSync('hop2-key-content');

    final secretStore = InMemorySecretStore();
    final serviceRepo = _FailingHostRepository(
      (host) => host.name == 'BrokenChain',
    );
    final folderRepo = InMemoryFolderRepository();
    final serviceTree = InMemoryHostTreeRepository(
      folders: folderRepo,
      hosts: serviceRepo,
    );
    final gatewayRepo = InMemoryHostRepository(gateways: true);
    final gatewayFolders = InMemoryFolderRepository();
    final gatewayTree = InMemoryHostTreeRepository(
      folders: gatewayFolders,
      hosts: gatewayRepo,
    );
    final identityRepo = InMemoryIdentityRepository(
      services: serviceRepo,
      gateways: gatewayRepo,
    );
    final identityFolders = InMemoryIdentityFolderRepository();
    final identityTree = InMemoryIdentityTreeRepository(
      folders: identityFolders,
      identities: identityRepo,
    );

    final hosts = HostController(
      repository: serviceRepo,
      secretStore: secretStore,
      treeRepository: serviceTree,
    );
    final folders = FolderController(
      folderRepository: folderRepo,
      hostRepository: serviceRepo,
      treeRepository: serviceTree,
    );
    final gateways = GatewayController(
      repository: gatewayRepo,
      secretStore: secretStore,
      treeRepository: gatewayTree,
      services: serviceRepo,
    );
    final identities = IdentityController(
      repository: identityRepo,
      secretStore: secretStore,
      treeRepository: identityTree,
      privateKeyValidator: validator,
    );

    // Existing chained pair (pre1 -> pre2) with no keys should be reused cleanly.
    await gateways.save(
      const Host(
        id: 'pre-1',
        name: 'pre1',
        hostname: 'pre1.test',
        username: 'u1',
      ),
    );
    await gateways.save(
      const Host(
        id: 'pre-2',
        name: 'pre2',
        hostname: 'pre2.test',
        username: 'u2',
        gatewayId: 'pre-1',
      ),
    );

    final hop1A = ImportedEndpoint.tryCreate(
      alias: 'hop1',
      hostname: 'hop1.test',
      username: 'u1',
      identityFiles: [hop1Key.path],
    )!;
    final hop2A = ImportedEndpoint.tryCreate(
      alias: 'hop2',
      hostname: 'hop2.test',
      username: 'u2',
      identityFiles: [hop2Key.path],
    )!;
    final hop1B = ImportedEndpoint.tryCreate(
      alias: 'hop1',
      hostname: 'hop1.test',
      username: 'u1',
      identityFiles: [hop1Key.path],
    )!;
    final hop2B = ImportedEndpoint.tryCreate(
      alias: 'hop2',
      hostname: 'hop2.test',
      username: 'u2',
      identityFiles: [hop2Key.path],
    )!;
    final hopOther = ImportedEndpoint.tryCreate(
      alias: 'hopOther',
      hostname: 'other.test',
      username: 'u3',
    )!;
    final hop2UnderOther = ImportedEndpoint.tryCreate(
      alias: 'hop2',
      hostname: 'hop2.test',
      username: 'u2',
      identityFiles: [hop2Key.path],
    )!;
    final failMid = ImportedEndpoint.tryCreate(
      alias: 'failMid',
      hostname: 'fail-mid.test',
      username: 'fm',
      inlinePrivateKey: '-----BEGIN OPENSSH PRIVATE KEY-----\nmid\n-----END OPENSSH PRIVATE KEY-----',
    )!;
    final failLeaf = ImportedEndpoint.tryCreate(
      alias: 'failLeaf',
      hostname: 'fail-leaf.test',
      username: 'fl',
      inlinePrivateKey: '-----BEGIN OPENSSH PRIVATE KEY-----\nleaf\n-----END OPENSSH PRIVATE KEY-----',
    )!;

    final entries = [
      ImportedServiceEntry(
        name: 'ReuseExisting',
        source: SshImportSource.openSsh,
        endpoint: ImportedEndpoint.tryCreate(
          alias: 'ReuseExisting',
          hostname: '10.0.0.10',
          username: 'app',
        ),
        jumps: [
          ImportedEndpoint.tryCreate(
            alias: 'pre1',
            hostname: 'pre1.test',
            username: 'u1',
          )!,
          ImportedEndpoint.tryCreate(
            alias: 'pre2',
            hostname: 'pre2.test',
            username: 'u2',
          )!,
        ],
      ),
      ImportedServiceEntry(
        name: 'ChainA',
        source: SshImportSource.openSsh,
        endpoint: ImportedEndpoint.tryCreate(
          alias: 'ChainA',
          hostname: '10.0.0.20',
          username: 'app',
        ),
        jumps: [hop1A, hop2A],
      ),
      ImportedServiceEntry(
        name: 'ChainB',
        source: SshImportSource.openSsh,
        endpoint: ImportedEndpoint.tryCreate(
          alias: 'ChainB',
          hostname: '10.0.0.21',
          username: 'app',
        ),
        jumps: [hop1B, hop2B],
      ),
      ImportedServiceEntry(
        name: 'ChainDifferentParent',
        source: SshImportSource.openSsh,
        endpoint: ImportedEndpoint.tryCreate(
          alias: 'ChainDifferentParent',
          hostname: '10.0.0.22',
          username: 'app',
        ),
        jumps: [hopOther, hop2UnderOther],
      ),
      ImportedServiceEntry(
        name: 'BrokenChain',
        source: SshImportSource.electerm,
        endpoint: ImportedEndpoint.tryCreate(
          alias: 'BrokenChain',
          hostname: '10.0.0.99',
          username: 'app',
        ),
        jumps: [hop1B, failMid, failLeaf],
      ),
    ];

    final service = SshToolImportService(
      hosts: hosts,
      folders: folders,
      gateways: gateways,
      identities: identities,
      home: tempDir.path,
    );

    final result = await service.save(
      selected: entries,
      baseFolderId: null,
      preserveFolders: false,
      conflict: SshImportConflict.skip,
      approvedKeyPaths: {
        hop1A: hop1Key.path,
        hop2A: hop2Key.path,
        hop1B: hop1Key.path,
        hop2B: hop2Key.path,
        hop2UnderOther: hop2Key.path,
      },
      importInlineKeys: true,
      importPasswords: false,
    );

    expect(result.imported, 4);
    expect(result.failed, 1);
    expect(result.skipped, 0);

    final savedHosts = {for (final h in await hosts.loadAll()) h.name: h};
    final allGateways = await gateways.loadAll();
    final gwById = {for (final g in allGateways) g.id: g};

    // Existing chain reused with zero extra gateways.
    expect(savedHosts['ReuseExisting']!.gatewayId, 'pre-2');

    // ChainA and ChainB share hop1 -> hop2.
    expect(savedHosts['ChainA']!.gatewayId, savedHosts['ChainB']!.gatewayId);
    final hop2Gw = gwById[savedHosts['ChainA']!.gatewayId]!;
    final hop1Gw = gwById[hop2Gw.gatewayId]!;
    expect(hop1Gw.hostname, 'hop1.test');
    expect(hop1Gw.gatewayId, isNull);
    expect(hop1Gw.identityId, isNotNull);
    expect(hop2Gw.hostname, 'hop2.test');
    expect(hop2Gw.identityId, isNotNull);

    // ChainDifferentParent gets its own hop2 under hopOther.
    final hop2AltGw = gwById[savedHosts['ChainDifferentParent']!.gatewayId]!;
    expect(hop2AltGw.id, isNot(hop2Gw.id));
    expect(gwById[hop2AltGw.gatewayId]!.hostname, 'other.test');

    // BrokenChain rolled back failLeaf BEFORE failMid and deleted both inline keys,
    // while leaving reused hop1Gw intact.
    expect(allGateways.where((g) => g.hostname.startsWith('fail-')), isEmpty);
    expect(gwById.containsKey(hop1Gw.id), isTrue);
    // Gateways: pre-1, pre-2, hop1, hop2(under hop1), hopOther, hop2(under hopOther) = 6.
    expect(allGateways, hasLength(6));
    // Identities: hop1, hop2(under hop1), hop2(under hopOther) = 3.
    expect(await identityRepo.getAll(), hasLength(3));
  });
}
