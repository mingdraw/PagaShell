import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/presentation/localization/app_translations.dart';
import 'package:pagashell/presentation/navigation/app_navigation.dart';
import 'package:pagashell/presentation/settings/settings_dialog.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'support/in_memory_binding.dart';
import 'support/in_memory_settings_repository.dart';

void main() {
  tearDown(() {
    Get.reset();
    Get.locale = null;
    Get.fallbackLocale = null;
    Get.clearTranslations();
  });

  testWidgets('RDP 在终端之后，性能模式与硬件加速开关移出通用且独立保存', (tester) async {
    tester.view.physicalSize = const Size(960, 540);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final repository = InMemorySettingsRepository(rdpPerformanceMode: true);
    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(settingsRepository: repository),
        platform: TargetPlatform.macOS,
      ),
    );
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      unawaited(Get.updateLocale(AppTranslations.englishLocale));
      await Future<void>.delayed(const Duration(milliseconds: 20));
    });
    await tester.pumpAndSettle();
    unawaited(showSettingsDialog());
    await tester.pumpAndSettle();

    final tabs = find.byKey(const ValueKey('settings-tabs'));
    final labels = tester
        .widgetList<Text>(
          find.descendant(of: tabs, matching: find.byType(Text)),
        )
        .map((text) => text.data)
        .toList();
    expect(labels.skip(labels.indexOf('Terminal')).take(2), [
      'Terminal',
      'RDP',
    ]);
    final performance = find.byKey(const ValueKey('rdp-performance-mode'));
    final hardware = find.byKey(const ValueKey('rdp-hardware-acceleration'));
    expect(performance, findsNothing);
    expect(hardware, findsNothing);

    await tester.tap(find.descendant(of: tabs, matching: find.text('RDP')));
    await tester.pumpAndSettle();
    expect(find.text('Hardware acceleration'), findsOneWidget);
    expect(find.byKey(const ValueKey('rdp-gpu-acceleration')), findsNothing);
    expect(
      find.byKey(const ValueKey('rdp-h264-hardware-decoding')),
      findsNothing,
    );
    expect(tester.widget<shadcn.Switch>(performance).value, isTrue);
    expect(tester.widget<shadcn.Switch>(hardware).value, isFalse);

    await tester.tap(performance);
    await tester.pumpAndSettle();
    expect(repository.rdpPerformanceMode, isFalse);
    expect(repository.rdpHardwareAcceleration, isNull);
    await tester.tap(hardware);
    await tester.pumpAndSettle();
    expect(repository.rdpHardwareAcceleration, isTrue);
    await tester.tap(hardware);
    await tester.pumpAndSettle();
    expect(repository.rdpHardwareAcceleration, isFalse);
    expect(tester.widget<shadcn.Switch>(performance).value, isFalse);

    AppNavigation.closeDialog<void>();
    await tester.pumpAndSettle();
  });
}
