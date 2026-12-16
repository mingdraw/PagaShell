import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/gateways/gateway_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/identities/identity_controller.dart';
import 'package:pagashell/application/session/recording_library.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/application/transfer/transfer_controller.dart';
import 'package:pagashell/domain/entities/app_theme_mode.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/host_label_catalog.dart';
import 'package:pagashell/domain/entities/host_tree_item.dart';
import 'package:pagashell/domain/entities/identity.dart';
import 'package:pagashell/domain/entities/shortcut_chord.dart';
import 'package:pagashell/domain/entities/sidebar_state.dart';
import 'package:pagashell/domain/terminal/local_terminal.dart';
import 'package:pagashell/presentation/components/app_dialog.dart';
import 'package:pagashell/presentation/components/app_icon_button.dart';
import 'package:pagashell/presentation/components/app_text_form_field.dart';
import 'package:pagashell/presentation/identities/identity_edit_dialog.dart';
import 'package:pagashell/presentation/localization/app_translations.dart';
import 'package:pagashell/presentation/shell/command_palette.dart';
import 'package:pagashell/presentation/shell/shell_page.dart';
import 'package:pagashell/presentation/theme/app_theme.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'support/fake_terminal_tools.dart';
import 'support/fixture_terminal.dart';

import 'support/in_memory_binding.dart';
import 'support/in_memory_settings_repository.dart';
import 'support/shadcn_test_app.dart';

class _LayoutTerminalEngine extends Fake implements LocalTerminalEngine {}

// 可选截图用于人工布局检查，不依赖平台截图或 golden 基线。
const _captureDir = String.fromEnvironment('PAGASHELL_CAPTURE_DIR');

Future<void> _capture(
  WidgetTester tester,
  GlobalKey key,
  String name, {
  double pixelRatio = 1,
}) async {
  if (_captureDir.isEmpty) return;
  final boundary =
      key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  await tester.runAsync(() async {
    final image = await boundary.toImage(pixelRatio: pixelRatio);
    try {
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      await Directory(_captureDir).create(recursive: true);
      await File('$_captureDir/$name.png')
          .writeAsBytes(bytes!.buffer.asUint8List());
    } finally {
      image.dispose();
    }
  });
}

Future<void> _checkPasswordFieldSize(
  WidgetTester tester,
  String passwordLabel,
) async {
  final reference = find.descendant(
    of: find.widgetWithText(AppTextFormField, '用户名'.tr),
    matching: find.byType(shadcn.TextField),
  );
  final password = find.descendant(
    of: find.widgetWithText(AppTextFormField, passwordLabel),
    matching: find.byType(shadcn.TextField),
  );
  final referenceSize = tester.getSize(reference);
  expect(tester.getSize(password), referenceSize);
  await tester.ensureVisible(password);
  await tester.pumpAndSettle();
  await tester.enterText(password, 'layout-check');
  final toggle = find.descendant(
    of: password,
    matching: find.byType(AppIconButton),
  );
  for (final obscure in [false, true]) {
    await tester.ensureVisible(toggle);
    await tester.pumpAndSettle();
    await tester.tap(toggle);
    await tester.pump();
    expect(tester.getSize(password), referenceSize);
    final field = tester.widget<shadcn.TextField>(password);
    expect(field.obscureText, obscure);
    expect(field.controller!.text, 'layout-check');
  }
}

