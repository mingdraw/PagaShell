import 'dart:async';
import 'dart:io' show Platform;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart' show PointerScrollEvent;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/domain/rdp/rdp_engine.dart';
import 'package:pagashell/domain/rdp/rdp_network_stats.dart';
import 'package:pagashell/presentation/rdp/rdp_desktop_panel.dart';
import 'package:pagashell/presentation/rdp/rdp_surface.dart';
import 'package:pagashell/presentation/shell/workspace_visibility.dart';

import 'support/fake_rdp_engine.dart';
import 'support/fake_vnc_engine.dart';
import 'support/shadcn_test_app.dart';

class _TrackedSession extends FakeVncSession
    implements RdpFrameVisibilitySession {
  _TrackedSession() {
    updates = StreamController<RdpFrame>(
      onPause: () => pauses++,
      onResume: () => resumes++,
    );
  }
  late final StreamController<RdpFrame> updates;
  int pauses = 0;
  int resumes = 0;
  final visibility = <bool>[];
  @override
  void setFramesVisible(bool visible) => visibility.add(visible);
  @override
  Stream<RdpFrame> get frames => updates.stream;
  @override
  Future<void> close() async {
    unawaited(updates.close());
    await super.close();
  }
}

class _PresentationLifecycleSession extends FakeVncSession
    implements RdpPresentationSession {
  _PresentationLifecycleSession() {
    updates = StreamController<RdpFrame>.broadcast(
      onListen: () => frameListeners++,
      onCancel: () async {
        frameListeners--;
        stopCalls++;
        await onStopFrames?.call();
      },
    );
    stats = StreamController<RdpNetworkStats>.broadcast(
      onListen: () => networkListeners++,
      onCancel: () => networkListeners--,
    );
  }

  late final StreamController<RdpFrame> updates;
  late final StreamController<RdpNetworkStats> stats;
  int frameListeners = 0;
  int networkListeners = 0;
  int stopCalls = 0;
  int suspendCalls = 0;
  int resumeCalls = 0;
  Future<void> Function()? onStopFrames;
  Future<void> Function()? onSuspend;
  Future<void> Function()? onResume;

  @override
  Stream<RdpFrame> get frames => updates.stream;

  @override
  Stream<RdpNetworkStats> get networkStats => stats.stream;

  @override
  Future<void> suspendPresentation() {
    suspendCalls++;
    return onSuspend?.call() ?? Future<void>.value();
  }

  @override
  Future<void> resumePresentation() {
    resumeCalls++;
    return onResume?.call() ?? Future<void>.value();
  }

  @override
  Future<void> close() async {
    unawaited(updates.close());
    unawaited(stats.close());
    await super.close();
  }
}

