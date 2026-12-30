import 'dart:async';
import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pagashell/application/rdp/desktop_tools.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/domain/rdp/rdp_engine.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/infrastructure/rdp/local_desktop_text.dart';
import 'package:pagashell/presentation/rdp/rdp_desktop_panel.dart';
import 'package:pagashell/presentation/rdp/rdp_surface.dart';

import '../test/support/desktop_fixture.dart';
import '../test/support/fake_rdp_engine.dart';
import '../test/support/fake_vnc_engine.dart';
import '../test/support/shadcn_test_app.dart';

class _Ssh extends Fake implements SshEngine {}

Map<String, int> _summary(List<int> values) {
  values.sort();
  return {
    'n': values.length,
    'p50_us': values[values.length ~/ 2],
    'p95_us': values[values.length * 95 ~/ 100],
  };
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('desktop input dispatch and explicit screenshot cost', (
    tester,
  ) async {
    // Measure the existing viewer handlers, independent of window system
    // injection, server round trips and the physical display refresh rate.
    final bytes = Uint8List(1280 * 800 * 4);
    for (var n = 0; n < bytes.length; n += 4) {
      bytes[n] = n ~/ 4;
      bytes[n + 1] = n ~/ (1280 * 4);
      bytes[n + 2] = 140;
      bytes[n + 3] = 255;
    }
    final frame = RdpFrame(width: 1280, height: 800, rgba: bytes);
    final patches = [
      for (final offset in [0, 128 * 128 * 4])
        RdpFrame(
          width: 1280,
          height: 800,
          x: 416,
          y: 264,
          patchWidth: 128,
          patchHeight: 128,
          rgba: Uint8List.sublistView(bytes, offset, offset + 128 * 128 * 4),
        ),
    ];
    final moves = List.generate(
      32,
      (i) => PointerHoverEvent(position: Offset(10 + i.toDouble(), 100)),
    );
    const down = PointerDownEvent(
      position: Offset(42, 100),
      buttons: kPrimaryMouseButton,
    );
    const up = PointerUpEvent(position: Offset(42, 100));
    const press = KeyDownEvent(
      physicalKey: PhysicalKeyboardKey.escape,
      logicalKey: LogicalKeyboardKey.escape,
      timeStamp: Duration.zero,
    );
    const release = KeyUpEvent(
      physicalKey: PhysicalKeyboardKey.escape,
      logicalKey: LogicalKeyboardKey.escape,
      timeStamp: Duration.zero,
    );
    final timings = <String, List<int>>{};
    final delivery = <String, List<int>>{};
    final painted = <String, List<int>>{};
    final shots = <int>[];
    final sizes = <int>[];
    final observationBytes = <String, int>{};
    const withRecognition = bool.fromEnvironment(
      'PAGASHELL_MEASURE_DESKTOP_OCR',
      defaultValue: true,
    );
    for (final vnc in [false, true]) {
      for (final registered in [false, true, true, false]) {
        final engine = vnc ? FakeVncSession() : FakeRdpSession();
        final sessions = SessionController(engine: _Ssh());
        final target = desktopSession(engine);
        sessions.sessions.add(target);
        sessions.activeSessionId.value = target.id;
        final desktop = registered
            ? Get.put(
                DesktopTools(
                  true.obs,
                  sessions,
                  textRecognizer: withRecognition
                      ? const LocalDesktopText()
                      : null,
                ),
              )
            : null;
        final label =
            '${target.host.serviceType.name}_${registered ? "enabled" : "unregistered"}';
        final values = timings.putIfAbsent(label, () => []);
        try {
          await tester.pumpWidget(
            ShadcnTestApp(
              home: RdpDesktopPanel(
                session: engine,
                active: true,
                dynamicResolution: false,
                onError: fail,
              ),
            ),
          );
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          engine.output.add(frame);
          final image = find.byKey(const ValueKey('rdp-desktop-image'));
          for (var i = 0; i < 100 && image.evaluate().isEmpty; i++) {
            await tester.pump(const Duration(milliseconds: 10));
          }
          expect(image, findsOneWidget);
          final surface =
              (tester.widget<CustomPaint>(image).painter! as RdpSurfacePainter)
                  .surface;
          final generation = surface.generation;
          final listener = tester.widget<Listener>(
            find
                .ancestor(
                  of: image,
                  matching: find.byWidgetPredicate(
                    (w) =>
                        w is Listener &&
                        w.onPointerHover != null &&
                        w.onPointerUp != null,
                  ),
                )
                .first,
          );
          final keyboard = tester.widget<Focus>(
            find
                .ancestor(
                  of: image,
                  matching: find.byWidgetPredicate(
                    (w) =>
                        w is Focus &&
                        w.onKeyEvent != null &&
                        w.focusNode != null,
                  ),
                )
                .first,
          );
          final key = keyboard.onKeyEvent!;
          final node = keyboard.focusNode!;
          for (var n = 0; n < 120; n++) {
            // Desktop integration hosts may lose foreground between batches.
            // Keep this local callback benchmark in the same input state.
            if (tester.binding.lifecycleState != AppLifecycleState.resumed) {
              tester.binding.handleAppLifecycleStateChanged(
                AppLifecycleState.resumed,
              );
            }
            final time = Stopwatch()..start();
            for (var j = 0; j < 8; j++) {
              for (final e in moves) {
                listener.onPointerHover!(e);
              }
              listener.onPointerDown!(down);
              listener.onPointerUp!(up);
              key(node, press);
              key(node, release);
            }
            time.stop();
            if (n >= 20) values.add(time.elapsedMicroseconds);
            await Future<void>.delayed(Duration.zero);
          }
          expect(
            engine is FakeVncSession
                ? engine.symbols.length
                : engine.keys.length,
            120 * 16,
            reason: label,
          );
          expect(
            engine.pointers.where((e) => e.$3 != 0x800).length,
            120 * 16,
            reason: label,
          );
          if (desktop != null && !vnc) {
            for (var i = 0; i < 12; i++) {
              final time = Stopwatch()..start();
              final result = desktop.call(
                DesktopTool.screenshot,
                {
                  'session_id': target.id,
                  'purpose': 'Timing',
                  'max_edge': 1280,
                },
                target: target,
                caller: DesktopFixture.agent,
                canControl: false,
                valid: () => true,
              );
              if (i == 0) {
                await tester.pump();
                await tester.tap(
                  find.byKey(const ValueKey('desktop-control-observe')),
                );
                await tester.pump();
              }
              final capture = await result;
              time.stop();
              expect(capture.image, isNotNull, reason: capture.data.toString());
              if (i >= 2) {
                shots.add(time.elapsedMicroseconds);
                sizes.add(capture.image!.length);
              }
            }
            if (observationBytes.isEmpty) {
              Future<DesktopResult> observe(
                DesktopTool tool,
                Map<String, Object> args,
              ) => desktop.call(
                tool,
                {'session_id': target.id, 'purpose': 'Size check', ...args},
                target: target,
                caller: DesktopFixture.agent,
                canControl: false,
                valid: () => true,
              );
              final small = await observe(DesktopTool.screenshot, {
                'max_edge': 1024,
              });
              expect((small.data['width'], small.data['height']), (1024, 640));
              final zoom = await observe(DesktopTool.zoom, {
                'frame_id': small.data['frame_id']!,
                'x': 100,
                'y': 100,
                'width': 256,
                'height': 160,
              });
              expect((zoom.data['width'], zoom.data['height']), (320, 200));
              final quiet = await observe(DesktopTool.wait, {
                'frame_id': zoom.data['frame_id']!,
                'observe': 'changes',
                'timeout_ms': 100,
              });
              expect(quiet.data['unchanged'], true);
              expect(quiet.image, isNull);
              observationBytes.addAll({
                '1280x800': sizes.first,
                '1024x640': small.image!.length,
                '320x200': zoom.image!.length,
                'unchanged': quiet.image?.length ?? 0,
              });
            }
            desktop.revoke(DesktopFixture.agent);
          }
          expect(surface.generation, generation);
          // Drive the panel's actual subscription and paint invalidation.
          // The pump includes test binding and frame scheduling time. It
          // cannot measure physical scanout or network-to-display latency.
          await tester.pumpAndSettle();
          final ready = delivery.putIfAbsent(label, () => []);
          final paint = painted.putIfAbsent(label, () => []);
          late Completer<void> received;
          void updated() => received.complete();
          surface.addListener(updated);
          try {
            for (var n = 0; n < 48; n++) {
              received = Completer<void>();
              final timer = Stopwatch()..start();
              engine.output.add(patches[n % 2]);
              await received.future.timeout(const Duration(seconds: 2));
              final notified = timer.elapsedMicroseconds;
              await tester.pump();
              timer.stop();
              if (n >= 8) {
                ready.add(notified);
                paint.add(timer.elapsedMicroseconds);
              }
            }
          } finally {
            surface.removeListener(updated);
          }
          expect(surface.generation, generation + 48);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          if (registered) await Get.delete<DesktopTools>();
          sessions.onClose();
        }
      }
    }
    debugPrint(
      'DESKTOP_CONTROL_PERF ${jsonEncode({'ocr': withRecognition, 'events_per_burst': 288, for (final entry in timings.entries) entry.key: _summary(entry.value), 'screenshot': _summary(shots), 'base64_bytes': sizes.first})}',
    );
    debugPrint(
      'DESKTOP_PANEL_PERF ${jsonEncode({'patch': '128x128', 'update': delivery.map((k, v) => MapEntry(k, _summary(v))), 'with_pump': painted.map((k, v) => MapEntry(k, _summary(v)))})}',
    );
    debugPrint(
      'DESKTOP_OBSERVATION_BASE64_BYTES ${jsonEncode(observationBytes)}',
    );
  });
}
