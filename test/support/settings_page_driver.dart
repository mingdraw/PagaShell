import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/domain/entities/settings_tab.dart';

export 'package:pagashell/domain/entities/settings_tab.dart';

Finder findSettingsNav(SettingsTab tab) =>
    find.byKey(ValueKey('settings-nav-${tab.name}'));

Future<void> tapSettingsNav(WidgetTester tester, SettingsTab tab) async {
  final navigation = findSettingsNav(tab);
  await tester.ensureVisible(navigation);
  await tester.pumpAndSettle();
  await tester.tap(navigation);
  await tester.pumpAndSettle();
}

Future<void> closeSettingsTab(WidgetTester tester) async {
  final close = find.byKey(
    const ValueKey('session-tab-close-${SessionController.settingsSessionId}'),
  );
  expect(close.hitTestable(), findsOneWidget);
  await tester.tap(close);
  await tester.pumpAndSettle();
}
