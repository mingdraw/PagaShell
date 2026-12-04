import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/folders/folder_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/sidebar_state.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'support/fixture_terminal.dart';
import 'support/in_memory_binding.dart';

void main() {
  tearDown(Get.reset);

  testWidgets('从标签定位折叠文件夹中、视口之外的已保存服务', (tester) async {
    tester.view.physicalSize = const Size(1280, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      PagaShellApp(binding: InMemoryBinding(), platform: TargetPlatform.macOS),
    );
    await tester.pumpAndSettle();
    final folders = Get.find<FolderController>();
    final hosts = Get.find<HostController>();
    final settings = Get.find<SettingsController>();
    final sessions = Get.find<SessionController>();
    for (var i = 0; i < 64; i++) {
      await hosts.save(
        Host(id: 'fixture-$i', name: 'Fixture $i', hostname: 'fixture.invalid'),
      );
    }
    final parent = await folders.create(name: 'Parent');
    final child = await folders.create(name: 'Child', parentId: parent.id);
    final target = Host(
      id: 'target',
      name: 'Locate target',
      hostname: 'target.invalid',
      folderId: child.id,
    );
    await hosts.save(target);
    folders.expanded.clear();
    await settings.setSidebarSectionExpanded(SidebarSection.services, false);
    await settings.setSidebarVisible(false);
    sessions.sessions.add(
      Session(
        id: 'target-tab',
        host: target,
        phase: SessionPhase.ready,
        terminal: Terminal(),
      ),
    );
    sessions.activate('target-tab');
    await tester.pumpAndSettle();
    final tab = find.widgetWithText(shadcn.KeyedTabItem<String>, target.name);
    final pointer = await tester.startGesture(
      tester.getCenter(tab),
      kind: PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await pointer.up();
    await tester.pumpAndSettle();
    await tester.tap(find.text('在侧栏中定位'));
    final highlight = find.byWidgetPredicate(
      (widget) =>
          widget.key is ValueKey<String> &&
          (widget.key! as ValueKey<String>).value.startsWith(
            'sidebar-locate-highlight-target-',
          ),
    );
    for (var i = 0; i < 30 && highlight.evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 32));
    }
    expect(folders.expanded, containsAll([parent.id, child.id]));
    expect(settings.sidebarVisible.value, isTrue);
    final row = find.byKey(const ValueKey('sidebar-host-row-target'));
    expect(row.hitTestable(), findsOneWidget);
    expect(highlight, findsOneWidget);
    await tester.pump(const Duration(milliseconds: 1250));
    await tester.pumpAndSettle();
    expect(highlight, findsNothing);
  });
}