void main() {
  tearDown(Get.reset);

  Future<void> waitForUpdate(WidgetTester tester, bool Function() ready) async {
    final elapsed = Stopwatch()..start();
    await tester.pump();
    while (!ready() && elapsed.elapsed < const Duration(seconds: 3)) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }
    expect(ready(), isTrue, reason: 'Desktop update did not finish');
  }

  final desktopImage = find.byKey(const ValueKey('rdp-desktop-image'));
  final cursorImage = find.byKey(const ValueKey('rdp-cursor-image'));

  RdpSurface current(WidgetTester tester) =>
      (tester
                  .widget<CustomPaint>(
                    find.byKey(const ValueKey('rdp-desktop-image')),
                  )
                  .painter!
              as RdpSurfacePainter)
          .surface;

  bool hasDesktopImage(WidgetTester tester) =>
      desktopImage.evaluate().isNotEmpty && current(tester).hasImage;

  testWidgets('Windows 纹理元数据切换视口，完整像素帧可切回图集', (tester) async {
    final session = FakeRdpSession();
    final errors = <String>[];
    await tester.pumpWidget(
      ShadcnTestApp(
        home: RdpDesktopPanel(
          session: session,
          active: true,
          onError: errors.add,
        ),
      ),
    );
    session.output.add(
      RdpFrame(
        width: 4,
        height: 3,
        rgba: Uint8List(0),
        patchWidth: 0,
        patchHeight: 0,
        textureId: 123,
      ),
    );
    await tester.pump();
    expect(tester.widget<Texture>(find.byType(Texture)).textureId, 123);
    expect(find.byKey(const ValueKey('rdp-desktop-image')), findsNothing);

    session.output.add(
      RdpFrame(
        width: 4,
        height: 3,
        rgba: Uint8List.fromList(List.filled(4 * 3 * 4, 255)),
      ),
    );
    await waitForUpdate(tester, () => hasDesktopImage(tester));
    expect(find.byType(Texture), findsNothing);
    expect(current(tester).hasImage, isTrue);
    expect(errors, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    await session.close();
  });

  testWidgets('窗口失焦期间局部像素更新保留其余画面，重新聚焦后可完整替换', (tester) async {
    final session = FakeRdpSession();
    addTearDown(() {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    });
    final errors = <String>[];
    await tester.pumpWidget(
      ShadcnTestApp(
        home: RdpDesktopPanel(
          session: session,
          active: true,
          onError: errors.add,
        ),
      ),
    );
    session.output.add(
      RdpFrame(
        width: 4,
        height: 3,
        rgba: Uint8List.fromList(List.filled(4 * 3 * 4, 255)),
      ),
    );
    await waitForUpdate(tester, () => hasDesktopImage(tester));
    final beforePatch = current(tester).generation;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(hasDesktopImage(tester), isTrue);
    expect(current(tester).generation, beforePatch);
    session.output.add(
      RdpFrame(
        width: 4,
        height: 3,
        x: 2,
        y: 1,
        patchWidth: 1,
        patchHeight: 1,
        rgba: Uint8List.fromList([255, 0, 0, 255]),
      ),
    );
    await waitForUpdate(tester, () => current(tester).generation > beforePatch);
    expect(hasDesktopImage(tester), isTrue);
    final data = await tester.runAsync(() async {
      final surface = current(tester);
      final recorder = ui.PictureRecorder();
      surface.paint(ui.Canvas(recorder));
      final picture = recorder.endRecording();
      final image = await picture.toImage(surface.width, surface.height);
      try {
        return await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      } finally {
        image.dispose();
        picture.dispose();
      }
    });
    final bytes = data!.buffer.asUint8List();
    expect(bytes.sublist((1 * 4 + 2) * 4, (1 * 4 + 3) * 4), [255, 0, 0, 255]);
    expect(bytes.sublist(0, 4), [255, 255, 255, 255]);
    expect(bytes.sublist(bytes.length - 4), [255, 255, 255, 255]);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(hasDesktopImage(tester), isTrue);
    session.output.add(
      RdpFrame(
        width: 6,
        height: 2,
        rgba: Uint8List.fromList(List.filled(6 * 2 * 4, 255)),
      ),
    );
    await waitForUpdate(tester, () => current(tester).width == 6);
    expect(current(tester).width, 6);
    expect(current(tester).height, 2);
    expect(errors, isEmpty);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await session.close();
  });

  testWidgets('光标形状单独更新，移动鼠标不重新解码桌面', (tester) async {
    const channel = MethodChannel('pagashell/rdpCursor');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (_) async => null);
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final session = FakeVncSession();
    final errors = <String>[];
    await tester.pumpWidget(
      ShadcnTestApp(
        home: RdpDesktopPanel(
          session: session,
          active: true,
          onError: errors.add,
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
    await waitForUpdate(tester, () => hasDesktopImage(tester));
    final generation = current(tester).generation;
    final canvas = find.byKey(const ValueKey('rdp-desktop-image'));
    final viewport = tester.widget<CustomPaint>(canvas);
    session.output.add(
      RdpFrame(
        width: 64,
        height: 32,
        patchWidth: 0,
        patchHeight: 0,
        rgba: Uint8List(0),
        cursor: RdpCursor(
          kind: RdpCursorKind.bitmap,
          width: 2,
          height: 2,
          hotspotX: 1,
          hotspotY: 1,
          rgba: Uint8List.fromList(List.filled(16, 255)),
        ),
      ),
    );
    final mouse = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
    final center = tester.getCenter(
      find.byKey(const ValueKey('rdp-desktop-image')),
    );
    await mouse.addPointer(location: center);
    await waitForUpdate(tester, () => cursorImage.evaluate().isNotEmpty);
    expect(tester.widget<CustomPaint>(canvas), same(viewport));
    final oldPosition = tester.getTopLeft(
      find.byKey(const ValueKey('rdp-cursor-image')),
    );
    await mouse.moveTo(center + const Offset(20, 10));
    await tester.pump(const Duration(milliseconds: 16));
    expect(
      tester.getTopLeft(find.byKey(const ValueKey('rdp-cursor-image'))),
      oldPosition + const Offset(20, 10),
    );
    expect(current(tester).generation, generation);
    expect(errors, isEmpty);
    await mouse.removePointer();
    await tester.pumpWidget(const SizedBox.shrink());
    await session.close();
  });

  for (final vnc in [false, true]) {
    Future<FakeRdpSession> showDesktop(WidgetTester tester) async {
      final session = vnc ? FakeVncSession() : FakeRdpSession();
      addTearDown(session.close);
      await tester.pumpWidget(
        ShadcnTestApp(
          home: RdpDesktopPanel(session: session, active: true, onError: fail),
        ),
      );
      session.output.add(
        RdpFrame(
          width: 800,
          height: 600,
          rgba: Uint8List(0),
          patchWidth: 0,
          patchHeight: 0,
          textureId: 123,
        ),
      );
      await tester.pump();
      return session;
    }

    testWidgets('${vnc ? 'VNC' : 'RDP'} 切到其他应用时释放键鼠并保留可见窗口的纹理和帧流', (
      tester,
    ) async {
      final session = await showDesktop(tester);
      final texture = find.byType(Texture);
      final mouse = await tester.startGesture(
        tester.getCenter(texture),
        kind: ui.PointerDeviceKind.mouse,
      );
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      addTearDown(() {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
      });
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(session.pointers.last.$3, 0x1000);
      if (session is FakeVncSession) {
        expect(session.symbols.last, (0xffe3, false));
      } else {
        expect(session.keys.last, (0x1d, false, false));
      }
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
      await mouse.up();
      await mouse.moveTo(tester.getCenter(texture) + const Offset(10, 0));
      await tester.pump();
      if (session is FakeVncSession) {
        expect(session.symbols, [(0xffe3, true), (0xffe3, false)]);
      } else {
        expect(session.keys, [(0x1d, true, false), (0x1d, false, false)]);
      }
      expect(session.pointers.map((p) => p.$3), [0x9000, 0x1000]);
      expect(session.output.hasListener, isTrue);
      expect(tester.widget<Texture>(texture).textureId, 123);
      // A remote resize must arrive without first refocusing the window.
      session.output.add(
        RdpFrame(
          width: 960,
          height: 540,
          rgba: Uint8List(0),
          patchWidth: 0,
          patchHeight: 0,
          textureId: 123,
        ),
      );
      await waitForUpdate(
        tester,
        () => tester.getSize(texture) == const Size(960, 540),
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(tester.widget<Texture>(texture).textureId, 123);
      expect(session.closes, 0);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('${vnc ? 'VNC' : 'RDP'} 首次移动立即发送，连续移动限频并在点击前发出末次位置', (
      tester,
    ) async {
      final session = await showDesktop(tester);
      final interval = Duration(milliseconds: vnc ? 16 : 8);
      final mouse = await tester.createGesture(
        kind: ui.PointerDeviceKind.mouse,
      );
      final center = tester.getCenter(find.byType(Texture));
      await mouse.addPointer(location: center);
      await tester.pump(interval);
      session.pointers.clear();
      await mouse.moveTo(center + const Offset(10, 0));
      await tester.pump();
      expect(session.pointers.map((p) => p.$3), [0x0800]);
      await mouse.moveTo(center + const Offset(20, 0));
      final latest = center + const Offset(30, 0);
      await mouse.moveTo(latest);
      const tick = Duration(milliseconds: 1);
      await tester.pump(interval - tick);
      expect(session.pointers, hasLength(1));
      await tester.pump(tick);
      expect(session.pointers, hasLength(2));
      final box = tester.renderObject<RenderBox>(find.byType(Texture));
      expect(session.pointers.last.$1, box.globalToLocal(latest).dx.round());
      final end = center + const Offset(40, 0);
      await mouse.moveTo(end);
      await mouse.down(end);
      await mouse.up();
      await tester.pump(interval * 2);
      expect(session.pointers.map((p) => p.$3), [
        0x0800,
        0x0800,
        0x0800,
        0x9000,
        0x1000,
      ]);
      expect(session.pointers[2].$1, session.pointers.last.$1);
      await mouse.removePointer();
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('${vnc ? 'VNC' : 'RDP'} 滚轮首格立即发送，后续合并并按协议拆分', (tester) async {
      final session = await showDesktop(tester);
      final center = tester.getCenter(find.byType(Texture));
      void scroll(double x, double y) => tester.binding.handlePointerEvent(
        PointerScrollEvent(position: center, scrollDelta: Offset(x, y)),
      );
      Iterable<(int, int)> sent() =>
          session.pointers.where((p) => p.$4 != 0).map((p) => (p.$3, p.$4));
      scroll(0, -120);
      await tester.pump();
      expect(sent(), [(0x0200, 120)]);
      for (var i = 0; i < 3; i++) {
        scroll(0, 120);
      }
      await tester.pump(const Duration(milliseconds: 15));
      expect(sent(), hasLength(1));
      await tester.pump(const Duration(milliseconds: 1));
      expect(
        sent().skip(1),
        vnc ? [(0x0300, 360)] : [(0x0300, 255), (0x0300, 105)],
      );
      await tester.pump(const Duration(milliseconds: 16));
      session.pointers.clear();
      scroll(-1080, 0);
      await tester.pump();
      expect(
        sent(),
        vnc
            ? [(0x0400, 960), (0x0400, 120)]
            : [for (var i = 0; i < 4; i++) (0x0400, 255), (0x0400, 60)],
      );
      await tester.pump(const Duration(milliseconds: 16));
      session.pointers.clear();
      scroll(0.25, 0.5);
      scroll(0.25, 0.5);
      await tester.pump();
      expect(sent(), isEmpty);
      await tester.pump(const Duration(milliseconds: 16));
      expect(sent(), [(0x0300, 1), (0x0500, 1)]);
      await tester.tapAt(center);
      await tester.pump(const Duration(milliseconds: 32));
      expect(sent(), hasLength(2));
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets('待发送鼠标移动被切换标签取消后，返回标签仍继续发送移动', (tester) async {
    final session = FakeRdpSession();
    final errors = <String>[];
    Widget panel(bool active) => ShadcnTestApp(
      home: RdpDesktopPanel(
        session: session,
        active: active,
        onError: errors.add,
      ),
    );
    await tester.pumpWidget(panel(true));
    session.output.add(
      RdpFrame(
        width: 64,
        height: 32,
        rgba: Uint8List.fromList(List.filled(64 * 32 * 4, 255)),
      ),
    );
    await waitForUpdate(tester, () => hasDesktopImage(tester));
    final mouse = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
    final center = tester.getCenter(
      find.byKey(const ValueKey('rdp-desktop-image')),
    );
    await mouse.addPointer(location: center);
    await mouse.moveTo(center + const Offset(10, 0));
    await mouse.moveTo(center + const Offset(15, 0));
    await tester.pumpWidget(panel(false));
    session.pointers.clear();
    await tester.pump(const Duration(milliseconds: 20));
    expect(session.pointers, isEmpty);
    await tester.pumpWidget(panel(true));
    session.pointers.clear();
    await mouse.moveTo(center + const Offset(20, 0));
    await tester.pump(const Duration(milliseconds: 20));
    expect(session.pointers.where((p) => p.$3 == 0x0800), hasLength(1));
    expect(errors, isEmpty);
    await mouse.removePointer();
    await tester.pumpWidget(const SizedBox.shrink());
    await session.close();
  });

  testWidgets('后台桌面暂停帧订阅，恢复激活后继续处理', (tester) async {
    final session = _TrackedSession();
    final errors = <String>[];
    Widget panel(bool active) => ShadcnTestApp(
      home: RdpDesktopPanel(
        session: session,
        active: active,
        onError: errors.add,
      ),
    );
    await tester.pumpWidget(panel(false));
    await tester.pump();
    expect(session.pauses, 1);
    await tester.pumpWidget(panel(true));
    await tester.pump();
    expect(session.resumes, 1);
    session.updates.add(
      RdpFrame(
        width: 4,
        height: 3,
        rgba: Uint8List.fromList(List.filled(48, 255)),
      ),
    );
    await waitForUpdate(tester, () => hasDesktopImage(tester));
    expect(current(tester).width, 4);
    final pauses = session.pauses;
    await tester.pumpWidget(panel(false));
    await tester.pump();
    expect(session.pauses, pauses + 1);
    expect(session.visibility, [false, true, false]);
    expect(errors, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
    await session.close();
  });

  testWidgets('Windows VNC 位图光标优先使用原生硬件光标', (tester) async {
    const channel = MethodChannel('pagashell/rdpCursor');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final calls = <(String, Object?)>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add((call.method, call.arguments));
      if (call.method == 'create') return 7;
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final session = FakeVncSession();
    final errors = <String>[];
    await tester.pumpWidget(
      ShadcnTestApp(
        home: RdpDesktopPanel(
          session: session,
          active: true,
          onError: errors.add,
        ),
      ),
    );
    session.output.add(
      RdpFrame(
        width: 64,
        height: 32,
        rgba: Uint8List.fromList(List.filled(64 * 32 * 4, 255)),
        cursor: RdpCursor(
          kind: RdpCursorKind.bitmap,
          width: 2,
          height: 2,
          hotspotX: 1,
          hotspotY: 1,
          rgba: Uint8List.fromList(List.filled(16, 255)),
        ),
      ),
    );
    await waitForUpdate(tester, () => hasDesktopImage(tester));
    final mouse = await tester.createGesture(kind: ui.PointerDeviceKind.mouse);
    final center = tester.getCenter(
      find.byKey(const ValueKey('rdp-desktop-image')),
    );
    await mouse.addPointer(location: center);
    await waitForUpdate(
      tester,
      () => calls.any((call) => call.$1 == 'activate' && call.$2 == 7),
    );
    expect(find.byKey(const ValueKey('rdp-cursor-image')), findsNothing);
    expect(calls.where((c) => c.$1 == 'create'), hasLength(1));
    expect(calls.where((c) => c.$1 == 'activate' && c.$2 == 7), hasLength(1));
    expect(errors, isEmpty);
    await mouse.removePointer();
    await tester.pumpWidget(const SizedBox.shrink());
    await session.close();
  }, skip: !Platform.isWindows);

  testWidgets('窗口仅失焦时不重建呈现，隐藏后重新可见时无需等到聚焦', (tester) async {
    final session = _PresentationLifecycleSession();
    addTearDown(session.close);
    final visible = ValueNotifier<bool>(true);
    addTearDown(visible.dispose);
    addTearDown(() {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    });
    await tester.pumpWidget(
      ShadcnTestApp(
        home: WorkspaceVisibility(
          notifier: visible,
          child: RdpDesktopPanel(session: session, active: true, onError: fail),
        ),
      ),
    );
    Future<void> lifecycle(AppLifecycleState state) async {
      tester.binding.handleAppLifecycleStateChanged(state);
      await tester.pump();
    }

    for (var i = 0; i < 3; i++) {
      await lifecycle(AppLifecycleState.inactive);
      expect(session.frameListeners, 1);
      expect(session.networkListeners, 1);
      await lifecycle(AppLifecycleState.resumed);
    }
    expect(session.stopCalls, 0);
    expect(session.suspendCalls, 0);
    expect(session.resumeCalls, 0);

    await lifecycle(AppLifecycleState.inactive);
    await lifecycle(AppLifecycleState.hidden);
    await waitForUpdate(tester, () => session.suspendCalls == 1);
    expect(session.frameListeners, 0);
    expect(session.networkListeners, 0);
    visible.value = false;
    await lifecycle(AppLifecycleState.inactive);
    expect(session.resumeCalls, 0);
    visible.value = true;
    await waitForUpdate(tester, () => session.frameListeners == 1);
    expect(session.resumeCalls, 1);
    await lifecycle(AppLifecycleState.resumed);
    expect(session.resumeCalls, 1);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('释放面板时正在挂起或恢复呈现不崩溃且不泄漏订阅', (tester) async {
    final visible = ValueNotifier<bool>(true);
    addTearDown(visible.dispose);
    final stopCompleter = Completer<void>();
    final suspendSession = _PresentationLifecycleSession()
      ..onStopFrames = () => stopCompleter.future;
    final suspendErrors = <String>[];
    await tester.pumpWidget(
      ShadcnTestApp(
        home: WorkspaceVisibility(
          notifier: visible,
          child: RdpDesktopPanel(
            session: suspendSession,
            active: true,
            onError: suspendErrors.add,
          ),
        ),
      ),
    );
    await tester.pump();
    expect(suspendSession.frameListeners, 1);
    expect(suspendSession.networkListeners, 1);

    Future<void> flushAsync() async {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump();
    }

    visible.value = false;
    await waitForUpdate(tester, () => suspendSession.stopCalls == 1);
    await tester.pumpWidget(const SizedBox.shrink());
    stopCompleter.complete();
    await flushAsync();
    expect(suspendSession.suspendCalls, 0);
    expect(tester.takeException(), isNull);
    expect(suspendErrors, isEmpty);
    await suspendSession.close();

    visible.value = true;
    final resumeCompleter = Completer<void>();
    final resumeSession = _PresentationLifecycleSession()
      ..onResume = () => resumeCompleter.future;
    final resumeErrors = <String>[];
    await tester.pumpWidget(
      ShadcnTestApp(
        home: WorkspaceVisibility(
          notifier: visible,
          child: RdpDesktopPanel(
            session: resumeSession,
            active: true,
            onError: resumeErrors.add,
          ),
        ),
      ),
    );
    await tester.pump();
    expect(resumeSession.frameListeners, 1);
    expect(resumeSession.networkListeners, 1);

    visible.value = false;
    await waitForUpdate(tester, () => resumeSession.suspendCalls == 1);
    await flushAsync();
    expect(resumeSession.frameListeners, 0);
    expect(resumeSession.networkListeners, 0);

    visible.value = true;
    await waitForUpdate(tester, () => resumeSession.resumeCalls == 1);
    await tester.pumpWidget(const SizedBox.shrink());
    resumeCompleter.complete();
    await flushAsync();
    expect(resumeSession.frameListeners, 0);
    expect(resumeSession.networkListeners, 0);
    expect(tester.takeException(), isNull);
    expect(resumeErrors, isEmpty);
    await resumeSession.close();
  });

  testWidgets('可见性切换挂起呈现异常由错误回调处理，不留下未捕获异常', (tester) async {
    final visible = ValueNotifier<bool>(true);
    addTearDown(visible.dispose);
    final session = _PresentationLifecycleSession()
      ..onSuspend = () async => throw StateError('suspend failed');
    final errors = <String>[];
    await tester.pumpWidget(
      ShadcnTestApp(
        home: WorkspaceVisibility(
          notifier: visible,
          child: RdpDesktopPanel(
            session: session,
            active: true,
            onError: errors.add,
          ),
        ),
      ),
    );
    await tester.pump();

    visible.value = false;
    await waitForUpdate(tester, () => errors.isNotEmpty);
    expect(session.suspendCalls, 1);
    expect(errors, ['远程桌面已断开，请重新连接']);
    expect(tester.takeException(), isNull);

    visible.value = true;
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 10)),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await session.close();
  });
}
