import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/folders/folder_controller.dart';
import 'package:pagashell/application/gateways/gateway_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/host_tree_item.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/presentation/components/app_select_field.dart';
import 'package:pagashell/presentation/components/app_text_form_field.dart';
import 'package:pagashell/presentation/gateways/gateway_select_field.dart';
import 'package:pagashell/presentation/hosts/host_edit_dialog.dart';
import 'package:pagashell/presentation/shell/connect_flow.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'support/in_memory_binding.dart';
import 'support/shadcn_test_app.dart';

class _RecordingEngine implements SshEngine {
  SshGateway? gateway;
  SshCredentials? credentials;
  int calls = 0;

  @override
  Future<SshEngineSession> connect(
    Host host,
    SshCredentials credentials, {
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
  }) async {
    calls++;
    this.gateway = gateway;
    this.credentials = credentials;
    throw const SshEngineException('测试结束');
  }
}

void main() {
  setUpAll(() async {
    if (Platform.environment['PAGASHELL_GATEWAY_CAPTURE_DIR'] == null) return;
    for (final font in {
      'packages/shadcn_flutter/GeistSans':
          'packages/shadcn_flutter/lib/fonts/Geist-Regular.otf',
      'packages/shadcn_flutter/LucideIcons':
          'packages/shadcn_flutter/lib/icons/LucideIcons.ttf',
    }.entries) {
      await (FontLoader(font.key)..addFont(rootBundle.load(font.value))).load();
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
  });
  const endpoint = Host(
    id: 'gateway',
    name: 'Production gateway',
    hostname: 'jump.example.test',
    username: 'jump-user',
  );
  const target = Host(
    id: 'service',
    name: 'Internal service',
    hostname: '10.0.0.5',
    username: 'service-user',
  );

  Future<void> pumpApp(WidgetTester tester, {SshEngine? engine}) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      RepaintBoundary(
        key: const ValueKey('gateway-preview'),
        child: PagaShellApp(
          binding: InMemoryBinding(sshEngine: engine ?? _RecordingEngine()),
          platform: TargetPlatform.macOS,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> menu(WidgetTester tester, String label) async {
    await tester.tap(findAppIconButton(label));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
  }

  testWidgets('网关组新建后单击不编辑，双击编辑复用凭证表单且没有高级网关选项', (tester) async {
    await pumpApp(tester);
    expect(find.text('网关'), findsOneWidget);
    await menu(tester, '网关组操作');
    final newGateway = tester.widget<shadcn.MenuButton>(
      find.widgetWithText(shadcn.MenuButton, '新建网关'),
    );
    expect((newGateway.leading! as AppIcon).icon, AppIcons.network);
    await tester.tap(find.text('新建网关'));
    await tester.pumpAndSettle();
    expect(find.text('高级选项'), findsNothing);
    final type = tester.widget<shadcn.RadioGroup<GatewayType>>(
      find.byType(shadcn.RadioGroup<GatewayType>),
    );
    expect(type.enabled, isTrue);
    expect(find.text('SSH'), findsOneWidget);
    expect(find.text('RDP'), findsNothing);
    expect(find.byKey(const ValueKey('rdp-domain')), findsNothing);
    await tester.enterText(
      find.widgetWithText(AppTextFormField, '名称'),
      endpoint.name,
    );
    await tester.enterText(
      find.widgetWithText(AppTextFormField, '网关地址'),
      endpoint.hostname,
    );
    await tester.enterText(
      find.widgetWithText(AppTextFormField, '密码'),
      'gateway-secret',
    );
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    final gateways = Get.find<GatewayController>();
    expect(gateways.hosts.single.hostname, endpoint.hostname);
    expect(
      await gateways.passwordOf(gateways.hosts.single.id),
      'gateway-secret',
    );
    expect(Get.find<HostController>().hosts, isEmpty);
    await tester.tap(find.text(endpoint.name));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    expect(find.text('编辑网关'), findsNothing);
    expect(Get.find<SessionController>().sessions, isEmpty);
    await tester.tap(find.text(endpoint.name));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(find.text(endpoint.name));
    await tester.pumpAndSettle();
    expect(find.text('编辑网关'), findsOneWidget);
    expect(find.text('已保存；留空保持不变'), findsOneWidget);
    expect(Get.find<SessionController>().sessions, isEmpty);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('SSH 网关保存自定义端口，复制保留账号和密码', (tester) async {
    await pumpApp(tester);
    await menu(tester, '网关组操作');
    await tester.tap(find.text('新建网关'));
    await tester.pumpAndSettle();
    final port = tester.widget<AppTextFormField>(
      find.widgetWithText(AppTextFormField, '端口'),
    );
    expect(port.controller.text, '22');
    await tester.enterText(find.widgetWithText(AppTextFormField, '端口'), '2222');
    await tester.enterText(
      find.widgetWithText(AppTextFormField, '名称'),
      'SSH jump',
    );
    await tester.enterText(
      find.widgetWithText(AppTextFormField, '网关地址'),
      'jump.test',
    );
    await tester.enterText(
      find.widgetWithText(AppTextFormField, '用户名'),
      'operator',
    );
    await tester.enterText(
      find.widgetWithText(AppTextFormField, '密码'),
      'ssh-secret',
    );
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    final gateways = Get.find<GatewayController>();
    final original = gateways.hosts.single;
    expect(original.gatewayType, GatewayType.ssh);
    expect(original.port, 2222);
    final context = tester.element(find.text('SSH jump'));
    unawaited(showHostEditDialog(context, copyFrom: original, gateway: true));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    final copy = gateways.hosts.firstWhere((g) => g.id != original.id);
    expect(copy.gatewayType, GatewayType.ssh);
    expect(copy.port, 2222);
    expect(copy.username, 'operator');
    expect(await gateways.passwordOf(copy.id), 'ssh-secret');
    expect(tester.takeException(), isNull);
  });

  testWidgets('网关嵌套拖放和同级排序，禁止拖入服务组，目录删除保留网关', (tester) async {
    await pumpApp(tester);
    final gateways = Get.find<GatewayController>();
    final folders = Get.find<GatewayFolderController>();
    final outer = await folders.create(name: 'Gateway folder');
    final inner = await folders.create(
      name: 'Nested gateway folder',
      parentId: outer.id,
    );
    folders.expanded.add(outer.id);
    await gateways.save(endpoint);
    await gateways.save(endpoint.copyWith(name: 'Another gateway'));
    // 编辑同一 ID 保持位置，不产生新端点。
    expect(gateways.hosts, hasLength(1));
    await tester.pumpAndSettle();
    Future<void> drag(Finder destination) async {
      final source = find.ancestor(
        of: find.text('Another gateway'),
        matching: find.byType(Draggable<HostTreeItem>),
      );
      final gesture = await tester.startGesture(tester.getCenter(source));
      await gesture.moveTo(tester.getCenter(destination));
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();
    }

    await drag(find.text('Nested gateway folder'));
    expect(gateways.hosts.single.folderId, inner.id);
    expect(folders.isExpanded(inner.id), isTrue);
    await drag(find.text('服务'));
    expect(gateways.hosts.single.folderId, inner.id);
    expect(Get.find<FolderController>().folders, isEmpty);
    await drag(find.text('网关'));
    expect(gateways.hosts.single.folderId, isNull);
    await expectLater(
      Get.find<GatewayTreeController>().move(
        HostTreeItem.folder(outer.id),
        HostTreePlacement(parentId: inner.id),
      ),
      throwsArgumentError,
    );
    await gateways.moveToFolder(endpoint.id, inner.id);
    await folders.remove(inner.id);
    expect(gateways.hosts.single.folderId, outer.id);
    expect(tester.takeException(), isNull);
  });

  for (final token in ['a', 'a' * 257]) {
    for (final fingerprint in ['', 'ab' * 32]) {
      testWidgets(
        'Page 网关表单接受 ${token.length} 字符令牌、${fingerprint.isEmpty ? 'TCP' : 'TLS'}，编辑保留',
        (tester) async {
          await pumpApp(tester);
          final context = tester.element(find.text('网关'));
          unawaited(showHostEditDialog(context, gateway: true));
          await tester.pumpAndSettle();
          await tester.tap(
            find.widgetWithText(shadcn.RadioCard<GatewayType>, 'Page'),
          );
          await tester.pumpAndSettle();
          expect(find.byKey(const ValueKey('host-username')), findsNothing);
          expect(find.text('认证方式'), findsNothing);
          expect(
            find.textContaining('WARNING: TLS is disabled.'),
            findsNothing,
          );
          expect(
            tester
                .widget<AppTextFormField>(
                  find.widgetWithText(AppTextFormField, '端口'),
                )
                .controller
                .text,
            '7443',
          );
          await tester.enterText(
            find.widgetWithText(AppTextFormField, '名称'),
            'Office Page',
          );
          await tester.enterText(
            find.widgetWithText(AppTextFormField, '中转 Server 地址'),
            'relay.test',
          );
          await tester.enterText(
            find.byKey(const ValueKey('page-client-id')),
            'office',
          );
          await tester.enterText(
            find.byKey(const ValueKey('page-fingerprint')),
            fingerprint,
          );
          await tester.pump();
          expect(
            find.byKey(const ValueKey('page-plaintext-warning')),
            findsNothing,
          );
          await tester.enterText(
            find.byKey(const ValueKey('host-password')),
            token,
          );
          await tester.tap(find.text('保存'));
          await tester.pumpAndSettle();
          final gateways = Get.find<GatewayController>();
          final saved = gateways.hosts.single;
          expect(saved.gatewayType, GatewayType.page);
          expect(saved.pageClientId, 'office');
          expect(saved.pageServerFingerprint, fingerprint);
          expect(saved.identityId, isNull);
          expect(await gateways.passwordOf(saved.id), token);
          unawaited(showHostEditDialog(context, host: saved, gateway: true));
          await tester.pumpAndSettle();
          expect(
            tester
                .widget<AppTextFormField>(
                  find.byKey(const ValueKey('host-password')),
                )
                .controller
                .text,
            isEmpty,
          );
          expect(find.text('已保存；留空保持不变'), findsOneWidget);
          await tester.tap(find.text('保存'));
          await tester.pumpAndSettle();
          expect(await gateways.passwordOf(saved.id), token);
          expect(tester.takeException(), isNull);
        },
      );
    }
  }

  testWidgets('Page 编辑拒绝无效指纹，清空指纹可保存为 TCP', (tester) async {
    await pumpApp(tester);
    final gateways = Get.find<GatewayController>();
    final page = endpoint.copyWith(
      gatewayType: GatewayType.page,
      port: 7443,
      pageClientId: 'office',
      pageServerFingerprint: 'ab' * 32,
    );
    await gateways.save(page);
    await gateways.savePassword(page.id, 'access');
    final dialog = showHostEditDialog(
      tester.element(find.text('网关')),
      host: page,
      gateway: true,
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('page-plaintext-warning')), findsNothing);
    await tester.enterText(
      find.byKey(const ValueKey('page-fingerprint')),
      'invalid',
    );
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('请输入 Server 提供的 SHA-256 证书指纹'), findsOneWidget);
    expect(gateways.hosts.single.pageServerFingerprint, 'ab' * 32);
    await tester.enterText(
      find.byKey(const ValueKey('page-fingerprint')),
      '  ',
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('WARNING: TLS is disabled.'), findsNothing);
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    await dialog;
    expect(gateways.hosts.single.pageServerFingerprint, isEmpty);
    expect(await gateways.passwordOf(page.id), 'access');
    expect(tester.takeException(), isNull);
  });

  testWidgets('Page 连接入口读取访问令牌，缺失令牌时拒绝连接且不回退直连', (tester) async {
    final engine = _RecordingEngine();
    await pumpApp(tester, engine: engine);
    final gateways = Get.find<GatewayController>();
    final page = endpoint.copyWith(
      gatewayType: GatewayType.page,
      pageClientId: 'office',
      pageServerFingerprint: '',
    );
    await gateways.save(page);
    final configured = target.copyWith(gatewayId: page.id);
    final hosts = Get.find<HostController>();
    await hosts.save(configured);
    await hosts.savePassword(configured.id, 'target-secret');
    await tester.pumpAndSettle();
    await connectToHost(tester.element(find.text('网关')), configured);
    expect(engine.calls, 0);
    await gateways.savePassword(page.id, 'access');
    await connectToHost(tester.element(find.text('网关')), configured);
    expect(engine.calls, 1);
    expect(engine.gateway!.host.gatewayType, GatewayType.page);
    expect(engine.gateway!.host.pageServerFingerprint, isEmpty);
    expect(engine.gateway!.credentials.password, 'access');
    expect(engine.credentials!.password, 'target-secret');
    await tester.pump();
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  Future<void> expandServiceOptions(WidgetTester tester) async {
    final toggle = find.byKey(const ValueKey('host-advanced-toggle'));
    expect(find.byType(AppSelectField<String>), findsNothing);
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
  }

  testWidgets('高级选项在绑定网关前后都默认收起，展开后可取消绑定', (tester) async {
    await pumpApp(tester);
    final gateways = Get.find<GatewayController>();
    final hosts = Get.find<HostController>();
    final folders = Get.find<GatewayFolderController>();
    final folder = await folders.create(name: 'Production');
    final nested = await folders.create(
      name: 'Private network',
      parentId: folder.id,
    );
    folders.expanded.clear();
    await gateways.save(endpoint.copyWith(folderId: nested.id));
    await hosts.save(target);
    await tester.pumpAndSettle();
    final context = tester.element(find.text('网关'));
    final dialog = showHostEditDialog(context, host: target);
    await tester.pumpAndSettle();
    expect(find.text('高级选项'), findsOneWidget);
    expect(find.text('密码保存在系统钥匙串，仅用于本服务'), findsNothing);
    await expandServiceOptions(tester);
    await tester.ensureVisible(find.byType(shadcn.Select<String>));
    await tester.tap(find.byType(shadcn.Select<String>));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('不使用网关（直接连接）'), findsNothing);
    expect(find.byKey(ValueKey('gateway-option-${endpoint.id}')), findsNothing);
    await tester.tap(find.byKey(ValueKey('gateway-folder-${folder.id}')));
    await tester.pumpAndSettle();
    expect(find.byKey(ValueKey('gateway-option-${endpoint.id}')), findsNothing);
    await tester.tap(find.byKey(ValueKey('gateway-folder-${nested.id}')));
    await tester.pumpAndSettle();
    // 弹层内展开文件夹不改变侧栏状态。
    expect(folders.isExpanded(folder.id), isFalse);
    await tester.tap(find.byKey(ValueKey('gateway-option-${endpoint.id}')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    await dialog;
    expect(hosts.hosts.single.gatewayId, endpoint.id);
    final editing = showHostEditDialog(context, host: hosts.hosts.single);
    await tester.pumpAndSettle();
    await expandServiceOptions(tester);
    expect(find.byType(AppSelectField<String>), findsOneWidget);
    await tester.ensureVisible(find.byType(shadcn.Select<String>));
    final capture = Platform.environment['PAGASHELL_GATEWAY_CAPTURE_DIR'];
    if (capture != null) {
      final boundary = tester.renderObject<RenderRepaintBoundary>(
        find.byKey(const ValueKey('gateway-preview')),
      );
      await tester.runAsync(() async {
        final image = await boundary.toImage();
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        await Directory(capture).create(recursive: true);
        await File('$capture/gateway-service-options.png')
            .writeAsBytes(bytes!.buffer.asUint8List());
        image.dispose();
      });
    }
    await tester.tap(find.byType(shadcn.Select<String>));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    // 重新打开时自动展开所选网关的所有祖先文件夹。
    expect(
      find.byKey(ValueKey('gateway-option-${endpoint.id}')),
      findsOneWidget,
    );
    // 再次点击已选网关取消选择，空值表示直接连接。
    await tester.tap(find.byKey(ValueKey('gateway-option-${endpoint.id}')));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<shadcn.Select<String>>(find.byType(shadcn.Select<String>))
          .value,
      isNull,
    );
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    await editing;
    expect(hosts.hosts.single.gatewayId, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('新建服务不选择网关直接保存，凭证登录不显示底部说明', (tester) async {
    await pumpApp(tester);
    final dialog = showHostEditDialog(tester.element(find.text('网关')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(AppTextFormField, '服务地址'),
      target.hostname,
    );
    await tester.tap(find.byKey(const ValueKey('host-advanced-toggle')));
    await tester.pumpAndSettle();
    expect(find.text('不使用网关（直接连接）'), findsNothing);
    expect(
      tester
          .widget<shadcn.Select<String>>(find.byType(shadcn.Select<String>))
          .value,
      isNull,
    );
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    await dialog;
    expect(Get.find<HostController>().hosts.single.gatewayId, isNull);

    final editing = showHostEditDialog(tester.element(find.text('网关')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('账号密码'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('已有凭证').last);
    await tester.pumpAndSettle();
    expect(find.text('使用所选凭证的用户名与密码或私钥登录，凭证可在多个服务复用'), findsNothing);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    await editing;
    expect(tester.takeException(), isNull);
  });

  testWidgets('连接入口分别解析网关和目标密码，引用中的网关不可删除', (tester) async {
    final engine = _RecordingEngine();
    await pumpApp(tester, engine: engine);
    final gateways = Get.find<GatewayController>();
    final hosts = Get.find<HostController>();
    await gateways.save(endpoint);
    await gateways.savePassword(endpoint.id, 'gateway-secret');
    final configured = target.copyWith(gatewayId: endpoint.id);
    await hosts.save(configured);
    await hosts.savePassword(target.id, 'target-secret');
    await tester.pumpAndSettle();
    await connectToHost(tester.element(find.text('网关')), configured);
    expect(engine.calls, 1);
    expect(engine.credentials!.password, 'target-secret');
    expect(engine.gateway!.credentials.password, 'gateway-secret');
    expect(engine.gateway!.host.id, endpoint.id);
    await expectLater(
      gateways.remove(endpoint.id),
      throwsA(isA<SshEngineException>()),
    );
    expect(await gateways.passwordOf(endpoint.id), 'gateway-secret');
    await hosts.save(configured.copyWith(gatewayId: null));
    await gateways.remove(endpoint.id);
    expect(await gateways.passwordOf(endpoint.id), isNull);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('英文小窗口高级选项可滚动，保存与取消始终可见', (tester) async {
    await pumpApp(tester);
    tester.view.physicalSize = const Size(800, 600);
    unawaited(Get.updateLocale(const Locale('en', 'US')));
    await tester.pumpAndSettle();
    await Get.find<GatewayController>().save(endpoint);
    await tester.pumpAndSettle();
    final dialog = showHostEditDialog(
      tester.element(find.text('Gateways')),
      host: target.copyWith(gatewayId: endpoint.id),
    );
    await tester.pumpAndSettle();
    expect(find.text('Advanced options'), findsOneWidget);
    await expandServiceOptions(tester);
    expect(find.byType(AppSelectField<String>), findsOneWidget);
    await tester.ensureVisible(find.byType(AppSelectField<String>));
    expect(find.text('Save').hitTestable(), findsOneWidget);
    expect(find.text('Cancel').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await dialog;
  });

  testWidgets('长列表滚到末尾后更新上级名称，缩短列表并移除上级仍可解除绑定', (tester) async {
    InMemoryBinding().dependencies();
    String? selected = 'jump-99';
    await tester.pumpWidget(
      ShadcnTestApp(
        home: Center(
          child: SizedBox(
            width: 420,
            child: GatewaySelectField(
              value: selected,
              onChanged: (id) => selected = id,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final hosts = Get.find<GatewayController>().hosts;
    hosts.assignAll([
      endpoint,
      for (var i = 1; i < 100; i++)
        Host(
          id: 'jump-$i',
          name: 'Gateway $i',
          hostname: 'jump-$i.test',
          gatewayId: endpoint.id,
          sortOrder: i,
        ),
    ]);
    await tester.pumpAndSettle();
    await tester.tap(find.byType(shadcn.Select<String>));
    await tester.pumpAndSettle();
    final last = find.byKey(const ValueKey('gateway-option-jump-99'));
    expect(last, findsNothing);
    final scroll = find
        .descendant(
          of: find.byType(shadcn.SelectPopup<String>),
          matching: find.byType(Scrollable),
        )
        .first;
    final position = tester.state<ScrollableState>(scroll).position;
    position.jumpTo(position.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(last.hitTestable(), findsOneWidget);
    hosts[0] = endpoint.copyWith(name: '新上级');
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: last, matching: find.textContaining('经 新上级')),
      findsOneWidget,
    );
    hosts.assignAll([hosts.last]);
    await tester.pumpAndSettle();
    final clear = find.byKey(const ValueKey('gateway-clear-unavailable'));
    expect(clear.hitTestable(), findsOneWidget);
    await tester.tap(clear);
    await tester.pumpAndSettle();
    expect(selected, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('失效网关阻止连接并保留绑定，用户可明确取消后改为直连', (tester) async {
    final engine = _RecordingEngine();
    await pumpApp(tester, engine: engine);
    final hosts = Get.find<HostController>();
    final configured = target.copyWith(gatewayId: 'retired');
    await hosts.save(configured);
    await hosts.savePassword(configured.id, 'target-secret');
    await tester.pumpAndSettle();
    await connectToHost(tester.element(find.text('网关')), configured);
    await tester.pumpAndSettle();
    expect(engine.calls, 0);
    expect(Get.find<SessionController>().sessions, isEmpty);
    expect(hosts.hosts.single.gatewayId, 'retired');
    expect(find.text('所选网关已不存在'), findsOneWidget);

    final dialog = showHostEditDialog(
      tester.element(find.text('网关')),
      host: configured,
    );
    await tester.pumpAndSettle();
    expect(find.byType(shadcn.Select<String>), findsNothing);
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(hosts.hosts.single.gatewayId, 'retired');
    expect(find.byType(shadcn.Select<String>), findsOneWidget);
    await tester.ensureVisible(find.byType(shadcn.Select<String>));
    await tester.tap(find.byType(shadcn.Select<String>));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('gateway-clear-unavailable')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    await dialog;
    expect(hosts.hosts.single.gatewayId, isNull);
    await connectToHost(tester.element(find.text('网关')), hosts.hosts.single);
    expect(engine.calls, 1);
    expect(engine.gateway, isNull);
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('直接网关仍存在但祖先已失效时显示原因并允许清除绑定', (tester) async {
    await pumpApp(tester);
    final gateways = Get.find<GatewayController>();
    final hosts = Get.find<HostController>();
    final leaf = Host(
      id: 'inner-ssh',
      name: '内层跳板',
      hostname: 'inner.test',
      gatewayId: endpoint.id,
    );
    await gateways.save(endpoint);
    await gateways.save(leaf);
    final configured = target.copyWith(gatewayId: leaf.id);
    await hosts.save(configured);
    await tester.pumpAndSettle();

    // Simulate an incomplete gateway snapshot left by an older configuration.
    gateways.hosts.removeWhere((host) => host.id == endpoint.id);
    await tester.pumpAndSettle();
    final dialog = showHostEditDialog(
      tester.element(find.text('网关')),
      host: configured,
    );
    await tester.pumpAndSettle();
    final preview = find.byKey(const ValueKey('host-gateway-chain-preview'));
    await expandServiceOptions(tester);
    expect(tester.widget<Text>(preview).data, '网关链路中的上级网关已不存在，请检查网关配置');
    final picker = find.byType(shadcn.Select<String>);
    await tester.ensureVisible(picker);
    await tester.tap(picker);
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('gateway-clear-unavailable')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    await dialog;
    expect(hosts.hosts.single.gatewayId, isNull);
  });

  testWidgets('英文小窗口 Page 网关表单可滚动且操作按钮可见', (tester) async {
    await pumpApp(tester);
    tester.view.physicalSize = const Size(800, 600);
    unawaited(Get.updateLocale(const Locale('en', 'US')));
    await tester.pumpAndSettle();
    final dialog = showHostEditDialog(
      tester.element(find.text('Gateways')),
      host: endpoint.copyWith(
        gatewayType: GatewayType.page,
        port: 7443,
        pageClientId: 'office',
        pageServerFingerprint: '',
      ),
      gateway: true,
    );
    await tester.pumpAndSettle();
    expect(find.text('Page'), findsOneWidget);
    expect(find.byKey(const ValueKey('host-username')), findsNothing);
    expect(find.textContaining('WARNING: TLS is disabled.'), findsNothing);
    await tester.ensureVisible(find.byKey(const ValueKey('page-fingerprint')));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const ValueKey('host-password')));
    await tester.pumpAndSettle();
    expect(find.text('Save').hitTestable(), findsOneWidget);
    expect(find.text('Cancel').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
    final capture = Platform.environment['PAGASHELL_GATEWAY_CAPTURE_DIR'];
    if (capture != null) {
      final boundary = tester.renderObject<RenderRepaintBoundary>(
        find.byKey(const ValueKey('gateway-preview')),
      );
      await tester.runAsync(() async {
        final image = await boundary.toImage();
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        await Directory(capture).create(recursive: true);
        await File('$capture/page-gateway-english-small.png')
            .writeAsBytes(bytes!.buffer.asUint8List());
        image.dispose();
      });
    }
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await dialog;
  });

  testWidgets('英文小窗口 SSH 网关表单可滚动且操作按钮可见', (tester) async {
    await pumpApp(tester);
    tester.view.physicalSize = const Size(800, 600);
    unawaited(Get.updateLocale(const Locale('en', 'US')));
    await tester.pumpAndSettle();
    final dialog = showHostEditDialog(
      tester.element(find.text('Gateways')),
      host: endpoint,
      gateway: true,
    );
    await tester.pumpAndSettle();
    expect(find.text('Gateway type'), findsOneWidget);
    expect(find.text('RDP'), findsNothing);
    expect(find.byKey(const ValueKey('rdp-domain')), findsNothing);
    await tester.ensureVisible(
      find.widgetWithText(AppTextFormField, 'Username'),
    );
    await tester.pumpAndSettle();
    expect(find.text('Save').hitTestable(), findsOneWidget);
    expect(find.text('Cancel').hitTestable(), findsOneWidget);
    final capture = Platform.environment['PAGASHELL_GATEWAY_CAPTURE_DIR'];
    if (capture != null) {
      final boundary = tester.renderObject<RenderRepaintBoundary>(
        find.byKey(const ValueKey('gateway-preview')),
      );
      await tester.runAsync(() async {
        final image = await boundary.toImage();
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        await Directory(capture).create(recursive: true);
        await File('$capture/ssh-gateway-english-small.png')
            .writeAsBytes(bytes!.buffer.asUint8List());
        image.dispose();
      });
    }
    await tester.ensureVisible(find.byKey(const ValueKey('host-note')));
    await tester.pumpAndSettle();
    expect(find.text('Save').hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    await dialog;
  });

  testWidgets('SSH 网关支持选择上级网关（含 Page 首跳）、显示实时链路预览，切换 Page 时隐藏并清空上级网关', (
    tester,
  ) async {
    await pumpApp(tester);
    final gateways = Get.find<GatewayController>();
    const pageGw = Host(
      id: 'gw-page',
      name: 'Page 入口',
      hostname: 'relay.example.test',
      port: 7443,
      gatewayType: GatewayType.page,
      pageClientId: 'office',
    );
    await gateways.save(pageGw);
    await gateways.savePassword(pageGw.id, 'page-token');
    await tester.pumpAndSettle();

    final context = tester.element(find.text('网关'));
    final createDialog = showHostEditDialog(context, gateway: true);
    await tester.pumpAndSettle();

    await tester.enterText(
      find.widgetWithText(AppTextFormField, '名称'),
      'SSH 跳板 B',
    );
    await tester.enterText(
      find.widgetWithText(AppTextFormField, '网关地址'),
      '10.0.0.2',
    );
    await tester.enterText(
      find.widgetWithText(AppTextFormField, '密码'),
      'jump-secret',
    );

    final parentSelect = find.descendant(
      of: find.byKey(const ValueKey('gateway-parent-field')),
      matching: find.byType(shadcn.Select<String>),
    );
    await tester.ensureVisible(parentSelect);
    await tester.tap(parentSelect);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byKey(const ValueKey('gateway-option-gw-page')));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('gateway-chain-preview')), findsOneWidget);
    expect(find.text('跳板链路：Page 入口 → SSH 跳板 B'), findsOneWidget);

    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    await createDialog;

    final savedJump = gateways.hosts.firstWhere((g) => g.id != pageGw.id);
    expect(savedJump.gatewayType, GatewayType.ssh);
    expect(savedJump.gatewayId, pageGw.id);

    // 编辑该 SSH 网关并切换为 Page 类型：应隐藏上级网关选择器、显示首跳提示，并在保存时清空 gatewayId。
    final editDialog = showHostEditDialog(
      context,
      host: savedJump,
      gateway: true,
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('gateway-parent-field')), findsOneWidget);
    expect(find.text('跳板链路：Page 入口 → SSH 跳板 B'), findsOneWidget);

    await tester.tap(
      find.widgetWithText(shadcn.RadioCard<GatewayType>, 'Page'),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('gateway-parent-field')), findsNothing);
    expect(
      find.byKey(const ValueKey('page-gateway-first-hop-hint')),
      findsOneWidget,
    );
    expect(find.text('Page 网关仅可作为首跳使用，不支持配置上级网关'), findsOneWidget);

    await tester.enterText(
      find.byKey(const ValueKey('page-client-id')),
      'branch',
    );
    await tester.enterText(
      find.byKey(const ValueKey('host-password')),
      'new-page-token',
    );
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    await editDialog;

    final updated = gateways.hosts.firstWhere((g) => g.id == savedJump.id);
    expect(updated.gatewayType, GatewayType.page);
    expect(updated.gatewayId, isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('上级网关下拉排除自身、子孙与超过 5 级的候选，服务编辑展示完整跳板链路预览', (tester) async {
    await pumpApp(tester);
    final gateways = Get.find<GatewayController>();
    const gw1 = Host(id: 'gw-1', name: '跳板1', hostname: '10.0.0.1');
    const gw2 = Host(
      id: 'gw-2',
      name: '跳板2',
      hostname: '10.0.0.2',
      gatewayId: 'gw-1',
    );
    const gw3 = Host(
      id: 'gw-3',
      name: '跳板3',
      hostname: '10.0.0.3',
      gatewayId: 'gw-2',
    );
    const gw4 = Host(
      id: 'gw-4',
      name: '跳板4',
      hostname: '10.0.0.4',
      gatewayId: 'gw-3',
    );
    const gw5 = Host(
      id: 'gw-5',
      name: '跳板5',
      hostname: '10.0.0.5',
      gatewayId: 'gw-4',
    );
    const gwOther = Host(id: 'gw-other', name: '独立跳板', hostname: '10.0.0.9');
    for (final gw in const [gw1, gw2, gw3, gw4, gw5, gwOther]) {
      await gateways.save(gw);
    }
    await tester.pumpAndSettle();

    final context = tester.element(find.text('网关'));

    // 编辑 gw-2：自身 gw-2 与子孙 gw-3/gw-4/gw-5 不可选；gw-1 与独立跳板可选。
    final editGw2 = showHostEditDialog(context, host: gw2, gateway: true);
    await tester.pumpAndSettle();
    final parentSelect = find.descendant(
      of: find.byKey(const ValueKey('gateway-parent-field')),
      matching: find.byType(shadcn.Select<String>),
    );
    await tester.ensureVisible(parentSelect);
    await tester.tap(parentSelect);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byKey(const ValueKey('gateway-option-gw-1')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('gateway-option-gw-other')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('gateway-option-gw-2')), findsNothing);
    expect(find.byKey(const ValueKey('gateway-option-gw-3')), findsNothing);
    expect(find.byKey(const ValueKey('gateway-option-gw-4')), findsNothing);
    expect(find.byKey(const ValueKey('gateway-option-gw-5')), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    await editGw2;

    // 编辑独立跳板：5 级末尾 gw-5 超过最大深度被排除，4 级 gw-4 可选且展示上游链路标签。
    final editOther = showHostEditDialog(context, host: gwOther, gateway: true);
    await tester.pumpAndSettle();
    await tester.ensureVisible(parentSelect);
    await tester.tap(parentSelect);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.byKey(const ValueKey('gateway-option-gw-5')), findsNothing);
    expect(find.byKey(const ValueKey('gateway-option-gw-4')), findsOneWidget);
    expect(find.textContaining('经 跳板1 → 跳板2 → 跳板3'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    await editOther;

    // 编辑绑定多级网关的服务：展示完整跳板链路预览。
    final editSvc = showHostEditDialog(
      context,
      host: target.copyWith(gatewayId: gw3.id),
    );
    await tester.pumpAndSettle();
    await expandServiceOptions(tester);
    await tester.ensureVisible(
      find.byKey(const ValueKey('host-gateway-chain-preview')),
    );
    expect(find.text('跳板链路：跳板1 → 跳板2 → 跳板3'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    await editSvc;
    expect(tester.takeException(), isNull);
  });

  testWidgets('多级跳板连接按外到内解析凭据（含 Page → SSH → Target 与逐跳凭据弹窗）', (tester) async {
    final engine = _RecordingEngine();
    await pumpApp(tester, engine: engine);
    final gateways = Get.find<GatewayController>();
    final hosts = Get.find<HostController>();

    // 1. Page → SSH → Target 全已存凭据直连解析。
    const pageHop = Host(
      id: 'gw-page-outer',
      name: 'Page 入口',
      hostname: 'relay.example.test',
      port: 7443,
      gatewayType: GatewayType.page,
      pageClientId: 'office',
    );
    const sshHop = Host(
      id: 'gw-ssh-inner',
      name: '内网跳板',
      hostname: '10.0.0.2',
      username: 'jump',
      gatewayId: 'gw-page-outer',
    );
    final serviceViaChain = target.copyWith(gatewayId: sshHop.id);
    await gateways.save(pageHop);
    await gateways.savePassword(pageHop.id, 'page-tok');
    await gateways.save(sshHop);
    await gateways.savePassword(sshHop.id, 'ssh-hop-secret');
    await hosts.save(serviceViaChain);
    await hosts.savePassword(serviceViaChain.id, 'target-secret');
    await tester.pumpAndSettle();

    final context = tester.element(find.text('网关'));
    await connectToHost(context, serviceViaChain);
    expect(engine.calls, 1);
    expect(engine.credentials!.password, 'target-secret');
    final chain = engine.gateway!.chain;
    expect(chain.map((g) => g.host.id).toList(), [
      'gw-page-outer',
      'gw-ssh-inner',
    ]);
    expect(chain[0].host.gatewayType, GatewayType.page);
    expect(chain[0].credentials.password, 'page-tok');
    expect(chain[0].gateway, isNull);
    expect(chain[1].host.gatewayType, GatewayType.ssh);
    expect(chain[1].credentials.password, 'ssh-hop-secret');
    expect(chain[1].gateway, same(chain[0]));

    // 2. 两级 SSH 跳板均未保存密码：按外到内依次弹窗并标明步骤「跳板网关 1/2」「2/2」。
    const hop1 = Host(
      id: 'gw-prompt-1',
      name: '外网入口',
      hostname: 'edge.example.test',
      username: 'edge-user',
    );
    const hop2 = Host(
      id: 'gw-prompt-2',
      name: '内网堡垒',
      hostname: '10.1.0.2',
      username: 'bastion-user',
      gatewayId: 'gw-prompt-1',
    );
    const servicePrompt = Host(
      id: 'svc-prompt',
      name: '核心库',
      hostname: '10.1.0.5',
      username: 'db',
      gatewayId: 'gw-prompt-2',
    );
    await gateways.save(hop1);
    await gateways.save(hop2);
    await hosts.save(servicePrompt);
    await hosts.savePassword(servicePrompt.id, 'svc-prompt-secret');
    await tester.pumpAndSettle();

    final connectFuture = connectToHost(context, servicePrompt);
    await tester.pumpAndSettle();
    expect(find.text('跳板网关 1/2：外网入口'), findsOneWidget);
    await tester.enterText(
      find.widgetWithText(AppTextFormField, '密码'),
      'hop1-pass',
    );
    await tester.tap(find.text('连接'));
    await tester.pumpAndSettle();

    expect(find.text('跳板网关 2/2：内网堡垒'), findsOneWidget);
    await tester.enterText(
      find.widgetWithText(AppTextFormField, '密码'),
      'hop2-pass',
    );
    await tester.tap(find.text('连接'));
    await tester.pumpAndSettle();
    await connectFuture;

    expect(engine.calls, 2);
    final promptedChain = engine.gateway!.chain;
    expect(promptedChain.map((g) => g.host.id).toList(), [
      'gw-prompt-1',
      'gw-prompt-2',
    ]);
    expect(promptedChain[0].credentials.password, 'hop1-pass');
    expect(promptedChain[1].credentials.password, 'hop2-pass');
    expect(engine.credentials!.password, 'svc-prompt-secret');
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
