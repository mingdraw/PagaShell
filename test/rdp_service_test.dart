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
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/identities/identity_controller.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/rdp_drive_mapping.dart';
import 'package:pagashell/domain/rdp/rdp_engine.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/presentation/components/app_text_form_field.dart';
import 'package:pagashell/presentation/hosts/host_edit_dialog.dart';
import 'package:pagashell/presentation/identities/identity_edit_dialog.dart';
import 'package:pagashell/presentation/navigation/app_navigation.dart';
import 'package:pagashell/presentation/rdp/rdp_desktop_panel.dart';
import 'package:pagashell/presentation/shell/connect_flow.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'support/fake_rdp_engine.dart';
import 'support/in_memory_binding.dart';
import 'support/shadcn_test_app.dart';

void main() {
  setUpAll(() async {
    if (Platform.environment['PAGASHELL_RDP_CAPTURE_DIR'] == null) return;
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
  Future<void> capture(WidgetTester tester, String name) async {
    final directory = Platform.environment['PAGASHELL_RDP_CAPTURE_DIR'];
    if (directory == null) return;
    final boundary = tester.renderObject<RenderRepaintBoundary>(
      find.byKey(const ValueKey('rdp-preview')),
    );
    await tester.runAsync(() async {
      final image = await boundary.toImage();
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      await Directory(directory).create(recursive: true);
      await File('$directory/$name.png')
          .writeAsBytes(data!.buffer.asUint8List());
      image.dispose();
    });
  }

  tearDown(() {
    Get.reset();
    Get.locale = null;
  });
  Future<void> pumpApp(WidgetTester tester, FakeRdpEngine engine) async {
    tester.view.physicalSize = const Size(800, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      RepaintBoundary(
        key: const ValueKey('rdp-preview'),
        child: PagaShellApp(
          binding: InMemoryBinding(rdpEngine: engine),
          platform: TargetPlatform.macOS,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('RDP 高级选项保存多个同名文件夹，复制服务不携带映射', (tester) async {
    const paths = ['/local/one/交换文件', '/local/two/交换文件', '/local/three/交换文件'];
    var picked = 0;
    await pumpApp(tester, FakeRdpEngine());
    unawaited(
      AppNavigation.dialog<Host>(
        HostEditDialog(pickRdpDriveFolder: () async => paths[picked++]),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('服务类型'), findsOneWidget);
    await tester.tap(find.widgetWithText(shadcn.RadioCard<ServiceType>, 'RDP'));
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<AppTextFormField>(find.widgetWithText(AppTextFormField, '端口'))
          .controller
          .text,
      '3389',
    );
    expect(find.textContaining('Windows 跳板机需运行'), findsNothing);
    expect(
      tester
          .widget<AppTextFormField>(find.byKey(const ValueKey('host-username')))
          .controller
          .text,
      'administrator',
    );
    await tester.enterText(
      find.widgetWithText(AppTextFormField, '名称'),
      'Windows',
    );
    await tester.enterText(
      find.widgetWithText(AppTextFormField, '服务地址'),
      'windows.test',
    );
    await tester.ensureVisible(find.byKey(const ValueKey('host-password')));
    await tester.enterText(
      find.byKey(const ValueKey('host-password')),
      'secret',
    );
    final domain = find.byKey(const ValueKey('rdp-domain'));
    final pick = find.byKey(const ValueKey('rdp-drive-pick'));
    final advanced = find.byKey(const ValueKey('host-advanced-toggle'));
    expect(domain, findsNothing);
    expect(pick, findsNothing);
    await tester.ensureVisible(advanced);
    await tester.tap(advanced);
    await tester.pumpAndSettle();
    await tester.ensureVisible(domain);
    await tester.enterText(domain, 'CORP');
    for (final path in paths) {
      await tester.ensureVisible(pick);
      await tester.tap(pick);
      await tester.pumpAndSettle();
      expect(find.text(path), findsOneWidget);
    }
    expect(find.text('交换文件'), findsOneWidget);
    expect(find.text('交换文件(2)'), findsOneWidget);
    expect(find.text('交换文件(3)'), findsOneWidget);
    expect(find.text('保存').hitTestable(), findsOneWidget);
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    final hosts = Get.find<HostController>();
    final original = hosts.hosts.single;
    expect(original.serviceType, ServiceType.rdp);
    expect(original.rdpDomain, 'CORP');
    expect(
      original.rdpDriveMappings.map(
        (mapping) => (mapping.name, mapping.localPath),
      ),
      [('交换文件', paths[0]), ('交换文件(2)', paths[1]), ('交换文件(3)', paths[2])],
    );
    expect(original.username, 'administrator');
    unawaited(
      showHostEditDialog(
        tester.element(find.text('Windows')),
        copyFrom: original,
      ),
    );
    await tester.pumpAndSettle();
    expect(domain, findsNothing);
    expect(find.text('交换文件(2)'), findsNothing);
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    final copy = hosts.hosts.firstWhere((h) => h.id != original.id);
    expect(copy.serviceType, ServiceType.rdp);
    expect(copy.rdpDomain, 'CORP');
    expect(copy.rdpDriveMappings, isEmpty);
    expect(copy.username, 'administrator');
    expect(await hosts.passwordOf(copy.id), 'secret');
    await tester.tap(find.text('Windows'), buttons: kSecondaryMouseButton);
    await tester.pumpAndSettle();
    expect(find.text('标签与色标'), findsOneWidget);
    expect(find.text('新建会话'), findsNothing);
    expect(find.text('文件传输'), findsNothing);
    expect(find.text('端口转发'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('移除一个映射后重连，只保留另一个映射及原来的名称', (tester) async {
    final engine = FakeRdpEngine();
    await pumpApp(tester, engine);
    const first = RdpDriveMapping(name: 'exchange', localPath: '/one/exchange');
    const second = RdpDriveMapping(
      name: 'exchange(2)',
      localPath: '/two/exchange',
    );
    const host = Host(
      id: 'windows',
      name: 'Windows',
      hostname: 'windows.test',
      port: 3389,
      serviceType: ServiceType.rdp,
      rdpDriveMappings: [first, second],
    );
    final hosts = Get.find<HostController>();
    await hosts.save(host);
    final sessions = Get.find<SessionController>();
    final id = await sessions.open(host, const SshCredentials.password('pw'));
    await tester.pump();
    expect(engine.connectedHosts.single.rdpDriveMappings, [first, second]);

    unawaited(showHostEditDialog(tester.element(find.text('服务')), host: host));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final remove = find.byKey(const ValueKey('rdp-drive-remove-exchange'));
    expect(remove, findsNothing);
    final advanced = find.byKey(const ValueKey('host-advanced-toggle'));
    await tester.ensureVisible(advanced);
    await tester.tap(advanced);
    await tester.pump();
    await tester.ensureVisible(remove);
    await tester.tap(remove);
    await tester.pump();
    expect(find.text(first.localPath), findsNothing);
    expect(find.text(second.name), findsOneWidget);
    await tester.tap(find.text('保存'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect((await hosts.findSaved(host.id))?.rdpDriveMappings, [second]);
    await sessions.reconnect(id);
    await tester.pump();
    expect(engine.connectedHosts.last.rdpDriveMappings, [second]);
    await sessions.closeAll();
    await tester.pumpAndSettle();
  });

  testWidgets('四种服务类型在默认宽度同行显示，窄窗口自动换行', (tester) async {
    await pumpApp(tester, FakeRdpEngine());
    await Get.find<SettingsController>().setExperimentalMosh(true);
    final width = ValueNotifier<double>(800);
    addTearDown(width.dispose);
    unawaited(
      AppNavigation.dialog<Host>(
        ValueListenableBuilder<double>(
          valueListenable: width,
          builder: (_, value, child) => Center(
            child: SizedBox(width: value, child: child),
          ),
          child: const HostEditDialog(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final cards = find.byType(shadcn.RadioCard<ServiceType>);
    expect(cards, findsNWidgets(4));
    List<Rect> positions() =>
        List.generate(4, (i) => tester.getRect(cards.at(i)));
    final normal = positions();
    expect(normal.map((r) => r.center.dy).toSet(), hasLength(1));
    expect(
      normal.map((r) => r.width),
      everyElement(closeTo(normal.first.width, 0.01)),
    );
    await capture(tester, 'service-types');
    final advanced = find.byKey(const ValueKey('host-advanced-toggle'));
    await tester.ensureVisible(advanced);
    await tester.tap(advanced);
    await tester.pumpAndSettle();
    final toggle = find.byKey(const ValueKey('host-mosh-enabled'));
    final badge = find.widgetWithText(shadcn.OutlineBadge, '实验性');
    expect(badge, findsOneWidget);
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(find.text('保存').hitTestable(), findsOneWidget);
    expect(find.text('SSH 端口'), findsOneWidget);
    expect(badge, findsOneWidget);
    await tester.ensureVisible(find.byKey(const ValueKey('mosh-udp-ports')));
    await tester.pumpAndSettle();
    await capture(tester, 'mosh-service');
    final telnetCard = find.widgetWithText(
      shadcn.RadioCard<ServiceType>,
      'Telnet',
    );
    expect(
      find.descendant(of: telnetCard, matching: findAppIcon(AppIcons.telnet)),
      findsOneWidget,
    );
    expect(AppIcons.telnet.svg, isNot(AppIcons.network.svg));
    await tester.ensureVisible(telnetCard);
    await tester.tap(telnetCard);
    await tester.pumpAndSettle();
    expect(toggle, findsNothing);
    expect(badge, findsNothing);
    width.value = 400;
    await tester.pumpAndSettle();
    expect(positions().map((r) => r.center.dy).toSet(), hasLength(2));
    expect(find.textContaining('Telnet 不加密'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('英文窄窗口中 Mosh 实验性标签和开关均可见', (tester) async {
    await pumpApp(tester, FakeRdpEngine());
    await Get.find<SettingsController>().setExperimentalMosh(true);
    unawaited(Get.updateLocale(const Locale('en', 'US')));
    await tester.pumpAndSettle();
    unawaited(
      AppNavigation.dialog<Host>(
        const Center(child: SizedBox(width: 400, child: HostEditDialog())),
      ),
    );
    await tester.pumpAndSettle();
    final advanced = find.byKey(const ValueKey('host-advanced-toggle'));
    await tester.ensureVisible(advanced);
    await tester.tap(advanced);
    await tester.pumpAndSettle();
    final toggle = find.byKey(const ValueKey('host-mosh-enabled'));
    // 窄窗口下标题和徽章会换行，居中显示整行，避免顶部裁掉标题。
    await Scrollable.ensureVisible(tester.element(toggle), alignment: 0.5);
    await tester.pumpAndSettle();
    expect(find.text('Enable Mosh').hitTestable(), findsOneWidget);
    expect(find.text('Experimental').hitTestable(), findsOneWidget);
    expect(toggle.hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
    await capture(tester, 'mosh-english');
  });

  testWidgets('服务和凭证切换协议只替换默认用户名，保留自定义值', (tester) async {
    await pumpApp(tester, FakeRdpEngine());
    for (final credential in [false, true]) {
      if (credential) {
        unawaited(showIdentityEditDialog(tester.element(find.text('服务'))));
      } else {
        unawaited(showHostEditDialog(tester.element(find.text('服务'))));
      }
      await tester.pumpAndSettle();
      final username = find.widgetWithText(AppTextFormField, '用户名');
      for (final (type, expected) in [
        ('RDP', 'administrator'),
        ('SSH', 'root'),
        ('VNC', ''),
        ('RDP', 'administrator'),
      ]) {
        final card = find.widgetWithText(shadcn.RadioCard<ServiceType>, type);
        await tester.ensureVisible(card);
        await tester.tap(card);
        await tester.pumpAndSettle();
        if (credential) {
          expect(
            find.text('认证方式'),
            type == 'SSH' ? findsOneWidget : findsNothing,
          );
        }
        if (type == 'VNC') {
          expect(username, findsNothing);
        } else {
          expect(
            tester.widget<AppTextFormField>(username).controller.text,
            expected,
          );
        }
      }
      await tester.ensureVisible(username);
      await tester.enterText(username, 'custom-operator');
      for (final type in ['SSH', 'RDP']) {
        final card = find.widgetWithText(shadcn.RadioCard<ServiceType>, type);
        await tester.ensureVisible(card);
        await tester.tap(card);
        await tester.pumpAndSettle();
        expect(
          tester.widget<AppTextFormField>(username).controller.text,
          'custom-operator',
        );
      }
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('RDP 凭证显示可选域，保存编辑复制保留域与自定义用户名', (tester) async {
    await pumpApp(tester, FakeRdpEngine());
    unawaited(showIdentityEditDialog(tester.element(find.text('服务'))));
    await tester.pumpAndSettle();
    expect(find.text('认证方式'), findsOneWidget);
    expect(find.byKey(const ValueKey('identity-rdp-domain')), findsNothing);
    await tester.tap(find.widgetWithText(shadcn.RadioCard<ServiceType>, 'RDP'));
    await tester.pumpAndSettle();
    expect(find.text('认证方式'), findsNothing);
    expect(find.widgetWithText(AppTextFormField, '密码'), findsOneWidget);
    final username = find.widgetWithText(AppTextFormField, '用户名');
    expect(
      tester.widget<AppTextFormField>(username).controller.text,
      'administrator',
    );
    await tester.enterText(
      find.widgetWithText(AppTextFormField, '名称'),
      'Windows login',
    );
    await tester.ensureVisible(username);
    await tester.enterText(username, 'custom-operator');
    final domain = find.byKey(const ValueKey('identity-rdp-domain'));
    await tester.ensureVisible(domain);
    await tester.enterText(domain, ' CORP ');
    final password = find.widgetWithText(AppTextFormField, '密码');
    await tester.ensureVisible(password);
    await tester.enterText(password, 'test-password');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    final identities = Get.find<IdentityController>();
    final original = identities.identities.single;
    expect(original.username, 'custom-operator');
    expect(original.rdpDomain, 'CORP');

    unawaited(
      showIdentityEditDialog(
        tester.element(find.text('服务')),
        copyFrom: original,
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tester.widget<AppTextFormField>(username).controller.text,
      'custom-operator',
    );
    expect(tester.widget<AppTextFormField>(domain).controller.text, 'CORP');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    final copy = identities.identities.firstWhere((i) => i.id != original.id);
    expect(copy.rdpDomain, 'CORP');
    expect(copy.username, 'custom-operator');
    expect(copy.secretRef, isNot(original.secretRef));
    expect(await identities.passwordOf(copy), 'test-password');

    unawaited(
      showIdentityEditDialog(tester.element(find.text('服务')), identity: copy),
    );
    await tester.pumpAndSettle();
    expect(tester.widget<AppTextFormField>(domain).controller.text, 'CORP');
    expect(find.text('认证方式'), findsNothing);
    await tester.ensureVisible(domain);
    await tester.enterText(domain, 'NEW-CORP');
    await tester.pumpAndSettle();
    await capture(tester, 'rdp-credential-domain');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    final edited = identities.byId(copy.id)!;
    expect(edited.rdpDomain, 'NEW-CORP');
    expect(await identities.passwordOf(edited), 'test-password');
    expect(identities.byId(original.id)?.rdpDomain, 'CORP');
    expect(tester.takeException(), isNull);
  });

  testWidgets('连接 RDP 服务创建桌面标签并复用，关闭其他标签不影响桌面', (tester) async {
    final engine = FakeRdpEngine();
    await pumpApp(tester, engine);
    const host = Host(
      id: 'w',
      name: 'Windows',
      hostname: 'windows.test',
      port: 3389,
      serviceType: ServiceType.rdp,
    );
    final hosts = Get.find<HostController>();
    await hosts.save(host);
    await hosts.savePassword(host.id, 'secret');
    await tester.pumpAndSettle();
    await connectToHost(tester.element(find.text('服务')), host);
    // Indeterminate progress intentionally remains until the first frame.
    await tester.pump();
    final sessions = Get.find<SessionController>();
    expect(sessions.sessions.single.kind, SessionKind.remoteDesktop);
    expect(find.byType(RdpDesktopPanel), findsOneWidget);
    await connectToHost(tester.element(find.text('服务')), host);
    expect(engine.created.length, 1);
    await connectToHost(tester.element(find.text('服务')), host, forceNew: true);
    await tester.pump();
    expect(engine.created.length, 2);
    await sessions.closeOthers(sessions.sessions.last.id);
    await tester.pump();
    expect(engine.created.first.closes, 1);
    expect(engine.created.last.closes, 0);
    await sessions.closeAll();
    await tester.pumpAndSettle();
    expect(engine.created.last.closes, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('SSH 服务切换 RDP 要求选择 RDP 凭证', (tester) async {
    var failNext = true;
    final engine = FakeRdpEngine(
      authenticationError: (_, _) {
        if (!failNext) return null;
        failNext = false;
        return const SshEngineException('连接超时');
      },
    );
    await pumpApp(tester, engine);
    final identity = await Get.find<IdentityController>().saveWithPassword(
      name: 'Windows login',
      username: 'operator',
      password: 'secret',
    );
    final rdpIdentity = await Get.find<IdentityController>().saveWithPassword(
      name: 'Windows RDP',
      username: 'operator',
      password: 'secret',
      serviceType: ServiceType.rdp,
      rdpDomain: 'CREDENTIAL-CORP',
    );
    final host = Host(
      id: 'switch',
      name: 'Switch',
      hostname: 'windows.test',
      identityId: identity.id,
      username: 'service-operator',
      rdpDomain: 'HOST-CORP',
    );
    await Get.find<HostController>().save(host);
    await tester.pumpAndSettle();
    unawaited(showHostEditDialog(tester.element(find.text('服务')), host: host));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(shadcn.RadioCard<ServiceType>, 'RDP'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('请选择凭证'), findsOneWidget);
    final credentialSelect = find.byType(shadcn.Select<String>).last;
    await tester.ensureVisible(credentialSelect);
    await tester.tap(credentialSelect);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Windows RDP（operator）').last);
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    final saved = Get.find<HostController>().hosts.single;
    expect(saved.isRdp, isTrue);
    expect(saved.identityId, rdpIdentity.id);
    expect(saved.username, 'service-operator');
    expect(saved.rdpDomain, 'HOST-CORP');
    await connectToHost(tester.element(find.text('服务')), saved);
    await tester.pump();
    expect(engine.attempts.single.username, 'operator');
    expect(engine.attempts.single.rdpDomain, 'CREDENTIAL-CORP');
    final sessions = Get.find<SessionController>();
    expect(sessions.sessions.single.phase, SessionPhase.failed);
    await sessions.retry(sessions.sessions.single.id);
    await tester.pump();
    expect(engine.attempts.length, 2);
    expect(engine.attempts.last.rdpDomain, 'CREDENTIAL-CORP');
    await sessions.closeAll();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('英文小窗口 RDP 服务表单可滚动，保存取消可见', (tester) async {
    await pumpApp(tester, FakeRdpEngine());
    unawaited(Get.updateLocale(const Locale('en', 'US')));
    await tester.pumpAndSettle();
    unawaited(
      showHostEditDialog(
        tester.element(find.text('Services')),
        host: const Host(
          id: 'w',
          name: 'Windows',
          hostname: 'windows.test',
          port: 3389,
          serviceType: ServiceType.rdp,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Service type'), findsOneWidget);
    expect(find.text('Save').hitTestable(), findsOneWidget);
    await capture(tester, 'rdp-service-english-top');
    final note = find.byKey(const ValueKey('host-note'));
    final advanced = find.byKey(const ValueKey('host-advanced-toggle'));
    expect(note, findsNothing);
    await tester.ensureVisible(advanced);
    await tester.pumpAndSettle();
    await tester.tap(advanced);
    await tester.pumpAndSettle();
    await tester.ensureVisible(note);
    await tester.pumpAndSettle();
    expect(note.hitTestable(), findsOneWidget);
    expect(find.text('Save').hitTestable(), findsOneWidget);
    expect(find.text('Cancel').hitTestable(), findsOneWidget);
    await capture(tester, 'rdp-service-english-bottom');
    expect(tester.takeException(), isNull);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
  });

  testWidgets('缩放桌面正确映射键鼠，失焦释放按键', (tester) async {
    final session = FakeRdpSession();
    final errors = <String>[];
    await tester.pumpWidget(
      ShadcnTestApp(
        home: SizedBox(
          width: 640,
          height: 400,
          child: RdpDesktopPanel(
            session: session,
            active: true,
            onError: errors.add,
          ),
        ),
      ),
    );
    session.output.add(
      RdpFrame(
        width: 64,
        height: 32,
        rgba: Uint8List.fromList(List.filled(64 * 32 * 4, 255)),
      ),
    );
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await tester.pumpAndSettle();
    final image = find.byKey(const ValueKey('rdp-desktop-image'));
    expect(image, findsOneWidget);
    await tester.tapAt(tester.getCenter(image));
    await tester.pump();
    expect(
      session.pointers.any((p) => p.$1 == 32 && p.$2 == 16 && p.$3 == 0x9000),
      isTrue,
    );
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.pump();
    expect(session.keys, contains((0x4b, true, true)));
    FocusManager.instance.primaryFocus?.unfocus();
    await tester.pump();
    expect(session.keys, contains((0x1d, false, false)));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    expect(errors, isEmpty);
    expect(rdpScanCode(PhysicalKeyboardKey.keyA), 0x1e);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await session.close();
  });
}
