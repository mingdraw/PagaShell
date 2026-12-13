import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/folders/folder_controller.dart';
import 'package:pagashell/application/gateways/gateway_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/sidebar_state.dart';
import 'package:pagashell/presentation/shell/widgets/sidebar.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'support/fixture_terminal.dart';
import 'support/in_memory_binding.dart';

void main() {
  tearDown(Get.reset);

  testWidgets('跨分组跳到等高列表中间，目标首次显示时就已居中并高亮', (tester) async {
    await tester.pumpWidget(
      PagaShellApp(binding: InMemoryBinding(), platform: TargetPlatform.macOS),
    );
    await tester.pumpAndSettle();
    List<Host> entries(String prefix) => [
      for (var i = 0; i < 80; i++)
        Host(
          id: '$prefix$i',
          name: '$prefix$i',
          hostname: 'example.invalid',
          sortOrder: i,
        ),
    ];
    Get.find<HostController>().hosts.assignAll(entries('s'));
    Get.find<GatewayController>().hosts.assignAll(entries('g'));
    await tester.pumpAndSettle();
    final sidebar = tester.state<SidebarStateView>(find.byType(Sidebar));
    for (final id in ['g40', 's40']) {
      final row = find.byKey(ValueKey('sidebar-host-row-$id'));
      expect(row, findsNothing);
      final jump = sidebar.locateHost(id, gateway: id == 'g40');
      for (var i = 0; i < 10 && row.evaluate().isEmpty; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(row.hitTestable(), findsOneWidget);
      final viewport = find.ancestor(
        of: row,
        matching: find.byType(CustomScrollView),
      );
      expect(
        tester.getCenter(row).dy,
        closeTo(tester.getCenter(viewport).dy, .5),
      );
      expect(_highlight(id), findsOneWidget);
      await jump;
    }
    await tester.pump(const Duration(milliseconds: 1250));
    await tester.pumpAndSettle();
    expect(_highlight('s40'), findsNothing);
  });

  testWidgets('快速连续定位只高亮最后一项，等高列表跨屏后保持可点击', (tester) async {
    tester.view.physicalSize = const Size(1280, 640);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      PagaShellApp(binding: InMemoryBinding(), platform: TargetPlatform.macOS),
    );
    await tester.pumpAndSettle();
    Get.find<HostController>().hosts.assignAll([
      for (var i = 0; i < 1000; i++)
        Host(id: 'h$i', name: 'host-$i', hostname: 'h$i.invalid', sortOrder: i),
    ]);
    await tester.pumpAndSettle();
    final sidebar = tester.state<SidebarStateView>(find.byType(Sidebar));
    final first = sidebar.locateHost('h999', gateway: false);
    await tester.pump();
    final last = sidebar.locateHost('h500', gateway: false);
    final highlight = _highlight('h500');
    for (var i = 0; i < 30 && highlight.evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 32));
    }
    expect(highlight, findsOneWidget);
    await Future.wait([first, last]);
    expect(
      find.byKey(const ValueKey('sidebar-host-row-h500')).hitTestable(),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('sidebar-host-row-h999')), findsNothing);
    await tester.pump(const Duration(milliseconds: 1250));
    await tester.pumpAndSettle();
  });

  testWidgets('折叠时替换同 ID 数据，定位会展开分组并只显示最新内容', (tester) async {
    await tester.pumpWidget(
      PagaShellApp(binding: InMemoryBinding(), platform: TargetPlatform.macOS),
    );
    await tester.pumpAndSettle();
    final hosts = Get.find<HostController>().hosts;
    const first = Host(
      id: 'service',
      name: 'original',
      hostname: 'fixture.invalid',
    );
    hosts.add(first);
    await tester.pumpAndSettle();
    expect(find.text('original'), findsOneWidget);
    await Get.find<SettingsController>().setSidebarSectionExpanded(
      SidebarSection.services,
      false,
    );
    await tester.pumpAndSettle();
    hosts[0] = first.copyWith(name: 'updated');
    await tester.pumpAndSettle();
    expect(find.text('updated'), findsNothing);
    final sidebar = tester.state<SidebarStateView>(find.byType(Sidebar));
    final located = sidebar.locateHost(first.id, gateway: false);
    await tester.pumpAndSettle();
    await located;
    expect(find.text('original'), findsNothing);
    expect(find.text('updated').hitTestable(), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 1250));
    await tester.pumpAndSettle();
  });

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
    final highlight = _highlight('target');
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

Finder _highlight(String id) => find.byWidgetPredicate(
  (widget) => switch (widget.key) {
    ValueKey<String>(:final value) => value.startsWith(
      'sidebar-locate-highlight-$id-',
    ),
    _ => false,
  },
);
