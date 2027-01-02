import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/configuration/ssh_tool_import_service.dart';
import 'package:pagashell/application/folders/folder_controller.dart';
import 'package:pagashell/application/gateways/gateway_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/identities/identity_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/import/parsers/openssh_tool_parser.dart';
import 'package:pagashell/domain/import/ssh_tool_import.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/infrastructure/db/app_database.dart';
import 'package:pagashell/infrastructure/db/drift_known_host_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_folder_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_tree_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_identity_folder_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_identity_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_identity_tree_repository.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';
import 'package:pagashell/presentation/components/app_copy_button.dart';
import 'package:pagashell/presentation/settings/settings_page.dart';
import 'package:pagashell/presentation/settings/trusted_hosts_settings_section.dart';
import 'package:path/path.dart' as p;
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'support/in_memory_binding.dart';
import 'support/settings_page_driver.dart';
import 'support/shadcn_test_app.dart';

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

class _FailingHostRepository extends InMemoryHostRepository {
  _FailingHostRepository(this.shouldFail);

  final bool Function(Host host) shouldFail;

  @override
  Future<void> upsert(Host host) async {
    if (shouldFail(host)) {
      throw StateError('simulated save failure');
    }
    await super.upsert(host);
  }
}

SshToolImportPreview _preview(String user, String text) =>
    parseOpenSshToolImport([
      ImportedConfigFile(relativePath: 'config', bytes: utf8.encode(text)),
    ], localUsername: user);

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
    final preview = _preview('test', '''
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
    final importer = SshToolImportService(
      hosts: hosts,
      folders: Get.find<FolderController>(),
      gateways: gateways,
      identities: identities,
      home: home.path,
    );
    final key = await importer.findKey(web.endpoint!, source: web.source);
    expect(key, p.join(home.path, 'work-key'));
    expect(validator.checked, isEmpty);
    final skipped = await importer.save(
      selected: [web],
      baseFolderId: folder.id,
      preserveFolders: true,
      conflict: SshImportConflict.skip,
      approvedKeyPaths: const {},
      importInlineKeys: false,
      importPasswords: false,
    );
    expect(skipped.skipped, 1);
    expect(await gateways.loadAll(), isEmpty);
    expect(validator.checked, isEmpty);
    final imported = await importer.save(
      selected: [web],
      baseFolderId: folder.id,
      preserveFolders: true,
      conflict: SshImportConflict.rename,
      approvedKeyPaths: {web.endpoint!: key!},
      importInlineKeys: false,
      importPasswords: false,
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

  test('OpenSSH 多级 ProxyJump 按外到内链路持久化、按上级网关隔离去重，失败时逆序回滚', () async {
    final validator = _KeyValidator();
    final home = Directory.systemTemp.createTempSync('paga-multihop-import-');
    addTearDown(() => home.deleteSync(recursive: true));
    final hop1Key = File(p.join(home.path, 'hop1-key'))
      ..writeAsStringSync('hop1-private-key');
    final hop2Key = File(p.join(home.path, 'hop2-key'))
      ..writeAsStringSync('hop2-private-key');
    final targetKey = File(p.join(home.path, 'target-key'))
      ..writeAsStringSync('target-private-key');

    final secretStore = InMemorySecretStore();
    final serviceRepo = _FailingHostRepository(
      (host) => host.name == 'failing-target',
    );
    final serviceFolders = InMemoryFolderRepository();
    final serviceTree = InMemoryHostTreeRepository(
      folders: serviceFolders,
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

    // Pre-existing direct gateway for hop2 (gatewayId == null) must NOT
    // collide with hop2 chained under hop1!
    await gateways.save(
      const Host(
        id: 'existing-direct-hop2',
        name: 'hop2',
        hostname: 'hop2.test',
        port: 2202,
        username: 'u2',
      ),
    );

    final preview = _preview('local', '''
Host hop1
  HostName hop1.test
  User u1
  IdentityFile ~/hop1-key
Host hop2
  HostName hop2.test
  User u2
  Port 2202
  IdentityFile ~/hop2-key
  ProxyJump hop1
Host hop3
  HostName hop3.test
  User u3
Host app-a
  HostName app-a.internal
  User app
  ProxyJump hop2
  IdentityFile ~/target-key
Host app-b
  HostName app-b.internal
  User app
  ProxyJump hop1,hop2
Host app-c
  HostName app-c.internal
  User app
  ProxyJump hop3,hop2
Host failing-target
  HostName fail.internal
  User app
  ProxyJump hop1,fail-mid,fail-inner
Host fail-mid
  HostName fail-mid.test
  User fm
  IdentityFile ~/hop2-key
Host fail-inner
  HostName fail-inner.test
  User fi
  IdentityFile ~/target-key
''');
    final byAlias = {for (final e in preview.entries) e.name: e};
    final importer = SshToolImportService(
      hosts: hosts,
      folders: FolderController(
        folderRepository: serviceFolders,
        hostRepository: serviceRepo,
        treeRepository: serviceTree,
      ),
      gateways: gateways,
      identities: identities,
      home: home.path,
    );

    final selected = [
      byAlias['app-a']!,
      byAlias['app-b']!,
      byAlias['app-c']!,
      byAlias['failing-target']!,
    ];
    final approvedKeys = <ImportedEndpoint, String>{};
    for (final entry in selected) {
      for (final ep in [?entry.endpoint, ...entry.jumps]) {
        if (await importer.findKey(ep, source: entry.source) case final path?) {
          approvedKeys[ep] = path;
        }
      }
    }
    expect(approvedKeys[byAlias['app-a']!.jumps[0]], hop1Key.path);
    expect(approvedKeys[byAlias['app-a']!.jumps[1]], hop2Key.path);
    expect(approvedKeys[byAlias['app-a']!.endpoint!], targetKey.path);

    final result = await importer.save(
      selected: selected,
      baseFolderId: null,
      preserveFolders: true,
      conflict: SshImportConflict.skip,
      approvedKeyPaths: approvedKeys,
      importInlineKeys: false,
      importPasswords: false,
    );
    expect(result.imported, 3);
    expect(result.failed, 1);
    expect(result.skipped, 0);

    final allHosts = {for (final h in await hosts.loadAll()) h.name: h};
    final allGateways = await gateways.loadAll();
    final gwById = {for (final g in allGateways) g.id: g};

    // app-a and app-b share the exact same hop1 -> hop2 chain (reused!).
    expect(allHosts['app-a']!.gatewayId, allHosts['app-b']!.gatewayId);
    final hop2UnderHop1 = gwById[allHosts['app-a']!.gatewayId]!;
    expect(hop2UnderHop1.id, isNot('existing-direct-hop2'));
    expect(hop2UnderHop1.hostname, 'hop2.test');
    expect(hop2UnderHop1.identityId, isNotNull);
    final hop1Gw = gwById[hop2UnderHop1.gatewayId]!;
    expect(hop1Gw.hostname, 'hop1.test');
    expect(hop1Gw.gatewayId, isNull);
    expect(hop1Gw.identityId, isNotNull);

    // app-c uses hop3 -> hop2: must create a distinct hop2 gateway under hop3!
    final hop2UnderHop3 = gwById[allHosts['app-c']!.gatewayId]!;
    expect(hop2UnderHop3.id, isNot(hop2UnderHop1.id));
    expect(hop2UnderHop3.id, isNot('existing-direct-hop2'));
    final hop3Gw = gwById[hop2UnderHop3.gatewayId]!;
    expect(hop3Gw.hostname, 'hop3.test');
    expect(hop3Gw.gatewayId, isNull);

    // failing-target reused hop1, created fail-mid -> fail-inner, then failed
    // saving the host: reverse rollback must delete fail-inner BEFORE fail-mid,
    // remove their identities, and leave reused hop1 intact!
    expect(allGateways.where((g) => g.hostname.startsWith('fail-')), isEmpty);
    expect(gwById.containsKey(hop1Gw.id), isTrue);
    // Total gateways: existing-direct-hop2, hop1, hop2(under hop1), hop3, hop2(under hop3) = 5.
    expect(allGateways, hasLength(5));
    // Total identities: hop1, hop2(under hop1), app-a, hop2(under hop3) = 4.
    expect(await identityRepo.getAll(), hasLength(4));
  });

  testWidgets('可信主机按需创建行，跳转、筛选和缩放后可展开完整指纹', (tester) async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final repository = DriftKnownHostRepository(db);
    final fingerprint = 'SHA256:${'0123456789abcdef' * 10}';
    final longType = 'ssh-${'long-algorithm-' * 6}';
    await tester.runAsync(
      () => db.batch((batch) {
        batch.insertAll(db.knownHosts, [
          for (var i = 100; i < 600; i++)
            KnownHostsCompanion.insert(
              hostname: 'node-$i',
              port: 22,
              keyType: i == 102
                  ? longType
                  : i.isEven
                  ? 'ssh-ed25519'
                  : 'ssh-rsa',
              fingerprint: i == 101 ? 'short' : '$fingerprint$i',
            ),
        ]);
      }),
    );
    InMemoryBinding(knownHosts: repository).dependencies();
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    Future<void> showList(double width, double scale) async {
      await tester.pumpWidget(
        ShadcnTestApp(
          home: shadcn.Scaffold(
            child: Center(
              child: SizedBox(
                width: width,
                child: MediaQuery(
                  data: MediaQueryData(textScaler: TextScaler.linear(scale)),
                  child: CustomScrollView(
                    controller: scroll,
                    slivers: const [TrustedHostsSettingsSection()],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
    }

    Finder row(int i) => find.byKey(ValueKey('trusted-host-ssh-node-$i:22'));
    Finder toggle(int i, String label) =>
        find.descendant(of: row(i), matching: find.text(label)).hitTestable();
    final search = find.byKey(const ValueKey('trusted-host-search'));
    await showList(760, 1);
    expect(find.byType(AppCopyButton).evaluate().length, lessThan(15));
    expect(row(599), findsNothing);
    await tester.tap(toggle(100, '展开指纹'));
    await tester.pumpAndSettle();
    expect(find.text('${fingerprint}100'), findsOneWidget);
    await tester.enterText(search, 'NODE-599');
    await tester.pumpAndSettle();
    expect(row(100), findsNothing);
    final input = tester.widget<EditableText>(
      find.descendant(of: search, matching: find.byType(EditableText)),
    );
    expect(input.focusNode.hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    expect(input.focusNode.hasFocus, isFalse);
    await tester.tap(toggle(599, '展开指纹'));
    await tester.pumpAndSettle();
    await tester.enterText(search, '');
    await tester.pumpAndSettle();
    expect(toggle(100, '收起指纹'), findsOneWidget);
    scroll.jumpTo(scroll.position.maxScrollExtent / 2);
    await tester.pumpAndSettle();
    final middle = find.text('展开指纹').hitTestable().first;
    final origin = tester.getTopLeft(middle);
    await tester.tap(middle);
    await tester.pumpAndSettle();
    final collapse = find.text('收起指纹').hitTestable();
    expect(tester.getTopLeft(collapse), origin);
    await tester.tap(collapse);
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(middle), origin);
    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(toggle(599, '收起指纹'), findsOneWidget);
    expect(find.text('${fingerprint}599'), findsOneWidget);
    await tester.tap(toggle(599, '收起指纹'));
    await tester.pumpAndSettle();
    expect(toggle(599, '展开指纹'), findsOneWidget);
    scroll.jumpTo(0);
    await tester.pumpAndSettle();
    await tester.tap(toggle(100, '收起指纹'));
    await tester.pumpAndSettle();
    await showList(390, 1.5);
    expect(
      tester.getSize(row(102)).height,
      greaterThan(tester.getSize(row(101)).height),
    );
    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(toggle(599, '展开指纹'), findsOneWidget);
    expect(
      find.ancestor(
        of: row(599),
        matching: find.byType(SliverPrototypeExtentList),
      ),
      findsOneWidget,
    );
    scroll.jumpTo(0);
    await tester.pumpAndSettle();
    await tester.ensureVisible(row(102));
    await tester.pumpAndSettle();
    await tester.tap(toggle(102, '展开指纹'));
    await tester.pumpAndSettle();
    expect(find.text('${fingerprint}102'), findsOneWidget);
    expect(tester.takeException(), isNull);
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
      await repository.trustIfAbsent(
        const SshHostKey(
          hostname: 'office@relay.test',
          port: 7443,
          keyType: 'PagaCode TLS',
          fingerprint: 'SHA256:node',
          protocol: ServerIdentityProtocol.pagacode,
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
    await tester.tap(find.byKey(const ValueKey('trusted-host-protocol')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('PAGACODE').hitTestable().last);
    await tester.pumpAndSettle();
    expect(find.text('office@relay.test:7443'), findsOneWidget);
    expect(find.text('rdp.test:3389'), findsNothing);
    expect(find.text('ssh.test:22'), findsNothing);
    await tester.tap(find.bySemanticsLabel('移除信任').hitTestable().first);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('trusted-host-confirm-remove')));
    await tester.pumpAndSettle();
    expect(
      await repository.find(
        'office@relay.test',
        7443,
        protocol: ServerIdentityProtocol.pagacode,
      ),
      isNull,
    );
    await tester.tap(find.byKey(const ValueKey('trusted-host-protocol')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('RDP').hitTestable().last);
    await tester.pumpAndSettle();
    expect(find.text('ssh.test:22'), findsNothing);
    expect(find.text('rdp.test:3389'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('移除信任').hitTestable().first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消').hitTestable().last);
    await tester.pumpAndSettle();
    expect(await repository.listAll(), hasLength(2));
    await tester.tap(find.byKey(const ValueKey('trusted-host-protocol')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('全部').hitTestable().last);
    await tester.pumpAndSettle();
    expect(find.text('ssh.test:22'), findsOneWidget);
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
