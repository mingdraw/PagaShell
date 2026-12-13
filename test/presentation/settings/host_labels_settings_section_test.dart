import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/host_label_catalog.dart';
import 'package:pagashell/presentation/settings/host_labels_settings_section.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../support/in_memory_binding.dart';
import '../../support/in_memory_settings_repository.dart';
import '../../support/settings_page_driver.dart';
import '../../support/shadcn_test_app.dart';

void main() {
  tearDown(() {
    Get.reset();
    Get.locale = null;
    Get.fallbackLocale = null;
    Get.clearTranslations();
  });

  Future<(SettingsController, HostController)> mountSection(
    WidgetTester tester, {
    HostLabelCatalog initialCatalog = const HostLabelCatalog.empty(),
  }) async {
    tester.view.physicalSize = const Size(960, 780);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final settingsRepo = InMemorySettingsRepository(
      hostLabelCatalog: initialCatalog,
    );
    InMemoryBinding(settingsRepository: settingsRepo).dependencies();
    final settings = Get.find<SettingsController>();
    final hosts = Get.find<HostController>();
    await settings.ready;

    await tester.pumpWidget(
      const ShadcnTestApp(
        home: shadcn.Scaffold(
          child: CustomScrollView(
            slivers: [
              SliverPadding(
                padding: EdgeInsets.all(20),
                sliver: HostLabelsSettingsSection(),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return (settings, hosts);
  }

  testWidgets('标签库按需创建行，滚动到末尾仍可追加、改色和删除', (tester) async {
    final (settings, _) = await mountSection(
      tester,
      initialCatalog: HostLabelCatalog(
        tags: [for (var i = 0; i < 2000; i++) HostTagMeta(name: 'tag-$i')],
      ),
    );
    Finder keyed(String key) => find.byKey(ValueKey(key));
    final first = keyed('settings-tag-color-tag-0');
    final last = keyed('settings-tag-color-tag-1999');
    final add = keyed('settings-add-tag-button');
    expect(first.hitTestable(), findsOneWidget);
    expect(last, findsNothing);
    final scroll = Scrollable.of(tester.element(add)).position;
    final previous = scroll.maxScrollExtent;
    await tester.enterText(keyed('settings-new-tag-input'), 'tail');
    await tester.tap(add);
    await tester.pumpAndSettle();
    expect(scroll.maxScrollExtent, greaterThan(previous));
    scroll.jumpTo(scroll.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(first, findsNothing);
    expect(last.hitTestable(), findsOneWidget);
    expect(keyed('settings-tag-delete-tail').hitTestable(), findsOneWidget);
    await tester.tap(last);
    await tester.pumpAndSettle();
    await tester.tap(keyed('host-color-swatch-ffdc2626'));
    await tester.pumpAndSettle();
    await tester.tap(keyed('settings-tag-tint-confirm'));
    await tester.pumpAndSettle();
    expect(settings.hostLabelCatalog.value.tagColorOf('tag-1999'), 0xFFDC2626);
    expect(keyed('settings-tag-delete-tail').hitTestable(), findsOneWidget);
    await tester.tap(keyed('settings-tag-delete-tail'));
    await tester.pumpAndSettle();
    await tester.tap(keyed('settings-tag-delete-confirm'));
    await tester.pumpAndSettle();
    expect(settings.hostLabelCatalog.value.tags.last.name, 'tag-1999');
    expect(scroll.maxScrollExtent, previous);
    expect(last.hitTestable(), findsOneWidget);
    scroll.jumpTo(0);
    await tester.pumpAndSettle();
    expect(first.hitTestable(), findsOneWidget);
    expect(last, findsNothing);
  });

  testWidgets('窄窗切换设置分类后恢复长标签库的位置，并响应相同 ID 服务的标签替换', (tester) async {
    tester.view.physicalSize = const Size(860, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final catalog = HostLabelCatalog(
      tags: [for (var i = 0; i < 500; i++) HostTagMeta(name: 'cluster-$i')],
    );
    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(
          settingsRepository: InMemorySettingsRepository(
            hostLabelCatalog: catalog,
          ),
        ),
        platform: TargetPlatform.macOS,
      ),
    );
    await tester.pumpAndSettle();
    final hosts = Get.find<HostController>();
    const host = Host(
      id: 'service',
      name: 'service',
      hostname: 'test.example',
      tags: ['cluster-0'],
    );
    hosts.hosts.assignAll([host]);
    hosts.knownTags(catalog);
    Get.find<SessionController>().openSettings(tab: SettingsTab.general);
    await tester.pumpAndSettle();
    final viewport = find.byKey(const PageStorageKey(SettingsTab.general));
    final content = find
        .descendant(of: viewport, matching: find.byType(Scrollable))
        .first;
    ScrollPosition position() =>
        tester.state<ScrollableState>(content).position;
    position().jumpTo(position().maxScrollExtent);
    await tester.pumpAndSettle();
    final end = position().pixels;
    final last = find.byKey(const ValueKey('settings-tag-rename-cluster-499'));
    expect(last.hitTestable(), findsOneWidget);
    await tapSettingsNav(tester, SettingsTab.terminal);
    await tapSettingsNav(tester, SettingsTab.general);
    expect(position().pixels, end);
    expect(last.hitTestable(), findsOneWidget);
    expect(find.text('1 台服务'), findsNothing);
    hosts.hosts[0] = host.copyWith(tags: ['cluster-499']);
    await tester.pumpAndSettle();
    expect(find.text('1 台服务'), findsOneWidget);
    expect(last.hitTestable(), findsOneWidget);
  });

  testWidgets('通用设置可添加自定义色标、删除色标时清理标签引用并默认保留主机图标色', (tester) async {
    final (settings, hosts) = await mountSection(
      tester,
      initialCatalog: HostLabelCatalog(
        customColors: const [0xFF0EA5E9],
        tags: const [HostTagMeta(name: 'edge', colorValue: 0xFF0EA5E9)],
      ),
    );
    await hosts.save(
      const Host(
        id: 'h1',
        name: 'edge-1',
        hostname: '10.0.0.1',
        tags: ['edge'],
        colorValue: 0xFF0EA5E9,
      ),
    );
    await tester.pumpAndSettle();

    // 添加颜色按钮高度应与左侧预设颜色胶囊高度完全一致（28px）
    final addColorSize = tester.getSize(
      find.byKey(const ValueKey('settings-add-custom-color')),
    );
    expect(addColorSize.height, 28);

    // 通过 ColorPicker 新增自定义色标（0xFF14B8A6）
    await tester.tap(find.byKey(const ValueKey('settings-add-custom-color')));
    await tester.pumpAndSettle();
    expect(find.text('添加自定义色标'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('host-color-picker-confirm')));
    await tester.pumpAndSettle();
    expect(
      settings.hostLabelCatalog.value.customColors,
      containsAll([0xFF0EA5E9, 0xFF14B8A6]),
    );

    // 删除自定义色标 0xFF0EA5E9：默认不勾选同步清除主机色标，仅清理标签淡色引用
    await tester.tap(
      find.byKey(const ValueKey('settings-delete-color-ff0ea5e9')),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('settings-delete-color-clear-hosts')),
      findsOneWidget,
    );
    await tester.tap(
      find.byKey(const ValueKey('settings-delete-color-confirm')),
    );
    await tester.pumpAndSettle();

    expect(settings.hostLabelCatalog.value.customColors, [0xFF14B8A6]);
    expect(settings.hostLabelCatalog.value.tagColorOf('edge'), isNull);
    expect((await hosts.findSaved('h1'))!.colorValue, 0xFF0EA5E9);
  });

  testWidgets('通用设置删除自定义色标勾选同步清除后，关联服务图标色标一并清除', (tester) async {
    final (settings, hosts) = await mountSection(
      tester,
      initialCatalog: HostLabelCatalog(customColors: const [0xFF14B8A6]),
    );
    await hosts.save(
      const Host(
        id: 'h1',
        name: 'edge-1',
        hostname: '10.0.0.1',
        colorValue: 0xFF14B8A6,
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(const ValueKey('settings-delete-color-ff14b8a6')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('settings-delete-color-clear-hosts')),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('settings-delete-color-confirm')),
    );
    await tester.pumpAndSettle();

    expect(settings.hostLabelCatalog.value.customColors, isEmpty);
    expect((await hosts.findSaved('h1'))!.colorValue, isNull);
  });

  testWidgets('通用设置可新建标签、从色标库设置单标签淡色（不影响主机色）、重命名合并与删除', (tester) async {
    final (settings, hosts) = await mountSection(
      tester,
      initialCatalog: HostLabelCatalog(customColors: const [0xFF14B8A6]),
    );
    await hosts.save(
      const Host(
        id: 'h1',
        name: 'api-1',
        hostname: '10.0.0.10',
        tags: ['prd', 'prod'],
        colorValue: 0xFF2563EB,
      ),
    );
    await tester.pumpAndSettle();

    // 1. 新建标签
    await tester.enterText(
      find.byKey(const ValueKey('settings-new-tag-input')),
      'gpu',
    );
    await tester.tap(find.byKey(const ValueKey('settings-add-tag-button')));
    await tester.pumpAndSettle();
    expect(
      settings.hostLabelCatalog.value.tags.map((e) => e.name),
      contains('gpu'),
    );

    // 2. 给标签设置淡色：弹窗只能从色标库选，无 ColorPicker，且不改变服务图标色
    await tester.tap(find.byKey(const ValueKey('settings-tag-color-gpu')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('host-color-picker-open')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('host-color-swatch-ff14b8a6')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('settings-tag-tint-confirm')));
    await tester.pumpAndSettle();
    expect(settings.hostLabelCatalog.value.tagColorOf('gpu'), 0xFF14B8A6);
    expect((await hosts.findSaved('h1'))!.colorValue, 0xFF2563EB);

    // 3. 将 prd 重命名合并到 prod
    await tester.tap(find.byKey(const ValueKey('settings-tag-rename-prd')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const ValueKey('settings-tag-rename-input')),
      'prod',
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('自动合并并去重'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('settings-tag-rename-confirm')));
    await tester.pumpAndSettle();
    expect((await hosts.findSaved('h1'))!.tags, ['prod']);

    // 4. 删除标签
    await tester.tap(find.byKey(const ValueKey('settings-tag-delete-prod')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('settings-tag-delete-confirm')));
    await tester.pumpAndSettle();
    expect((await hosts.findSaved('h1'))!.tags, isEmpty);
  });
}
