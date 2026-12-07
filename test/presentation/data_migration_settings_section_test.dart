import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/folders/folder_controller.dart';
import 'package:pagashell/application/gateways/gateway_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/presentation/localization/app_translations.dart';
import 'package:pagashell/presentation/settings/data_migration_settings_section.dart';
import 'package:path/path.dart' as p;

import '../support/in_memory_binding.dart';
import '../support/in_memory_local_file_repository.dart';
import '../support/shadcn_test_app.dart';

class _TempHomeLocalFiles extends InMemoryLocalFileRepository {
  _TempHomeLocalFiles(this.homeDirectory);

  @override
  final String homeDirectory;
}

class _AcceptingKeyValidator implements PrivateKeyValidator, SshEngine {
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

Future<void> _pumpUntilFound(WidgetTester tester, Finder finder) async {
  for (var i = 0; i < 60; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();
    if (finder.evaluate().isNotEmpty) break;
  }
  await tester.pumpAndSettle();
}

Future<void> _pumpUntilGone(WidgetTester tester, Finder finder) async {
  for (var i = 0; i < 60; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();
    if (finder.evaluate().isEmpty) break;
  }
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(Get.reset);

  testWidgets(
    'imports Termius CSV with preserved folders and opted-in passwords',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      InMemoryBinding().dependencies();
      final tempDir = Directory.systemTemp.createTempSync('paga-ui-import-');
      addTearDown(() => tempDir.deleteSync(recursive: true));

      final csvFile = File(p.join(tempDir.path, 'termius.csv'))
        ..writeAsStringSync('''
Groups,Label,Tags,Hostname/IP,Protocol,Port,Username,Password
Prod/Web,Web-01,"edge",203.0.113.10,ssh,22,deploy,secret-pw
Prod/DB,DB-01,"db",203.0.113.20,ssh,2222,postgres,
''');

      await tester.pumpWidget(
        ShadcnTestApp(
          home: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: DataMigrationSettingsSection(
              pickImportFiles: (_) async => [XFile(csvFile.path)],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Switching source to a non-directory tool hides the folder picker button.
      final sourcePicker = find.byKey(
        const ValueKey('migration-import-source'),
      );
      expect(sourcePicker, findsOneWidget);
      expect(
        find.byKey(const ValueKey('migration-pick-directory')),
        findsOneWidget,
      );
      await tester.tap(sourcePicker);
      await tester.pumpAndSettle();
      await tester.tap(find.text('PuTTY / KiTTY').last);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('migration-pick-directory')),
        findsNothing,
      );
      await tester.tap(sourcePicker);
      await tester.pumpAndSettle();
      await tester.tap(find.text('自动识别（推荐）').last);
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('migration-pick-openssh')));
      await _pumpUntilFound(tester, find.text('预览：termius.csv（Termius）'));

      expect(find.text('预览：termius.csv（Termius）'), findsOneWidget);
      expect(find.text('Web-01'), findsOneWidget);
      expect(find.text('DB-01'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('migration-preserve-folders')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('migration-import-passwords')),
        findsOneWidget,
      );

      // Uncheck DB-01 and opt into saving plaintext passwords.
      final secondEntry = find.byKey(const ValueKey('migration-entry-1'));
      await tester.ensureVisible(secondEntry);
      await tester.pumpAndSettle();
      await tester.tap(secondEntry);
      await tester.pumpAndSettle();

      final passwordToggle = find.byKey(
        const ValueKey('migration-import-passwords'),
      );
      await tester.ensureVisible(passwordToggle);
      await tester.pumpAndSettle();
      await tester.tap(passwordToggle);
      await tester.pumpAndSettle();

      final confirm = find.byKey(const ValueKey('migration-confirm-openssh'));
      await tester.ensureVisible(confirm);
      await tester.pumpAndSettle();
      await tester.tap(confirm);
      await _pumpUntilGone(tester, confirm);

      final hosts = Get.find<HostController>();
      final folders = Get.find<FolderController>();
      final allHosts = await hosts.loadAll();
      expect(allHosts, hasLength(1));
      expect(allHosts.single.name, 'Web-01');
      expect(await hosts.passwordOf(allHosts.single.id), 'secret-pw');
      expect(folders.pathOf(allHosts.single.folderId), 'Prod / Web');

      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
    },
  );

  testWidgets('supports directory import, preview search, and English locale', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    InMemoryBinding().dependencies();
    final tempDir = Directory.systemTemp.createTempSync('paga-ui-dir-');
    addTearDown(() => tempDir.deleteSync(recursive: true));

    final subDir = Directory('${tempDir.path}/Cluster')..createSync();
    for (var i = 1; i <= 10; i++) {
      File('${subDir.path}/node-$i.xsh').writeAsStringSync('''
[CONNECTION]
Protocol=SSH
Host=10.0.0.$i
Port=22

[CONNECTION:AUTHENTICATION]
UserName=root
''');
    }

    await tester.pumpWidget(
      ShadcnTestApp(
        locale: AppTranslations.englishLocale,
        home: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: DataMigrationSettingsSection(
            pickImportDirectory: (_) async => tempDir.path,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.text('Import external SSH service configurations'),
      findsOneWidget,
    );
    expect(find.text('Choose folder…'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('migration-pick-directory')));
    final searchField = find.byKey(const ValueKey('migration-preview-search'));
    await _pumpUntilFound(tester, searchField);

    expect(searchField, findsOneWidget);
    await tester.ensureVisible(searchField);
    await tester.enterText(searchField, 'node-10');
    await tester.pumpAndSettle();

    expect(find.text('root@10.0.0.10:22'), findsOneWidget);
    expect(find.text('root@10.0.0.2:22'), findsNothing);
  });

  testWidgets(
    'previews multi-hop OpenSSH ProxyJump chains, discovers keys on outer hops, and saves chained gateways',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final tempDir = Directory.systemTemp.createTempSync('paga-ui-multihop-');
      addTearDown(() => tempDir.deleteSync(recursive: true));

      final validator = _AcceptingKeyValidator();
      InMemoryBinding(
        sshEngine: validator,
        localFiles: _TempHomeLocalFiles(tempDir.path),
      ).dependencies();

      final hop1Key = File(p.join(tempDir.path, 'hop1_ed25519'))
        ..writeAsStringSync('hop1-key');
      final hop2Key = File(p.join(tempDir.path, 'hop2_ed25519'))
        ..writeAsStringSync('hop2-key');

      final configFile = File(p.join(tempDir.path, 'config'))
        ..writeAsStringSync('''
Host hop1
  HostName hop1.test
  User u1
  IdentityFile ~/hop1_ed25519
Host hop2
  HostName hop2.test
  User u2
  Port 2200
  IdentityFile ~/hop2_ed25519
  ProxyJump hop1
Host target
  HostName 10.9.0.5
  User app
  ProxyJump hop2
Host cycleA
  HostName cycle-a.test
  ProxyJump cycleB
Host cycleB
  HostName cycle-b.test
  ProxyJump cycleA
''');

      await tester.pumpWidget(
        ShadcnTestApp(
          home: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: DataMigrationSettingsSection(
              pickImportFiles: (_) async => [XFile(configFile.path)],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('migration-pick-openssh')));
      await _pumpUntilFound(tester, find.text('预览：config（OpenSSH）'));

      // Target row shows chained hops A → B and both hop keys.
      expect(
        find.text('跳板机：u1@hop1.test:22 → u2@hop2.test:2200'),
        findsOneWidget,
      );
      expect(find.text('本地私钥：${hop1Key.path}'), findsWidgets);
      expect(find.text('本地私钥：${hop2Key.path}'), findsWidgets);
      expect(
        find.text('不支持的代理配置（ProxyCommand、循环引用或超过 5 级跳板），此项不会导入'),
        findsNWidgets(2),
      );

      // Uncheck hop1 & hop2 entries so ONLY target (which has NO key of its own,
      // only keys on its two jump hops!) remains selected — key checkbox must stay enabled!
      await tester.tap(find.byKey(const ValueKey('migration-entry-0')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('migration-entry-1')));
      await tester.pumpAndSettle();

      final keyToggle = find.byKey(const ValueKey('migration-import-keys'));
      await tester.ensureVisible(keyToggle);
      await tester.pumpAndSettle();
      await tester.tap(keyToggle);
      await tester.pumpAndSettle();

      final confirm = find.byKey(const ValueKey('migration-confirm-openssh'));
      await tester.ensureVisible(confirm);
      await tester.pumpAndSettle();
      await tester.tap(confirm);
      await _pumpUntilGone(tester, confirm);

      final hosts = Get.find<HostController>();
      final gateways = Get.find<GatewayController>();
      final savedHost = (await hosts.loadAll()).single;
      expect(savedHost.name, 'target');
      final allGateways = await gateways.loadAll();
      final gwById = {for (final g in allGateways) g.id: g};
      final gw2 = gwById[savedHost.gatewayId]!;
      final gw1 = gwById[gw2.gatewayId]!;
      expect(gw1.hostname, 'hop1.test');
      expect(gw1.gatewayId, isNull);
      expect(gw1.identityId, isNotNull);
      expect(gw2.hostname, 'hop2.test');
      expect(gw2.port, 2200);
      expect(gw2.identityId, isNotNull);
      expect(validator.validated, containsAll(['hop1-key', 'hop2-key']));

      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
    },
  );
}
