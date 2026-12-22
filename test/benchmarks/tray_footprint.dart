// Standalone release target. No saved hosts, production database or keychain.
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/app_binding.dart';
import 'package:pagashell/application/tray/system_tray_controller.dart';
import 'package:pagashell/domain/vault/secret_store.dart';
import 'package:pagashell/infrastructure/db/app_database.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';
import 'package:pagashell/src/rust/frb_generated.dart';
import 'package:window_manager/window_manager.dart';

class _ProbeBinding extends AppBinding {
  _ProbeBinding(this.root) : super(localHomeDirectory: root.path);
  final Directory root;

  @override
  AppDatabase createDatabase() => AppDatabase.openAt(root.path);

  @override
  SecretStore createSecretStore() => InMemorySecretStore();
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await RustLib.init();
  final root = await Directory.systemTemp.createTemp('pagashell-idle-');
  WindowManager.instance.getCurrent()!
    ..titleBarStyle = TitleBarStyle.hidden
    ..setSize(const Size(1200, 760).toNative(), false)
    ..show();
  runApp(PagaShellApp(binding: _ProbeBinding(root)));
  await Future<void>.delayed(const Duration(seconds: 3));
  final tray = Get.find<SystemTrayController>();
  await Future<void>.delayed(const Duration(seconds: 17));
  stdout.writeln('probe visible');
  await Future<void>.delayed(const Duration(seconds: 3));
  await tray.onHideWindow!();
  await Future<void>.delayed(const Duration(seconds: 20));
  if (!tray.windowHiddenInTray.value) throw StateError('not hidden');
  stdout.writeln('probe tray');
  await Future<void>.delayed(const Duration(seconds: 3));
  await tray.onShowWindow!();
  await Future<void>.delayed(const Duration(seconds: 5));
  if (tray.windowHiddenInTray.value) throw StateError('not restored');
  stdout.writeln('probe restored');
  await Future<void>.delayed(const Duration(seconds: 3));
  await Get.find<AppDatabase>().close();
  await root.delete(recursive: true);
  exit(0);
}
