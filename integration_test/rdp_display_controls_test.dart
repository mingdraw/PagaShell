import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/rdp/desktop_tools.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/rdp/rdp_engine.dart';
import 'package:pagashell/infrastructure/window/native_app_window.dart';
import 'package:pagashell/presentation/rdp/rdp_desktop_panel.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;
import 'package:window_manager/window_manager.dart';

import '../test/support/fake_rdp_engine.dart';
import '../test/support/fake_vnc_engine.dart';
import '../test/support/in_memory_binding.dart';

RdpFrame _frame(int width, int height) => RdpFrame(
  width: width,
  height: height,
  rgba: Uint8List.fromList(List.filled(width * height * 4, 255)),
);

Future<void> _capture(
  WidgetTester tester,
  String name, {
  FakeRdpSession? fullscreen,
}) async {
  if (Platform.environment['PAGASHELL_RDP_DISPLAY_CAPTURE'] != '1') return;
  final ui.Image image;
  if (fullscreen == null) {
    final boundary = tester.renderObject<RenderRepaintBoundary>(
      find.byKey(const ValueKey('rdp-display-preview')),
    );
    image = await boundary.toImage();
  } else {
    // A separate native window paints into its own FlutterView. Capture only
    // that test view without adding a repaint boundary to the desktop widget.
    final view = View.of(tester.element(_panel(fullscreen)));
    final root = tester.binding.renderViews.singleWhere(
      (root) => root.flutterView.viewId == view.viewId,
    );
    image = await (root.debugLayer! as OffsetLayer).toImage(
      Offset.zero & view.physicalSize,
      pixelRatio: 1 / view.devicePixelRatio,
    );
  }
  try {
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    final file = File(
      '${Directory.systemTemp.path}/pagashell-rdp-display-$name.png',
    );
    await file.writeAsBytes(png!.buffer.asUint8List());
    debugPrint('RDP_DISPLAY_CAPTURE: ${file.path}');
  } finally {
    image.dispose();
  }
}

Finder _panel(FakeRdpSession session) => find.byWidgetPredicate(
  (widget) => widget is RdpDesktopPanel && identical(widget.session, session),
);

