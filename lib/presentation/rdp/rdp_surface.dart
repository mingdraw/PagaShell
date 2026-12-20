import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

import '../../domain/rdp/rdp_engine.dart';
import '../../domain/ssh/ssh_engine.dart';

const _tileSize = 128;
const _invalidFrame = SshEngineException('远程桌面画面无效');

Future<ui.Image> decodeRdpPixels(Uint8List rgba, int width, int height) {
  final completer = Completer<ui.Image>();
  ui.decodeImageFromPixels(
    rgba,
    width,
    height,
    ui.PixelFormat.rgba8888,
    completer.complete,
  );
  return completer.future;
}

class _Atlas {
  _Atlas(this.image, [this.regions = const []]);
  final ui.Image image;
  final List<RdpTile> regions;
  late final _AtlasBatch batch = _AtlasBatch(regions);

  // Remove an old batch only if every destination is fully replaced.
  // Check equal layouts in linear time, even for thousands of rectangles.
  bool coveredBy(List<RdpTile> next) {
    if (regions.isEmpty ||
        (next.length != 1 && next.length != regions.length)) {
      return false;
    }
    for (var i = 0; i < regions.length; i++) {
      final a = regions[i];
      final b = next[next.length == 1 ? 0 : i];
      if (b.x > a.x ||
          b.y > a.y ||
          b.x + b.width < a.x + a.width ||
          b.y + b.height < a.y + a.height) {
        return false;
      }
    }
    return true;
  }

  void paint(ui.Canvas canvas, ui.Paint paint) {
    if (regions.isEmpty) {
      canvas.drawImage(image, Offset.zero, paint);
    } else if (regions.length == 1) {
      // Translation and a hard clip keep the sampler's one-pixel border
      // available, including for a window that crosses many tile boundaries.
      final t = regions.single;
      canvas.save();
      canvas.clipRect(
        Rect.fromLTWH(
          t.x.toDouble(),
          t.y.toDouble(),
          t.width.toDouble(),
          t.height.toDouble(),
        ),
        doAntiAlias: false,
      );
      canvas.drawImage(
        image,
        Offset((t.x - t.sourceX).toDouble(), (t.y - t.sourceY).toDouble()),
        paint,
      );
      canvas.restore();
    } else {
      canvas.drawRawAtlas(
        image,
        batch.transforms,
        batch.sources,
        null,
        null,
        null,
        paint,
      );
    }
  }
}

class _AtlasBatch {
  _AtlasBatch(List<RdpTile> tiles)
    : transforms = Float32List(tiles.length * 4),
      sources = Float32List(tiles.length * 4) {
    var offset = 0;
    for (final tile in tiles) {
      transforms[offset] = 1;
      transforms[offset + 2] = tile.x.toDouble();
      transforms[offset + 3] = tile.y.toDouble();
      sources[offset] = tile.sourceX.toDouble();
      sources[offset + 1] = tile.sourceY.toDouble();
      sources[offset + 2] = (tile.sourceX + tile.width).toDouble();
      sources[offset + 3] = (tile.sourceY + tile.height).toDouble();
      offset += 4;
    }
  }
  final Float32List transforms;
  final Float32List sources;
}

/// The first image is the base. Later opaque updates paint over it in arrival
/// order. Updates are applied serially and retained storage is bounded.
class RdpSurface extends ChangeNotifier {
  int width = 0;
  int height = 0;
  int generation = 0;
  int compactions = 0;
  int? textureId;
  final _atlases = <_Atlas>[];
  final _paint = ui.Paint()
    ..filterQuality = ui.FilterQuality.low
    ..isAntiAlias = false;
  bool _disposed = false;

  int get retainedPixels => _atlases.fold(
    0,
    (sum, atlas) => sum + atlas.image.width * atlas.image.height,
  );
  bool get hasImage => width > 0;

  void setLowQuality(bool low) {
    final target = low ? ui.FilterQuality.none : ui.FilterQuality.low;
    if (_paint.filterQuality == target) return;
    _paint.filterQuality = target;
    if (!_disposed && hasImage) notifyListeners();
  }

