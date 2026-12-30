import 'dart:typed_data';

/// A line in the PNG's top-left pixel coordinates, never host screen coordinates.
typedef DesktopTextLine = ({String text, int x, int y, int width, int height});

/// Local-only OCR. The second pass reads enlarged regions of the exact same
/// immutable PNG. A missing result must not prevent delivery of the screenshot.
abstract interface class DesktopTextRecognizer {
  Future<List<DesktopTextLine>> detect(
    Uint8List png, {
    required int width,
    required int height,
    required bool detail,
  });

  /// One result per requested rectangle, in the original order. Empty strings
  /// denote unreadable or ambiguous strips.
  Future<List<String>> reread(
    Uint8List png,
    List<DesktopTextLine> regions, {
    required bool detail,
  });
}