Future<void> _waitForWindow(
  WidgetTester tester,
  Window window,
  bool fullscreen, {
  FakeRdpSession? session,
}) async {
  final target = session == null
      ? find.byType(RdpDesktopPanel)
      : _panel(session);
  for (var attempt = 0; attempt < 100; attempt++) {
    await tester.pump(const Duration(milliseconds: 100));
    if (target.evaluate().length != 1) continue;
    final panel = tester.widget<RdpDesktopPanel>(target);
    final view = View.of(tester.element(target));
    if (!window.isFullScreen &&
        (view.viewId != ui.PlatformDispatcher.instance.implicitView!.viewId) ==
            fullscreen &&
        panel.fullscreen == fullscreen &&
        !panel.fullscreenBusy &&
        find
            .descendant(
              of: target,
              matching: find.byKey(const ValueKey('rdp-desktop-image')),
            )
            .evaluate()
            .isNotEmpty) {
      return;
    }
  }
  final panels = tester.widgetList<RdpDesktopPanel>(target);
  fail(
    'Expected full screen = $fullscreen with a displayed desktop frame. '
    'lifecycle=${tester.binding.lifecycleState}, '
    'panels=${panels.map((p) => (full: p.fullscreen, focused: p.windowFocused, busy: p.fullscreenBusy))}',
  );
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('原生独立窗口并行全屏 RDP 和 VNC，返回主窗口并只关闭目标远程', (tester) async {
    final window = WindowManager.instance.getCurrent()!;
    final originalFullscreen = window.isFullScreen;
    final originalSize = window.size.toSize();
    final desktop = FakeRdpSession();
    // AppKit may briefly hide the window during a Space transition. Like the
    // native stream, start each new subscription with a complete frame.
    desktop.output.onListen = () => desktop.output.add(_frame(1280, 800));
    SessionController? sessions;
    try {
      window.titleBarStyle = TitleBarStyle.hidden;
      window.show();
      window.focus();
      await tester.pumpWidget(
        RepaintBoundary(
          key: const ValueKey('rdp-display-preview'),
          child: PagaShellApp(
            binding: InMemoryBinding(appWindow: NativeAppWindow()),
          ),
        ),
      );
      await tester.pumpAndSettle();
      sessions = Get.find<SessionController>();
      sessions.sessions.add(
        Session(
          id: 'desktop-fixture',
          host: const Host(
            id: 'fixture',
            name: 'Windows display test',
            hostname: 'display.test',
            serviceType: ServiceType.rdp,
            port: 3389,
          ),
          kind: SessionKind.remoteDesktop,
          phase: SessionPhase.ready,
          desktopSession: desktop,
        ),
      );
      sessions.activate('desktop-fixture');
      await tester.pump();
      for (var attempt = 0; attempt < 50; attempt++) {
        await tester.pump(const Duration(milliseconds: 100));
        if (find
            .byKey(const ValueKey('rdp-desktop-image'))
            .evaluate()
            .isNotEmpty) {
          break;
        }
      }
      expect(find.byKey(const ValueKey('rdp-desktop-image')), findsOneWidget);
      await _capture(tester, 'window');
      final tools = Get.find<DesktopTools>();
      final rdp = sessions.sessionById('desktop-fixture')!;
      final caller = (mcp: false, identity: Object());
      Future<DesktopResult> operate(
        Session session,
        DesktopTool tool, [
        Map<String, Object?> args = const {},
      ]) => tools.call(
        tool,
        {'session_id': session.id, 'purpose': 'Verify remote display', ...args},
        target: session,
        caller: caller,
        canControl: true,
        valid: () => true,
      );
      final first = operate(rdp, DesktopTool.screenshot);
      await tester.pumpAndSettle();
      await _capture(tester, 'consent');
      await tester.tap(find.byKey(const ValueKey('desktop-control-allow')));
      final initial = await first;
      expect(initial.isError, isFalse, reason: initial.data.toString());
      final move = await operate(rdp, DesktopTool.mouse, {
        'frame_id': initial.data['frame_id'],
        'action': 'move',
        'x': 640,
        'y': 400,
      });
      expect(move.data['input_sent'], isTrue, reason: move.data.toString());
      expect(desktop.pointers.last, (640, 400, 0x0800, 0));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('desktop-tool-pointer')),
        findsOneWidget,
      );
      await _capture(tester, 'tool-pointer');
      final view = tools.attachedView(desktop)!;
      final pointerCount = desktop.pointers.length;
      Future<void> checkExclusiveControl() async {
        expect(view.continuous, isTrue);
        await tester.tap(find.byKey(const ValueKey('rdp-desktop-image')));
        await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
        await tester.pumpAndSettle();
        expect(view.blocksLocalInput, isTrue);
        expect(desktop.pointers, hasLength(pointerCount));
        expect(desktop.keys, isEmpty);
      }

      await checkExclusiveControl();
      await tester.tap(find.byKey(const ValueKey('rdp-enter-fullscreen')));
      await _waitForWindow(tester, window, true);
      final corner = tester.getRect(
        find.byKey(const ValueKey('desktop-fullscreen-status')),
      );
      final toolbar = tester.getRect(
        find.byKey(const ValueKey('rdp-fullscreen-toolbar')),
      );
      final panel = tester.getRect(_panel(desktop));
      expect(panel.right - corner.right, closeTo(24, 0.5));
      expect(corner.top - panel.top, greaterThanOrEqualTo(24));
      expect(corner.overlaps(toolbar), isFalse);
      await _capture(tester, 'remote-window', fullscreen: desktop);
      await checkExclusiveControl();
      await _capture(tester, 'controlled-fullscreen');
      await tester.tap(find.byKey(const ValueKey('rdp-exit-fullscreen')));
      await _waitForWindow(tester, window, false);
      await checkExclusiveControl();
      sessions.openSettings();
      await tester.pumpAndSettle();
      final backgroundStop = find.byKey(
        const ValueKey('desktop-background-stop-desktop-fixture'),
      );
      expect(backgroundStop, findsOneWidget);
      desktop.output.add(
        RdpFrame(width: 1280, height: 800, rgba: Uint8List(1280 * 800 * 4)),
      );
      final updated = await operate(rdp, DesktopTool.wait, {
        'frame_id': initial.data['frame_id'],
      });
      expect(
        updated.data['timed_out'],
        isFalse,
        reason: updated.data.toString(),
      );
      expect(updated.image, isNot(initial.image));
      final key = await operate(rdp, DesktopTool.keyboard, {
        'frame_id': updated.data['frame_id'],
        'keys': ['Enter'],
      });
      expect(key.data['input_sent'], isTrue, reason: key.data.toString());
      expect(desktop.keys, [(0x1c, true, false), (0x1c, false, false)]);
      desktop.keys.clear();
      await _capture(tester, 'background');
      await tester.tap(backgroundStop);
      await tester.pumpAndSettle();
      expect(view.blocksLocalInput, isFalse);
      expect(backgroundStop, findsNothing);
      expect(tools.background, isEmpty);
      await sessions.close(sessions.activeSessionId.value!);
      sessions.activate(rdp.id);
      await tester.pumpAndSettle();
      desktop.output.add(_frame(1280, 800));
      await tester.pumpAndSettle();
      final state = tester.state(find.byType(RdpDesktopPanel));
      await tester.tap(find.byKey(const ValueKey('rdp-enter-fullscreen')));
      await _waitForWindow(tester, window, true);
      expect(find.byType(shadcn.TabPane<String>), findsOneWidget);
      expect(find.text('当前画面已全屏显示'), findsOneWidget);
      expect(tester.state(find.byType(RdpDesktopPanel)), same(state));
      await _capture(tester, 'fullscreen');
      await tester.tap(find.byKey(const ValueKey('rdp-exit-fullscreen')));
      await _waitForWindow(tester, window, false);
      expect(find.byType(shadcn.TabPane<String>), findsOneWidget);

      await tester.tapAt(
        tester.getCenter(find.byKey(const ValueKey('rdp-desktop-image'))),
      );
      for (final expected in [true, false]) {
        await tester.pump(const Duration(milliseconds: 150));
        final panel = tester.widget<RdpDesktopPanel>(_panel(desktop));
        final canType =
            panel.windowFocused &&
            (tester.binding.lifecycleState ?? AppLifecycleState.resumed) ==
                AppLifecycleState.resumed;
        debugPrint(
          'full=${panel.fullscreen} focused=${panel.windowFocused} lifecycle=${tester.binding.lifecycleState}',
        );
        if (!canType) {
          // A locked console may create a Space but cannot grant keyboard
          // focus. A synthetic key must not be routed to an unfocused desktop.
          final before = desktop.keys.length;
          await tester.sendKeyEvent(LogicalKeyboardKey.keyQ);
          await tester.pump();
          expect(desktop.keys, hasLength(before));
          debugPrint(
            'Desktop has no OS keyboard focus, using toolbar for full screen = $expected',
          );
          await tester.tap(
            find.byKey(
              ValueKey(
                expected ? 'rdp-enter-fullscreen' : 'rdp-exit-fullscreen',
              ),
            ),
          );
          await _waitForWindow(tester, window, expected);
          continue;
        }
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await _waitForWindow(tester, window, expected);
      }
      expect(tester.state(find.byType(RdpDesktopPanel)), same(state));
      expect(desktop.keys.where((k) => k.$1 == 0x1c), isEmpty);
      expect(desktop.closes, 0);
      const channel = MethodChannel('pagashell/desktopWindows');
      Future<bool?> action(int id, String method) =>
          channel.invokeMethod<bool>(method, {'viewId': id});
      await tester.tap(find.byKey(const ValueKey('rdp-enter-fullscreen')));
      await _waitForWindow(tester, window, true);
      final rdpId = View.of(tester.element(_panel(desktop))).viewId;
      await tester.tap(find.byKey(const ValueKey('rdp-show-main')));
      await tester.pump(const Duration(milliseconds: 850));
      expect(window.isVisible, isTrue);
      expect(await action(rdpId, 'isFullscreen'), isTrue);
      expect(
        tester.widget<RdpDesktopPanel>(_panel(desktop)).windowFocused,
        isFalse,
      );

      final vnc = FakeVncSession();
      vnc.output.onListen = () => vnc.output.add(_frame(1024, 768));
      sessions.sessions.add(
        Session(
          id: 'desktop-vnc',
          host: const Host(
            id: 'vnc',
            name: 'VNC display test',
            hostname: 'display.test',
            serviceType: ServiceType.vnc,
            port: 5900,
          ),
          kind: SessionKind.remoteDesktop,
          phase: SessionPhase.ready,
          desktopSession: vnc,
        ),
      );
      sessions.activate('desktop-vnc');
      await _waitForWindow(tester, window, false, session: vnc);
      final vncState = tester.state(_panel(vnc));
      await tester.tap(find.byKey(const ValueKey('rdp-enter-fullscreen')));
      await _waitForWindow(tester, window, true, session: vnc);
      final vncId = View.of(tester.element(_panel(vnc))).viewId;
      expect(vncId, isNot(rdpId));
      expect(ui.PlatformDispatcher.instance.views, hasLength(3));
      expect(await action(rdpId, 'isFullscreen'), isTrue);
      expect(await action(vncId, 'isFullscreen'), isTrue);
      expect(tester.state(_panel(desktop)), same(state));
      expect(tester.state(_panel(vnc)), same(vncState));
      expect(
        find.byKey(const ValueKey('desktop-fullscreen-desktop-vnc')),
        findsOneWidget,
      );
      final target = sessions.sessionById('desktop-vnc')!;
      final observer = (mcp: true, identity: 42);
      final pending = tools.call(
        DesktopTool.screenshot,
        {'session_id': target.id, 'purpose': 'Verify VNC view'},
        target: target,
        caller: observer,
        canControl: false,
        valid: () => true,
      );
      await tester.pumpAndSettle();
      final observe = find.byKey(const ValueKey('desktop-control-observe'));
      expect(View.of(tester.element(observe)).viewId, vncId);
      expect(find.byKey(const ValueKey('desktop-control-ask')), findsNothing);
      expect(find.byKey(const ValueKey('desktop-control-allow')), findsNothing);
      await tester.tap(observe);
      final shot = await pending;
      expect(shot.isError, isFalse, reason: shot.data.toString());
      expect(shot.image, startsWith('iVBORw0KGgo'));
      expect(shot.data['access'], 'observe');
      expect(shot.data['desktop_width'], 1024);
      expect(shot.data['desktop_height'], 768);
      final token = shot.data['frame_id']! as String;
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(
          of: _panel(vnc),
          matching: find.byKey(const ValueKey('rdp-show-main')),
        ),
      );
      await tester.pump(const Duration(milliseconds: 850));
      expect(tools.mayShare(observer, target, token), isTrue);
      expect(tools.mayShare(caller, target, token), isFalse);
      final stop = find.byKey(const ValueKey('desktop-tab-stop'));
      expect(
        View.of(tester.element(stop)).viewId,
        ui.PlatformDispatcher.instance.implicitView!.viewId,
      );
      await _capture(tester, 'shared-fullscreen');
      await tester.tap(stop);
      await tester.pumpAndSettle();
      expect(tools.mayShare(observer, target, token), isFalse);
      expect(find.byKey(const ValueKey('desktop-control-stop')), findsNothing);
      expect(await action(vncId, 'isFullscreen'), isTrue);
      expect(await action(vncId, 'activate'), isTrue);
      await tester.pump(const Duration(milliseconds: 850));
      expect(await action(vncId, 'requestClose'), isTrue);
      for (var attempt = 0; attempt < 100 && vnc.closes == 0; attempt++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.pumpAndSettle();
      expect(window.isVisible, isTrue);
      expect(window.isFullScreen, isFalse);
      expect(vnc.closes, 1);
      expect(desktop.closes, 0);
      expect(sessions.sessions.single.id, 'desktop-fixture');
      expect(await action(rdpId, 'isFullscreen'), isTrue);
      await tester.tap(find.byKey(const ValueKey('desktop-show-window')));
      await tester.pump(const Duration(milliseconds: 850));
      expect(await action(rdpId, 'requestClose'), isTrue);
      for (var attempt = 0; attempt < 100 && desktop.closes == 0; attempt++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await tester.pumpAndSettle();
      expect(desktop.closes, 1);
      expect(sessions.sessions, isEmpty);
      expect(ui.PlatformDispatcher.instance.views, hasLength(1));
      expect(tester.takeException(), isNull);
    } finally {
      await sessions?.closeAll();
      window.isFullScreen = originalFullscreen;
      await tester.pumpAndSettle();
      if (!originalFullscreen) window.setSize(originalSize.toNative(), false);
      await tester.pumpWidget(const SizedBox.shrink());
      Get.reset();
    }
  }, skip: !(Platform.isMacOS || Platform.isWindows || Platform.isLinux));
}
