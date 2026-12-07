import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/configuration/ssh_config_import.dart';
import 'package:pagashell/application/folders/folder_controller.dart';
import 'package:pagashell/application/gateways/gateway_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/identities/identity_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/import/ssh_config_parser.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/infrastructure/db/app_database.dart';
import 'package:pagashell/infrastructure/db/drift_known_host_repository.dart';
import 'package:pagashell/presentation/settings/settings_page.dart';
import 'package:path/path.dart' as p;

import 'support/in_memory_binding.dart';
import 'support/settings_page_driver.dart';

class _KeyValidator implements PrivateKeyValidator, SshEngine {
  final checked = <String>[];
  @override
  Future<void> validatePrivateKey(
    String privateKey, {
    String? passphrase,
  }) async {
    checked.add(privateKey);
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

  test('OpenSSH 按选择迁移服务和单跳网关，同名保留，批准的私钥进入凭证库', () async {
    final validator = _KeyValidator();
    final binding = InMemoryBinding(sshEngine: validator)..dependencies();
    final home = Directory.systemTemp.createTempSync('paga-openssh-import-');
    addTearDown(() => home.deleteSync(recursive: true));
    File('${home.path}/work-key').writeAsStringSync('fixture private key');
    final hosts = Get.find<HostController>();
    final gateways = Get.find<GatewayController>();
    final identities = Get.find<IdentityController>();
    final folder = await Get.find<FolderController>().create(name: 'Imported');
    await hosts.save(
      Host(
        id: 'keep',
        name: 'Web',
        hostname: 'original.test',
        folderId: folder.id,
      ),
    );
    final preview = const SshConfigParser(localUsername: 'test').parse('''
Host web
  HostName web.test
  User deploy
  ProxyJump bastion
  IdentityFile ~/work-key
Host bastion
  HostName bastion.test
Host extra
  HostName extra.test
''');
    final web = preview.entries.first;
    final importer = SshConfigImport(
      hosts: hosts,
      gateways: gateways,
      identities: identities,
      home: home.path,
    );
    final key = await importer.findKey(web.endpoint!);
    expect(key, p.join(home.path, 'work-key'));
    expect(validator.checked, isEmpty);
    final skipped = await importer.save(
      selected: [web],
      folderId: folder.id,
      conflict: SshImportConflict.skip,
      approvedKeys: const {},
    );
    expect(skipped.skipped, 1);
    expect(await gateways.loadAll(), isEmpty);
    expect(validator.checked, isEmpty);
    final imported = await importer.save(
      selected: [web],
      folderId: folder.id,
      conflict: SshImportConflict.rename,
      approvedKeys: {web.endpoint!: key!},
    );
    expect(imported.imported, 1);
    final host = (await hosts.loadAll()).singleWhere(
      (host) => host.id != 'keep',
    );
    expect(host.name, 'web (2)');
    expect(host.hostname, 'web.test');
    expect(host.folderId, folder.id);
    expect((await hosts.findSaved('keep'))!.hostname, 'original.test');
    final jump = (await gateways.loadAll()).single;
    expect((jump.hostname, host.gatewayId), ('bastion.test', jump.id));
    final identity = (await identities.findSaved(host.identityId))!;
    expect(validator.checked, ['fixture private key']);
    expect(
      await binding.secretStore.read(identity.secretRef!),
      contains('fixture private key'),
    );
  });

  testWidgets('安全页可筛选并确认移除信任，设置中也可查看快捷键和迁移入口', (tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final repository = DriftKnownHostRepository(db);
    await tester.runAsync(() async {
      await repository.trustIfAbsent(
        const SshHostKey(
          hostname: 'ssh.test',
          port: 22,
          keyType: 'ssh-ed25519',
          fingerprint: 'SHA256:key',
        ),
      );
      await repository.trustIfAbsent(
        const SshHostKey(
          hostname: 'rdp.test',
          port: 3389,
          keyType: 'X.509',
          fingerprint: 'SHA256:certificate',
          protocol: ServerIdentityProtocol.rdp,
        ),
      );
    });
    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(knownHosts: repository),
        platform: TargetPlatform.macOS,
      ),
    );
    await tester.pumpAndSettle();
    openSettingsPage(tab: SettingsTab.security);
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('trusted-host-search')),
      '3389',
    );
    await tester.pumpAndSettle();
    expect(find.text('ssh.test:22'), findsNothing);
    expect(find.text('rdp.test:3389'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('移除信任').hitTestable().first);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('trusted-host-confirm-remove')));
    await tester.pumpAndSettle();
    expect(find.text('无匹配信任记录'), findsOneWidget);
    expect((await repository.listAll()).single.hostname, 'ssh.test');

    await tapSettingsNav(tester, SettingsTab.dataMigration);
    expect(
      find.byKey(const ValueKey('migration-import-pagashell')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('migration-pick-openssh')),
      findsOneWidget,
    );
    await tapSettingsNav(tester, SettingsTab.general);
    final search = find.byKey(const ValueKey('shortcut-reference-search'));
    expect(search, findsNothing);
    await tapSettingsNav(tester, SettingsTab.shortcuts);
    await tester.ensureVisible(search);
    await tester.enterText(search, 'Ctrl + Shift + Tab');
    await tester.pumpAndSettle();
    expect(find.text('⌃⇧⇥'), findsOneWidget);
    expect(
      find.text('Ctrl + Shift + Tab'),
      findsOneWidget,
    ); // Search text only.
    await tester.enterText(search, '⌃⇥');
    await tester.pumpAndSettle();
    expect(find.text('切换到下一个标签'), findsOneWidget);
    await tester.enterText(search, '⌘T');
    await tester.pumpAndSettle();
    expect(find.text('打开本地终端'), findsOneWidget);
    expect(
      find.text('⌘T').evaluate().where((element) => element.widget is Text),
      hasLength(1),
    );
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
  });
}