void main() {
  setUpAll(() async {
    if (_captureDir.isEmpty) return;
    for (final entry in {
      'packages/shadcn_flutter/GeistSans':
          'packages/shadcn_flutter/lib/fonts/Geist-Regular.otf',
      'packages/shadcn_flutter/GeistMono':
          'packages/shadcn_flutter/lib/fonts/GeistMono-Regular.otf',
      'packages/shadcn_flutter/LucideIcons':
          'packages/shadcn_flutter/lib/icons/LucideIcons.ttf',
    }.entries) {
      await (FontLoader(
        entry.key,
      )..addFont(rootBundle.load(entry.value))).load();
    }
    final cjk = File('/System/Library/Fonts/STHeiti Light.ttc');
    if (cjk.existsSync()) {
      await (FontLoader(
        'PingFang SC',
      )..addFont(cjk.readAsBytes().then(ByteData.sublistView))).load();
    }
  });
  tearDown(() {
    Get.reset();
    Get.locale = null;
    Get.fallbackLocale = null;
    Get.clearTranslations();
  });

  for (final size in [const Size(800, 600), const Size(1280, 800)]) {
    testWidgets('终端 $size 非整行回滚时绘制不越过视口边界', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final key = GlobalKey();
      await tester.pumpWidget(
        RepaintBoundary(
          key: key,
          child: PagaShellApp(
            binding: InMemoryBinding(),
            platform: TargetPlatform.macOS,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final terminal = Terminal();
      for (var line = 0; line < 200; line++) {
        // 使用独特的单元格底色检查实际绘制范围，不依赖字体或字形位置。
        terminal.writeText(
          'output row $line\r\n',
          background: (3 << 25) | 0xfc19a1,
        );
      }
      final sessions = Get.find<SessionController>();
      sessions.sessions.add(
        Session(
          id: 'bounds',
          host: const Host(
            id: 'bounds',
            name: '终端边界',
            hostname: 'example.test',
          ),
          phase: SessionPhase.ready,
          terminal: terminal,
        ),
      );
      sessions.activeSessionId.value = 'bounds';
      await tester.pumpAndSettle();
      final view = find.byType(TerminalView);
      final state = tester.state<TerminalViewState>(view);
      final scroll = tester
          .state<ScrollableState>(
            find.descendant(of: view, matching: find.byType(Scrollable)),
          )
          .position;
      expect(
        scroll.maxScrollExtent,
        greaterThan(state.renderTerminal.lineHeight * 10),
      );
      scroll.jumpTo(state.renderTerminal.lineHeight * 1.9);
      await tester.pump();
      final rect = tester.getRect(view);
      final counts = await tester.runAsync(() async {
        final boundary =
            key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final image = await boundary.toImage();
        try {
          final bytes = (await image.toByteData(
            format: ui.ImageByteFormat.rawRgba,
          ))!;
          var inside = 0;
          var outside = 0;
          for (var y = 0; y < image.height; y++) {
            for (var x = 0; x < image.width; x++) {
              final offset = (y * image.width + x) * 4;
              if (bytes.getUint32(offset) != 0xFC19A1FF) continue;
              if (rect.contains(Offset(x + 0.5, y + 0.5))) {
                inside++;
              } else {
                outside++;
              }
            }
          }
          return (inside, outside);
        } finally {
          image.dispose();
        }
      });
      expect(counts!.$1, greaterThan(0));
      expect(counts.$2, 0, reason: '滚动行只能绘制在终端视口内部');
      await _capture(tester, key, 'terminal-bounds-${size.width.toInt()}');
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('图标按钮按配置显示 shadcn 提示，保留无障碍名称和点击行为', (tester) async {
    final semantics = tester.ensureSemantics();
    try {
      await tester.pumpWidget(
        PagaShellApp(
          binding: InMemoryBinding(),
          platform: TargetPlatform.macOS,
        ),
      );
      await tester.pumpAndSettle();
      final sessions = Get.find<SessionController>();
      sessions.sessions.add(
        const Session(
          id: 'hover-preview',
          host: Host(
            id: 'hover-host',
            name: '192.168.100.221',
            hostname: 'example.test',
          ),
          phase: SessionPhase.failed,
          error: '连接失败',
        ),
      );
      sessions.activeSessionId.value = 'hover-preview';
      await tester.pumpAndSettle();
      final labels = tester
          .widgetList<AppIconButton>(find.byType(AppIconButton))
          .map((button) => button.semanticLabel)
          .where((label) => label.isNotEmpty)
          .toSet();
      expect(labels, containsAll(['服务组操作', '关闭标签']));
      final mouse = await tester.createGesture(
        kind: ui.PointerDeviceKind.mouse,
      );
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      for (final label in labels) {
        final button = findAppIconButton(label);
        expect(find.bySemanticsLabel(label), findsOneWidget);
        expect(
          tester
              .getSemantics(find.bySemanticsLabel(label))
              .flagsCollection
              .isButton,
          isTrue,
        );
        await mouse.moveTo(tester.getCenter(button));
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        await tester.pump(const Duration(milliseconds: 250));
        final tooltip = tester.widget<AppIconButton>(button).tooltip;
        if (tooltip == null) {
          expect(find.byType(shadcn.TooltipContainer), findsNothing);
        } else {
          expect(find.byType(shadcn.TooltipContainer), findsOneWidget);
          expect(find.text(tooltip), findsOneWidget);
        }
        await mouse.moveTo(Offset.zero);
        await tester.pumpAndSettle();
      }

      await tester.tap(findAppIconButton('服务组操作'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.widgetWithText(shadcn.MenuButton, '新建文件夹'));
      await tester.pumpAndSettle();
      expect(find.byType(AppDialog), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      await tester.tap(findAppIconButton('关闭标签'));
      await tester.pumpAndSettle();
      expect(sessions.sessions, isEmpty);
      expect(tester.takeException(), isNull);
    } finally {
      semantics.dispose();
    }
  });

  testWidgets('操作菜单只高亮当前项，支持键盘导航和取消', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final key = GlobalKey();
    await tester.pumpWidget(
      RepaintBoundary(
        key: key,
        child: PagaShellApp(
          binding: InMemoryBinding(),
          platform: TargetPlatform.macOS,
        ),
      ),
    );
    final hosts = Get.find<HostController>();
    await hosts.save(
      const Host(id: 'preview', name: 'web-01', hostname: 'example.test'),
    );
    await tester.pumpAndSettle();
    final mouse = await tester.createGesture(
      kind: ui.PointerDeviceKind.mouse,
      buttons: kSecondaryMouseButton,
    );
    await mouse.addPointer(location: tester.getCenter(find.text('web-01')));
    addTearDown(mouse.removePointer);
    await tester.pump();
    expect(findAppIcon(AppIcons.ellipsis), findsNothing);
    await mouse.down(tester.getCenter(find.text('web-01')));
    await mouse.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await _capture(tester, key, 'zh-1280-host-menu');

    bool highlighted(String label) => tester
        .widgetList<shadcn.OverflowDecoratedBox>(
          find.descendant(
            of: find.widgetWithText(shadcn.MenuButton, label),
            matching: find.byType(shadcn.OverflowDecoratedBox),
          ),
        )
        .any(
          (box) =>
              box.decoration is BoxDecoration &&
              (((box.decoration as BoxDecoration).color?.a ?? 0) > 0),
        );

    await mouse.moveTo(tester.getCenter(find.text('编辑')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    await _capture(tester, key, 'zh-1280-host-menu-hover');
    expect(highlighted('新建会话'), isFalse);
    expect(highlighted('编辑'), isTrue);
    expect(highlighted('删除'), isFalse);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(highlighted('编辑'), isFalse);
    expect(highlighted('复制'), isTrue);
    expect(highlighted('删除'), isFalse);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(highlighted('复制'), isFalse);
    expect(highlighted('导出配置'), isTrue);
    expect(highlighted('删除'), isFalse);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(highlighted('导出配置'), isFalse);
    expect(highlighted('删除'), isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.byType(shadcn.MenuButton), findsNothing);
    expect(hosts.hosts, hasLength(1));

    await mouse.moveTo(tester.getCenter(find.text('web-01')));
    await mouse.down(tester.getCenter(find.text('web-01')));
    await mouse.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await mouse.moveTo(tester.getCenter(find.text('编辑')));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.byType(AppDialog), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(hosts.hosts, hasLength(1));
    await tester.tap(find.text('web-01'), buttons: kSecondaryMouseButton);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('新建会话'), findsOneWidget);
    expect(find.text('文件传输'), findsOneWidget);
    expect(find.text('编辑'), findsOneWidget);
    expect(find.text('复制'), findsOneWidget);
    expect(find.text('导出配置'), findsOneWidget);
    expect(find.text('删除'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('快速连接的最近徽标和地址在较高行距下无溢出', (tester) async {
    InMemoryBinding().dependencies();
    final theme = AppTheme.shadcnDark;
    await tester.pumpWidget(
      ShadcnTestApp(
        // 模拟字形行高较大的桌面字体，无需依赖测试机安装的字体。
        theme: theme.copyWith(
          typography: () => theme.typography.copyWith(
            base: () => theme.typography.base.copyWith(height: 1.4),
          ),
        ),
        home: const SizedBox.shrink(),
      ),
    );
    await tester.pumpAndSettle();
    const host = Host(id: 'recent', name: '开发机', hostname: 'example.test');
    await Get.find<HostController>().save(host);
    await Get.find<SettingsController>().recordRecentHost(host.id);

    unawaited(showCommandPalette(tester.element(find.byType(ShadcnTestApp))));
    await tester.pumpAndSettle();

    expect(tester.takeException(), isNull);
    expect(find.text('最近'.tr).hitTestable(), findsOneWidget);
    expect(find.text(host.address).hitTestable(), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('仪表盘在最小窗口及放大字体下保留服务和快捷操作，显示自定义按键', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    Get.locale = AppTranslations.englishLocale;
    final repo = InMemorySettingsRepository(
      shortcutOverrides: {
        'palette': ShortcutChord(
          LogicalKeyboardKey.keyP.keyId,
          ShortcutChord.control | ShortcutChord.shift,
        ),
      },
      sidebarState: SidebarState(
        width: SidebarState.maxWidth,
        recentHostIds: const ['desktop', 'shell'],
      ),
    );
    await tester.pumpWidget(
      PagaShellApp(
        platform: TargetPlatform.windows,
        binding: InMemoryBinding(
          settingsRepository: repo,
          localTerminalEngine: _LayoutTerminalEngine(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    Get.find<HostController>().hosts.assignAll(const [
      Host(
        id: 'desktop',
        name: 'Windows',
        hostname: 'desktop.example.test',
        serviceType: ServiceType.rdp,
        port: 3389,
      ),
      Host(id: 'shell', name: 'Remote shell', hostname: 'remote.example.test'),
    ]);
    await tester.pumpAndSettle();
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('welcome-action-command-palette')),
        matching: find.text('Ctrl + Shift + P'),
      ),
      findsOneWidget,
    );
    expect(find.text('Ctrl + Shift + K'), findsNothing);
    tester.view.physicalSize = const Size(860, 540);
    tester.platformDispatcher.textScaleFactorTestValue = 1.35;
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    for (final key in [
      'welcome-command-bar',
      'welcome-action-new-service',
      'welcome-action-local-terminal',
      'welcome-action-command-palette',
      'welcome-filter-menu',
      'welcome-host-shell',
    ]) {
      final target = find.byKey(ValueKey(key));
      await tester.ensureVisible(target);
      await tester.pumpAndSettle();
      expect(target.hitTestable(), findsOneWidget);
    }
    final input = find.byKey(const ValueKey('welcome-search-input'));
    await tester.ensureVisible(input);
    await tester.tap(input);
    await tester.pumpAndSettle();
    await tester.enterText(input, 'remote');
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('welcome-search-host-shell')).hitTestable(),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
  });

  for (final (platform, ratio) in const [
    (TargetPlatform.macOS, 2.0),
    (TargetPlatform.windows, 1.25),
    (TargetPlatform.linux, 1.0),
  ]) {
    testWidgets('$platform 仪表盘背景与固定标签在侧栏收放后无接缝，仅选中时着色', (tester) async {
      tester.view.devicePixelRatio = ratio;
      tester.view.physicalSize = const Size(1000, 640) * ratio;
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final key = GlobalKey();
      await tester.pumpWidget(
        RepaintBoundary(
          key: key,
          child: PagaShellApp(platform: platform, binding: InMemoryBinding()),
        ),
      );
      await tester.pumpAndSettle();
      final settings = Get.find<SettingsController>();
      final sessions = Get.find<SessionController>();
      final tab = find.byKey(const ValueKey('dashboard-tab-surface'));
      final pane = find.byType(shadcn.TabPane<String>);
      for (final mode in [AppThemeMode.light, AppThemeMode.dark]) {
        settings.themeMode.value = mode;
        sessions.openSettings();
        await tester.pumpAndSettle();
        expect(tester.widget<CustomPaint>(tab).painter, isNull);
        expect(
          tester.widget<shadcn.TabPane<String>>(pane).backgroundColor,
          AppTheme.background(tester.element(pane)),
        );
        sessions.openDashboard();
        for (final visible in [true, false]) {
          await settings.setSidebarVisible(visible);
          await tester.pumpAndSettle();
          final rect = tester.getRect(tab);
          final expected = AppTheme.dashboardHeader(tester.element(tab));
          expect(
            tester.widget<shadcn.TabPane<String>>(pane).backgroundColor,
            expected,
          );
          // 跨过图标下方、TabPane 顶边和仪表盘起始行逐像素取样。
          final boundary = tester.renderObject<RenderRepaintBoundary>(
            find.byKey(key),
          );
          final pixels = await tester.runAsync(() async {
            final image = await boundary.toImage(pixelRatio: ratio);
            try {
              final bytes = (await image.toByteData(
                format: ui.ImageByteFormat.rawRgba,
              ))!;
              return <int>{
                for (
                  var y = ((rect.bottom - 4) * ratio).ceil();
                  y < (rect.bottom + 6) * ratio;
                  y++
                )
                  for (final x in [
                    rect.left + 8,
                    rect.center.dx,
                    rect.right - 8,
                  ])
                    bytes.getUint32(
                          (y * image.width + (x * ratio).floor()) * 4,
                        ) >>>
                        8,
              };
            } finally {
              image.dispose();
            }
          });
          expect(pixels, {
            expected.toARGB32() & 0xffffff,
          }, reason: '$mode sidebar=$visible');
        }
      }
    });
  }

  for (final locale in AppTranslations.supportedLocales) {
    testWidgets('$locale 仪表盘在深浅主题和紧凑窗口显示六条等高连接', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1200, 756);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      Get.locale = locale;
      const preview = [
        Host(
          id: 'edge',
          name: '边缘网关',
          hostname: '192.0.2.10',
          username: 'ops',
          tags: ['Edge'],
        ),
        Host(
          id: 'api',
          name: 'API Server',
          hostname: 'api.example.test',
          username: 'deploy',
          port: 2222,
          colorValue: 0xFFEA580C,
          tags: ['Production', 'API'],
        ),
        Host(
          id: 'db',
          name: 'PostgreSQL',
          hostname: '192.0.2.18',
          username: 'dbadmin',
        ),
        Host(
          id: 'desktop',
          name: 'Windows 开发机',
          hostname: '192.0.2.21',
          username: 'admin',
          port: 3389,
          serviceType: ServiceType.rdp,
          gatewayId: 'gw-0',
          tags: ['Office'],
        ),
        Host(
          id: 'build',
          name: 'Build Runner',
          hostname: 'ci.example.test',
          username: 'runner',
          tags: ['CI'],
        ),
        Host(
          id: 'mac',
          name: 'Mac mini',
          hostname: '192.0.2.30',
          username: '',
          port: 5900,
          serviceType: ServiceType.vnc,
        ),
      ];
      final repo = InMemorySettingsRepository(
        themeMode: AppThemeMode.dark,
        sidebarState: SidebarState(
          visible: false,
          recentHostIds: [for (final h in preview) h.id],
        ),
        hostLabelCatalog: HostLabelCatalog(
          tags: const [
            HostTagMeta(name: 'Production', colorValue: 0xFFEA580C),
            HostTagMeta(name: 'Office', colorValue: 0xFF2563EB),
          ],
        ),
      );
      final tools = FakeTerminalTools();
      final key = GlobalKey();
      await tester.pumpWidget(
        RepaintBoundary(
          key: key,
          child: PagaShellApp(
            platform: TargetPlatform.macOS,
            binding: InMemoryBinding(
              settingsRepository: repo,
              localTerminalEngine: tools,
              recordingsLibrary: RecordingLibrary(
                tools,
                tools,
                () async => '/recordings',
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final prefix = locale.toLanguageTag();
      final hosts = Get.find<HostController>();
      final settings = Get.find<SettingsController>();
      await _capture(tester, key, '$prefix-dashboard-empty');
      Get.find<IdentityController>().identities.assignAll([
        for (var i = 0; i < 7; i++)
          Identity(
            id: 'account-$i',
            name: 'Account $i',
            username: 'ops',
            authType: AuthType.password,
          ),
      ]);
      Get.find<GatewayController>().hosts.assignAll([
        for (var i = 0; i < 3; i++)
          Host(id: 'gw-$i', name: 'Gateway $i', hostname: 'gw$i.example.test'),
      ]);
      hosts.hosts.assignAll([
        ...preview,
        for (var i = 1; i <= 18; i++)
          Host(
            id: 'web-$i',
            name: 'Web Node $i',
            hostname: '192.0.2.${40 + i}',
          ),
      ]);
      await tester.pumpAndSettle();
      Finder row(Host h) => find.byKey(ValueKey('welcome-host-${h.id}'));
      final bar = find.byKey(const ValueKey('welcome-command-bar'));
      final palette = find.byKey(
        const ValueKey('welcome-action-command-palette'),
      );
      final connect = find.byKey(const ValueKey('welcome-search-connect'));
      expect(find.descendant(of: bar, matching: palette), findsOneWidget);
      expect(
        find.descendant(of: palette, matching: find.text('⌘K')),
        findsOneWidget,
      );
      expect(
        tester.getTopRight(palette).dx,
        lessThan(tester.getTopLeft(connect).dx),
      );
      expect(tester.getSize(bar).height, inInclusiveRange(42, 46));
      for (final mode in [AppThemeMode.dark, AppThemeMode.light]) {
        settings.themeMode.value = mode;
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        for (final host in preview) {
          expect(row(host).hitTestable(), findsOneWidget);
          expect(tester.getSize(row(host)), tester.getSize(row(preview.first)));
        }
        expect(
          find
              .byKey(const ValueKey('welcome-action-local-terminal'))
              .hitTestable(),
          findsOneWidget,
        );
        await _capture(
          tester,
          key,
          '$prefix-welcome-${mode.name}',
          pixelRatio: 2,
        );
        if (_captureDir.isNotEmpty && mode == AppThemeMode.dark) {
          final pointer = await tester.createGesture(
            kind: PointerDeviceKind.mouse,
          );
          await pointer.addPointer(location: Offset.zero);
          await pointer.moveTo(
            tester.getTopLeft(row(preview.first)) + const Offset(26, 24),
          );
          await tester.pumpAndSettle();
          await _capture(tester, key, '$prefix-welcome-hover', pixelRatio: 2);
          await pointer.removePointer();
          await tester.tap(find.byKey(const ValueKey('welcome-filter-rdp')));
          await tester.pumpAndSettle();
          await _capture(tester, key, '$prefix-welcome-filtered');
          await tester.tap(find.byKey(const ValueKey('welcome-filter-all')));
          await tester.pumpAndSettle();
        }
        final input = find.byKey(const ValueKey('welcome-search-input'));
        await tester.enterText(input, '192.0.2');
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('welcome-search-host-edge')).hitTestable(),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
        await _capture(
          tester,
          key,
          '$prefix-welcome-search-${mode.name}',
          pixelRatio: 2,
        );
        await tester.tap(find.byKey(const ValueKey('welcome-search-clear')));
        await tester.pumpAndSettle();
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
      }

      final sessions = Get.find<SessionController>();
      // 常用窗口打开侧栏后，最近连接显示满八行，标题与工具栏仍保持对齐。
      sessions.recentHostIds.assignAll([
        for (final host in preview) host.id,
        'web-1',
        'web-2',
      ]);
      await settings.setSidebarVisible(true);
      await tester.pumpAndSettle();
      final lastRow = find.byKey(const ValueKey('welcome-host-web-2'));
      expect(lastRow.hitTestable(), findsOneWidget);
      expect(
        tester.getBottomLeft(lastRow).dy,
        lessThan(tester.view.physicalSize.height),
      );
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('dashboard-main'))).dy,
        tester.getTopLeft(find.byKey(const ValueKey('dashboard-tools'))).dy,
      );
      await _capture(tester, key, '$prefix-dashboard-desktop', pixelRatio: 2);
      if (_captureDir.isNotEmpty) {
        final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
        await mouse.addPointer(location: Offset.zero);
        await mouse.moveTo(
          tester.getTopLeft(row(preview[2])) + const Offset(28, 24),
        );
        await tester.pumpAndSettle();
        await _capture(
          tester,
          key,
          '$prefix-dashboard-desktop-hover',
          pixelRatio: 2,
        );
        await mouse.removePointer();

        // 与普通标签并排，保留完整的协议筛选栏，便于检查页头接缝。
        final originalSize = tester.view.physicalSize;
        tester.view.physicalSize = const Size(1320, 800);
        sessions.openSettings();
        sessions.openDashboard();
        for (final mode in [AppThemeMode.dark, AppThemeMode.light]) {
          settings.themeMode.value = mode;
          await tester.pumpAndSettle();
          await _capture(
            tester,
            key,
            '$prefix-dashboard-background-${mode.name}',
            pixelRatio: 2,
          );
        }
        tester.view.physicalSize = originalSize;
      }
      sessions.recentHostIds.clear();
      await settings.setSidebarVisible(false);
      sessions.sessions.assignAll([
        Session(id: 'shell', host: preview.first, phase: SessionPhase.ready),
        Session(
          id: 'sftp',
          host: preview[1],
          kind: SessionKind.fileTransfer,
          phase: SessionPhase.ready,
        ),
        Session(
          id: 'failed',
          host: preview[3],
          kind: SessionKind.remoteDesktop,
          phase: SessionPhase.failed,
        ),
      ]);
      TransferTask task(String id) => TransferTask(
        id: id,
        sessionId: 'sftp',
        kind: TransferKind.download,
        fileName: 'fixture',
        remotePath: '/remote/fixture',
        localPath: '/local/fixture',
      );
      Get.find<TransferController>().tasks.assignAll([
        task('active')
          ..status.value = TransferStatus.running
          ..transferred.value = 45
          ..total.value = 100
          ..bytesPerSecond.value = 12.4 * 1024 * 1024,
        task('waiting')..status.value = TransferStatus.queued,
      ]);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('dashboard-tab-sessions')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('dashboard-state-ready')).hitTestable(),
        findsOneWidget,
      );
      await _capture(tester, key, '$prefix-dashboard-sessions');
      await tester.tap(find.byKey(const ValueKey('dashboard-tab-labels')));
      await tester.pumpAndSettle();
      await _capture(tester, key, '$prefix-dashboard-labels');
      await tester.tap(find.byKey(const ValueKey('dashboard-tab-recent')));
      await tester.pumpAndSettle();
      await _capture(tester, key, '$prefix-dashboard-active');
      await settings.setSidebarVisible(true);
      tester.view.physicalSize = const Size(1280, 800);
      await tester.pumpAndSettle();
      expect(row(preview.last).hitTestable(), findsOneWidget);
      expect(
        find.byKey(const ValueKey('dashboard-playback')).hitTestable(),
        findsOneWidget,
      );
      await _capture(tester, key, '$prefix-dashboard-sidebar');
      if (_captureDir.isNotEmpty) {
        settings.themeMode.value = AppThemeMode.dark;
        await tester.pumpAndSettle();
        await _capture(tester, key, '$prefix-dashboard-sidebar-dark');
        settings.themeMode.value = AppThemeMode.light;
      }
      tester.view.physicalSize = const Size(800, 600);
      await tester.pumpAndSettle();
      await _capture(tester, key, '$prefix-dashboard-compact');
      hosts.hosts[0] = preview.first.copyWith(
        name:
            'a-very-long-service-name-for-the-edge-network-with-multiple-tags',
        hostname: 'gateway.stage.edge.network.example.test',
        tags: const ['long-primary-tag-for-service', 'second', 'third'],
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(row(preview.first).hitTestable(), findsOneWidget);
      expect(row(preview.last).hitTestable(), findsOneWidget);
      expect(
        find.byKey(const ValueKey('dashboard-status-rail')),
        findsOneWidget,
      );
      await _capture(tester, key, '$prefix-welcome-compact');
      expect(palette.hitTestable(), findsOneWidget);
      expect(
        find.descendant(of: palette, matching: findAppIcon(AppIcons.keyboard)),
        findsOneWidget,
      );
      expect(find.text('⌘K'), findsNothing);
      final pointer = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await pointer.addPointer(location: tester.getCenter(palette));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
      await tester.pump(const Duration(milliseconds: 250));
      expect(
        find.descendant(
          of: find.byType(shadcn.TooltipContainer),
          matching: find.textContaining('⌘K'),
        ),
        findsOneWidget,
      );
      await pointer.removePointer();
      await tester.pumpAndSettle();
    });

    for (final size in [const Size(800, 600), const Size(1280, 800)]) {
      testWidgets('$locale $size 仪表盘、快速连接与表单无溢出，操作可见', (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = size;
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetPhysicalSize);
        Get.locale = locale;
        final key = GlobalKey();
        final prefix = '${locale.toLanguageTag()}-${size.width.toInt()}';
        await tester.pumpWidget(
          RepaintBoundary(
            key: key,
            child: PagaShellApp(
              binding: InMemoryBinding(),
              platform: TargetPlatform.macOS,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(find.text('搜索服务、凭证或网关'.tr), findsOneWidget);
        expect(
          find.widgetWithText(shadcn.PrimaryButton, '快速连接'.tr).hitTestable(),
          findsOneWidget,
        );
        await _capture(tester, key, '$prefix-workspace');

        final hosts = Get.find<HostController>();
        const previewHosts = [
          Host(
            id: 'quick-app',
            name: 'app-01',
            hostname: '192.0.2.10',
            username: 'deploy',
          ),
          Host(
            id: 'quick-db',
            name: 'db-02-production-with-a-long-descriptive-host-name',
            hostname: 'database.production.example.test',
          ),
        ];
        for (final host in previewHosts) {
          await hosts.save(host);
        }
        await tester.pumpAndSettle();
        for (final host in previewHosts) {
          final source = find.ancestor(
            of: find.text(host.name),
            matching: find.byType(Draggable<HostTreeItem>),
          );
          final sourceSize = tester.getSize(source);
          final draggable = tester.widget<Draggable<HostTreeItem>>(source);
          final drag = await tester.startGesture(
            tester.getCenter(find.text(host.name)),
          );
          await drag.moveBy(const Offset(100, 0));
          await tester.pump();
          final feedbackSize = tester.getSize(
            find.byWidget(draggable.feedback),
          );
          expect(feedbackSize, sourceSize);
          expect(tester.takeException(), isNull);
          await _capture(tester, key, '$prefix-drag-${host.id}');
          await drag.cancel();
          await tester.pumpAndSettle();
        }
        await tester.tap(find.widgetWithText(shadcn.PrimaryButton, '快速连接'.tr));
        await tester.pumpAndSettle();
        final popover = find.byKey(const ValueKey('welcome-search-popover'));
        expect(popover, findsOneWidget);
        expect(
          find.byKey(const ValueKey('command-palette-input')),
          findsNothing,
        );
        for (final host in previewHosts) {
          expect(
            find
                .descendant(of: popover, matching: find.text(host.address))
                .hitTestable(),
            findsOneWidget,
          );
        }
        expect(tester.takeException(), isNull);
        await _capture(tester, key, '$prefix-quick-connect');
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(popover, findsNothing);
        for (final host in previewHosts) {
          await hosts.remove(host.id);
        }
        await tester.pumpAndSettle();

        await tester.tap(findAppIconButton('服务组操作'.tr));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.widgetWithText(shadcn.MenuButton, '新建服务'.tr));
        await tester.pumpAndSettle();
        final save = find.widgetWithText(shadcn.PrimaryButton, '保存'.tr);
        expect(find.text('留空则使用服务地址'.tr), findsOneWidget);
        expect(save.hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
        await _checkPasswordFieldSize(tester, '密码'.tr);
        await _capture(tester, key, '$prefix-host');
        await tester.tap(find.text('取消'.tr));
        await tester.pumpAndSettle();

        unawaited(
          showIdentityEditDialog(tester.element(find.byType(ShellPage))),
        );
        await tester.pumpAndSettle();
        await _checkPasswordFieldSize(tester, '密码'.tr);
        expect(save.hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
        await _capture(tester, key, '$prefix-password-identity');
        await tester.tap(find.text('取消'.tr));
        await tester.pumpAndSettle();

        unawaited(
          showIdentityEditDialog(
            tester.element(find.byType(ShellPage)),
            identity: const Identity(
              id: 'preview',
              name: 'deploy',
              username: 'deploy',
              authType: AuthType.privateKey,
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(save.hitTestable(), findsOneWidget);
        // 较长表单可滚动到最后的敏感字段，操作区不随内容移出视口。
        await tester.ensureVisible(find.text('私钥口令（可选）'.tr));
        await tester.pumpAndSettle();
        await _checkPasswordFieldSize(tester, '私钥口令（可选）'.tr);
        expect(save.hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
        await _capture(tester, key, '$prefix-private-key');
        await tester.tap(find.text('取消'.tr));
        await tester.pumpAndSettle();

        await tester.tap(findAppIconButton('服务组操作'.tr));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('新建文件夹'.tr));
        await tester.pumpAndSettle();
        final folderCard = find.descendant(
          of: find.byType(AppDialog),
          matching: find.byType(shadcn.Card),
        );
        final folderDialogSize = tester.getSize(folderCard);
        expect(folderDialogSize.width, lessThan(400));
        expect(folderDialogSize.height, lessThan(260));
        final confirm = find.widgetWithText(shadcn.PrimaryButton, '确定'.tr);
        expect(confirm.hitTestable(), findsOneWidget);
        await _capture(tester, key, '$prefix-folder');
        await tester.tap(confirm);
        await tester.pumpAndSettle();
        expect(find.text('必填'.tr), findsOneWidget);
        expect(tester.getSize(folderCard).height, lessThan(300));
        expect(confirm.hitTestable(), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.tap(find.text('取消'.tr));
        await tester.pumpAndSettle();
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }
  }
}
