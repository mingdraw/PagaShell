import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/rdp/rdp_engine.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/presentation/rdp/rdp_surface.dart';

Uint8List solid(int width, int height, List<int> color) {
  final bytes = Uint8List(width * height * 4);
  for (var i = 0; i < bytes.length; i += 4) {
    bytes.setRange(i, i + 4, color);
  }
  return bytes;
}

Future<Uint8List> readPixels(RdpSurface surface, {double scale = 1}) async {
  final recorder = ui.PictureRecorder();
  surface.paint(ui.Canvas(recorder)..scale(scale));
  final picture = recorder.endRecording();
  final image = await picture.toImage(
    (surface.width * scale).round(),
    (surface.height * scale).round(),
  );
  try {
    return (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer
        .asUint8List();
  } finally {
    image.dispose();
    picture.dispose();
  }
}

void main() {
  testWidgets('分块首帧允许完整单元，大块仅释放被完全覆盖的旧补丁', (tester) async {
    await tester.runAsync(() async {
      final surface = RdpSurface();
      addTearDown(surface.dispose);
      const width = 256;
      const height = 2;
      const base = [9, 25, 57, 255];
      final expected = solid(width, height, base);
      await surface.apply(
        RdpFrame(
          width: width,
          height: height,
          rgba: expected,
          tiles: const [
            RdpTile(
              x: 0,
              y: 0,
              width: 128,
              height: height,
              sourceX: 0,
              sourceY: 0,
            ),
            RdpTile(
              x: 128,
              y: 0,
              width: 128,
              height: height,
              sourceX: 128,
              sourceY: 0,
            ),
          ],
        ),
      );
      Future<void> write(int x, int count, int value) async {
        final data = solid(count, 1, [value, 50, 7, 255]);
        await surface.apply(
          RdpFrame(
            width: width,
            height: height,
            x: x,
            patchWidth: count,
            patchHeight: 1,
            rgba: data,
          ),
        );
        expected.setRange(x * 4, (x + count) * 4, data);
      }

      await write(126, 2, 31);
      await write(129, 3, 85);
      await write(125, 5, 163);
      expect(surface.retainedPixels, width * height + 3 + 5);
      expect(surface.compactions, 0);
      expect(await readPixels(surface), expected);
    });
  });

  testWidgets('稀疏补丁按顺序整批绘制，复用同一区域，缩放时邻接像素和整图一致', (tester) async {
    await tester.runAsync(() async {
      const width = 384;
      const height = 256;
      const background = [10, 25, 80, 255];
      final pixels = solid(width, height, background);
      final surface = RdpSurface();
      addTearDown(surface.dispose);
      await surface.apply(RdpFrame(width: width, height: height, rgba: pixels));
      Future<void> patch(int x, int y, int value) async {
        final offset = (y * width + x) * 4;
        pixels.setRange(offset, offset + 4, [value, 23, 165, 255]);
        final data = Uint8List(5 * 5 * 4);
        for (var row = 0; row < 5; row++) {
          final at = ((y + row - 2) * width + x - 2) * 4;
          data.setRange(row * 20, row * 20 + 20, pixels, at);
        }
        await surface.apply(
          RdpFrame(
            width: width,
            height: height,
            patchWidth: 5,
            patchHeight: 5,
            rgba: data,
            tiles: [
              RdpTile(
                x: x - 1,
                y: y - 1,
                width: 3,
                height: 3,
                sourceX: 1,
                sourceY: 1,
              ),
            ],
          ),
        );
      }

      for (var i = 0; i < 32; i++) {
        await patch(127, 128, i + 50);
      }
      expect(surface.retainedPixels, width * height + 25);
      expect(surface.compactions, 0);
      await patch(128, 128, 220);
      await patch(126, 129, 160);
      await patch(127, 128, 240);
      final reference = RdpSurface();
      addTearDown(reference.dispose);
      await reference.apply(
        RdpFrame(width: width, height: height, rgba: pixels),
      );
      for (final scale in [1.0, 0.75, 1.5]) {
        final actual = await readPixels(surface, scale: scale);
        final expected = await readPixels(reference, scale: scale);
        if (scale == 1) {
          expect(actual, expected);
          continue;
        }
        // Filtering from a translated source can round an interpolated RGB
        // component differently than sampling the entire desktop.
        expect(actual.length, expected.length);
        for (var i = 0; i < actual.length; i++) {
          if (actual[i] == expected[i]) continue;
          expect(
            (actual[i] - expected[i]).abs(),
            lessThanOrEqualTo(i % 4 == 3 ? 0 : 1),
            reason: 'scale $scale at byte $i',
          );
        }
      }
      // A legacy, unpadded update still merges over every preceding patch.
      await surface.apply(
        RdpFrame(
          width: width,
          height: height,
          x: 126,
          y: 129,
          patchWidth: 1,
          patchHeight: 1,
          rgba: solid(1, 1, background),
        ),
      );
      final at = (129 * width + 126) * 4;
      pixels.setRange(at, at + 4, background);
      expect(await readPixels(surface), pixels);
    });
  });

  testWidgets('移动补丁压实后交替更新完整分块和跨边小块，再切换分辨率', (tester) async {
    await tester.runAsync(() async {
      const width = 512;
      const height = 256;
      final surface = RdpSurface();
      addTearDown(surface.dispose);
      final pixels = solid(width, height, [32, 35, 57, 255]);
      await surface.apply(RdpFrame(width: width, height: height, rgba: pixels));
      Future<void> fill(int x, int y, int size, List<int> color) async {
        final padded = size + 2;
        await surface.apply(
          RdpFrame(
            width: width,
            height: height,
            patchWidth: padded,
            patchHeight: padded,
            rgba: solid(padded, padded, color),
            tiles: [
              RdpTile(
                x: x,
                y: y,
                width: size,
                height: size,
                sourceX: 1,
                sourceY: 1,
              ),
            ],
          ),
        );
        final row = solid(size, 1, color);
        for (var i = y; i < y + size; i++) {
          final offset = (i * width + x) * 4;
          pixels.setRange(offset, offset + row.length, row);
        }
      }

      for (var i = 0; i < 19; i++) {
        await fill(120 + i * 14, 126, 6, [i, 5, 6, 255]);
      }
      expect(surface.compactions, 1);
      expect(await readPixels(surface), pixels);
      const blue = [10, 5, 208, 255];
      for (var i = 0; i < 4; i++) {
        await fill(256, 128, 128, blue);
        expect(await readPixels(surface), pixels);
        await fill(254 + i, 126, 6, [90, i, 30, 255]);
        expect(await readPixels(surface), pixels);
      }
      await surface.apply(
        RdpFrame(width: 5, height: 3, rgba: solid(5, 3, blue)),
      );
      expect(surface.retainedPixels, 15);
      expect(await readPixels(surface), solid(5, 3, blue));
    });
  });

  testWidgets('打包图集更新不相邻分块和右下边缘，其余像素保持不变', (tester) async {
    await tester.runAsync(() async {
      final surface = RdpSurface();
      addTearDown(surface.dispose);
      await surface.apply(
        RdpFrame(
          width: 257,
          height: 129,
          rgba: solid(257, 129, [255, 255, 255, 255]),
        ),
      );
      final atlas = solid(256, 128, [255, 0, 0, 255]);
      for (var row = 0; row < 128; row++) {
        atlas.setRange(
          (row * 256 + 128) * 4,
          (row * 256 + 256) * 4,
          solid(128, 1, [0, 0, 255, 255]),
        );
      }
      await surface.apply(
        RdpFrame(
          width: 257,
          height: 129,
          patchWidth: 256,
          patchHeight: 128,
          rgba: atlas,
          tiles: const [
            RdpTile(
              x: 0,
              y: 0,
              width: 128,
              height: 128,
              sourceX: 0,
              sourceY: 0,
            ),
            RdpTile(
              x: 256,
              y: 128,
              width: 1,
              height: 1,
              sourceX: 128,
              sourceY: 0,
            ),
          ],
        ),
      );
      final pixels = await readPixels(surface);
      for (var y = 0; y < 129; y++) {
        for (var x = 0; x < 257; x++) {
          final expected = x < 128 && y < 128
              ? [255, 0, 0, 255]
              : x == 256 && y == 128
              ? [0, 0, 255, 255]
              : [255, 255, 255, 255];
          expect(
            pixels.sublist((y * 257 + x) * 4, (y * 257 + x + 1) * 4),
            expected,
          );
        }
      }
      expect(surface.compactions, 0);
    });
  });

  testWidgets('跨分块的部分矩形按顺序覆盖，没有接缝或丢失未更新像素', (tester) async {
    await tester.runAsync(() async {
      final surface = RdpSurface();
      addTearDown(surface.dispose);
      await surface.apply(
        RdpFrame(
          width: 256,
          height: 128,
          rgba: solid(256, 128, [255, 255, 255, 255]),
        ),
      );
      await surface.apply(
        RdpFrame(
          width: 256,
          height: 128,
          x: 127,
          y: 0,
          patchWidth: 2,
          patchHeight: 128,
          rgba: solid(2, 128, [255, 0, 0, 255]),
        ),
      );
      final pixels = await readPixels(surface);
      for (var y = 0; y < 128; y++) {
        for (var x = 0; x < 256; x++) {
          expect(
            pixels.sublist((y * 256 + x) * 4, (y * 256 + x + 1) * 4),
            x == 127 || x == 128 ? [255, 0, 0, 255] : [255, 255, 255, 255],
          );
        }
      }
    });
  });

  testWidgets('缩小图集时不采样一像素补边之外的透明背景', (tester) async {
    await tester.runAsync(() async {
      final surface = RdpSurface();
      addTearDown(surface.dispose);
      const green = [0, 255, 0, 255];
      await surface.apply(
        RdpFrame(width: 384, height: 384, rgba: solid(384, 384, green)),
      );
      // Pack one tile into a padded atlas; the rest is unrelated transparent
      // space. The adjacent desktop tiles still use the previous image.
      const atlasWidth = 260;
      final atlas = Uint8List(atlasWidth * 260 * 4);
      final row = solid(130, 1, green);
      for (var y = 0; y < 130; y++) {
        atlas.setRange(y * atlasWidth * 4, (y * atlasWidth + 130) * 4, row);
      }
      await surface.apply(
        RdpFrame(
          width: 384,
          height: 384,
          patchWidth: atlasWidth,
          patchHeight: 260,
          rgba: atlas,
          tiles: const [
            RdpTile(
              x: 128,
              y: 128,
              width: 128,
              height: 128,
              sourceX: 1,
              sourceY: 1,
            ),
          ],
        ),
      );
      expect(await readPixels(surface, scale: 0.375), solid(144, 144, green));
    });
  });

  testWidgets('图集碎片有界压实并保留每个分块的最新内容', (tester) async {
    await tester.runAsync(() async {
      final surface = RdpSurface();
      addTearDown(surface.dispose);
      await surface.apply(
        RdpFrame(
          width: 512,
          height: 256,
          rgba: solid(512, 256, [255, 255, 255, 255]),
        ),
      );
      for (var i = 0; i < 16; i++) {
        final index = i % 8;
        await surface.apply(
          RdpFrame(
            width: 512,
            height: 256,
            patchWidth: 512,
            patchHeight: 256,
            rgba: solid(512, 256, [i, 0, 0, 255]),
            tiles: [
              RdpTile(
                x: index % 4 * 128,
                y: index ~/ 4 * 128,
                width: 128,
                height: 128,
                sourceX: 0,
                sourceY: 0,
              ),
            ],
          ),
        );
        expect(surface.retainedPixels, lessThanOrEqualTo(512 * 256 * 3));
      }
      expect(surface.compactions, greaterThan(0));
      final pixels = await readPixels(surface);
      for (var i = 0; i < 8; i++) {
        final at = (i ~/ 4 * 128 * 512 + i % 4 * 128) * 4;
        expect(pixels.sublist(at, at + 4), [i + 8, 0, 0, 255]);
      }
    });
  });

  testWidgets('小块更新达到图集数量上限时会压实，仍保留每块的颜色', (tester) async {
    await tester.runAsync(() async {
      final surface = RdpSurface();
      addTearDown(surface.dispose);
      const width = 640;
      const height = 512;
      await surface.apply(
        RdpFrame(
          width: width,
          height: height,
          rgba: solid(width, height, [255, 0, 0, 255]),
        ),
      );
      for (var index = 0; index < 16; index++) {
        await surface.apply(
          RdpFrame(
            width: width,
            height: height,
            patchWidth: 128,
            patchHeight: 128,
            rgba: solid(128, 128, [index, 0, 0, 255]),
            tiles: [
              RdpTile(
                x: index % 5 * 128,
                y: index ~/ 5 * 128,
                width: 128,
                height: 128,
                sourceX: 0,
                sourceY: 0,
              ),
            ],
          ),
        );
      }
      expect(surface.compactions, 1);
      final pixels = await readPixels(surface);
      for (var index = 0; index < 20; index++) {
        final offset = (index ~/ 5 * 128 * width + index % 5 * 128) * 4;
        expect(pixels[offset], index < 16 ? index : 255);
      }
    });
  });

  testWidgets('无效图集不能覆盖有效基底，分辨率变化必须提供完整画面', (tester) async {
    await tester.runAsync(() async {
      final surface = RdpSurface();
      addTearDown(surface.dispose);
      await surface.apply(
        RdpFrame(width: 4, height: 3, rgba: solid(4, 3, [255, 255, 255, 255])),
      );
      final generation = surface.generation;
      await expectLater(
        surface.apply(
          RdpFrame(
            width: 4,
            height: 3,
            patchWidth: 1,
            patchHeight: 1,
            rgba: solid(1, 1, [0, 0, 0, 255]),
            tiles: const [
              RdpTile(x: 0, y: 0, width: 4, height: 3, sourceX: 0, sourceY: 0),
            ],
          ),
        ),
        throwsA(isA<SshEngineException>()),
      );
      await expectLater(
        surface.apply(
          RdpFrame(
            width: 256,
            height: 128,
            patchWidth: 128,
            patchHeight: 128,
            rgba: solid(128, 128, [0, 0, 0, 255]),
          ),
        ),
        throwsA(isA<SshEngineException>()),
      );
      expect(surface.generation, generation);
      expect((surface.width, surface.height), (4, 3));
      expect(await readPixels(surface), solid(4, 3, [255, 255, 255, 255]));
    });
  });

  testWidgets('同一帧内多块区域交叠，按提交顺序合并且释放中间图集', (tester) async {
    await tester.runAsync(() async {
      final surface = RdpSurface();
      addTearDown(surface.dispose);
      await surface.apply(
        RdpFrame(width: 4, height: 3, rgba: solid(4, 3, [255, 255, 255, 255])),
      );
      await surface.apply(
        RdpFrame(
          width: 4,
          height: 3,
          patchWidth: 3,
          patchHeight: 1,
          rgba: Uint8List.fromList([
            255,
            0,
            0,
            255,
            255,
            0,
            0,
            255,
            0,
            0,
            255,
            255,
          ]),
          tiles: const [
            RdpTile(x: 1, y: 0, width: 2, height: 1, sourceX: 0, sourceY: 0),
            RdpTile(x: 2, y: 0, width: 1, height: 1, sourceX: 2, sourceY: 0),
          ],
        ),
      );
      final expected = solid(4, 3, [255, 255, 255, 255])
        ..setRange(4, 12, [255, 0, 0, 255, 0, 0, 255, 255]);
      expect(await readPixels(surface), expected);
      expect(surface.retainedPixels, 12);
    });
  });

  testWidgets('解码期间销毁会释放迟到图像，不再通知监听器', (tester) async {
    await tester.runAsync(() async {
      final surface = RdpSurface();
      var notifications = 0;
      surface.addListener(() => notifications++);
      final pending = surface.apply(
        RdpFrame(
          width: 512,
          height: 256,
          rgba: solid(512, 256, [255, 255, 255, 255]),
        ),
      );
      surface.dispose();
      await pending;
      expect(notifications, 0);
      expect(surface.retainedPixels, 0);
    });
  });

  testWidgets('窗口隐藏时释放远程桌面图像缓存', (tester) async {
    await tester.runAsync(() async {
      final surface = RdpSurface();
      addTearDown(surface.dispose);
      await surface.apply(
        RdpFrame(
          width: 640,
          height: 360,
          rgba: solid(640, 360, [18, 24, 35, 255]),
        ),
      );
      expect(surface.hasImage, isTrue);
      expect(surface.retainedPixels, 640 * 360);
      surface.suspend();
      expect(surface.hasImage, isFalse);
      expect(surface.width, 0);
      expect(surface.height, 0);
      expect(surface.retainedPixels, 0);
    });
  });
}
