import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/presentation/localization/app_translations.dart';
import 'package:pagashell/presentation/settings/settings_page.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'support/in_memory_binding.dart';
import 'support/in_memory_settings_repository.dart';
import 'support/settings_page_driver.dart';

void main() {
  tearDown(() {
    Get.reset();
    Get.locale = null;
    Get.fallbackLocale = null;
    Get.clearTranslations();
  });

  testWidgets('RDP 在终端之后，声音、全屏、性能和硬件加速独立保存', (tester) async {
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
    openSettingsPage();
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
    final fullscreen = find.byKey(const ValueKey('rdp-start-fullscreen'));
    final audio = find.byKey(const ValueKey('rdp-audio-playback'));
    expect(audio, findsNothing);
    expect(performance, findsNothing);
    expect(hardware, findsNothing);
    expect(fullscreen, findsNothing);

    await tapSettingsNav(tester, SettingsTab.rdp);
    expect(find.text('Start in full screen'), findsOneWidget);
    expect(find.text('Receive remote audio'), findsOneWidget);
    expect(find.text('Hardware acceleration'), findsOneWidget);
    expect(find.byKey(const ValueKey('rdp-gpu-acceleration')), findsNothing);
    expect(
      find.byKey(const ValueKey('rdp-h264-hardware-decoding')),
      findsNothing,
    );
    expect(tester.widget<shadcn.Switch>(performance).value, isTrue);
    expect(tester.widget<shadcn.Switch>(hardware).value, isFalse);
    expect(tester.widget<shadcn.Switch>(fullscreen).value, isFalse);
    expect(tester.widget<shadcn.Switch>(audio).value, isTrue);
    await tester.tap(audio);
    await tester.pumpAndSettle();
    expect(tester.widget<shadcn.Switch>(audio).value, isFalse);
    expect(repository.rdpAudioPlayback, isFalse);

    await tester.tap(fullscreen);
    await tester.pumpAndSettle();
    expect(tester.widget<shadcn.Switch>(fullscreen).value, isTrue);
    expect(repository.rdpStartFullscreen, isTrue);
    expect(repository.rdpPerformanceMode, isTrue);
    expect(repository.rdpHardwareAcceleration, isNull);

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
    expect(repository.rdpAudioPlayback, isFalse);
    expect(tester.widget<shadcn.Switch>(performance).value, isFalse);
    expect(tester.widget<shadcn.Switch>(fullscreen).value, isTrue);

    await closeSettingsTab(tester);
  });
}
