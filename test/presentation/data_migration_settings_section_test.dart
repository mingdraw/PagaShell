import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/folders/folder_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/presentation/localization/app_translations.dart';
import 'package:pagashell/presentation/settings/data_migration_settings_section.dart';
import 'package:path/path.dart' as p;

import '../support/in_memory_binding.dart';
import '../support/shadcn_test_app.dart';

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
}
