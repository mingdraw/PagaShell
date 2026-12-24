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
import 'package:integration_test/integration_test.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/rdp/rdp_engine.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/domain/vnc/vnc_engine.dart';
import 'package:pagashell/infrastructure/ssh/rust_ssh_engine.dart';
import 'package:pagashell/src/rust/api/desktop.dart' as rdp;
import 'package:pagashell/src/rust/frb_generated.dart';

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
        ], contains(-259));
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
            if (inputs.length == 26 && !inputReceived.isCompleted) {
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
          // Recycle the native buffers. Every patch must preserve the other
          // pixel, including changes written to another slot in the meantime.
          final expected = [17, 34, 56, 255, 0, 255, 0, 255];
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
      await frames.cancel();
      await desktop.keySymbol(0xff51, down: true);
      await desktop.keySymbol(0xff51, down: false);
      await desktop.pointer(1, 0, 0x9000);
      await (desktop as RdpBatchInputSession).inputBatch(const [
        RdpPointerInput(1, 0, 0x0300, wheel: 360),
        RdpPointerInput(1, 0, 0x0400, wheel: 960),
      ]);
      await desktop.pointer(1, 0, 0x1000);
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
