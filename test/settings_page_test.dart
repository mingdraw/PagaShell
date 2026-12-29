import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/infrastructure/db/app_database.dart';
import 'package:pagashell/infrastructure/db/drift_known_host_repository.dart';
import 'package:pagashell/presentation/components/app_text_form_field.dart';
import 'package:pagashell/presentation/settings/settings_page.dart';
import 'package:pagashell/presentation/shell/widgets/settings_menu_button.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'support/fixture_terminal.dart';
import 'support/in_memory_binding.dart';
import 'support/settings_page_driver.dart';

void main() {
  tearDown(Get.reset);

  testWidgets('实验性开关默认开启，手动关闭后独立保存', (tester) async {
    final binding = InMemoryBinding();
    await tester.pumpWidget(PagaShellApp(binding: binding));
    await tester.pumpAndSettle();
    openSettingsPage(tab: SettingsTab.experimental);
    await tester.pumpAndSettle();
    final settings = Get.find<SettingsController>();
    expect(settings.experimentalMosh.value, isTrue);
    expect(settings.experimentalRemoteCode.value, isTrue);
    expect(settings.experimentalDesktopControl.value, isTrue);
    for (final id in ['mosh', 'remote-code', 'desktop-control']) {
      final toggle = find.byKey(ValueKey('experimental-$id'));
      await tester.ensureVisible(toggle);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(settings.experimentalMosh.value, isFalse);
      expect(settings.experimentalRemoteCode.value, id == 'mosh');
      expect(
        settings.experimentalDesktopControl.value,
        id != 'desktop-control',
      );
    }
    final restored = SettingsController(repository: binding.settingsRepository);
    await restored.ready;
    expect(restored.experimentalMosh.value, isFalse);
    expect(restored.experimentalRemoteCode.value, isFalse);
    expect(restored.experimentalDesktopControl.value, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('安全设置可保存 Agent 端点并清空为自动发现', (tester) async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final knownHosts = DriftKnownHostRepository(db);
    await tester.runAsync(knownHosts.listAll);
    final binding = InMemoryBinding(knownHosts: knownHosts);
    await tester.pumpWidget(
      PagaShellApp(binding: binding, platform: TargetPlatform.macOS),
    );
    await tester.pumpAndSettle();
    openSettingsPage(tab: SettingsTab.security);
    await tester.pumpAndSettle();

    final endpoint = find.byKey(const ValueKey('settings-ssh-agent-endpoint'));
    final save = find.text('保存 SSH Agent 设置');
    await tester.ensureVisible(endpoint);
    await tester.enterText(endpoint, 'relative.sock');
    await tester.ensureVisible(save);
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(find.text('SSH Agent 套接字必须是本机绝对路径'), findsOneWidget);
    expect(await binding.settingsRepository.readSshAgentEndpoint(), isNull);

    await tester.enterText(endpoint, ' ~/.ssh/test-agent.sock ');
    await tester.ensureVisible(save);
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(
      await binding.settingsRepository.readSshAgentEndpoint(),
      '~/.ssh/test-agent.sock',
    );
    await tester.enterText(endpoint, '');
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(await binding.settingsRepository.readSshAgentEndpoint(), isEmpty);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
  }, variant: const TargetPlatformVariant({TargetPlatform.macOS}));

  testWidgets('设置与终端可以自由切换，齿轮和命令面板复用设置及表单草稿', (tester) async {
    tester.view.physicalSize = const Size(1280, 560);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      PagaShellApp(binding: InMemoryBinding(), platform: TargetPlatform.macOS),
    );
    await tester.pumpAndSettle();

    final sessions = Get.find<SessionController>();
    final terminal = Terminal();
    sessions.sessions.add(
      Session(
        id: 'fixture',
        host: const Host(
          id: 'fixture',
          name: '测试终端',
          hostname: 'fixture.invalid',
        ),
        phase: SessionPhase.ready,
        terminal: terminal,
      ),
    );
    sessions.activate('fixture');
    await tester.pumpAndSettle();
    final gear = find.byKey(const ValueKey('app-settings-button'));
    final terminalTab = find.widgetWithText(
      shadcn.KeyedTabItem<String>,
      '测试终端',
    );
    await tester.tap(gear);
    await tester.pumpAndSettle();
    expect(Get.isDialogOpen, isFalse);
    expect(sessions.activeSessionId.value, SessionController.settingsSessionId);
    expect(
      find.ancestor(
        of: gear,
        matching: find.descendant(
          of: find.byType(SettingsMenuButton),
          matching: find.byType(DecoratedBox),
        ),
      ),
      findsNothing,
    );
    expect(
      find.ancestor(
        of: gear,
        matching: find.descendant(
          of: find.byType(SettingsMenuButton),
          matching: find.byWidgetPredicate(
            (widget) =>
                widget is Semantics && widget.properties.selected == true,
          ),
        ),
      ),
      findsNothing,
    );
    final settingsState = tester.state(find.byType(SettingsPage));
    await tapSettingsNav(tester, SettingsTab.proxy);
    await tester.tap(find.text('手动设置'));
    await tester.pumpAndSettle();
    final address = find.byKey(const ValueKey('proxy-address'));
    await tester.enterText(address, '127.0.0.1:1080');
    final proxyScroll = find.ancestor(
      of: address,
      matching: find.byType(Scrollable),
    );
    final position = tester.state<ScrollableState>(proxyScroll).position;
    expect(position.maxScrollExtent, greaterThan(0));
    position.jumpTo(position.maxScrollExtent);
    await tester.pumpAndSettle();
    final scrollOffset = position.pixels;

    await tester.tap(terminalTab);
    await tester.pumpAndSettle();
    expect(sessions.activeSessionId.value, 'fixture');
    expect(
      tester.widget<TerminalView>(find.byType(TerminalView)).terminal,
      same(terminal),
    );
    expect(find.byType(SettingsPage), findsNothing);
    await tester.tap(gear);
    await tester.pumpAndSettle();
    await tester.tap(gear);
    await tester.pumpAndSettle();
    expect(sessions.settingsTab.value, SettingsTab.proxy);
    expect(tester.state(find.byType(SettingsPage)), same(settingsState));
    expect(
      tester.widget<AppTextFormField>(address).controller.text,
      '127.0.0.1:1080',
    );
    expect(
      tester.state<ScrollableState>(proxyScroll).position.pixels,
      scrollOffset,
    );

    openSettingsPage(tab: SettingsTab.ai);
    await tester.pumpAndSettle();
    final model = find.byKey(const ValueKey('ai-model-id'));
    await tester.ensureVisible(model);
    await tester.enterText(model, 'draft-model');
    await tester.tap(terminalTab);
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pumpAndSettle();
    expect(Get.isDialogOpen, isTrue);
    await tester.enterText(find.byType(EditableText).last, '设置');
    await tester.pumpAndSettle();
    expect(find.text('打开设置'), findsOneWidget);
    expect(
      find.byKey(
        const ValueKey('palette-tab-${SessionController.settingsSessionId}'),
      ),
      findsNothing,
    );
    await tester.tap(find.text('打开设置'));
    await tester.pumpAndSettle();
    expect(Get.isDialogOpen, isFalse);
    expect(sessions.settingsTab.value, SettingsTab.ai);
    expect(
      tester.widget<AppTextFormField>(model).controller.text,
      'draft-model',
    );
    expect(
      sessions.sessions.where((s) => s.kind == SessionKind.settings),
      hasLength(1),
    );
    await closeSettingsTab(tester);
    expect(Get.isDialogOpen, isFalse);
    expect(sessions.sessions.single.id, 'fixture');
    expect(tester.takeException(), isNull);
  });
}
