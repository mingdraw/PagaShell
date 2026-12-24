import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/domain/entities/app_theme_mode.dart';
import 'package:pagashell/domain/entities/glass_style.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/sidebar_state.dart';
import 'package:pagashell/presentation/components/app_text_form_field.dart';
import 'package:pagashell/presentation/hosts/host_edit_dialog.dart';
import 'package:pagashell/presentation/shell/connection_search.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../support/glass_tooltip.dart';
import '../support/in_memory_binding.dart';
import '../support/in_memory_settings_repository.dart';

const _host = Host(
  id: 'db',
  name: 'Orders',
  hostname: 'db.example',
  username: 'ops',
  port: 2222,
);

Future<HostController> _start(WidgetTester tester, Host host) async {
  tester.view.physicalSize = const Size(1280, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final settings = InMemorySettingsRepository()
    ..sidebarState = SidebarState(recentHostIds: [host.id]);
  await tester.pumpWidget(
    PagaShellApp(
      binding: InMemoryBinding(settingsRepository: settings),
      platform: TargetPlatform.macOS,
    ),
  );
  await tester.pumpAndSettle();
  final hosts = Get.find<HostController>();
  await hosts.save(host);
  await tester.pumpAndSettle();
  return hosts;
}

Future<void> _hoverName(
  WidgetTester tester,
  TestGesture mouse,
  Finder row,
  String name,
) async {
  final title = find.descendant(of: row, matching: find.text(name));
  await mouse.moveTo(tester.getTopLeft(title) + const Offset(4, 6));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 600));
  await tester.pumpAndSettle();
}

