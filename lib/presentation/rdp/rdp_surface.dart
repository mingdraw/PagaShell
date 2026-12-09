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
  _Atlas(this.image);
  final ui.Image image;
  int get pixels => image.width * image.height;

  final _tiles = <int, _Tile>{};
  _AtlasBatch? _batch;
  bool get isEmpty => _tiles.isEmpty;

  void add(int index, _Tile tile) {
    _tiles[index] = tile;
    _batch = null;
  }

  void remove(int index) {
    _tiles.remove(index);
    _batch = null;
  }

  _AtlasBatch get batch => _batch ??= _AtlasBatch(_tiles.values);
}

class _Tile {
  _Tile(this.atlas, this.source, this.destination);
  final _Atlas atlas;
  final Rect source;
  final Rect destination;
}

class _AtlasBatch {
  _AtlasBatch(Iterable<_Tile> tiles)
    : transforms = Float32List(tiles.length * 4),
      sources = Float32List(tiles.length * 4) {
    var offset = 0;
    for (final tile in tiles) {
      // RSTransform: identity rotation/scale, translation to the output tile.
      transforms[offset] = 1;
      transforms[offset + 2] = tile.destination.left;
      transforms[offset + 3] = tile.destination.top;
      sources[offset] = tile.source.left;
      sources[offset + 1] = tile.source.top;
      sources[offset + 2] = tile.source.right;
      sources[offset + 3] = tile.source.bottom;
      offset += 4;
    }
  }
  final Float32List transforms;
  final Float32List sources;
}

/// One upload per native atlas, then GPU source-rectangle draws. Updates must be
/// applied serially. Only changed tile slots and their atlas batches are touched.
/// Retained atlas storage is bounded by compaction.
class RdpSurface extends ChangeNotifier {
  int width = 0;
  int height = 0;
  int generation = 0;
  int compactions = 0;
  int? textureId;
  _Atlas? _fullAtlas;
  List<_Tile?> _tiles = [];
  final Set<_Atlas> _atlases = {};
  // The packed atlas has a one-pixel gutter for bilinear sampling only.
  final _paint = ui.Paint()
    ..filterQuality = ui.FilterQuality.low
    ..isAntiAlias = false;
  bool _disposed = false;

