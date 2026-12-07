import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/configuration/ssh_config_import.dart';
import 'package:pagashell/application/configuration/ssh_tool_import_service.dart';
import 'package:pagashell/application/folders/folder_controller.dart';
import 'package:pagashell/application/gateways/gateway_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/identities/identity_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/import/parsers/ssh_tool_import_dispatcher.dart';
import 'package:pagashell/domain/import/ssh_tool_import.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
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
}
