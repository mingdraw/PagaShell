import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/host_label_catalog.dart';
import 'package:pagashell/presentation/settings/host_labels_settings_section.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../support/in_memory_binding.dart';
import '../../support/in_memory_settings_repository.dart';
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
          child: SingleChildScrollView(
            padding: EdgeInsets.all(20),
            child: HostLabelsSettingsSection(),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return (settings, hosts);
  }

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
