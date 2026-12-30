import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/widgets.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart'
    show AnyhowException;
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart' show RxBool;
import 'package:integration_test/integration_test.dart';
import 'package:pagashell/application/rdp/desktop_tools.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/rdp/rdp_engine.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/domain/vnc/vnc_engine.dart';
import 'package:pagashell/infrastructure/ssh/rust_ssh_engine.dart';
import 'package:pagashell/infrastructure/window/native_app_window.dart';
import 'package:pagashell/presentation/rdp/desktop_capture.dart';
import 'package:pagashell/presentation/rdp/rdp_surface.dart';
import 'package:pagashell/presentation/rdp/rdp_window_platform.dart';
import 'package:pagashell/src/rust/api/desktop.dart' as rdp;
import 'package:pagashell/src/rust/frb_generated.dart';

import '../test/support/desktop_fixture.dart';

/// Runs the real Dart → FRB → Rust → TCP path without saved user data.
/// flutter test integration_test/vnc_connection_test.dart -d macos
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(RustLib.init);

  test('原生 RDP：帧长轮询的会话错误通过桥接返回', () async {
    await expectLater(
      rdp.desktopFrame(sessionId: 0, afterSequence: 0),
      throwsA(
        isA<AnyhowException>().having(
          (error) => error.message,
          'message',
          contains('RDP 会话已关闭'),
        ),
      ),
    );
  });

  testWidgets('原生 VNC 首帧、音频开关、局部更新、键鼠及断开', (tester) async {
    // Only the mock RFB peer supplies input for this test. LiveTest's
    // physical mouse inspector looks up a RenderView even for the final
    // AppKit exit packet dispatched after removing the secondary view.
    final live = tester.binding as LiveTestWidgetsFlutterBinding;
    final inspector = live.deviceEventDispatcher;
    live.deviceEventDispatcher = null;
    addTearDown(() => live.deviceEventDispatcher = inspector);
    const width = 1280;
    const height = 800;
    final textureSetting =
        Platform.environment['PAGASHELL_RDP_TEXTURE'] ??
        const String.fromEnvironment('PAGASHELL_RDP_TEXTURE');
    final expectTexture = textureSetting != '0' && textureSetting != 'false';
    final checkTexture =
        (Platform.isWindows || Platform.isMacOS) && expectTexture;
    final textureKey = GlobalKey();
    final listener = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    Socket? peer;
    VncEngineSession? desktop;
    StreamIterator<RdpFrame>? frames;
    final inputReceived = Completer<List<List<int>>>();
    final disconnected = Completer<void>();
    final prefetched = Completer<void>();
    final audioStopped = Completer<void>();
    final audioResumed = Completer<void>();
    const audioStart = [255, 1, 0, 2, 3, 2, 0, 0, 187, 128, 255, 1, 0, 0];
    var incrementalRequests = 0;
    final worker = () async {
      peer = await listener.first;
      final reader = _SocketReader(peer!);
      try {
        peer!.add(ascii.encode('RFB 003.008\n'));
        expect(ascii.decode(await reader.read(12)), 'RFB 003.008\n');
        peer!.add([1, 2]); // One security type: standard VNC password.
        expect(await reader.read(1), [2]);
        peer!.add(List<int>.generate(16, (index) => index));
        // Independently calculated DES fixture for password "secret".
        expect(await reader.read(16), [
          0xee,
          0x22,
          0x53,
          0x9f,
          0x33,
          0xa5,
          0x98,
          0x3e,
          0xc1,
          0x2f,
          0x9c,
          0x2e,
          0xdb,
          0xc9,
          0x95,
          0xdd,
        ]);
        peer!.add([0, 0, 0, 0]); // Authentication accepted.
        expect(await reader.read(1), [1]); // Shared desktop.
        peer!.add([
          width >> 8, width & 255, height >> 8, height & 255,
          32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0,
          0, 0, 0, 4, 116, 101, 115, 116, // Desktop name "test".
        ]);
        expect(await reader.read(2), [2, 0]); // SetEncodings.
        final count = ByteData.sublistView(await reader.read(2)).getUint16(0);
        final encodings = ByteData.sublistView(await reader.read(count * 4));
        expect([
          for (var i = 0; i < count; i++) encodings.getInt32(i * 4),
        ], containsAll([-259, -239]));
        expect((await reader.read(10)).sublist(0, 2), [3, 0]);
        peer!.add([
          0, 0, 0, 1, // QEMU Audio capability acknowledgment.
          0, 0, 0, 0, width >> 8, width & 255, height >> 8, height & 255,
          255, 255, 254, 253,
        ]);
        expect(await reader.read(audioStart.length), audioStart);
        peer!.add([
          255, 1, 0, 1, // Begin, one block of silence, End.
          255, 1, 0, 2, 0, 0, 15, 0, ...Uint8List(3840),
          255, 1, 0, 0,
        ]);
        peer!.add([
          0, 0, 0, 1, // FramebufferUpdate: one Raw rectangle.
          0, 0, 0, 0, width >> 8, width & 255, height >> 8, height & 255,
          0, 0, 0, 0,
        ]);
        final pixels = Uint8List(width * height * 4);
        pixels[2] = 255;
        pixels[5] = 255;
        pixels[pixels.length - 4] = 255;
        peer!.add(pixels);
        final inputs = <List<int>>[];
        while (true) {
          final kind = (await reader.read(1)).single;
          if (kind == 255) {
            if (!audioStopped.isCompleted) {
              expect(await reader.read(3), [1, 0, 1]);
              audioStopped.complete();
            } else {
              expect(
                await reader.read(audioStart.length - 1),
                audioStart.sublist(1),
              );
              audioResumed.complete();
            }
            continue;
          }
          final length = switch (kind) {
            3 => 9, // FramebufferUpdateRequest.
            4 => 7, // KeyEvent.
            5 => 5, // PointerEvent.
            _ => throw StateError('Unexpected RFB message $kind'),
          };
          final body = await reader.read(length);
          if (kind == 3) {
            // The socket can receive a prefetch during an asynchronous pump.
            expectSync(body.first, 1); // Incremental request.
            incrementalRequests++;
            if (!prefetched.isCompleted) prefetched.complete();
          } else {
            inputs.add([kind, ...body]);
            if (inputs.length == 46 && !inputReceived.isCompleted) {
              inputReceived.complete(inputs.toList());
            }
          }
        }
      } on _PeerClosed {
        if (!inputReceived.isCompleted) {
          inputReceived.complete(const []);
        }
        disconnected.complete();
      } finally {
        await reader.cancel();
      }
    }();
    try {
      desktop =
          await const RustVncEngine()
                  .connectDesktop(
                    Host(
                      id: 'vnc-native-test',
                      name: 'Disposable VNC',
                      hostname: '127.0.0.1',
                      username: '',
                      port: listener.port,
                      serviceType: ServiceType.vnc,
                    ),
                    const SshCredentials.password('secret'),
                    verifyHostKey: (_) async =>
                        throw StateError('Direct VNC has no host key'),
                  )
                  .timeout(const Duration(seconds: 15))
              as VncEngineSession;
      frames = StreamIterator(desktop.frames);
      expect(
        await frames.moveNext().timeout(const Duration(seconds: 5)),
        isTrue,
      );
      final frame = frames.current;
      expect((frame.width, frame.height), (width, height));
      expect(frame.tiles, isEmpty);
      if (expectTexture) {
        expect(frame.textureId, isNotNull);
        expect(frame.rgba, isEmpty);
        expect((frame.patchWidth, frame.patchHeight), (0, 0));
        if (checkTexture) {
          // Crop two pixels from the real external texture at its source scale.
          // A registered texture may still be black if ANGLE rejects the handle.
          await tester.pumpWidget(
            Center(
              child: RepaintBoundary(
                key: textureKey,
                child: SizedBox(
                  width: 2,
                  height: 1,
                  child: ClipRect(
                    child: OverflowBox(
                      alignment: Alignment.topLeft,
                      minWidth: width.toDouble(),
                      maxWidth: width.toDouble(),
                      minHeight: height.toDouble(),
                      maxHeight: height.toDouble(),
                      child: Texture(
                        textureId: frame.textureId!,
                        filterQuality: ui.FilterQuality.none,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
          await _expectTexturePixels(tester, textureKey, [
            255,
            0,
            0,
            255,
            0,
            255,
            0,
            255,
          ]);
        }
      } else {
        expect(frame.textureId, isNull);
        expect(frame.rgba.length, width * height * 4);
        expect(frame.rgba.sublist(0, 8), [255, 0, 0, 255, 0, 255, 0, 255]);
      }
      // Read the already delivered desktop without requesting another frame.
      final surface = RdpSurface();
      addTearDown(surface.dispose);
      await surface.apply(frame);
      await _checkCapture(surface, [255, 0, 0, 255, 0, 255, 0, 255]);
      // VNC can request the next update before the viewer releases its frame.
      await prefetched.future.timeout(const Duration(seconds: 5));
      final audio = desktop as RdpAudioSession;
      expect(audio.audioMode, DesktopAudioMode.playing);
      await audio.setAudioPlayback(false);
      await audioStopped.future.timeout(const Duration(seconds: 5));
      expect(audio.audioMode, DesktopAudioMode.disabled);
      final visibility = desktop as RdpFrameVisibilitySession;
      visibility.setFramesVisible(false);
      await audio.setAudioPlayback(true);
      await audioResumed.future.timeout(const Duration(seconds: 5));
      expect(audio.audioMode, DesktopAudioMode.playing);
      final nextFrame = frames.moveNext();
      peer!.add([
        0, 0, 0, 1, // Raw rectangle at (0, 0), 1 × 1 pixel.
        0, 0, 0, 0, 0, 1, 0, 1, 0, 0, 0, 0,
        56, 34, 17, 0,
      ]);
      await expectLater(
        nextFrame.timeout(const Duration(milliseconds: 120)),
        throwsA(isA<TimeoutException>()),
      );
      // Windows forwards visibility to the worker asynchronously, so another
      // request may already be in flight even though delivery is paused.
      if (!Platform.isWindows) expect(incrementalRequests, 1);
      visibility.setFramesVisible(true);
      expect(await nextFrame.timeout(const Duration(seconds: 5)), isTrue);
      final delta = frames.current;
      await surface.apply(delta);
      // A cursor-only update must not complete desktop_wait(change), detach
      // an existing native texture or invalidate the remote pixel surface.
      final cursorOnly = frames.moveNext();
      peer!.add([
        0, 0, 0, 1, // FramebufferUpdate, one 1x1 cursor at hotspot 0, 0.
        0, 0, 0, 0, 0, 1, 0, 1,
        255, 255, 255, 17, // CursorPseudo (-239).
        0, 255, 0, 0, 128, // Opaque green pixel and 1-bit mask.
      ]);
      expect(await cursorOnly.timeout(const Duration(seconds: 5)), isTrue);
      final cursor = frames.current;
      expect(cursor.cursor?.kind, RdpCursorKind.bitmap);
      expect(cursor.cursor?.rgba, [0, 255, 0, 255]);
      expect(cursor.rgba, isEmpty);
      expect(cursor.textureId, isNull);
      final generation = surface.generation;
      await surface.apply(cursor);
      expect(surface.generation, generation);
      expect(surface.textureId, frame.textureId);
      if (!expectTexture) {
        await _checkCapture(surface, [17, 34, 56, 255, 0, 255, 0, 255]);
      }
      if (expectTexture) {
        expect(delta.textureId, frame.textureId);
        expect(delta.rgba, isEmpty);
        expect(delta.tiles, isEmpty);
        if (checkTexture) {
          await _expectTexturePixels(tester, textureKey, [
            17,
            34,
            56,
            255,
            0,
            255,
            0,
            255,
          ]);
          await _checkCapture(surface, [17, 34, 56, 255, 0, 255, 0, 255]);
          // Recycle the native buffers. Every patch must preserve the other
          // pixel, including changes written to another slot in the meantime.
          final expected = [17, 34, 56, 255, 0, 255, 0, 255];
          final platform = RdpWindowPlatform();
          final extra = await platform.create('VNC local texture test');
          final texture = textureKey.currentContext!.widget;
          try {
            await tester.pumpWidget(
              ViewAnchor(
                view: View(
                  view: extra,
                  child: Center(child: texture),
                ),
                child: const SizedBox.shrink(),
              ),
            );
            expect(await platform.action(extra.viewId, 'show'), isTrue);
            expect(View.of(textureKey.currentContext!).viewId, extra.viewId);
            await _expectTexturePixels(tester, textureKey, expected);
            await _checkCapture(surface, expected);
            for (var i = 1; i <= 10; i++) {
              final x = i % 2;
              final update = frames.moveNext();
              peer!.add([
                0,
                0,
                0,
                1,
                0,
                x,
                0,
                0,
                0,
                1,
                0,
                1,
                0,
                0,
                0,
                0,
                i + 17,
                i + 43,
                i + 81,
                0,
              ]);
              expect(await update.timeout(const Duration(seconds: 5)), isTrue);
              expect(frames.current.textureId, frame.textureId);
              expected.setRange(x * 4, x * 4 + 3, [i + 81, i + 43, i + 17]);
              await _expectTexturePixels(tester, textureKey, expected);
            }
            await _checkCapture(surface, expected);
            expect(await platform.action(extra.viewId, 'leave'), isTrue);
          } finally {
            await tester.pumpWidget(Center(child: texture));
            await platform.action(extra.viewId, 'destroy');
          }
          expect(
            View.of(textureKey.currentContext!).viewId,
            ui.PlatformDispatcher.instance.implicitView!.viewId,
          );
          await _expectTexturePixels(tester, textureKey, expected);
          await _checkCapture(surface, expected);
          await tester.pumpWidget(const SizedBox.shrink());
        }
      } else {
        final tile = delta.tiles.single;
        final offset = (tile.sourceY * delta.patchWidth + tile.sourceX) * 4;
        expect((tile.x, tile.y), (0, 0));
        expect((tile.width, tile.height), (2, 2));
        expect((delta.patchWidth, delta.patchHeight), (4, 4));
        expect(delta.rgba.sublist(offset, offset + 8), [
          17,
          34,
          56,
          255,
          0,
          255,
          0,
          255,
        ]);
      }
      // Remove the texture widget and hide the test window. No pump or
      // visible compositor may be needed to capture newer remote pixels.
      final window = NativeAppWindow();
      final wasVisible = await window.isVisible();
      debugPrint('VNC_BACKGROUND_CAPTURE hiding, wasVisible=$wasVisible');
      if (wasVisible) await window.hide();
      try {
        await Future<void>.delayed(const Duration(milliseconds: 150));
        expect(await window.isVisible(), isFalse);
        for (var i = 0; i < 3; i++) {
          final next = frames.moveNext();
          peer!.add([
            0,
            0,
            0,
            1,
            0,
            0,
            0,
            0,
            0,
            2,
            0,
            1,
            0,
            0,
            0,
            0,
            31 + i,
            41 + i,
            51 + i,
            0,
            61 + i,
            71 + i,
            81 + i,
            0,
          ]);
          expect(await next.timeout(const Duration(seconds: 5)), isTrue);
          await surface.apply(frames.current);
          // Windows notifies Flutter that the native upload has completed
          // via its message queue, independently of the frame metadata.
          await Future<void>.delayed(const Duration(milliseconds: 40));
          await _checkCapture(surface, [
            51 + i,
            41 + i,
            31 + i,
            255,
            81 + i,
            71 + i,
            61 + i,
            255,
          ]).timeout(const Duration(seconds: 5));
        }
        debugPrint(
          'VNC_BACKGROUND_CAPTURE hidden=true texture=${surface.textureId != null} updates=3',
        );
      } finally {
        if (wasVisible) await window.show();
      }
      await frames.cancel();
      await desktop.keySymbol(0xff51, down: true);
      await desktop.keySymbol(0xff51, down: false);
      await desktop.pointer(1, 0, 0x9000);
      await (desktop as RdpBatchInputSession).inputBatch(const [
        RdpPointerInput(1, 0, 0x0300, wheel: 360),
        RdpPointerInput(1, 0, 0x0400, wheel: 960),
      ]);
      await desktop.pointer(1, 0, 0x1000);
      await _exerciseDesktopTools(desktop, surface);
      final inputs = await inputReceived.future.timeout(
        const Duration(seconds: 5),
      );
      expect(inputs, [
        [4, 1, 0, 0, 0, 0, 0xff, 0x51],
        [4, 0, 0, 0, 0, 0, 0xff, 0x51],
        [5, 1, 0, 1, 0, 0],
        // Three vertical and eight horizontal pulses preserve button 1.
        for (final mask in [...List.filled(3, 16), ...List.filled(8, 32)]) ...[
          [5, mask | 1, 0, 1, 0, 0],
          [5, 1, 0, 1, 0, 0],
        ],
        [5, 0, 0, 1, 0, 0],
        // Agent's approved background click under per-input review. No
        // keyboard event may escape the subsequent cancelled approval.
        for (final mask in [0, 1, 0]) [5, mask, 0, 41, 0, 41],
        // Ctrl + right-click maps the last pixel of the 640x400 view to
        // (1279,799). The modifier is released after the mouse button.
        [4, 1, 0, 0, 0, 0, 255, 227],
        for (final mask in [0, 4, 0]) [5, mask, 4, 255, 3, 31],
        [4, 0, 0, 0, 0, 0, 255, 227],
        [4, 1, 0, 0, 0, 0, 255, 225],
        for (var i = 0; i < 2; i++) ...[
          [4, 1, 0, 0, 0, 0, 255, 83],
          [4, 0, 0, 0, 0, 0, 255, 83],
        ],
        [4, 0, 0, 0, 0, 0, 255, 225],
        [4, 1, 0, 0, 0, 0, 255, 227],
        [4, 1, 0, 0, 0, 0, 255, 27],
        [4, 0, 0, 0, 0, 0, 255, 27],
        [4, 0, 0, 0, 0, 0, 255, 227],
        // U+4E2D, without using the clipboard.
        [4, 1, 0, 0, 1, 0, 78, 45],
        [4, 0, 0, 0, 1, 0, 78, 45],
      ]);
      expect(await desktop.resize(1024, 768), isFalse);
      await desktop.close();
      await desktop.close();
      await disconnected.future.timeout(const Duration(seconds: 5));
      await worker;
      // The Dart typed data keeps its pixels after the native session ends.
      if (!expectTexture) {
        expect(frame.rgba.sublist(frame.rgba.length - 4), [0, 0, 255, 255]);
      }
    } finally {
      await frames?.cancel();
      await desktop?.close();
      peer?.destroy();
      await listener.close();
    }
  }, timeout: const Timeout(Duration(minutes: 1)));
}

class _NoSsh extends Fake implements SshEngine {}

Future<void> _exerciseDesktopTools(
  VncEngineSession engine,
  RdpSurface surface,
) async {
  final sessions = SessionController(engine: _NoSsh());
  final target = desktopSession(engine);
  sessions.sessions.add(target);
  final tools = DesktopTools(RxBool(true), sessions)..onInit();
  final capture = DesktopCapture(surface);
  var visible = true;
  final view = DesktopView(
    visible: () => visible,
    backgroundReady: () => true,
    size: () => (width: surface.width, height: surface.height),
    revision: () => surface.generation,
    capture: capture.capture,
    sample: capture.sample,
    send: (input, valid, verify) async {
      if (verify != null) await verify();
      if (!valid()) return false;
      if (input.text case final text?) {
        await engine.text(text);
      } else {
        await (engine as RdpBatchInputSession).inputBatch(input.events);
      }
      return true;
    },
  );
  tools.attach(engine, view);
  try {
    Future<DesktopResult> call(
      DesktopTool tool,
      Map<String, Object?> args, {
      DesktopCaller caller = DesktopFixture.mcp,
      bool canControl = true,
    }) => tools.call(
      tool,
      {'session_id': target.id, 'purpose': 'Check desktop', ...args},
      target: target,
      caller: caller,
      canControl: canControl,
      autoMouse: !caller.mcp,
      valid: () => true,
    );
    // Use the native VNC frames for all three cases. Only the Agent with
    // mouse access can click without another prompt.
    for (final (caller, mode) in [
      (DesktopFixture.mcp, DesktopGrant.observe),
      (DesktopFixture.mcp, DesktopGrant.ask),
      (DesktopFixture.agent, DesktopGrant.ask),
    ]) {
      Future<DesktopResult> invoke(
        DesktopTool tool,
        Map<String, Object?> args,
      ) => call(tool, args, caller: caller, canControl: mode.controlsInput);
      final start = invoke(DesktopTool.screenshot, {'max_edge': 640});
      final request = view.prompt.value!;
      expect(request.canControl, mode.controlsInput);
      expect(request.autoMouse, !caller.mcp);
      view.decide(request, mode);
      final first = await start;
      expect(first.image, isNotNull);
      visible = false;
      var token = first.data['frame_id'];
      if (mode == DesktopGrant.observe) {
        final wait = await invoke(DesktopTool.wait, {
          'frame_id': token,
          'observe': 'changes',
          'timeout_ms': 100,
        });
        expect(wait.image, isNull);
        expect(wait.data['unchanged'], true);
        token = wait.data['frame_id'];
      }
      final input = invoke(DesktopTool.mouse, {
        'frame_id': token,
        if (!caller.mcp) 'observe': 'same',
        'action': 'click',
        'button': 'left',
        'x': 20,
        'y': 20,
      });
      if (!caller.mcp) {
        expect(view.prompt.value, isNull);
        final followUp = await input;
        expect(followUp.data['input_sent'], true);
        expect(followUp.data['frame_id'], isNot(token));
        expect(followUp.image, startsWith('iVBORw0KGgo'));
        expect((followUp.data['width'], followUp.data['height']), (640, 400));
      } else if (mode == DesktopGrant.ask) {
        expect(view.prompt.value?.tool, DesktopTool.mouse);
        view.cancelPendingApproval();
      }
      if (caller.mcp) expect((await input).denied, isTrue);
      final next = await invoke(DesktopTool.screenshot, {'max_edge': 640});
      expect(next.image, isNotNull, reason: next.data.toString());
      if (!caller.mcp) {
        final keyboard = invoke(DesktopTool.keyboard, {
          'frame_id': next.data['frame_id'],
          'keys': ['Enter'],
        });
        expect(view.prompt.value?.tool, DesktopTool.keyboard);
        view.cancelPendingApproval();
        expect((await keyboard).denied, true);
      }
      expect(view.grant.value, mode);
      expect(view.blocksLocalInput, mode == DesktopGrant.ask);
      expect(view.prompt.value, isNull);
      tools.revoke(caller);
      expect(view.active, isFalse);
      visible = true;
    }
    for (final (tool, args) in <(DesktopTool, Map<String, Object>)>[
      (
        DesktopTool.mouse,
        {
          'action': 'click',
          'button': 'right',
          'x': 639,
          'y': 399,
          'modifiers': ['Ctrl'],
        },
      ),
      (
        DesktopTool.keyboard,
        {
          'keys': ['Shift', 'ArrowRight'],
          'repeat': 2,
        },
      ),
      (
        DesktopTool.keyboard,
        {
          'keys': ['Ctrl', 'Esc'],
        },
      ),
      (DesktopTool.type, {'text': '中'}),
    ]) {
      final shot = call(DesktopTool.screenshot, {'max_edge': 640});
      if (view.prompt.value case final request?) {
        view.decide(request, DesktopGrant.control);
      }
      final result = await shot;
      expect(result.isError, isFalse, reason: result.data.toString());
      expect((result.data['width'], result.data['height']), (640, 400));
      visible = false;
      expect(view.continuous, isTrue);
      expect(view.blocksLocalInput, isTrue);
      final input = await call(tool, {
        'frame_id': result.data['frame_id'],
        ...args,
      });
      expect(input.data['input_sent'], isTrue, reason: input.data.toString());
    }
    tools.revoke(DesktopFixture.mcp);
    expect(view.blocksLocalInput, isFalse);
    expect(view.active, isFalse);
  } finally {
    tools.onClose();
    // This test borrows the live session. The outer test owns its lifecycle.
    sessions.sessions.clear();
    sessions.onClose();
  }
}

Future<void> _checkCapture(RdpSurface surface, List<int> expected) async {
  final pixels = await DesktopCapture(surface)
      .capture((x: 0, y: 0, width: 2, height: 1), 1280);
  expect((pixels.width, pixels.height), (2, 1));
  final codec = await ui.instantiateImageCodec(base64Decode(pixels.pngBase64));
  final frame = await codec.getNextFrame();
  try {
    final bytes = await frame.image.toByteData();
    expect(Uint8List.sublistView(bytes!), orderedEquals(expected));
  } finally {
    frame.image.dispose();
    codec.dispose();
  }
}

Future<void> _expectTexturePixels(
  WidgetTester tester,
  GlobalKey key,
  List<int> expected,
) async {
  final boundary =
      key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final deadline = Stopwatch()..start();
  Uint8List? pixels;
  do {
    await tester.pump();
    final image = await boundary.toImage();
    try {
      pixels = (await image.toByteData())?.buffer.asUint8List();
      if (listEquals(pixels, expected)) return;
    } finally {
      image.dispose();
    }
    // The D3D upload may complete after Rust returns the frame metadata.
    await Future<void>.delayed(const Duration(milliseconds: 16));
  } while (deadline.elapsed < const Duration(seconds: 2));
  expect(pixels, orderedEquals(expected));
}

class _PeerClosed implements Exception {}

class _SocketReader {
  _SocketReader(Socket socket) : _chunks = StreamIterator(socket);
  final StreamIterator<Uint8List> _chunks;
  Uint8List _chunk = Uint8List(0);
  int _offset = 0;

  Future<Uint8List> read(int length) async {
    final result = Uint8List(length);
    var copied = 0;
    while (copied < length) {
      if (_offset == _chunk.length) {
        if (!await _chunks.moveNext()) throw _PeerClosed();
        _chunk = _chunks.current;
        _offset = 0;
      }
      final remaining = _chunk.length - _offset;
      final count = remaining < length - copied ? remaining : length - copied;
      result.setRange(copied, copied + count, _chunk, _offset);
      _offset += count;
      copied += count;
    }
    return result;
  }

  Future<void> cancel() => _chunks.cancel();
}
