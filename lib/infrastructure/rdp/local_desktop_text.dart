import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';

import '../../domain/rdp/desktop_text_recognizer.dart';

/// Reads only the PNG passed by the authorized desktop capture. No system
/// screenshots, clipboard, temporary files or network OCR services.
class LocalDesktopText implements DesktopTextRecognizer {
  const LocalDesktopText();

  static const _channel = MethodChannel('pagashell/desktopText');
  static const _strip = 80;
  static const _maxBytes = 2 * 1024 * 1024;
  static final _executable = Platform.isLinux
      ? '/usr/bin/tesseract'
      : Platform.isWindows
      ? r'C:\Program Files\Tesseract-OCR\tesseract.exe'
      : null;

  static bool _small(int width, int height) =>
      width > 0 &&
      height > 0 &&
      width <= 800 &&
      height <= 800 &&
      width * height <= 240000;

  @override
  Future<List<DesktopTextLine>> detect(
    Uint8List png, {
    required int width,
    required int height,
    required bool detail,
  }) async {
    if (png.isEmpty || png.length > _maxBytes) return const [];
    if (!Platform.isMacOS) {
      final executable = _executable;
      if (executable == null || !File(executable).existsSync()) {
        return const [];
      }
    }
    // Small zooms can contain glyphs only a few pixels high. Read them at
    // 2x, then map outward to the original PNG for the independent strip
    // pass. The model still gets the original pixels and coordinate system.
    if (detail && _small(width, height)) {
      final larger = await _magnify(png);
      if (larger != null && larger.length <= _maxBytes) {
        final lines = await _recognize(larger, detail);
        return [
          for (final l in lines)
            (
              text: l.text,
              x: l.x ~/ 2,
              y: l.y ~/ 2,
              width: (l.x + l.width + 1) ~/ 2 - l.x ~/ 2,
              height: (l.y + l.height + 1) ~/ 2 - l.y ~/ 2,
            ),
        ];
      }
    }
    return _recognize(png, detail);
  }

  static Future<List<DesktopTextLine>> _recognize(
    Uint8List png,
    bool detail,
  ) async {
    if (png.isEmpty || png.length > _maxBytes) return const [];
    if (!Platform.isMacOS) return _tesseract(png, detail);
    final result = await _channel.invokeListMethod<Object?>('recognize', {
      'png': png,
      'detail': detail,
    });
    if (result == null || result.length > 256) return const [];
    return [
      for (final line in result)
        if (line case [
          final String text,
          final int x,
          final int y,
          final int width,
          final int height,
        ])
          (text: text, x: x, y: y, width: width, height: height),
    ];
  }

  @override
  Future<List<String>> reread(
    Uint8List png,
    List<DesktopTextLine> regions, {
    required bool detail,
  }) async {
    if (regions.isEmpty || regions.length > 8) return const [];
    // Put each crop in a separate band. One OCR call rechecks every candidate
    // without fetching another remote frame or re-uploading the full picture.
    final sheet = await _magnify(png, regions: regions);
    if (sheet == null) return const [];
    final rows = List.generate(regions.length, (_) => <DesktopTextLine>[]);
    for (final line in await _recognize(sheet, detail)) {
      final index = line.y ~/ _strip;
      if (line.y < 0 ||
          index >= rows.length ||
          line.y + line.height > (index + 1) * _strip) {
        continue;
      }
      rows[index].add(line);
    }
    return [
      for (final row in rows)
        (row..sort((a, b) => a.x.compareTo(b.x))).map((l) => l.text).join(' '),
    ];
  }

  // OCR engines often omit a lone wrapped character (e.g. the last digit of
  // an identifier). Repeating OCR on the first line would confirm a prefix.
  // Inspect only a tiny patch below each candidate; never guess the suffix.
  static Future<Set<int>> _continuations(
    ui.Image source,
    List<DesktopTextLine> regions,
  ) async {
    const w = 48, h = 12;
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    final paint = ui.Paint()..filterQuality = ui.FilterQuality.low;
    for (var i = 0; i < regions.length; i++) {
      final r = regions[i];
      final y = r.y + r.height + 1;
      final span = r.height * 4;
      if (r.text.length < 8 ||
          r.width < span ||
          y + r.height > source.height ||
          r.x + span > source.width) {
        continue;
      }
      canvas.drawImageRect(
        source,
        ui.Rect.fromLTWH(
          r.x.toDouble(),
          y.toDouble(),
          span.toDouble(),
          r.height.toDouble(),
        ),
        ui.Rect.fromLTWH(0, (i * h).toDouble(), w.toDouble(), h.toDouble()),
        paint,
      );
    }
    final picture = recorder.endRecording();
    try {
      final sample = await picture.toImage(w, h * regions.length);
      try {
        final bytes = await sample.toByteData();
        if (bytes == null) return const {};
        final wrapped = <int>{};
        for (var i = 0; i < regions.length; i++) {
          var ink = 0;
          var rest = 0;
          for (var y = 0; y < h; y++) {
            final row = (i * h + y) * w * 4;
            final background = bytes.getUint8(row + (w - 1) * 4 + 1);
            for (var x = 0; x < w - 1; x++) {
              if ((bytes.getUint8(row + x * 4 + 1) - background).abs() < 36) {
                continue;
              }
              if (x < 18) {
                ink++;
              } else {
                rest++;
              }
            }
          }
          if (ink >= 5 && rest < 3) wrapped.add(i);
        }
        return wrapped;
      } finally {
        sample.dispose();
      }
    } finally {
      picture.dispose();
    }
  }

