import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/workspace_preferences.dart';
import 'package:pagashell/domain/rdp/rdp_engine.dart';
import 'package:pagashell/domain/rdp/rdp_resolution.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/infrastructure/ssh/rdp_connection_error.dart';
import 'package:pagashell/presentation/components/app_icon_button.dart';
import 'package:pagashell/presentation/components/app_menu.dart';
import 'package:pagashell/presentation/components/app_text_form_field.dart';
import 'package:pagashell/presentation/hosts/host_edit_dialog.dart';
import 'package:pagashell/presentation/navigation/app_navigation.dart';
import 'package:pagashell/presentation/rdp/rdp_desktop_panel.dart';
import 'package:pagashell/presentation/rdp/rdp_surface.dart';
import 'package:pagashell/presentation/shell/connect_flow.dart';
import 'package:pagashell/presentation/shell/widgets/sidebar.dart';
import 'package:pagashell/presentation/theme/app_theme.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'support/fake_app_window.dart';
import 'support/fake_rdp_engine.dart';
import 'support/fake_vnc_engine.dart';
import 'support/in_memory_binding.dart';
import 'support/in_memory_settings_repository.dart';
import 'support/shadcn_test_app.dart';

const _imageKey = ValueKey('rdp-desktop-image');
const _menuKey = ValueKey('rdp-resolution-menu');
const _audioKey = ValueKey('rdp-audio-menu');
const _fallbackKey = ValueKey('rdp-resolution-fallback');
const _enterKey = ValueKey('rdp-enter-fullscreen');
const _exitKey = ValueKey('rdp-exit-fullscreen');
const _closeKey = ValueKey('rdp-fullscreen-close');
const _defaultNotice = '分辨率不满足自适应要求，已使用默认分辨率（1280 × 800）';
const _graphicsMessage =
    'RDP 服务器结束了会话：[RDP specific code]: Graphics subsystem failed (0x0000112F)';
final _graphicsWithoutResize = rdpSessionError('RDP 会话运行失败：$_graphicsMessage');
final _graphicsAfterResize = rdpSessionError(
  'RDP 会话运行失败：RDP 调整分辨率后远端图形异常 (0x0000112F): '
  '$_graphicsMessage',
);

Future<void> _frame(
  WidgetTester tester,
  FakeRdpSession session,
  int width,
  int height, {
  String protocolLabel = 'RDP',
}) async {
  session.output.add(
    RdpFrame(
      width: width,
      height: height,
      rgba: Uint8List.fromList(List.filled(width * height * 4, 255)),
    ),
  );
  // Start the stream event in fake time, then wait for the real image callback.
  await tester.pump();
  for (var attempt = 0; attempt < 50; attempt++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump();
    final image = find.byKey(_imageKey);
    if (image.evaluate().isNotEmpty) {
      final surface =
          (tester.widget<CustomPaint>(image).painter! as RdpSurfacePainter)
              .surface;
      if (surface.width == width &&
          surface.height == height &&
          find
              .text('$protocolLabel · $width × $height', skipOffstage: false)
              .evaluate()
              .isNotEmpty) {
        await tester.pump();
        return;
      }
    }
  }
  fail('No $width × $height frame was displayed');
}

Future<void> _choose(WidgetTester tester, String label) async {
  await tester.tap(find.byKey(_menuKey));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 200));
  await tester.tap(find.text(label).last);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 200));
}

Future<void> _chooseAudio(WidgetTester tester, String label) async {
  await tester.tap(find.byKey(_audioKey).hitTestable());
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 250));
  await tester.tap(find.text(label).last);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
}

Future<FakeRdpSession> _panel(
  WidgetTester tester, {
  List<String>? errors,
  Size windowSize = const Size(1100, 800),
  bool fullscreen = false,
  VoidCallback? onToggleFullscreen,
}) async {
  tester.view.physicalSize = windowSize;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final session = FakeRdpSession();
  await tester.pumpWidget(
    ShadcnTestApp(
      home: RdpDesktopPanel(
        session: session,
        active: true,
        fullscreen: fullscreen,
        onError: (error) => errors?.add(error),
        onToggleFullscreen: onToggleFullscreen,
      ),
    ),
  );
  await tester.pump();
  await _frame(tester, session, 1280, 800);
  return session;
}

Future<SessionController> _shell(
  WidgetTester tester,
  TargetPlatform platform, {
  FakeAppWindow? appWindow,
  FakeRdpEngine? rdpEngine,
  FakeVncEngine? vncEngine,
  bool startFullscreen = false,
}) async {
  tester.view.physicalSize = const Size(1280, 800);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    PagaShellApp(
      binding: InMemoryBinding(
        appWindow: appWindow,
        rdpEngine: rdpEngine,
        vncEngine: vncEngine,
        settingsRepository: InMemorySettingsRepository(
          rdpStartFullscreen: startFullscreen,
        ),
      ),
      platform: platform,
    ),
  );
  await tester.pumpAndSettle();
  return Get.find<SessionController>();
}

Host _desktopHost(ServiceType serviceType) => Host(
  id: 'w',
  name: 'Windows',
  hostname: 'windows.test',
  serviceType: serviceType,
  port: serviceType.defaultPort,
);

Future<FakeRdpSession> _desktop(
  WidgetTester tester,
  SessionController sessions, {
  bool fixedResolution = true,
  ServiceType serviceType = ServiceType.rdp,
}) async {
  final desktop = serviceType == ServiceType.vnc
      ? FakeVncSession()
      : FakeRdpSession();
  sessions.sessions.add(
    Session(
      id: 'desktop',
      host: _desktopHost(serviceType),
      kind: SessionKind.remoteDesktop,
      phase: SessionPhase.ready,
      desktopSession: desktop,
    ),
  );
  sessions.activate('desktop');
  await tester.pump();
  // 先让自动展开的连接栏就位，再发送首帧。避免等待动画时触发自适应分辨率请求。
  if (Get.find<SettingsController>().workspacePreferences.value.mode ==
      WorkspaceMode.ai) {
    await tester.pump(AppTheme.sidebarTransitionDuration);
  }
  await _frame(tester, desktop, 1280, 800, protocolLabel: serviceType.label);
  // Fullscreen lifecycle fixtures keep a fixed image; automatic resizing is
  // exercised separately with explicit server frame confirmations.
  if (fixedResolution) {
    expect(find.byKey(_menuKey).hitTestable(), findsOneWidget);
    await _choose(tester, '1280 × 800');
  }
  return desktop;
}

