import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:crypto/crypto.dart';
import 'package:flutter/widgets.dart' show Matrix4;

import '../../application/rdp/desktop_tools.dart';
import 'rdp_surface.dart';

/// Rasterize just the remote texture (or its existing atlas) on demand. This
/// never subscribes to frames, consumes damage, reads a window, or changes the
/// presenter's CPU/GPU mode. Crop before readback, even on a 6K desktop.
class DesktopCapture(final RdpSurface surface) {
  bool _inFlight = false;

  // A Dart timeout cannot cancel a native readback. Do not start a second
  // one while an abandoned scene is still rendering or encoding.
  Future<T> _exclusive<T>(Future<T> Function() run) async {
    if (_inFlight) throw StateError('Desktop capture busy');
    _inFlight = true;
    try {
      return await run();
    } finally {
      _inFlight = false;
    }
  }

  Future<ui.Image> _raster(DesktopArea area, int edge) async {
    if (!surface.hasImage ||
        area.x < 0 ||
        area.y < 0 ||
        area.width < 1 ||
        area.height < 1 ||
        area.x + area.width > surface.width ||
        area.y + area.height > surface.height ||
        edge < 1 ||
        edge > 1600) {
      throw StateError('Desktop image unavailable');
    }
    final scale = min(1.0, edge / max(area.width, area.height));
    final width = max(1, (area.width * scale).round());
    final height = max(1, (area.height * scale).round());
    final builder = ui.SceneBuilder();
    final matrix = Matrix4.diagonal3Values(
      width / area.width,
      height / area.height,
      1,
    )..translateByDouble(-area.x.toDouble(), -area.y.toDouble(), 0, 1);
    builder.pushTransform(matrix.storage);
    ui.Picture? picture;
    if (surface.textureId case final texture?) {
      builder.addTexture(
        texture,
        width: surface.width.toDouble(),
        height: surface.height.toDouble(),
        filterQuality: scale < 1 ? ui.FilterQuality.low : ui.FilterQuality.none,
      );
    } else {
      final recorder = ui.PictureRecorder();
      surface.paint(ui.Canvas(recorder));
      picture = recorder.endRecording();
      builder.addPicture(ui.Offset.zero, picture);
    }
    builder.pop();
    final scene = builder.build();
    try {
      return await scene.toImage(width, height);
    } finally {
      scene.dispose();
      picture?.dispose();
    }
  }

  // Derive the comparison sample and, if necessary, smaller PNGs from
  // the same immutable image. Do not re-read a moving external texture.
  static Future<ui.Image> _scaled(ui.Image image, int edge) async {
    final longest = max(image.width, image.height);
    if (longest <= edge) return image.clone();
    final w = max(1, (image.width * edge / longest).round());
    final h = max(1, (image.height * edge / longest).round());
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawImageRect(
      image,
      ui.Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
      ui.Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()),
      ui.Paint()..filterQuality = ui.FilterQuality.low,
    );
    final picture = recorder.endRecording();
    try {
      return await picture.toImage(w, h);
    } finally {
      picture.dispose();
    }
  }

  static Future<Uint8List> _sample(ui.Image image, DesktopArea area) async {
    final thumbnail = await _scaled(image, desktopSampleEdgeFor(area));
    try {
      final data = await thumbnail.toByteData();
      if (data == null) throw StateError('Desktop sample unavailable');
      return Uint8List.sublistView(data);
    } finally {
      thumbnail.dispose();
    }
  }

  Future<Uint8List> sample(DesktopArea area, int edge) => _exclusive(() async {
    final image = await _raster(area, edge);
    try {
      return await _sample(image, area);
    } finally {
      image.dispose();
    }
  });

  Future<DesktopPixels> capture(
    DesktopArea area,
    int maxEdge, {
    bool forInput = true,
  }) => _exclusive(() async {
    // PNG encoding runs in the native engine. Keep base64 out of the UI
    // isolate and leave room in the MCP message for metadata and JSON.
    final source = await _raster(area, maxEdge);
    var image = source;
    try {
      while (true) {
        final data = await image.toByteData(format: ui.ImageByteFormat.png);
        if (data == null) break;
        if (data.lengthInBytes > 2 * 1024 * 1024) {
          final edge = max(image.width, image.height);
          if (edge <= 320) break;
          final next = await _scaled(source, max(320, edge * 3 ~/ 4));
          if (!identical(image, source)) image.dispose();
          image = next;
          continue;
        }
        final bytes = Uint8List.sublistView(data);
        final encoded = await _encode(bytes);
        return DesktopPixels(
          width: image.width,
          height: image.height,
          sample: forInput ? await _sample(image, area) : Uint8List(0),
          pngBase64: encoded.data,
          pngBytes: bytes,
          digest: encoded.digest,
        );
      }
    } finally {
      if (!identical(image, source)) image.dispose();
      source.dispose();
    }
    throw StateError('Desktop PNG unavailable');
  });

  // Only hash explicitly requested PNGs. Never retain the image or use the
  // lossy safety thumbnail to decide whether two observations are identical.
  static Future<({String data, String digest})> _encode(Uint8List bytes) =>
      Isolate.run(
        () => (
          data: base64Encode(bytes),
          digest: sha256.convert(bytes).toString(),
        ),
      );
}