void main() {
  tearDown(Get.reset);

  testWidgets('已有备注的服务仍默认折叠，手动展开可编辑，收起后仍保存', (tester) async {
    final hosts = await _start(tester, _host);
    final context = tester.element(find.byType(PagaShellApp));
    final toggle = find.byKey(const ValueKey('host-advanced-toggle'));
    final note = find.byKey(const ValueKey('host-note'));
    unawaited(showHostEditDialog(context, host: _host));
    await tester.pumpAndSettle();
    expect(note, findsNothing);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    await tester.ensureVisible(note);
    await tester.pumpAndSettle();
    final color = find.byKey(const ValueKey('host-color'));
    final gateway = find.byKey(const ValueKey('gateway-select-null'));
    expect(
      tester.getBottomLeft(color).dy,
      lessThan(tester.getTopLeft(note).dy),
    );
    expect(
      tester.getBottomLeft(note).dy,
      lessThan(tester.getTopLeft(gateway).dy),
    );
    await tester.enterText(note, '  订单主库，每晚备份  ');
    await tester.ensureVisible(toggle);
    await tester.pumpAndSettle();
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(note, findsNothing);
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    final saved = (await hosts.findSaved(_host.id))!;
    expect(saved.note, '订单主库，每晚备份');

    unawaited(showHostEditDialog(context, host: saved));
    await tester.pumpAndSettle();
    expect(note, findsNothing);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(tester.widget<AppTextFormField>(note).controller.text, saved.note);
    await tester.ensureVisible(note);
    await tester.enterText(note, '');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect((await hosts.findSaved(_host.id))!.note, isEmpty);
  });

  testWidgets('侧栏和最近连接在名称上悬停后显示备注，离开后收起，空备注只显示名称与地址', (tester) async {
    final host = _host.copyWith(note: '订单主库，每晚备份', tags: ['prod', 'east']);
    final hosts = await _start(tester, host);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    final tooltip = find.byType(shadcn.TooltipContainer);
    final sidebar = find.byKey(const ValueKey('sidebar-host-row-db'));
    final recent = find.byKey(const ValueKey('welcome-host-db'));

    for (final row in [sidebar, recent]) {
      final height = tester.getSize(row).height;
      expect(find.text(host.note), findsNothing);
      await _hoverName(tester, mouse, row, host.name);
      expect(tester.getSize(row).height, height);
      for (final text in [host.name, host.address, host.note]) {
        expect(
          find.descendant(of: tooltip, matching: find.text(text)),
          findsOneWidget,
        );
      }
      await mouse.moveTo(Offset.zero);
      await tester.pumpAndSettle();
      expect(find.text(host.note), findsNothing);
    }
    await hosts.save(host.copyWith(note: '  '));
    await tester.pumpAndSettle();
    await _hoverName(tester, mouse, sidebar, host.name);
    expect(
      find.descendant(of: tooltip, matching: find.byType(Text)),
      findsNWidgets(2),
    );
    expect(
      find.descendant(of: tooltip, matching: find.text(host.address)),
      findsOneWidget,
    );
    await mouse.moveTo(Offset.zero);
    await tester.pumpAndSettle();
    final longNote = List.filled(20, '备份期间请勿重启服务。').join('\n');
    await hosts.save(host.copyWith(note: longNote));
    await tester.pumpAndSettle();
    await _hoverName(tester, mouse, recent, host.name);
    final body = tester.widget<Text>(find.text(longNote));
    expect(body.maxLines, 6);
    expect(body.overflow, TextOverflow.ellipsis);
    expect(tester.getRect(tooltip).bottom, lessThan(800));
    await mouse.moveTo(Offset.zero);
    await tester.pumpAndSettle();
    expect(tooltip, findsNothing);
  });

  testWidgets('玻璃主题服务悬浮框的名称、地址和备注均清晰，低模糊时遮住下层文字', (tester) async {
    final host = _host.copyWith(note: '订单主库，每晚备份');
    await _start(tester, host);
    final settings = Get.find<SettingsController>();
    await settings.setThemeMode(AppThemeMode.glass);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);
    final tooltip = find.byType(shadcn.TooltipContainer);
    const min = GlassStyle.minOpacity;
    for (final (row, style, blurred) in const [
      ('welcome-host-db', GlassStyle(), true),
      ('sidebar-host-row-db', GlassStyle(opacityPercent: min, blur: 3), true),
      ('welcome-host-db', GlassStyle(opacityPercent: min, blur: 2), false),
      ('welcome-host-db', GlassStyle(opacityPercent: min, blur: 0), false),
      ('sidebar-host-row-db', GlassStyle(opacityPercent: 100), false),
    ]) {
      await settings.setGlassStyle(style);
      await tester.pumpAndSettle();
      await _hoverName(tester, mouse, find.byKey(ValueKey(row)), host.name);
      expectGlassTooltip(tester, [
        find.text(host.name),
        find.text(host.address),
        find.text(host.note),
      ], blurred: blurred);
      await mouse.moveTo(Offset.zero);
      await tester.pumpAndSettle();
      expect(tooltip, findsNothing);
    }
  });

  testWidgets('侧栏、快速连接与命令面板优先展示命中的长备注片段，清空搜索后恢复地址', (tester) async {
    final host = _host.copyWith(note: '这是仅供测试的超长服务备注，定时备份\n上海主库，请勿重启');
    await _start(tester, host);
    Future<void> checkResult(String inputKey, String resultKey) async {
      final input = find.byKey(ValueKey(inputKey));
      final row = find.byKey(ValueKey(resultKey));
      await tester.enterText(input, '2222 上海');
      await tester.pumpAndSettle();
      final detail = tester.widget<Text>(
        find.descendant(of: row, matching: find.textContaining('上海主库')),
      );
      final text = detail.textSpan!.toPlainText();
      expect(text, startsWith('…'));
      expect(text, endsWith('上海主库，请勿重启 · ${host.address}'));
      expect(text, isNot(contains('\n')));
      expect(detail.maxLines, 1);
      expect(detail.overflow, TextOverflow.ellipsis);
      await tester.enterText(input, '');
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: row, matching: find.textContaining('上海主库')),
        findsNothing,
      );
      if (inputKey != 'sidebar-search') {
        expect(
          find.descendant(of: row, matching: find.text(host.address)),
          findsOneWidget,
        );
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
    }

    await checkResult('sidebar-search', 'sidebar-host-row-db');
    await checkResult('welcome-search-input', 'welcome-search-host-db');
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyK);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await tester.pumpAndSettle();
    await checkResult('command-palette-input', 'palette-host-db');
  });

  test('备注片段按字面量匹配并保留组合字符，未命中继续显示原副标题', () {
    final host = _host.copyWith(note: '导入前缀文字👩‍💻生产环境 [Db.1]备份');
    final pattern = connectionSearchPattern(['[db.1]']);
    expect(
      hostSearchDetail(host, pattern),
      '…👩‍💻生产环境 [Db.1]备份 · ${host.address}',
    );
    expect(hostSearchDetail(host, null), host.address);
    expect(hostSearchDetail(_host, pattern, fallback: '路径'), '路径');
    expect(
      hostSearchDetail(
        host.copyWith(note: '订单系统主库，每晚 02:00 自动备份'),
        connectionSearchPattern(['自动备份']),
      ),
      startsWith('…02:00 自动备份'),
    );
  });
}