// 使用 FakeAppWindow 替代旧版 MethodChannel('window_manager') 桩。

void main() {
  tearDown(() {
    Get.reset();
    Get.locale = null;
  });

  test('自适应尺寸满足协议范围和客户端像素上限', () {
    expect(
      RdpResolution.fromViewport(1367.8, 767.9),
      const RdpResolution(1366, 766),
    );
    expect(RdpResolution.fromViewport(934, 674), const RdpResolution(934, 674));
    expect(RdpResolution.fromViewport(100, 100), const RdpResolution(200, 200));
    final large = RdpResolution.fromViewport(16000, 12000);
    expect(large.width % 2, 0);
    expect(large.height % 2, 0);
    expect(large.width * large.height, lessThanOrEqualTo(16777216));
    expect(large.width, inInclusiveRange(200, 8192));
    expect(large.height, inInclusiveRange(200, 8192));
    expect(RdpResolution.presets, contains(const RdpResolution(3840, 2160)));
  });

  testWidgets('RDP 临时静音立即生效，取消重连保持原状，确认仅改变本次连接', (tester) async {
    final engine = FakeRdpEngine();
    final sessions = await _shell(
      tester,
      TargetPlatform.macOS,
      rdpEngine: engine,
    );
    final id = await sessions.open(
      _desktopHost(ServiceType.rdp),
      const SshCredentials.password('test'),
    );
    await tester.pump();
    final first = engine.created.single;
    await _frame(tester, first, 1280, 800);
    await _chooseAudio(tester, '临时静音（仍接收）');
    expect(first.audioChanges, [false]);
    expect(first.audioMode, DesktopAudioMode.muted);
    expect(first.closes, 0);
    await _chooseAudio(tester, '接收并播放');
    expect(first.audioChanges, [false, true]);
    expect(first.audioMode, DesktopAudioMode.playing);
    await _chooseAudio(tester, '停止接收（需重连）');
    expect(find.text('重新连接以停止接收远端声音？'), findsOneWidget);
    await tester.tap(find.text('取消').last);
    await tester.pumpAndSettle();
    expect(first.closes, 0);
    expect(engine.audioOverrides, [null]);

    await _chooseAudio(tester, '停止接收（需重连）');
    await tester.tap(find.byKey(const ValueKey('rdp-audio-reconnect')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(first.closes, 1);
    expect(engine.audioOverrides, [null, false]);
    expect(sessions.activeSessionId.value, id);
    final second = engine.created.last;
    expect(second.audioMode, DesktopAudioMode.disabled);
    expect(Get.find<SettingsController>().rdpAudioPlayback.value, isTrue);
    await sessions.reconnectDesktopAudio(id, source: first, enabled: true);
    expect(second.closes, 0);
    await _frame(tester, second, 1280, 800);
    await _chooseAudio(tester, '接收并播放（需重连）');
    expect(find.text('重新连接以接收远端声音？'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('rdp-audio-reconnect')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(second.closes, 1);
    expect(engine.audioOverrides, [null, false, true]);
    await sessions.reconnect(id);
    expect(engine.audioOverrides, [null, false, true, null]);
    await sessions.closeAll();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('VNC 在全屏和普通工具栏直接停收与恢复，不影响其他会话', (tester) async {
    final engine = FakeVncEngine();
    final sessions = await _shell(
      tester,
      TargetPlatform.macOS,
      appWindow: FakeAppWindow(),
      vncEngine: engine,
    );
    final host = _desktopHost(ServiceType.vnc);
    const credentials = SshCredentials.password('test');
    final id = await sessions.open(host, credentials);
    await tester.pump();
    final first = engine.created.single;
    await _frame(tester, first, 1280, 800, protocolLabel: 'VNC');
    await tester.tap(find.byKey(_enterKey));
    await tester.pumpAndSettle();
    await _chooseAudio(tester, '不接收');
    expect(first.audioMode, DesktopAudioMode.disabled);
    expect(first.audioChanges, [false]);
    expect(
      find.byKey(const ValueKey('rdp-audio-reconnect-dialog')),
      findsNothing,
    );
    await tester.tap(find.byKey(_exitKey));
    await tester.pumpAndSettle();
    await sessions.open(host, credentials);
    await tester.pump();
    final second = engine.created.last;
    expect(second, isNot(same(first)));
    expect(second.audioMode, DesktopAudioMode.playing);
    sessions.activate(id);
    await tester.pump();
    expect(
      tester
          .widget<AppMenuButton<DesktopAudioMode>>(find.byKey(_audioKey))
          .selectedValue,
      DesktopAudioMode.disabled,
    );
    await _chooseAudio(tester, '接收并播放');
    expect(first.audioChanges, [false, true]);
    expect(first.closes, 0);
    expect(second.audioChanges, isEmpty);
    expect(Get.find<SettingsController>().rdpAudioPlayback.value, isTrue);
    await sessions.closeAll();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('临时音频操作失败不影响当前图像和后续重试', (tester) async {
    final errors = <String>[];
    final session = await _panel(tester, errors: errors);
    session.onAudioChange = (_) async => throw StateError('audio');
    await _chooseAudio(tester, '临时静音（仍接收）');
    expect(session.audioMode, DesktopAudioMode.playing);
    expect(session.closes, 0);
    expect(errors, isEmpty);
    expect(find.byKey(_imageKey), findsOneWidget);
    session.onAudioChange = null;
    await _chooseAudio(tester, '临时静音（仍接收）');
    expect(session.audioMode, DesktopAudioMode.muted);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('分辨率菜单请求远端调整并等待实际尺寸帧，保留连接', (tester) async {
    final errors = <String>[];
    final session = await _panel(tester, errors: errors);
    await _choose(tester, '1920 × 1080');
    expect(session.resizes, [(1920, 1080)]);
    expect(find.text('RDP · 1280 × 800'), findsOneWidget);
    await _frame(tester, session, 1920, 1080);
    expect(find.text('RDP · 1920 × 1080'), findsOneWidget);
    expect(
      tester.widget<AppMenuButton<String>>(find.byKey(_menuKey)).selectedValue,
      '1920x1080',
    );
    expect(find.byType(shadcn.CircularProgressIndicator), findsNothing);
    expect(errors, isEmpty);
    expect(session.closes, 0);
    await tester.pumpWidget(const SizedBox.shrink());
    await session.close();
    expect(tester.takeException(), isNull);
  });

  testWidgets('不支持、尺寸拒绝和未确认分辨率均提示并保持桌面可操作', (tester) async {
    final errors = <String>[];
    final session = await _panel(tester, errors: errors);
    session.onResize = (_, _) async => false;
    await _choose(tester, '1920 × 1080');
    expect(find.text('远端不支持动态分辨率，已保留当前画面'), findsOneWidget);
    expect(
      tester.widget<AppMenuButton<String>>(find.byKey(_menuKey)).selectedValue,
      '1280x800',
    );
    session.onResize = (_, _) async =>
        throw const SshEngineException('远端不支持所选分辨率，请选择较小的尺寸');
    await _choose(tester, '3840 × 2160');
    expect(find.text('远端不支持所选分辨率，请选择较小的尺寸'), findsOneWidget);
    session.onResize = (_, _) async => true;
    await _choose(tester, '1920 × 1080');
    await tester.pump(const Duration(seconds: 9));
    await tester.pump();
    expect(find.text('远端未确认分辨率调整，已保留当前画面'), findsOneWidget);
    expect(find.byKey(_imageKey), findsOneWidget);
    await tester.tapAt(tester.getCenter(find.byKey(_imageKey)));
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    await tester.pump();
    expect(session.keys, contains((0x1e, true, false)));
    expect(errors, isEmpty);
    expect(session.closes, 0);
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
    await session.close();
    expect(tester.takeException(), isNull);
  });

  testWidgets('默认自适应窗口合并连续变化，固定模式不跟随窗口', (tester) async {
    final session = await _panel(tester);
    expect(
      tester.widget<AppMenuButton<String>>(find.byKey(_menuKey)).selectedValue,
      'auto',
    );
    expect(find.text('自适应窗口'), findsOneWidget);
    expect(find.byKey(const ValueKey('rdp-scale-menu')), findsNothing);
    expect(find.text('Ctrl+Alt+Del'), findsOneWidget);
    expect(find.byKey(_enterKey), findsOneWidget);
    expect(session.resizes, isEmpty);
    await tester.pump(const Duration(milliseconds: 349));
    expect(session.resizes, isEmpty);
    await tester.pump(const Duration(milliseconds: 1));
    expect(session.resizes, hasLength(1));
    var requested = session.resizes.last;
    final fitted = find
        .ancestor(of: find.byKey(_imageKey), matching: find.byType(FittedBox))
        .first;
    final viewport = tester.getSize(fitted);
    final target = RdpResolution.fromViewport(viewport.width, viewport.height);
    expect(requested, (target.width, target.height));
    // A server may align the requested height and send only that frame.
    await _frame(tester, session, requested.$1, requested.$2 - 4);
    await tester.pump(const Duration(seconds: 9));
    expect(session.resizes, hasLength(1));
    expect(find.text('远端未确认分辨率调整，已保留当前画面'), findsNothing);
    for (final width in [900.0, 1000.0, 1200.0]) {
      tester.view.physicalSize = Size(width, 800);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(session.resizes, hasLength(1));
    await tester.pump(const Duration(milliseconds: 350));
    expect(session.resizes, hasLength(2));
    requested = session.resizes.last;
    expect(requested.$1, 1200);
    await _frame(tester, session, requested.$1, requested.$2);
    await _choose(tester, '1280 × 800');
    await _frame(tester, session, 1280, 800);
    final count = session.resizes.length;
    tester.view.physicalSize = const Size(1400, 900);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(session.resizes, hasLength(count));
    await tester.pumpWidget(const SizedBox.shrink());
    await session.close();
    expect(tester.takeException(), isNull);
  });

  for (final sent in [false, true]) {
    testWidgets('自动适配${sent ? '未确认' : '不支持'}时提示保留默认分辨率', (tester) async {
      final errors = <String>[];
      final session = await _panel(tester, errors: errors);
      session.onResize = (_, _) async => sent;
      await tester.pump(const Duration(milliseconds: 350));
      expect(session.resizes, hasLength(1));
      if (sent) await tester.pump(const Duration(seconds: 9));
      await tester.pump();
      expect(find.text('固定分辨率'), findsOneWidget);
      expect(find.text(_defaultNotice), findsOneWidget);
      expect(
        tester
            .widget<AppMenuButton<String>>(find.byKey(_menuKey))
            .selectedValue,
        '1280x800',
      );
      expect(find.byType(shadcn.CircularProgressIndicator), findsNothing);
      expect(find.byKey(const ValueKey('app-notice-close')), findsNothing);
      tester.view.physicalSize = const Size(1200, 800);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(session.resizes, hasLength(1));
      expect(session.closes, 0);

      session.onResize = (_, _) async => true;
      await _choose(tester, '自适应窗口');
      expect(find.byKey(_fallbackKey), findsNothing);
      expect(session.resizes, hasLength(2));
      final (width, height) = session.resizes.last;
      expect(width, 1200);
      await _frame(tester, session, width, height);
      expect(find.text('RDP · $width × $height'), findsOneWidget);
      expect(errors, isEmpty);
      await tester.pumpWidget(const SizedBox.shrink());
      await session.close();
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('等待远端确认时再次改变窗口大小，原请求的超时仍生效', (tester) async {
    final session = await _panel(tester);
    await tester.pump(const Duration(milliseconds: 350));
    expect(session.resizes, hasLength(1));
    tester.view.physicalSize = const Size(1300, 900);
    await tester.pump();
    await tester.pump(const Duration(seconds: 8));
    await tester.pump();
    expect(session.resizes, hasLength(1));
    expect(find.text(_defaultNotice), findsOneWidget);
    expect(find.byType(shadcn.CircularProgressIndicator), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    await session.close();
  });

  testWidgets('实际帧先于发送应答到达，迟到的拒绝不能覆盖下一次调整', (tester) async {
    final session = await _panel(tester);
    final reply = Completer<bool>();
    session.onResize = (_, _) => reply.future;
    await tester.pump(const Duration(milliseconds: 350));
    final (width, height) = session.resizes.single;
    await _frame(tester, session, width, height);
    session.onResize = null;
    tester.view.physicalSize = const Size(1300, 900);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(session.resizes, hasLength(2));
    reply.complete(false);
    await tester.pump();
    final target = session.resizes.last;
    await _frame(tester, session, target.$1, target.$2);
    await tester.pump(const Duration(seconds: 9));
    expect(find.byKey(_fallbackKey), findsNothing);
    expect(find.text('自适应窗口'), findsOneWidget);
    expect(session.resizes, hasLength(2));
    await tester.pumpWidget(const SizedBox.shrink());
    await session.close();
  });

  testWidgets('窗口太小时保留连接的默认分辨率，不发送布局请求', (tester) async {
    final session = await _panel(tester, windowSize: const Size(1100, 190));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pump();
    expect(find.text(_defaultNotice), findsOneWidget);
    expect(find.byKey(_imageKey), findsOneWidget);
    expect(session.resizes, isEmpty);
    expect(session.closes, 0);
    await tester.pumpWidget(const SizedBox.shrink());
    await session.close();
    expect(tester.takeException(), isNull);
  });

  testWidgets('编辑 RDP 服务无需选择图形模式，连接后仍可自适应', (tester) async {
    final engine = FakeRdpEngine();
    final sessions = await _shell(
      tester,
      TargetPlatform.macOS,
      rdpEngine: engine,
    );
    final hosts = Get.find<HostController>();
    const host = Host(
      id: 'rdp-service',
      name: 'Windows',
      hostname: 'windows.test',
      port: 3389,
      serviceType: ServiceType.rdp,
    );
    await hosts.save(host);
    await hosts.savePassword(host.id, 'test');
    await tester.pumpAndSettle();
    unawaited(showHostEditDialog(tester.element(find.text('服务')), host: host));
    await tester.pumpAndSettle();
    expect(find.text('RDP 图形模式', skipOffstage: false), findsNothing);
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    final saved = (await hosts.findSaved(host.id))!;
    await connectToHost(tester.element(find.text('服务')), saved);
    await tester.pump();
    final desktop = engine.created.single;
    await _frame(tester, desktop, 1280, 800);
    expect(find.text('自适应窗口'), findsOneWidget);
    tester.view.physicalSize = const Size(1100, 760);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    final (width, height) = desktop.resizes.single;
    await _frame(tester, desktop, width, height);
    await tester.pump(const Duration(seconds: 9));
    expect(find.text('RDP · $width × $height'), findsOneWidget);
    expect(desktop.resizes, [(width, height)]);
    expect(desktop.closes, 0);
    expect(engine.authentications, 1);
    expect(sessions.sessions.single.phase, SessionPhase.ready);
    await sessions.closeAll();
    await tester.pumpAndSettle();
  });

  testWidgets('全屏工具栏收起后也会显示默认分辨率提示', (tester) async {
    final session = await _panel(tester, fullscreen: true);
    final reveal = find.byKey(const ValueKey('rdp-fullscreen-reveal'));
    await tester.pump(const Duration(milliseconds: 350));
    expect(session.resizes, hasLength(1));
    await tester.pump(const Duration(seconds: 3));
    expect(reveal, findsOneWidget);

    await tester.pump(const Duration(seconds: 6));
    await tester.pump();
    expect(reveal, findsNothing);
    expect(find.text(_defaultNotice), findsOneWidget);
    await tester.pump(const Duration(seconds: 6));
    expect(reveal, findsOneWidget);
    expect(session.closes, 0);
    await tester.pumpWidget(const SizedBox.shrink());
    await session.close();
    expect(tester.takeException(), isNull);
  });

  for (final restores in [true, false]) {
    testWidgets('超出远端尺寸限制后${restores ? '在同一会话恢复默认尺寸' : '显示远端保留的实际尺寸'}', (
      tester,
    ) async {
      final errors = <String>[];
      final session = await _panel(tester, errors: errors);
      await tester.pump(const Duration(milliseconds: 350));
      final (previousWidth, previousHeight) = session.resizes.single;
      await _frame(tester, session, previousWidth, previousHeight);
      session.onResize = (width, _) async {
        if (width == 1280) return restores;
        throw rdpSessionError('远端不支持所选分辨率，请选择较小的尺寸');
      };
      tester.view.physicalSize = const Size(1400, 850);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pump();
      expect(session.resizes, hasLength(3));
      expect(session.resizes[1].$1, 1400);
      expect(session.resizes.last, (1280, 800));
      expect(find.text(_defaultNotice), findsNothing);

      if (restores) {
        expect(find.text('分辨率不满足自适应要求，正在切回默认分辨率…'), findsOneWidget);
        await _frame(tester, session, 1280, 800);
        expect(find.text(_defaultNotice), findsOneWidget);
      } else {
        expect(
          find.text('远端未切换到默认分辨率，已保留当前分辨率（$previousWidth × $previousHeight）'),
          findsOneWidget,
        );
        expect(
          find.text('RDP · $previousWidth × $previousHeight'),
          findsOneWidget,
        );
      }
      tester.view.physicalSize = const Size(1500, 850);
      await tester.pump();
      await tester.pump(const Duration(seconds: 9));
      expect(session.resizes, hasLength(3));
      expect(errors, isEmpty);
      expect(session.closes, 0);
      await tester.pumpWidget(const SizedBox.shrink());
      await session.close();
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('自适应确认超时后收到迟到的尺寸帧，只在原会话恢复一次默认尺寸', (tester) async {
    final session = await _panel(tester);
    await tester.pump(const Duration(milliseconds: 350));
    final (width, height) = session.resizes.single;
    await tester.pump(const Duration(seconds: 9));
    expect(find.text(_defaultNotice), findsOneWidget);
    expect(session.resizes, [(width, height)]);

    await _frame(tester, session, width, height);
    expect(session.resizes, [(width, height), (1280, 800)]);
    expect(find.text(_defaultNotice), findsNothing);
    await _frame(tester, session, 1280, 800);
    expect(find.text(_defaultNotice), findsOneWidget);
    expect(session.closes, 0);
    await tester.pumpWidget(const SizedBox.shrink());
    await session.close();
    expect(tester.takeException(), isNull);
  });

  for (final (description, requestResize, confirmResize, failure) in [
    ('尚未请求调整时遇到图形错误', false, false, _graphicsWithoutResize),
    ('自适应已显示新画面后遇到图形错误', true, true, _graphicsAfterResize),
    ('自适应等待确认时网络断线', true, false, const SshEngineException('RDP 数据接收失败')),
  ]) {
    testWidgets('$description，报告断线且不重连', (tester) async {
      final rdpEngine = FakeRdpEngine();
      final sessions = await _shell(
        tester,
        TargetPlatform.macOS,
        rdpEngine: rdpEngine,
      );
      const host = Host(
        id: 'compatibility-test',
        name: 'Windows',
        hostname: 'compatibility.test',
        username: 'user',
        serviceType: ServiceType.rdp,
        port: 3389,
      );
      final sessionId = await sessions.open(
        host,
        const SshCredentials.password('test', username: 'user'),
      );
      await tester.pump();
      final original = rdpEngine.created.single;
      await _frame(tester, original, 1280, 800);
      if (requestResize) {
        await tester.pump(const Duration(milliseconds: 350));
        final (width, height) = original.resizes.single;
        if (confirmResize) await _frame(tester, original, width, height);
      } else {
        expect(original.resizes, isEmpty);
      }

      original.output.addError(failure);
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 9));
      expect(original.closes, 1);
      expect(rdpEngine.authentications, 1);
      expect(sessions.sessions.single.id, sessionId);
      expect(sessions.sessions.single.phase, SessionPhase.failed);
      expect(sessions.sessions.single.error, failure.message);
      expect(find.byKey(_fallbackKey), findsNothing);
      if (failure is RdpGraphicsException) {
        expect(find.textContaining('0x0000112F'), findsOneWidget);
      }
      await sessions.close(sessionId);
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('全屏工具栏自动收起，可用顶边唤出并固定', (tester) async {
    final native = FakeAppWindow();
    final sessions = await _shell(
      tester,
      TargetPlatform.macOS,
      appWindow: native,
    );
    final desktop = await _desktop(tester, sessions);
    await tester.tap(find.byKey(_enterKey));
    await tester.pumpAndSettle();
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(6, 120));
    await mouse.down(tester.getCenter(find.text('RDP · 1280 × 800')));
    await mouse.up();
    expect(desktop.pointers.where((e) => e.$3 == 0x9000), isEmpty);
    await mouse.moveTo(const Offset(6, 120));
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(find.byKey(_exitKey), findsNothing);

    final reveal = find.byKey(const ValueKey('rdp-fullscreen-reveal'));
    expect(tester.getSize(reveal).height, greaterThan(4));
    expect(tester.getTopLeft(reveal).dy, greaterThan(0));
    await mouse.moveTo(tester.getCenter(reveal));
    await tester.pump();
    expect(find.byKey(_exitKey).hitTestable(), findsOneWidget);

    final pin = find.byKey(const ValueKey('rdp-fullscreen-pin'));
    await mouse.moveTo(tester.getCenter(pin));
    await tester.tap(pin, kind: PointerDeviceKind.mouse);
    await mouse.moveTo(const Offset(6, 120));
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    expect(find.byKey(_exitKey).hitTestable(), findsOneWidget);
    await tester.tap(find.byKey(_exitKey));
    await tester.pumpAndSettle();
    expect(native.fullscreenRequests, [true, false]);
    await mouse.removePointer();
    await sessions.closeAll();
    await tester.pumpAndSettle();
  });

  testWidgets('全屏快捷键释放远端修饰键并截获 Enter，Esc 仍发送到远端', (tester) async {
    var toggles = 0;
    final session = await _panel(tester, onToggleFullscreen: () => toggles++);
    await tester.tapAt(tester.getCenter(find.byKey(_imageKey)));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyRepeatEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(toggles, 1);
    expect(session.keys, contains((0x1d, false, false)));
    expect(session.keys, contains((0x38, false, false)));
    expect(session.keys.where((k) => k.$1 == 0x1c), isEmpty);
    expect(session.keys, contains((0x01, true, false)));
    await tester.pumpWidget(const SizedBox.shrink());
    await session.close();
    expect(tester.takeException(), isNull);
  });

  for (final platform in [
    TargetPlatform.macOS,
    TargetPlatform.windows,
    TargetPlatform.linux,
  ]) {
    testWidgets('$platform 远程桌面聚焦时应用快捷键生效，W 组合键交给远端', (tester) async {
      final sessions = await _shell(tester, platform);
      final desktop = await _desktop(tester, sessions);
      final isMac = platform == TargetPlatform.macOS;
      final modifier = isMac
          ? LogicalKeyboardKey.metaLeft
          : LogicalKeyboardKey.controlLeft;

      Future<void> shortcut(
        LogicalKeyboardKey key, {
        bool shift = false,
      }) async {
        await tester.tapAt(tester.getCenter(find.byKey(_imageKey)));
        await tester.sendKeyDownEvent(modifier);
        if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(key);
        if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyUpEvent(modifier);
        await tester.pumpAndSettle();
      }

      await shortcut(LogicalKeyboardKey.keyK, shift: !isMac);
      expect(find.text('输入服务名称 / 地址，回车连接…'), findsWidgets);
      AppNavigation.closeDialog<void>();
      await tester.pumpAndSettle();
      await shortcut(LogicalKeyboardKey.keyN, shift: !isMac);
      expect(find.byType(HostEditDialog), findsOneWidget);
      AppNavigation.closeDialog<void>();
      await tester.pumpAndSettle();
      await shortcut(LogicalKeyboardKey.keyW);
      expect(sessions.sessions.map((session) => session.id), ['desktop']);
      expect(sessions.activeSessionId.value, 'desktop');
      expect(desktop.closes, 0);
      expect(
        desktop.keys,
        containsAll([(0x11, true, false), (0x11, false, false)]),
      );
      expect(
        desktop.keys.where((key) => [0x25, 0x31].contains(key.$1)),
        isEmpty,
      );
      await sessions.closeAll();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('$platform 全屏隐藏侧栏标签，悬浮框退出且保留画面和会话', (tester) async {
      final native = FakeAppWindow();
      final sessions = await _shell(tester, platform, appWindow: native);
      final desktop = await _desktop(tester, sessions);
      final state = tester.state(find.byType(RdpDesktopPanel));
      final sidebar = tester.state(find.byType(Sidebar));
      await tester.tap(find.byKey(const ValueKey('agent-toggle')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('agent-input')),
        'Preserve Agent draft',
      );
      await tester.tap(find.byKey(_enterKey));
      await tester.pumpAndSettle();
      expect(native.fullscreenRequests, [true]);
      expect(find.byKey(_exitKey).hitTestable(), findsOneWidget);
      expect(find.byType(shadcn.TabPane<String>), findsNothing);
      expect(find.byType(Sidebar), findsNothing);
      expect(
        find.byKey(const ValueKey('agent-panel')).hitTestable(),
        findsNothing,
      );
      expect(tester.state(find.byType(RdpDesktopPanel)), same(state));
      final fitted = find
          .ancestor(of: find.byKey(_imageKey), matching: find.byType(FittedBox))
          .first;
      expect(tester.getSize(fitted), const Size(1280, 800));
      expect(tester.widget<FittedBox>(fitted).fit, BoxFit.contain);
      await _frame(tester, desktop, 1600, 900);
      expect(tester.getSize(find.byKey(_imageKey)), const Size(1600, 900));
      await tester.tap(find.byKey(_exitKey));
      await tester.pumpAndSettle();
      expect(native.fullscreenRequests, [true, false]);
      expect(find.byKey(_exitKey), findsNothing);
      expect(find.byType(shadcn.TabPane<String>), findsOneWidget);
      expect(tester.state(find.byType(Sidebar)), same(sidebar));
      expect(tester.state(find.byType(RdpDesktopPanel)), same(state));
      expect(find.text('RDP · 1600 × 900'), findsOneWidget);
      expect(
        tester
            .widget<AppTextFormField>(find.byKey(const ValueKey('agent-input')))
            .controller
            .text,
        'Preserve Agent draft',
      );
      expect(desktop.closes, 0);
      await sessions.closeAll();
      await tester.pumpAndSettle();
      expect(desktop.closes, 1);
      expect(tester.takeException(), isNull);
    });
  }

  for (final serviceType in [ServiceType.rdp, ServiceType.vnc]) {
    for (final mode in WorkspaceMode.values) {
      testWidgets('${mode.name} ${serviceType.label} 窗口和全屏都将 ⌘W 交给远端', (
        tester,
      ) async {
        final sessions = await _shell(
          tester,
          TargetPlatform.macOS,
          appWindow: FakeAppWindow(),
        );
        await Get.find<SettingsController>().setWorkspacePreferences(
          mode: mode,
        );
        await tester.pumpAndSettle();
        final desktop = await _desktop(
          tester,
          sessions,
          serviceType: serviceType,
        );
        for (final fullscreen in [false, true]) {
          if (fullscreen) {
            await tester.tap(find.byKey(_enterKey));
            await tester.pumpAndSettle();
            expect(find.byKey(_exitKey), findsOneWidget);
          }
          await tester.tapAt(tester.getCenter(find.byKey(_imageKey)));
          await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
          await tester.sendKeyEvent(LogicalKeyboardKey.keyW);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
          await tester.pumpAndSettle();
          expect(sessions.activeSessionId.value, 'desktop');
          expect(desktop.closes, 0);
          if (desktop is FakeVncSession) {
            expect(desktop.symbols, [
              (0xffeb, true),
              (0x77, true),
              (0x77, false),
              (0xffeb, false),
            ]);
            desktop.symbols.clear();
          } else {
            expect(desktop.keys, [
              (0x5b, true, true),
              (0x11, true, false),
              (0x11, false, false),
              (0x5b, false, true),
            ]);
            desktop.keys.clear();
          }
        }
        await sessions.closeAll();
        await tester.pumpAndSettle();
      }, variant: const TargetPlatformVariant({TargetPlatform.macOS}));
    }

    testWidgets('AI 模式保留 ${serviceType.label} 画面、连接和草稿，退出全屏还原双侧操作', (
      tester,
    ) async {
      final native = FakeAppWindow();
      final sessions = await _shell(
        tester,
        TargetPlatform.macOS,
        appWindow: native,
      );
      final settings = Get.find<SettingsController>();
      await settings.setWorkspacePreferences(mode: WorkspaceMode.ai);
      await tester.pumpAndSettle();
      final input = find.byKey(const ValueKey('agent-input'));
      await tester.enterText(input, 'Preserve draft');
      final desktop = await _desktop(
        tester,
        sessions,
        serviceType: serviceType,
      );
      final state = tester.state(find.byType(RdpDesktopPanel));
      await tester.tap(find.byKey(_enterKey));
      await tester.pumpAndSettle();
      expect(native.fullscreenRequests, [true]);
      expect(input, findsNothing);
      expect(tester.state(find.byType(RdpDesktopPanel)), same(state));
      await tester.tap(find.byKey(_exitKey));
      await tester.pumpAndSettle();
      expect(native.fullscreenRequests, [true, false]);
      expect(
        tester.widget<AppTextFormField>(input).controller.text,
        'Preserve draft',
      );
      final toggle = find.byKey(const ValueKey('ai-workspace-toggle'));
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(find.byType(RdpDesktopPanel), findsNothing);
      await tester.enterText(input, 'Chat only');
      expect(desktop.texts, isEmpty);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(tester.state(find.byType(RdpDesktopPanel)), same(state));
      expect(desktop.closes, 0);
      await sessions.closeAll();
      await tester.pumpAndSettle();
      expect(desktop.closes, 1);
    });

    testWidgets('${serviceType.label} 连接成功后默认全屏，退出后切回保持普通窗口', (tester) async {
      final native = FakeAppWindow();
      final pending = Completer<RdpEngineSession>();
      final sessions = await _shell(
        tester,
        TargetPlatform.macOS,
        appWindow: native,
        rdpEngine: FakeRdpEngine(pending: pending),
        vncEngine: FakeVncEngine()..pending = pending,
        startFullscreen: true,
      );
      final opening = sessions.open(
        _desktopHost(serviceType),
        const SshCredentials.password('test'),
      );
      await tester.pump();
      expect(sessions.sessions.single.phase.isBusy, isTrue);
      expect(native.fullscreenRequests, isEmpty);

      final desktop = serviceType == ServiceType.rdp
          ? FakeRdpSession()
          : FakeVncSession();
      pending.complete(desktop);
      final id = await opening;
      await tester.pump();
      expect(native.fullscreenRequests, [true]);
      expect(
        tester.widget<RdpDesktopPanel>(find.byType(RdpDesktopPanel)).fullscreen,
        isTrue,
      );

      native.emitFullScreen(false);
      sessions.openSettings();
      await tester.pump();
      sessions.activate(id);
      await tester.pump();
      expect(native.fullscreenRequests, [true]);
      expect(
        tester.widget<RdpDesktopPanel>(find.byType(RdpDesktopPanel)).fullscreen,
        isFalse,
      );
      expect(desktop.closes, 0);
      await sessions.closeAll();
      await tester.pumpAndSettle();
    });

    testWidgets('macOS 全屏 ${serviceType.label} 点击窗口关闭只关闭当前远程', (tester) async {
      final native = FakeAppWindow();
      final sessions = await _shell(
        tester,
        TargetPlatform.macOS,
        appWindow: native,
      );
      await Get.find<SettingsController>().setMinimizeToTrayOnClose(true);
      final other = sessions.openSettings();
      final desktop = await _desktop(
        tester,
        sessions,
        fixedResolution: false,
        serviceType: serviceType,
      );
      await tester.tap(find.byKey(_enterKey));
      await tester.pumpAndSettle();

      native.emitFullscreenEvents = false;
      expect(native.requestClose(), isFalse);
      expect(native.requestClose(), isFalse);
      await tester.pump();
      expect(native.fullscreenRequests, [true, false]);
      expect(desktop.closes, 0);

      native.emitFullScreen(false);
      await tester.pumpAndSettle();
      expect(desktop.closes, 1);
      expect(sessions.sessions.single.id, other);
      expect(sessions.activeSessionId.value, other);
      expect(
        native.calls,
        isNot(anyOf(contains('close'), contains('destroy'), contains('hide'))),
      );

      // 远程全屏结束后，普通窗口关闭仍按设置隐藏到托盘。
      expect(native.requestClose(), isFalse);
      await tester.pumpAndSettle();
      expect(native.visible, isFalse);
      expect(sessions.sessions.single.id, other);
      await sessions.closeAll();
      await tester.pumpAndSettle();
    });

    testWidgets('${serviceType.label} 全屏关闭等待窗口退出，只关闭当前标签', (tester) async {
      final native = FakeAppWindow();
      final sessions = await _shell(
        tester,
        TargetPlatform.macOS,
        appWindow: native,
      );
      sessions.sessions.add(
        const Session(
          id: 'other',
          host: Host(id: 'ssh', name: 'SSH', hostname: 'ssh.test'),
          phase: SessionPhase.failed,
        ),
      );
      final desktop = await _desktop(
        tester,
        sessions,
        fixedResolution: false,
        serviceType: serviceType,
      );
      expect(find.byKey(_closeKey), findsNothing);
      await tester.tap(find.byKey(_enterKey));
      await tester.pumpAndSettle();
      final close = find.byKey(_closeKey);
      expect(close.hitTestable(), findsOneWidget);

      native.emitFullscreenEvents = false;
      await tester.tap(close);
      await tester.pump();
      expect(native.fullscreenRequests, [true, false]);
      expect(tester.widget<AppIconButton>(close).onPressed, isNull);
      expect(sessions.sessions.map((s) => s.id), ['other', 'desktop']);
      expect(desktop.closes, 0);

      native.emitFullScreen(false);
      await tester.pumpAndSettle();
      expect(sessions.sessions.single.id, 'other');
      expect(sessions.activeSessionId.value, 'other');
      expect(desktop.closes, 1);
      expect(native.fullscreenRequests, [true, false]);
      expect(
        native.calls,
        isNot(anyOf(contains('close'), contains('destroy'), contains('hide'))),
      );
      expect(find.byType(shadcn.TabPane<String>), findsOneWidget);
      expect(find.byKey(_closeKey), findsNothing);
      await sessions.closeAll();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('后台 VNC 连接成功时保持当前标签和普通窗口', (tester) async {
    final native = FakeAppWindow();
    final pending = Completer<RdpEngineSession>();
    final sessions = await _shell(
      tester,
      TargetPlatform.macOS,
      appWindow: native,
      vncEngine: FakeVncEngine()..pending = pending,
      startFullscreen: true,
    );
    final opening = sessions.open(
      _desktopHost(ServiceType.vnc),
      const SshCredentials.password('test'),
    );
    final settings = sessions.openSettings();
    pending.complete(FakeVncSession());
    final id = await opening;
    await tester.pump();
    expect(sessions.activeSessionId.value, settings);
    expect(native.fullscreenRequests, isEmpty);

    sessions.activate(id);
    await tester.pump();
    expect(native.fullscreenRequests, isEmpty);
    await sessions.closeAll();
    await tester.pumpAndSettle();
  });

  testWidgets('默认全屏在下次连接生效，重连全屏等待原生退出动画', (tester) async {
    final native = FakeAppWindow();
    final sessions = await _shell(
      tester,
      TargetPlatform.macOS,
      appWindow: native,
      rdpEngine: FakeRdpEngine(),
    );
    final id = await sessions.open(
      _desktopHost(ServiceType.rdp),
      const SshCredentials.password('test'),
    );
    await tester.pump();
    expect(native.fullscreenRequests, isEmpty);

    await Get.find<SettingsController>().setRdpStartFullscreen(true);
    await tester.pump();
    expect(native.fullscreenRequests, isEmpty);
    await sessions.reconnect(id);
    await tester.pump();
    expect(native.fullscreenRequests, [true]);

    native.emitFullscreenEvents = false;
    await sessions.reconnect(id);
    await tester.pump();
    expect(native.fullscreenRequests, [true, false]);
    native.emitFullscreenEvents = true;
    native.emitFullScreen(false);
    await tester.pump();
    expect(native.fullscreenRequests, [true, false, true]);
    await sessions.closeAll();
    await tester.pumpAndSettle();
  });

  testWidgets('原生全屏动画期间禁止重复请求，系统退出事件恢复页签', (tester) async {
    final native = FakeAppWindow()..emitFullscreenEvents = false;
    final sessions = await _shell(
      tester,
      TargetPlatform.macOS,
      appWindow: native,
    );
    await _desktop(tester, sessions);
    await tester.tap(find.byKey(_enterKey));
    await tester.pump();
    await tester.tap(find.byKey(_exitKey));
    await tester.pump();
    expect(native.fullscreenRequests, [true]);
    native.emitFullScreen(true);
    await tester.pumpAndSettle();
    native.emitFullScreen(false);
    await tester.pumpAndSettle();
    expect(find.byKey(_exitKey), findsNothing);
    expect(find.byType(shadcn.TabPane<String>), findsOneWidget);
    await sessions.closeAll();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('原生窗口未发全屏事件时，三秒后按实际状态回退或确认', (tester) async {
    final native = FakeAppWindow()..emitFullscreenEvents = false;
    final sessions = await _shell(
      tester,
      TargetPlatform.macOS,
      appWindow: native,
    );
    final desktop = await _desktop(tester, sessions);
    RdpDesktopPanel panel() =>
        tester.widget<RdpDesktopPanel>(find.byType(RdpDesktopPanel));

    // 窗口接受了调用，但没有进入全屏。
    await tester.tap(find.byKey(_enterKey));
    await tester.pump();
    native.fullscreen = false;
    await tester.pump(const Duration(milliseconds: 2999));
    expect(panel().fullscreenBusy, isTrue);
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pumpAndSettle();
    expect(panel().fullscreen, isFalse);
    expect(panel().fullscreenBusy, isFalse);
    expect(find.text('无法进入全屏，请重试'), findsOneWidget);
    expect(sessions.activeSession?.desktopSession, same(desktop));

    // 重试后原生状态已经改变，即使没收到通知也能继续关闭当前远程。
    await tester.tap(find.byKey(_enterKey));
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(panel().fullscreen, isTrue);
    expect(panel().fullscreenBusy, isFalse);
    expect(native.requestClose(), isFalse);
    await tester.pump();
    expect(desktop.closes, 0);
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
    expect(desktop.closes, 1);
    expect(native.fullscreenRequests, [true, true, false]);
    expect(native.visible, isTrue);
    expect(sessions.sessions, isEmpty);
  });

  testWidgets('英文小窗口自适应分辨率跟随全屏进出且控件可见', (tester) async {
    final native = FakeAppWindow();
    final sessions = await _shell(
      tester,
      TargetPlatform.windows,
      appWindow: native,
    );
    tester.view.physicalSize = const Size(800, 600);
    unawaited(Get.updateLocale(const Locale('en', 'US')));
    await tester.pumpAndSettle();
    final desktop = await _desktop(tester, sessions, fixedResolution: false);
    expect(find.text('Fit to window').hitTestable(), findsOneWidget);
    expect(find.text('Send text'), findsNothing);
    await tester.pump(const Duration(milliseconds: 350));
    var requested = desktop.resizes.last;
    expect(requested.$1, lessThan(800));
    expect(requested.$2, lessThan(600));
    await _frame(tester, desktop, requested.$1, requested.$2);
    await tester.tap(find.byKey(_enterKey));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 400));
    expect(desktop.resizes.last, (800, 600));
    await _frame(tester, desktop, 800, 600);
    expect(find.text('Exit full screen').hitTestable(), findsOneWidget);
    expect(find.byKey(_audioKey).hitTestable(), findsOneWidget);
    await tester.tap(find.byKey(_exitKey));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 400));
    requested = desktop.resizes.last;
    expect(requested.$1, lessThan(800));
    expect(requested.$2, lessThan(600));
    await _frame(tester, desktop, requested.$1, requested.$2);
    expect(find.text('Fit to window').hitTestable(), findsOneWidget);
    expect(native.fullscreenRequests, [true, false]);
    expect(desktop.resizes, hasLength(3));
    expect(desktop.closes, 0);
    await sessions.closeAll();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('全屏命令失败可重试，关闭前退出失败保留会话', (tester) async {
    final native = FakeAppWindow()..failEnterFullScreen = true;
    final sessions = await _shell(
      tester,
      TargetPlatform.windows,
      appWindow: native,
    );
    final desktop = await _desktop(tester, sessions);
    await tester.tap(find.byKey(_enterKey));
    await tester.pumpAndSettle();
    expect(find.byKey(_exitKey), findsNothing);
    expect(find.text('无法进入全屏，请重试'), findsOneWidget);
    native.failEnterFullScreen = false;
    await tester.tap(find.byKey(_enterKey));
    await tester.pumpAndSettle();
    native.failExitFullScreen = true;
    await tester.tap(find.byKey(_closeKey));
    await tester.pumpAndSettle();
    expect(find.byKey(_closeKey).hitTestable(), findsOneWidget);
    expect(find.text('无法退出全屏，请重试'), findsOneWidget);
    expect(desktop.closes, 0);
    native.failExitFullScreen = false;
    await tester.tap(find.byKey(_exitKey));
    await tester.pumpAndSettle();
    expect(find.byKey(_exitKey), findsNothing);
    expect(desktop.closes, 0);
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    await sessions.closeAll();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  for (final change in ['close', 'fail', 'activate']) {
    testWidgets('全屏时 $change 当前桌面自动恢复普通窗口', (tester) async {
      final native = FakeAppWindow();
      final sessions = await _shell(
        tester,
        TargetPlatform.linux,
        appWindow: native,
      );
      await _desktop(tester, sessions);
      await tester.tap(find.byKey(_enterKey));
      await tester.pumpAndSettle();
      switch (change) {
        case 'close':
          await sessions.close('desktop');
        case 'fail':
          await sessions.desktopFailed('desktop', '远程桌面已断开，请重新连接');
        case 'activate':
          sessions.sessions.add(
            const Session(
              id: 'other',
              host: Host(id: 'ssh', name: 'SSH', hostname: 'ssh.test'),
              phase: SessionPhase.failed,
              error: 'fixture',
            ),
          );
          sessions.activate('other');
      }
      await tester.pumpAndSettle();
      expect(native.fullscreenRequests, [true, false]);
      expect(find.byKey(_exitKey), findsNothing);
      expect(find.byType(shadcn.TabPane<String>), findsOneWidget);
      await sessions.closeAll();
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  }
}