  Future<void> apply(RdpFrame frame) async {
    if (_disposed) return;
    if (frame.width < 1 ||
        frame.height < 1 ||
        frame.width * frame.height > 24000000 ||
        frame.patchWidth < 0 ||
        frame.patchHeight < 0 ||
        frame.rgba.length != frame.patchWidth * frame.patchHeight * 4) {
      throw _invalidFrame;
    }
    final resized = width != frame.width || height != frame.height;
    if (frame.textureId case final id?) {
      if (id < 0 ||
          frame.rgba.isNotEmpty ||
          frame.tiles.isNotEmpty ||
          frame.patchWidth != 0 ||
          frame.patchHeight != 0) {
        throw _invalidFrame;
      }
      if (textureId == id && !resized) return;
      _clearAtlases();
      textureId = id;
      width = frame.width;
      height = frame.height;
      generation++;
      notifyListeners();
      return;
    }
    if (frame.rgba.isEmpty) {
      if (frame.tiles.isNotEmpty) throw _invalidFrame;
      return;
    }
    final full =
        frame.tiles.isEmpty &&
        frame.x == 0 &&
        frame.y == 0 &&
        frame.patchWidth == frame.width &&
        frame.patchHeight == frame.height;
    if (textureId != null && !full) throw _invalidFrame;
    final regions = full
        ? const <RdpTile>[]
        : frame.tiles.isNotEmpty
        ? List<RdpTile>.of(frame.tiles, growable: false)
        : [
            RdpTile(
              x: frame.x,
              y: frame.y,
              width: frame.patchWidth,
              height: frame.patchHeight,
              sourceX: 0,
              sourceY: 0,
            ),
          ];
    for (final t in regions) {
      if (t.x < 0 ||
          t.y < 0 ||
          t.width < 1 ||
          t.height < 1 ||
          t.x + t.width > frame.width ||
          t.y + t.height > frame.height ||
          t.sourceX < 0 ||
          t.sourceY < 0 ||
          t.sourceX + t.width > frame.patchWidth ||
          t.sourceY + t.height > frame.patchHeight) {
        throw _invalidFrame;
      }
    }
    if (resized && !full) _validateBase(frame, regions);

    final image = await decodeRdpPixels(
      frame.rgba,
      frame.patchWidth,
      frame.patchHeight,
    );
    if (_disposed) {
      image.dispose();
      return;
    }
    if (full || resized) {
      _clearAtlases();
    } else {
      _atlases.removeWhere((atlas) {
        if (!atlas.coveredBy(regions)) return false;
        atlas.image.dispose();
        return true;
      });
    }
    _atlases.add(_Atlas(image, regions));
    textureId = null;
    width = frame.width;
    height = frame.height;
    // Keep a tiny single-cell desktop in one image. On larger desktops,
    // retain at most 16 batches and three desktop equivalents of pixels.
    if (_atlases.length > 16 ||
        retainedPixels > width * height * 3 ||
        (_atlases.length > 1 && width <= _tileSize && height <= _tileSize)) {
      await _compact();
    }
    if (!_disposed) {
      generation++;
      notifyListeners();
    }
  }

  // Legacy atlas providers may send the initial desktop as multiple complete
  // grid cells. A sub-tile update cannot initialize a cell on its own.
  void _validateBase(RdpFrame frame, List<RdpTile> regions) {
    final columns = (frame.width + _tileSize - 1) ~/ _tileSize;
    final rows = (frame.height + _tileSize - 1) ~/ _tileSize;
    final covered = Uint8List(columns * rows);
    for (final t in regions) {
      final right = t.x + t.width;
      final bottom = t.y + t.height;
      for (var y = t.y ~/ _tileSize; y * _tileSize < bottom; y++) {
        for (var x = t.x ~/ _tileSize; x * _tileSize < right; x++) {
          final index = y * columns + x;
          if (covered[index] != 0) continue;
          if (t.x > x * _tileSize ||
              t.y > y * _tileSize ||
              right < math.min(frame.width, (x + 1) * _tileSize) ||
              bottom < math.min(frame.height, (y + 1) * _tileSize)) {
            throw _invalidFrame;
          }
          covered[index] = 1;
        }
      }
    }
    if (covered.contains(0)) throw _invalidFrame;
  }

  void _clearAtlases() {
    for (final previous in _atlases) {
      previous.image.dispose();
    }
    _atlases.clear();
  }

  Future<void> _compact() async {
    final recorder = ui.PictureRecorder();
    paint(ui.Canvas(recorder));
    final picture = recorder.endRecording();
    late final ui.Image image;
    try {
      image = await picture.toImage(width, height);
    } finally {
      picture.dispose();
    }
    if (_disposed) {
      image.dispose();
      return;
    }
    _clearAtlases();
    _atlases.add(_Atlas(image));
    compactions++;
  }

  void paint(ui.Canvas canvas) {
    for (final atlas in _atlases) {
      atlas.paint(canvas, _paint);
    }
  }

  /// Drop presentation images while the window is hidden. The next frame
  /// stream is opened from sequence zero, so the remote side sends a fresh
  /// base instead of a patch that depends on the released image.
  void suspend() {
    if (_disposed) return;
    _clearAtlases();
    textureId = null;
    width = 0;
    height = 0;
    generation++;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _clearAtlases();
    super.dispose();
  }
}

class RdpSurfacePainter extends CustomPainter {
  RdpSurfacePainter(this.surface) : super(repaint: surface);
  final RdpSurface surface;

  @override
  void paint(Canvas canvas, Size size) => surface.paint(canvas);

  @override
  bool shouldRepaint(RdpSurfacePainter oldDelegate) =>
      oldDelegate.surface != surface;
}
