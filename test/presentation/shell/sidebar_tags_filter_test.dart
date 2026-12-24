import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/folders/folder_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/host_label_catalog.dart';
import 'package:pagashell/presentation/components/app_icon.dart';
import 'package:pagashell/presentation/theme/app_theme.dart';

import '../../support/in_memory_binding.dart';
import '../../support/in_memory_settings_repository.dart';

void main() {
  tearDown(() {
    Get.reset();
    Get.locale = null;
    Get.fallbackLocale = null;
    Get.clearTranslations();
  });

  Future<(HostController, FolderController)> mountSidebar(
    WidgetTester tester, {
    HostLabelCatalog catalog = const HostLabelCatalog.empty(),
  }) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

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
    return (Get.find<HostController>(), Get.find<FolderController>());
  }

  testWidgets('行内标签胶囊展示、溢出提示、Hover 让位，且标签淡色绝不影响服务图标颜色', (tester) async {
    final (hosts, _) = await mountSidebar(
      tester,
      catalog: HostLabelCatalog(
        tags: const [HostTagMeta(name: 'prod', colorValue: 0xFFDC2626)],
      ),
    );
    await hosts.save(
      const Host(
        id: 'h1',
        name: 'web-a',
        hostname: '10.0.0.1',
        tags: ['prod', 'aliyun', 'canary'],
        colorValue: 0xFF2563EB, // 蓝色主机图标，即便带有红色标签也保持蓝色
      ),
    );
    await tester.pumpAndSettle();

    final row = find.byKey(const ValueKey('sidebar-host-row-h1'));
    final tagsContainer = find.byKey(const ValueKey('sidebar-host-tags-h1'));
    final rowSize = tester.getSize(row);
    expect(tagsContainer, findsNothing);
    final focus = tester
        .widget<FocusableActionDetector>(
          find
              .descendant(
                of: row,
                matching: find.byType(FocusableActionDetector),
              )
              .first,
        )
        .focusNode!;
    focus.requestFocus();
    await tester.pumpAndSettle();
    expect(tagsContainer, findsOneWidget);
    expect(
      find.descendant(of: tagsContainer, matching: find.text('prod')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: tagsContainer, matching: find.text('aliyun')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: tagsContainer, matching: find.text('+1')),
      findsOneWidget,
    );

    // 验证主机图标严格保留 Host.colorValue 蓝色，不受 prod 的红色淡色影响
    final hostIcon = tester.widget<AppIcon>(
      find
          .descendant(
            of: row,
            matching: find.byWidgetPredicate(
              (w) => w is AppIcon && w.icon == AppIcons.fileTerminal,
            ),
          )
          .first,
    );
    expect(hostIcon.color, const Color(0xFF2563EB));

    focus.unfocus();
    await tester.pumpAndSettle();
    // Hover 时快捷操作显示，行内标签胶囊保持可见且自适应不溢出
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(tester.getCenter(find.text('web-a')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('host-quick-edit-h1')), findsOneWidget);
    expect(tagsContainer, findsOneWidget);
    expect(tester.getSize(row), rowSize);

    await mouse.moveTo(Offset.zero);
    await tester.pumpAndSettle();
    expect(tagsContainer, findsNothing);

    // 文件夹内默认宽度（264px）悬停带淡色多标签主机：标签保持靠左紧贴主机名，且零溢出
    final selfFolder = await Get.find<FolderController>().create(name: '自用');
    await hosts.save(
      Host(
        id: 'h-aliyun',
        name: 'Aliyun',
        hostname: '10.0.0.8',
        folderId: selfFolder.id,
        tags: const ['prod', '测试', '自用'],
        colorValue: 0xFF10B981,
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('自用'));
    await tester.pumpAndSettle();
    final aliyunTags = find.byKey(const ValueKey('sidebar-host-tags-h-aliyun'));
    expect(aliyunTags, findsNothing);

    await mouse.moveTo(
      tester.getCenter(find.byKey(const ValueKey('sidebar-host-row-h-aliyun'))),
    );
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('host-quick-edit-h-aliyun')),
      findsOneWidget,
    );
    expect(aliyunTags, findsOneWidget);
    final hoveredTitleRect = tester.getRect(find.text('Aliyun'));
    final hoveredTagsRect = tester.getRect(aliyunTags);
    expect(
      hoveredTagsRect.left - hoveredTitleRect.right,
      lessThanOrEqualTo(16),
    );

    // 这段宽度原先只显示首个标签，漏掉剩余数量。
    await mouse.moveTo(Offset.zero);
    await tester.pumpAndSettle();
    final settings = Get.find<SettingsController>();
    await settings.setSidebarWidth(240);
    await tester.pumpAndSettle();
    await mouse.moveTo(tester.getCenter(find.text('Aliyun')));
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: aliyunTags, matching: find.text('prod')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: aliyunTags, matching: find.text('+2')),
      findsOneWidget,
    );

    // 侧栏最窄时仍能显示汇总，并保留快捷按钮。
    await mouse.moveTo(Offset.zero);
    await tester.pumpAndSettle();
    await settings.setSidebarWidth(AppTheme.sidebarMinWidth);
    await tester.pumpAndSettle();
    expect(
      tester.getSize(find.byKey(const ValueKey('sidebar-viewport'))).width,
      AppTheme.sidebarMinWidth,
    );
    await mouse.moveTo(
      tester.getTopLeft(find.text('Aliyun')) + const Offset(4, 4),
    );
    await tester.pumpAndSettle();
    final sftp = find.byKey(const ValueKey('host-quick-sftp-h-aliyun'));
    expect(sftp.hitTestable(), findsOneWidget);
    expect(
      find.byKey(const ValueKey('host-quick-forward-h-aliyun')),
      findsNothing,
    );
    expect(
      find.byKey(const ValueKey('host-quick-edit-h-aliyun')).hitTestable(),
      findsOneWidget,
    );
    expect(
      find.descendant(of: aliyunTags, matching: find.text('+3')),
      findsOneWidget,
    );
    expect(
      tester.getRect(aliyunTags).right,
      lessThan(tester.getRect(sftp).left),
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('行内标签只展示，筛选菜单支持标签和色标组合筛选，并保留 #tag 联想', (tester) async {
    final (hosts, folders) = await mountSidebar(
      tester,
      catalog: HostLabelCatalog(
        tags: const [HostTagMeta(name: 'prod', colorValue: 0xFFDC2626)],
      ),
    );
    final prodFolder = await folders.create(name: '核心集群');
    await hosts.save(
      Host(
        id: 'h1',
        name: 'api-red',
        hostname: '10.0.0.1',
        folderId: prodFolder.id,
        tags: const ['prod', 'gpu'],
        colorValue: 0xFFDC2626,
      ),
    );
    await hosts.save(
      Host(
        id: 'h2',
        name: 'api-blue',
        hostname: '10.0.0.2',
        folderId: prodFolder.id,
        tags: const ['prod'],
        colorValue: 0xFF2563EB,
      ),
    );
    await hosts.save(
      const Host(
        id: 'h3',
        name: 'dev-box',
        hostname: '10.0.0.3',
        tags: ['dev'],
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('核心集群'));
    await tester.pumpAndSettle();
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    await mouse.moveTo(
      tester.getCenter(find.byKey(const ValueKey('sidebar-host-row-h1'))),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey('sidebar-host-tags-h1')),
        matching: find.text('prod'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('dev-box'), findsOneWidget);

    final folder = find.text('核心集群');
    final folderTop = tester.getTopLeft(folder).dy;
    final filter = find.byKey(const ValueKey('sidebar-filter-button'));
    expect(
      tester.getSize(filter),
      tester.getSize(find.byKey(const ValueKey('sidebar-toggle'))),
    );
    await tester.tap(filter);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      find.byKey(const ValueKey('sidebar-filter-popover')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('sidebar-filter-tag-prod')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.getTopLeft(folder).dy, folderTop);
    expect(find.text('api-red'), findsOneWidget);
    expect(find.text('api-blue'), findsOneWidget);
    expect(find.text('dev-box'), findsNothing);

    // 在同一筛选弹层叠加红色色标，只保留 api-red。
    await tester.tap(
      find.byKey(const ValueKey('sidebar-filter-color-ffdc2626')),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('api-red'), findsOneWidget);
    expect(find.text('api-blue'), findsNothing);

    // 收起弹层后，已选条件不再占用列表上方的空间。
    await tester.tapAt(const Offset(900, 400));
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(folder).dy, folderTop);
    expect(find.text('清空'), findsNothing);

    await tester.tap(filter);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('清空筛选'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('dev-box'), findsOneWidget);
    await tester.tapAt(const Offset(900, 400));
    await tester.pumpAndSettle();

    // 搜索框输入 #gp 弹出 #tag 联想并回车添加筛选。
    final search = find.byKey(const ValueKey('sidebar-search'));
    await tester.enterText(search, '#gp');
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('sidebar-hashtag-suggestions')),
      findsOneWidget,
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(folder).dy, folderTop);
    expect(find.text('api-red'), findsOneWidget);
    expect(find.text('api-blue'), findsNothing);
  });

  testWidgets('服务右键「标签与色标」可就地修改标签与色标且保留已保存密码', (tester) async {
    final (hosts, _) = await mountSidebar(tester);
    await hosts.save(
      const Host(
        id: 'h1',
        name: 'worker-1',
        hostname: '10.0.1.1',
        tags: ['old'],
      ),
    );
    await hosts.savePassword('h1', 'secret-pass');
    await tester.pumpAndSettle();

    final row = find.byKey(const ValueKey('sidebar-host-row-h1'));
    await tester.tap(row, buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('标签与色标'));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('quick-host-color')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('host-color-swatch-ff059669')));
    await tester.pumpAndSettle();

    final quickTags = find.byKey(const ValueKey('quick-host-tags'));
    final quickInput = find.descendant(
      of: quickTags,
      matching: find.byType(EditableText),
    );
    final existingText = tester
        .widget<EditableText>(quickInput)
        .controller
        .text;
    await tester.enterText(quickInput, '${existingText}gpu');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();

    final save = find.byKey(const ValueKey('quick-labels-save')).hitTestable();
    expect(save, findsOneWidget);
    await tester.tap(save);
    await tester.pumpAndSettle();

    final updated = await hosts.findSaved('h1');
    expect(updated!.colorValue, 0xFF059669);
    expect(updated.tags, ['old', 'gpu']);
    expect(await hosts.passwordOf('h1'), 'secret-pass');
  });
}