  static Future<Uint8List?> _magnify(
    Uint8List png, {
    List<DesktopTextLine>? regions,
  }) async {
    final codec = await ui.instantiateImageCodec(png);
    try {
      final source = (await codec.getNextFrame()).image;
      try {
        final paint = ui.Paint()..filterQuality = ui.FilterQuality.medium;
        if (regions == null) {
          if (!_small(source.width, source.height)) return null;
          final recorder = ui.PictureRecorder();
          ui.Canvas(recorder)
            ..scale(2)
            ..drawImage(source, ui.Offset.zero, paint);
          return await _encode(recorder, source.width * 2, source.height * 2);
        }
        final wrapped = await _continuations(source, regions);
        if (wrapped.length == regions.length) return null;
        final bounds = ui.Rect.fromLTWH(
          0,
          0,
          source.width.toDouble(),
          source.height.toDouble(),
        );
        final recorder = ui.PictureRecorder();
        final canvas = ui.Canvas(recorder);
        canvas.drawColor(const ui.Color(0xffffffff), ui.BlendMode.src);
        final width = min(
          1250,
          regions.map((l) => l.width * 3 + 36).reduce(max),
        );
        for (var i = 0; i < regions.length; i++) {
          if (wrapped.contains(i)) continue;
          final r = regions[i];
          final rect = ui.Rect.fromLTWH(
            r.x.toDouble(),
            r.y.toDouble(),
            r.width.toDouble(),
            r.height.toDouble(),
          ).inflate(3).intersect(bounds);
          if (rect.isEmpty) continue;
          final scale = min(
            3.0,
            min((width - 12) / rect.width, (_strip - 12) / rect.height),
          );
          final h = rect.height * scale;
          canvas.drawImageRect(
            source,
            rect,
            ui.Rect.fromLTWH(
              6,
              i * _strip + (_strip - h) / 2,
              rect.width * scale,
              h,
            ),
            paint,
          );
        }
        return await _encode(recorder, width, _strip * regions.length);
      } finally {
        source.dispose();
      }
    } finally {
      codec.dispose();
    }
  }

  static Future<Uint8List?> _encode(
    ui.PictureRecorder recorder,
    int width,
    int height,
  ) async {
    final picture = recorder.endRecording();
    try {
      final image = await picture.toImage(width, height);
      try {
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        return bytes == null ? null : Uint8List.sublistView(bytes);
      } finally {
        image.dispose();
      }
    } finally {
      picture.dispose();
    }
  }

  // Optional system installation. Never look up a binary in the working
  // directory or shell PATH. Restrict both the job duration and its output.
  static Future<List<DesktopTextLine>> _tesseract(
    Uint8List png,
    bool detail,
  ) async {
    final executable = _executable;
    if (executable == null) return const [];
    final process = await Process.start(
      executable,
      [
        'stdin',
        'stdout',
        '-l',
        detail ? 'eng+chi_sim+chi_tra' : 'eng',
        '--psm',
        '11',
        'tsv',
      ],
      workingDirectory: File(executable).parent.path,
      includeParentEnvironment: false,
      environment: {
        'OMP_THREAD_LIMIT': '1',
        if (Platform.isWindows)
          'SystemRoot': Platform.environment['SystemRoot'] ?? r'C:\Windows',
      },
    );
    final bytes = BytesBuilder(copy: false);
    Future<void> collect() async {
      await for (final chunk in process.stdout) {
        if (bytes.length + chunk.length > 128 * 1024) {
          throw const FormatException();
        }
        bytes.add(chunk);
      }
    }

    Future<void> write() async {
      process.stdin.add(png);
      await process.stdin.close();
    }

    try {
      await Future.wait([
        collect(),
        process.stderr.drain<void>(),
        write(),
        process.exitCode.then<void>((code) {
          if (code != 0) throw const FormatException();
        }),
      ], eagerError: true).timeout(const Duration(milliseconds: 1100));
    } on Object {
      process.kill();
      return const [];
    }
    return parseLines(utf8.decode(bytes.takeBytes()));
  }

  /// TSV level 5 is a word. Preserve the page/block/paragraph/line identity
  /// so two nearby columns cannot confirm each other.
  static List<DesktopTextLine> parseLines(String tsv) {
    final lines = <String, DesktopTextLine>{};
    for (final row in const LineSplitter().convert(tsv)) {
      final fields = row.split('\t');
      if (fields.length != 12 || fields.first != '5') continue;
      final key = fields.sublist(1, 5).join('/');
      final word = fields[11].trim();
      if (word.isEmpty) continue;
      final x = int.tryParse(fields[6]), y = int.tryParse(fields[7]);
      final w = int.tryParse(fields[8]), h = int.tryParse(fields[9]);
      if (x == null || y == null || w == null || h == null) return const [];
      if (x < 0 || y < 0 || w <= 0 || h <= 0 || x + w > 1600 || y + h > 1600) {
        return const [];
      }
      final old = lines[key];
      final left = old == null ? x : min(old.x, x);
      final top = old == null ? y : min(old.y, y);
      final text = old == null ? word : '${old.text} $word';
      if (text.length > 256) return const [];
      lines[key] = (
        text: text,
        x: left,
        y: top,
        width: max(x + w, old == null ? 0 : old.x + old.width) - left,
        height: max(y + h, old == null ? 0 : old.y + old.height) - top,
      );
      if (lines.length > 256) return const [];
    }
    return lines.values.toList();
  }
}