  int get retainedPixels =>
      _atlases.fold(0, (sum, atlas) => sum + atlas.pixels);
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
    if (frame.textureId case final id?) {
      if (id < 0 ||
          frame.rgba.isNotEmpty ||
          frame.tiles.isNotEmpty ||
          frame.patchWidth != 0 ||
          frame.patchHeight != 0) {
        throw _invalidFrame;
      }
      if (textureId == id && width == frame.width && height == frame.height) {
        return;
      }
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
    final regions = frame.tiles.isEmpty
        ? [
            RdpTile(
              x: frame.x,
              y: frame.y,
              width: frame.patchWidth,
              height: frame.patchHeight,
              sourceX: 0,
              sourceY: 0,
            ),
          ]
        : frame.tiles;
    for (final region in regions) {
      if (region.x < 0 ||
          region.y < 0 ||
          region.width < 1 ||
          region.height < 1 ||
          region.x + region.width > frame.width ||
          region.y + region.height > frame.height ||
          region.sourceX < 0 ||
          region.sourceY < 0 ||
          region.sourceX + region.width > frame.patchWidth ||
          region.sourceY + region.height > frame.patchHeight) {
        throw _invalidFrame;
      }
    }
    final created = <_Atlas>{};
    var transferred = false;
    try {
      final atlas = _Atlas(
        await decodeRdpPixels(frame.rgba, frame.patchWidth, frame.patchHeight),
      );
      created.add(atlas);
      if (_disposed) return;
      if (full) {
        width = frame.width;
        height = frame.height;
        textureId = null;
        _setFullAtlas(atlas);
        transferred = true;
        generation++;
        notifyListeners();
        return;
      }
      final resized = width != frame.width || height != frame.height;
      final columns = (frame.width + _tileSize - 1) ~/ _tileSize;
      final rows = (frame.height + _tileSize - 1) ~/ _tileSize;
      final oldFull = resized ? null : _fullAtlas;
      // Validate and merge the entire frame before changing the painted surface.
      final updates = <int, _Tile>{};
      for (final region in regions) {
        final target = Rect.fromLTWH(
          region.x.toDouble(),
          region.y.toDouble(),
          region.width.toDouble(),
          region.height.toDouble(),
        );
        for (
          var y = region.y ~/ _tileSize;
          y <= (region.y + region.height - 1) ~/ _tileSize;
          y++
        ) {
          for (
            var x = region.x ~/ _tileSize;
            x <= (region.x + region.width - 1) ~/ _tileSize;
            x++
          ) {
            final index = y * columns + x;
            final destination = Rect.fromLTWH(
              (x * _tileSize).toDouble(),
              (y * _tileSize).toDouble(),
              math.min(_tileSize, frame.width - x * _tileSize).toDouble(),
              math.min(_tileSize, frame.height - y * _tileSize).toDouble(),
            );
            final overlap = destination.intersect(target);
            final source = overlap.shift(
              Offset(
                (region.sourceX - region.x).toDouble(),
                (region.sourceY - region.y).toDouble(),
              ),
            );
            if (overlap == destination) {
              // Native atlas entries always cover a complete tile, including
              // the clipped right/bottom edges. This path does no rasterization.
              updates[index] = _Tile(atlas, source, destination);
            } else {
              // Single-rectangle providers can also submit sub-tile updates.
              // Only that tile is flattened; native atlas frames skip this path.
              final previous =
                  updates[index] ??
                  (oldFull != null
                      ? _Tile(oldFull, destination, destination)
                      : resized || _tiles.isEmpty
                      ? null
                      : _tiles[index]);
              if (previous == null) throw _invalidFrame;
              final recorder = ui.PictureRecorder();
              final canvas = ui.Canvas(recorder);
              canvas.drawImageRect(
                previous.atlas.image,
                previous.source,
                Rect.fromLTWH(0, 0, destination.width, destination.height),
                ui.Paint(),
              );
              canvas.drawImageRect(
                atlas.image,
                source,
                overlap.shift(-destination.topLeft),
                ui.Paint()..blendMode = ui.BlendMode.src,
              );
              final picture = recorder.endRecording();
              late final ui.Image image;
              try {
                image = await picture.toImage(
                  destination.width.toInt(),
                  destination.height.toInt(),
                );
              } finally {
                picture.dispose();
              }
              final merged = _Atlas(image);
              created.add(merged);
              if (_disposed) return;
              updates[index] = _Tile(
                merged,
                Rect.fromLTWH(0, 0, destination.width, destination.height),
                destination,
              );
            }
          }
        }
      }
      final tileCount = columns * rows;
      if (resized || (oldFull == null && _tiles.isEmpty)) {
        if (updates.length != tileCount) throw _invalidFrame;
        _clearAtlases();
        _tiles = List<_Tile?>.filled(tileCount, null);
      } else if (oldFull != null) {
        // Expand the full image into tile references exactly once, on the first
        // patch. Further patches update the same slots in place.
        _tiles = List<_Tile?>.filled(tileCount, null);
        _fullAtlas = null;
        for (var index = 0; index < tileCount; index++) {
          if (updates.containsKey(index)) continue;
          final x = index % columns * _tileSize;
          final y = index ~/ columns * _tileSize;
          final rect = Rect.fromLTWH(
            x.toDouble(),
            y.toDouble(),
            math.min(_tileSize, width - x).toDouble(),
            math.min(_tileSize, height - y).toDouble(),
          );
          _putTile(index, _Tile(oldFull, rect, rect));
        }
        if (oldFull.isEmpty) {
          _atlases.remove(oldFull);
          oldFull.image.dispose();
        }
      }
      for (final MapEntry(:key, :value) in updates.entries) {
        _putTile(key, value);
      }
      width = frame.width;
      height = frame.height;
      for (final atlas in created) {
        if (!_atlases.contains(atlas)) atlas.image.dispose();
      }
      transferred = true;
      // Small atlases can stay below the pixel limit while adding many draws.
      if (_atlases.length > 16 || retainedPixels > width * height * 3) {
        await _compact();
      }
      if (!_disposed) {
        generation++;
        notifyListeners();
      }
    } finally {
      if (!transferred) {
        for (final atlas in created) {
          atlas.image.dispose();
        }
      }
    }
  }

  void _putTile(int index, _Tile tile) {
    final previous = _tiles[index]?.atlas;
    if (previous != null && previous != tile.atlas) {
      previous.remove(index);
      if (previous.isEmpty) {
        _atlases.remove(previous);
        previous.image.dispose();
      }
    }
    _tiles[index] = tile;
    tile.atlas.add(index, tile);
    _atlases.add(tile.atlas);
  }

  void _setFullAtlas(_Atlas atlas) {
    _clearAtlases();
    _atlases.add(atlas);
    _fullAtlas = atlas;
  }

  void _clearAtlases() {
    for (final previous in _atlases) {
      previous.image.dispose();
    }
    _atlases.clear();
    _fullAtlas = null;
    _tiles = [];
  }

  Future<void> _compact() async {
    // A mostly-replaced large atlas can be pinned by one unchanged tile. Bound
    // that fragmentation instead of retaining every historical GPU allocation.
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
    _setFullAtlas(_Atlas(image));
    compactions++;
  }

  void paint(ui.Canvas canvas) {
    final full = _fullAtlas;
    if (full != null) {
      canvas.drawImage(full.image, Offset.zero, _paint);
      return;
    }
    // Submit one sprite batch per retained atlas instead of crossing into the
    // engine separately for every 128-pixel tile.
    for (final atlas in _atlases) {
      final batch = atlas.batch;
      canvas.drawRawAtlas(
        atlas.image,
        batch.transforms,
        batch.sources,
        null,
        null,
        null,
        _paint,
      );
    }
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
