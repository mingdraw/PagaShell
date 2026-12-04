import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/domain/entities/app_theme_mode.dart';
import 'package:pagashell/presentation/settings/settings_page.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;
import 'package:window_manager/window_manager.dart';

import '../test/support/in_memory_binding.dart';
import '../test/support/settings_page_driver.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('macOS 设置标签随真实窗口与 Agent 栏尺寸切换导航方向', (tester) async {
    final window = WindowManager.instance.getCurrent()!;
    final originalSize = window.size.toSize();
    try {
      window.setSize(const Size(1280, 760).toNative(), false);
      await tester.pumpWidget(PagaShellApp(binding: InMemoryBinding()));
      await tester.pumpAndSettle();
      final settings = Get.find<SettingsController>();
      await settings.setThemeMode(AppThemeMode.light);
      await tester.tap(find.byKey(const ValueKey('app-settings-button')));
      await tester.pumpAndSettle();
      await tapSettingsNav(tester, SettingsTab.terminal);

      final page = find.byType(SettingsPage);
      final state = tester.state(page);
      final navigation = find.byKey(const ValueKey('settings-tabs'));
      expect(
        tester.widget<SingleChildScrollView>(navigation).scrollDirection,
        Axis.vertical,
      );
      expect(
        shadcn.Theme.of(tester.element(page)).colorScheme.brightness,
        Brightness.light,
      );

      window.setSize(const Size(900, 600).toNative(), false);
      await tester.tap(find.byKey(const ValueKey('agent-toggle')));
      await settings.setThemeMode(AppThemeMode.dark);
      await tester.pumpAndSettle();
      expect(
        tester.widget<SingleChildScrollView>(navigation).scrollDirection,
        Axis.horizontal,
      );
      expect(
        shadcn.Theme.of(tester.element(page)).colorScheme.brightness,
        Brightness.dark,
      );
      expect(tester.state(page), same(state));
      expect(
        Get.find<SessionController>().settingsTab.value,
        SettingsTab.terminal,
      );
      expect(Get.isDialogOpen, isFalse);
      expect(tester.takeException(), isNull);
      await closeSettingsTab(tester);
      expect(page, findsNothing);
    } finally {
      window.setSize(originalSize.toNative(), false);
    }
  }, skip: !Platform.isMacOS);
}
