import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/painting.dart';
import 'package:pagashell/terminal/paga_terminal.dart';
import 'package:pagashell/terminal/src/ui/custom_glyphs.dart';
import 'package:pagashell/terminal/src/ui/palette_builder.dart';
import 'package:pagashell/terminal/src/ui/paragraph_cache.dart';

/// Encapsulates the logic for painting various terminal elements.
class TerminalPainter {
  TerminalPainter({
    required this._theme,
    required this._textStyle,
    required this._textScaler,
    double devicePixelRatio = 1.0,
  }) : _devicePixelRatio = _normalizeDevicePixelRatio(devicePixelRatio),
       _paragraphCache = ParagraphCache.acquire(_textStyle, _textScaler);

  static double _normalizeDevicePixelRatio(double value) =>
      value > 0 && value.isFinite ? value : 1.0;

  /// A lookup table from terminal colors to Flutter colors.
  late var _colorPalette = PaletteBuilder(_theme).build();

  /// [_colorPalette] 的 ARGB32 值，字形缓存键直接用整数颜色，命中时不分配 Color。
  late var _paletteValues = _argbValues(_colorPalette);
  late int _foreground = _theme.foreground.toARGB32();
  late int _background = _theme.background.toARGB32();

  static List<int> _argbValues(List<Color> colors) =>
      List<int>.generate(colors.length, (i) => colors[i].toARGB32());

  /// 共享的固定支撑线段落样式，与 [_textStyle] / [_textScaler] 同步更新。
  late ParagraphStyle _paragraphStyle = _textStyle.toParagraphStyle(
    _textScaler,
  );
  ParagraphStyle get paragraphStyle => _paragraphStyle;

  /// Size of each character in the terminal.
  double _rawCharWidth = 0;
  final List<bool> _canBatchAscii = [false, false, false, false];
  late var _cellSize = _measureCharSize();

  /// 已排版字形，按 [_textStyle] 与 [_textScaler] 在终端之间共享。
  /// 构造时即取得引用，尚未绘制的终端也能与释放操作成对。
  ParagraphCache _paragraphCache;

  /// 释放共享的字形缓存引用。
  void dispose() {
    ParagraphCache.release(_textStyle, _textScaler);
  }

  /// 绘制配置版本：样式、缩放、主题或系统字体变化时递增，
  /// 调用方据此丢弃按行录制的绘制结果。
  int get generation => _generation;
  int _generation = 0;

  /// 背景、光标与高亮绘制复用 Paint，避免逐格、逐帧分配。
  /// 背景矩形关闭抗锯齿并共享取整列边界，消除相邻色块发丝缝且不再向外多画 1px。
  final _backgroundPaint = Paint()..isAntiAlias = false;
  late final _decorationPaint = Paint()..strokeWidth = snapStrokeWidth(1);
  final _cursorPaint = Paint()..isAntiAlias = false;
  late final _customGlyphs = TerminalCustomGlyphs(
    devicePixelRatio: _devicePixelRatio,
  );

  double get devicePixelRatio => _devicePixelRatio;
  double _devicePixelRatio;
  set devicePixelRatio(double value) {
    final normalized = _normalizeDevicePixelRatio(value);
    if (normalized == _devicePixelRatio) return;
    _devicePixelRatio = normalized;
    _customGlyphs.devicePixelRatio = normalized;
    _decorationPaint.strokeWidth = snapStrokeWidth(1);
    _cellSize = _measureCharSize();
    _generation++;
  }

  @pragma('vm:prefer-inline')
  double snapToPhysicalPixel(double value) =>
      (value * _devicePixelRatio).roundToDouble() / _devicePixelRatio;

  @pragma('vm:prefer-inline')
  double _ceilToPhysicalPixel(double value) =>
      (value * _devicePixelRatio - 1e-6).ceilToDouble() / _devicePixelRatio;

  @pragma('vm:prefer-inline')
  double snapStrokeWidth(double logicalWidth) {
    final physical = (logicalWidth * _devicePixelRatio).roundToDouble();
    return (physical < 1 ? 1 : physical) / _devicePixelRatio;
  }

  TerminalStyle get textStyle => _textStyle;
  TerminalStyle _textStyle;
  set textStyle(TerminalStyle value) {
    if (value == _textStyle) return;
    ParagraphCache.release(_textStyle, _textScaler);
    _textStyle = value;
    _paragraphStyle = _textStyle.toParagraphStyle(_textScaler);
    _cellSize = _measureCharSize();
    _paragraphCache = ParagraphCache.acquire(_textStyle, _textScaler);
    _generation++;
  }

  TextScaler get textScaler => _textScaler;
  TextScaler _textScaler = TextScaler.linear(1.0);
  set textScaler(TextScaler value) {
    if (value == _textScaler) return;
    ParagraphCache.release(_textStyle, _textScaler);
    _textScaler = value;
    _paragraphStyle = _textStyle.toParagraphStyle(_textScaler);
    _cellSize = _measureCharSize();
    _paragraphCache = ParagraphCache.acquire(_textStyle, _textScaler);
    _generation++;
  }

  TerminalTheme get theme => _theme;
  TerminalTheme _theme;
  set theme(TerminalTheme value) {
    if (value == _theme) return;
    _theme = value;
    _foreground = value.foreground.toARGB32();
    _background = value.background.toARGB32();
    _colorPalette = PaletteBuilder(value).build();
    _paletteValues = _argbValues(_colorPalette);
    _generation++;
  }

  Size _measureCharSize() {
    const testM = 'mmmmmmmmmm';
    const testI = 'iiiiiiiiii';

    double measure(String text, {bool bold = false, bool italic = false}) {
      final textStyle = _textStyle.toTextStyle(bold: bold, italic: italic);
      final builder = ParagraphBuilder(_paragraphStyle);
      builder.pushStyle(textStyle.getTextStyle(textScaler: _textScaler));
      builder.addText(text);
      final paragraph = builder.build();
      paragraph.layout(const ParagraphConstraints(width: double.infinity));
      final width = paragraph.maxIntrinsicWidth / text.length;
      paragraph.dispose();
      return width;
    }

    final textStyle = _textStyle.toTextStyle();
    final builder = ParagraphBuilder(_paragraphStyle);
    builder.pushStyle(textStyle.getTextStyle(textScaler: _textScaler));
    builder.addText(testM);

    final paragraph = builder.build();
    paragraph.layout(const ParagraphConstraints(width: double.infinity));

    final rawWidth = paragraph.maxIntrinsicWidth / testM.length;
    final height = paragraph.height;
    paragraph.dispose();

    _rawCharWidth = rawWidth;
    for (var idx = 0; idx < 4; idx++) {
      final bold = idx & 1 != 0;
      final italic = idx & 2 != 0;
      if (rawWidth <= 0) {
        _canBatchAscii[idx] = false;
      } else {
        final wM = idx == 0
            ? rawWidth
            : measure(testM, bold: bold, italic: italic);
        final wI = measure(testI, bold: bold, italic: italic);
        _canBatchAscii[idx] =
            (wM - rawWidth).abs() <= 1e-3 && (wI - rawWidth).abs() <= 1e-3;
      }
    }

    final snappedWidth = rawWidth > 0
        ? math.max(1 / _devicePixelRatio, snapToPhysicalPixel(rawWidth))
        : rawWidth;
    return Size(snappedWidth, _ceilToPhysicalPixel(height));
  }

  /// The size of each character in the terminal.
  Size get cellSize => _cellSize;

  /// When the set of font available to the system changes, call this method to
  /// clear cached state related to font rendering.
  void clearFontCache() {
    _paragraphStyle = _textStyle.toParagraphStyle(_textScaler);
    _cellSize = _measureCharSize();
    ParagraphCache.clearAll();
    _generation++;
  }

  /// Paints the cursor based on the current cursor type.
  void paintCursor(
    Canvas canvas,
    Offset offset, {
    required TerminalCursorType cursorType,
    bool hasFocus = true,
  }) {
    final stroke = snapStrokeWidth(1);
    final rect = Rect.fromLTRB(
      snapToPhysicalPixel(offset.dx),
      snapToPhysicalPixel(offset.dy),
      snapToPhysicalPixel(offset.dx + _cellSize.width),
      snapToPhysicalPixel(offset.dy + _cellSize.height),
    );
    final paint = _cursorPaint..color = _theme.cursor;

    if (!hasFocus) {
      paint
        ..style = PaintingStyle.stroke
        ..strokeWidth = stroke;
      canvas.drawRect(rect.deflate(paint.strokeWidth * 0.5), paint);
      return;
    }

    paint.style = PaintingStyle.fill;
    switch (cursorType) {
      case TerminalCursorType.block:
        canvas.drawRect(rect, paint);
      case TerminalCursorType.underline:
        canvas.drawRect(
          Rect.fromLTRB(
            rect.left,
            rect.bottom - stroke,
            rect.right,
            rect.bottom,
          ),
          paint,
        );
      case TerminalCursorType.verticalBar:
        canvas.drawRect(
          Rect.fromLTWH(rect.left, rect.top, stroke, rect.height),
          paint,
        );
    }
  }

  @pragma('vm:prefer-inline')
  void paintHighlight(Canvas canvas, Offset offset, int length, Color color) {
    final endOffset = offset.translate(
      length * _cellSize.width,
      _cellSize.height,
    );

    final paint = _decorationPaint
      ..color = color
      ..style = PaintingStyle.fill;

    canvas.drawRect(Rect.fromPoints(offset, endOffset), paint);
  }

  @pragma('vm:prefer-inline')
  double _colX(double baseDx, int col) =>
      snapToPhysicalPixel(baseDx + col * _cellSize.width);

  /// Paints [line] to [canvas] at [offset]. The x offset of [offset] is usually
  /// 0, and the y offset is the top of the line.
  ///
  /// 分三遍绘制：
  /// 1. 合并相邻同色背景为共享边界的精确矩形（无 1px 越界、无发丝缝）；
  /// 2. 实心 Powerline 分隔符在文字之前绘制，既可微幅搭接同色背景消除非整数
  ///    DPI 接缝，又绝不会切掉连续分隔符尖端或遮挡相邻单元格文字；
  /// 3. 普通文字、图标与制表符/块元素逐格绘制，保持严格单元格对齐。
  void paintLine(Canvas canvas, Offset offset, BufferLine line) {
    final cellData = CellData.empty();
    final hasSolidPowerline = _paintLineBackground(
      canvas,
      offset,
      line,
      cellData,
    );
    if (hasSolidPowerline) {
      _paintSolidPowerlineRuns(canvas, offset, line, cellData);
    }

    final stored = line.storedColumns;
    final asciiRun = StringBuffer();
    var runStart = -1;
    var runCount = 0;
    ParagraphBuilder? runBuilder;
    var activeFg = 0;
    var activeStyleFlags = -1;
    var hasActiveSpan = false;
    double? cachedDy;

    void flushSingleCell(CellData single, int charCode, int column, int end) {
      final nerd = single.text == null && _isNerdGlyph(charCode);
      final paragraph = _paragraph(single, charCode, nerd);
      final x = _colX(offset.dx, column);
      if (nerd) {
        final clampedEnd = math.min(end, line.length);
        final right =
            end - column == 1 &&
                clampedEnd < line.length &&
                line.isBlankCell(clampedEnd)
            ? clampedEnd + 1
            : clampedEnd;
        _paintNerdGlyph(
          canvas,
          paragraph,
          Rect.fromLTRB(
            x,
            offset.dy,
            _colX(offset.dx, clampedEnd),
            offset.dy + _cellSize.height,
          ),
          _colX(offset.dx, right),
        );
        return;
      }
      final dy = snapToPhysicalPixel(
        ((_cellSize.height - paragraph.height) * 0.5).clamp(
          0.0,
          _cellSize.height,
        ),
      );
      canvas.drawParagraph(
        paragraph,
        Offset(x, snapToPhysicalPixel(offset.dy + dy)),
      );
    }

    void pushRunStyle(int fg, int styleFlags) {
      final builder = runBuilder!;
      if (hasActiveSpan) builder.pop();
      final style = _textStyle.toTextStyle(
        color: Color(fg),
        bold: styleFlags & ParagraphCache.bold != 0,
        italic: styleFlags & ParagraphCache.italic != 0,
        underline: styleFlags & ParagraphCache.underline != 0,
        strikethrough: styleFlags & ParagraphCache.strikethrough != 0,
      );
      builder.pushStyle(
        style
            .copyWith(letterSpacing: _cellSize.width - _rawCharWidth)
            .getTextStyle(textScaler: _textScaler),
      );
      activeFg = fg;
      activeStyleFlags = styleFlags;
      hasActiveSpan = true;
    }

    void flushAsciiRun() {
      if (runCount == 0) return;
      final builder = runBuilder!;
      final text = asciiRun.toString();
      asciiRun.clear();
      if (text.isNotEmpty) builder.addText(text);
      if (runCount == 1) {
        final single = CellData.empty();
        line.getCellData(runStart, single);
        final code = single.content & CellContent.codepointMask;
        runCount = 0;
        runBuilder = null;
        hasActiveSpan = false;
        activeStyleFlags = -1;
        flushSingleCell(single, code, runStart, runStart + 1);
        return;
      }
      if (hasActiveSpan) builder.pop();
      final paragraph = builder.build();
      paragraph.layout(const ParagraphConstraints(width: double.infinity));
      final dy = cachedDy ??= snapToPhysicalPixel(
        ((_cellSize.height - paragraph.height) * 0.5).clamp(
          0.0,
          _cellSize.height,
        ),
      );
      canvas.drawParagraph(
        paragraph,
        Offset(_colX(offset.dx, runStart), snapToPhysicalPixel(offset.dy + dy)),
      );
      paragraph.dispose();
      runCount = 0;
      runBuilder = null;
      hasActiveSpan = false;
      activeStyleFlags = -1;
    }

    for (var i = 0; i < stored;) {
      line.getCellData(i, cellData);
      final span = cellData.content >> CellContent.widthShift == 2 ? 2 : 1;
      final charCode = cellData.content & CellContent.codepointMask;
      final column = i;
      i += span;
      if (charCode == 0 || cellData.flags & CellFlags.invisible != 0) {
        flushAsciiRun();
        continue;
      }
      final styleFlags =
          (cellData.flags & CellFlags.bold != 0 ? ParagraphCache.bold : 0) |
          (cellData.flags & CellFlags.italic != 0 ? ParagraphCache.italic : 0) |
          (cellData.flags & CellFlags.underline != 0
              ? ParagraphCache.underline
              : 0) |
          (cellData.flags & CellFlags.strikethrough != 0
              ? ParagraphCache.strikethrough
              : 0);
      final isPlainSpace =
          charCode == 0x20 &&
          cellData.text == null &&
          styleFlags &
                  (ParagraphCache.underline | ParagraphCache.strikethrough) ==
              0;
      // 普通空格只在运行段内部随批次推进，行首/段间空格直接跳过以缩短绘制跨度。
      if (isPlainSpace && runCount == 0) {
        continue;
      }
      final isStyledSpace =
          charCode == 0x20 &&
          cellData.text == null &&
          styleFlags &
                  (ParagraphCache.underline | ParagraphCache.strikethrough) !=
              0;
      final canBatch =
          span == 1 &&
          cellData.text == null &&
          charCode >= 0x20 &&
          charCode <= 0x7E &&
          !isStyledSpace &&
          _canBatchAscii[styleFlags & 3] &&
          !(isPlainSpace &&
              activeStyleFlags &
                      (ParagraphCache.underline |
                          ParagraphCache.strikethrough) !=
                  0);
      if (canBatch) {
        if (isPlainSpace && runCount > 0) {
          asciiRun.writeCharCode(0x20);
          runCount++;
          continue;
        }
        final fg = _effectiveForegroundArgb(cellData);
        if (runCount == 0) {
          runStart = column;
          runBuilder = ParagraphBuilder(_paragraphStyle);
          pushRunStyle(fg, styleFlags);
        } else if (fg != activeFg || styleFlags != activeStyleFlags) {
          final buffered = asciiRun.toString();
          asciiRun.clear();
          if (buffered.isNotEmpty) runBuilder!.addText(buffered);
          pushRunStyle(fg, styleFlags);
        }
        // Replace underlined/struck spaces with NBSP so SkParagraph renders the line.
        asciiRun.writeCharCode(
          charCode == 0x20 &&
                  styleFlags &
                          (ParagraphCache.underline |
                              ParagraphCache.strikethrough) !=
                      0
              ? 0xA0
              : charCode,
        );
        runCount++;
        continue;
      }
      flushAsciiRun();
      if (isPlainSpace) continue;
      final x = _colX(offset.dx, column);
      if (span == 1 &&
          cellData.text == null &&
          TerminalCustomGlyphs.isCustomGlyph(charCode)) {
        final rect = Rect.fromLTRB(
          x,
          offset.dy,
          _colX(offset.dx, i),
          offset.dy + _cellSize.height,
        );
        if (!TerminalCustomGlyphs.isSolidPowerline(charCode)) {
          _customGlyphs.paintGlyph(
            canvas,
            rect,
            charCode,
            Color(_effectiveForegroundArgb(cellData)),
          );
        }
        _paintCellDecorations(canvas, rect, cellData);
        continue;
      }
      flushSingleCell(cellData, charCode, column, i);
    }
    flushAsciiRun();
  }

  /// 返回该行是否包含实心 Powerline 字形，普通输出行可零开销跳过第二遍扫描。
  bool _paintLineBackground(
    Canvas canvas,
    Offset offset,
    BufferLine line,
    CellData cellData,
  ) {
    int? runArgb;
    var runStart = 0;
    var runEnd = 0;
    var hasSolidPowerline = false;

    void flush() {
      final argb = runArgb;
      if (argb == null) return;
      _backgroundPaint.color = Color(argb);
      canvas.drawRect(
        Rect.fromLTRB(
          _colX(offset.dx, runStart),
          offset.dy,
          _colX(offset.dx, runEnd),
          offset.dy + _cellSize.height,
        ),
        _backgroundPaint,
      );
    }

    final stored = line.storedColumns;
    for (var i = 0; i < stored; i++) {
      line.getCellData(i, cellData);
      final span = cellData.content >> CellContent.widthShift == 2 ? 2 : 1;
      if (!hasSolidPowerline &&
          span == 1 &&
          cellData.text == null &&
          TerminalCustomGlyphs.isSolidPowerline(
            cellData.content & CellContent.codepointMask,
          )) {
        hasSolidPowerline = true;
      }
      final argb = _cellBackgroundArgb(cellData);
      if (argb != runArgb || i != runEnd) {
        flush();
        runArgb = argb;
        runStart = i;
      }
      runEnd = i + span;
      i += span - 1;
    }
    flush();
    return hasSolidPowerline;
  }

  void _paintSolidPowerlineRuns(
    Canvas canvas,
    Offset offset,
    BufferLine line,
    CellData cellData,
  ) {
    final neighbor = CellData.empty();
    final top = offset.dy;
    final bottom = offset.dy + _cellSize.height;

    // 左衔接字形（    等）从右向左绘制：右侧字形先向左侧同色背景微幅搭接，
    // 再由左侧字形的尖端/圆弧覆盖在其上，既消除接缝又绝不切尖。
    final stored = line.storedColumns;
    for (var i = stored - 1; i >= 0; i--) {
      line.getCellData(i, cellData);
      if (cellData.text != null ||
          cellData.flags & CellFlags.invisible != 0 ||
          cellData.content >> CellContent.widthShift == 2) {
        continue;
      }
      final cp = cellData.content & CellContent.codepointMask;
      if (!TerminalCustomGlyphs.isLeftJoiningPowerline(cp)) continue;
      final fg = _effectiveForegroundArgb(cellData);
      final left = _colX(offset.dx, i);
      final right = _colX(offset.dx, i + 1);
      double? joinLeft;
      if (i > 0) {
        line.getCellData(i - 1, neighbor);
        if (cellBackgroundColor(neighbor)?.toARGB32() == fg) {
          joinLeft = left - 0.5;
        }
      }
      _customGlyphs.paintSolidPowerline(
        canvas,
        Rect.fromLTRB(left, top, right, bottom),
        cp,
        Color(fg),
        joinLeft: joinLeft,
      );
    }

    // 右衔接字形（    等）从左向右绘制，对称处理。
    for (var i = 0; i < stored; i++) {
      line.getCellData(i, cellData);
      if (cellData.text != null ||
          cellData.flags & CellFlags.invisible != 0 ||
          cellData.content >> CellContent.widthShift == 2) {
        continue;
      }
      final cp = cellData.content & CellContent.codepointMask;
      if (!TerminalCustomGlyphs.isRightJoiningPowerline(cp)) continue;
      final fg = _effectiveForegroundArgb(cellData);
      final left = _colX(offset.dx, i);
      final right = _colX(offset.dx, i + 1);
      double? joinRight;
      if (i + 1 < line.length) {
        line.getCellData(i + 1, neighbor);
        if (cellBackgroundColor(neighbor)?.toARGB32() == fg) {
          joinRight = right + 0.5;
        }
      }
      _customGlyphs.paintSolidPowerline(
        canvas,
        Rect.fromLTRB(left, top, right, bottom),
        cp,
        Color(fg),
        joinRight: joinRight,
      );
    }
  }

  @pragma('vm:prefer-inline')
  int? _cellBackgroundArgb(CellData cellData) {
    if (cellData.flags & CellFlags.inverse != 0) {
      return _colorValue(cellData.foreground, _foreground);
    }
    if (cellData.background & CellColor.typeMask == CellColor.normal) {
      return null;
    }
    return _colorValue(cellData.background, _background);
  }

  /// The effective background color of a cell, or `null` when the cell uses
  /// the default background and nothing needs to be painted.
  @pragma('vm:prefer-inline')
  Color? cellBackgroundColor(CellData cellData) {
    if (cellData.flags & CellFlags.inverse != 0) {
      return resolveForegroundColor(cellData.foreground);
    }
    if (cellData.background & CellColor.typeMask == CellColor.normal) {
      return null;
    }
    return resolveBackgroundColor(cellData.background);
  }

  @pragma('vm:prefer-inline')
  int _effectiveForegroundArgb(CellData cellData) {
    final cellFlags = cellData.flags;
    var color = cellFlags & CellFlags.inverse == 0
        ? _colorValue(cellData.foreground, _foreground)
        : _colorValue(cellData.background, _background);
    if (cellFlags & CellFlags.faint != 0) {
      color = (color & 0x00FFFFFF) | 0x80000000;
    }
    return color;
  }

  void _paintCellDecorations(Canvas canvas, Rect cellRect, CellData cellData) {
    final cellFlags = cellData.flags;
    if (cellFlags & CellFlags.invisible != 0) return;
    final hasUnderline = cellFlags & CellFlags.underline != 0;
    final hasStrike = cellFlags & CellFlags.strikethrough != 0;
    if (!hasUnderline && !hasStrike) return;
    final paint = _decorationPaint
      ..color = Color(_effectiveForegroundArgb(cellData))
      ..style = PaintingStyle.stroke;
    if (hasUnderline) {
      final y = cellRect.bottom - 1;
      canvas.drawLine(
        Offset(cellRect.left, y),
        Offset(cellRect.right, y),
        paint,
      );
    }
    if (hasStrike) {
      final y = cellRect.top + cellRect.height * 0.5;
      canvas.drawLine(
        Offset(cellRect.left, y),
        Offset(cellRect.right, y),
        paint,
      );
    }
  }

  @pragma('vm:prefer-inline')
  static bool _isNerdGlyph(int codepoint) =>
      (codepoint >= 0xE000 &&
          codepoint <= 0xF8FF &&
          (codepoint < 0xE0A0 || codepoint > 0xE0D7)) ||
      (codepoint >= 0xF0000 && codepoint <= 0xFFFFD) ||
      (codepoint >= 0x100000 && codepoint <= 0x10FFFD);

  Paragraph _paragraph(CellData cellData, int charCode, bool nerd) {
    final cellFlags = cellData.flags;
    final color = _effectiveForegroundArgb(cellData);
    final cluster = cellData.text;

    final styleFlags =
        (cellFlags & CellFlags.bold != 0 ? ParagraphCache.bold : 0) |
        (cellFlags & CellFlags.italic != 0 ? ParagraphCache.italic : 0) |
        (cellFlags & CellFlags.underline != 0 ? ParagraphCache.underline : 0) |
        (cellFlags & CellFlags.strikethrough != 0
            ? ParagraphCache.strikethrough
            : 0);

    final glyphKey = ParagraphCache.glyphKey(
      cellData.content,
      color,
      styleFlags,
    );
    final clusterStyle = ParagraphCache.clusterStyle(color, styleFlags);
    var paragraph = cluster == null
        ? _paragraphCache.glyph(glyphKey)
        : _paragraphCache.cluster(cluster, clusterStyle);

    if (paragraph == null) {
      var style = _textStyle.toTextStyle(
        color: Color(color),
        bold: styleFlags & ParagraphCache.bold != 0,
        italic: styleFlags & ParagraphCache.italic != 0,
        underline: styleFlags & ParagraphCache.underline != 0,
        strikethrough: styleFlags & ParagraphCache.strikethrough != 0,
      );
      if (nerd) {
        // Prefer the proportional symbols even when the selected system font
        // bundles its own narrow Nerd glyphs. Keep the selected font as fallback.
        style = style.copyWith(
          fontFamily: TerminalStyle.symbolsFontFamily,
          fontFamilyFallback: [
            _textStyle.fontFamily,
            ..._textStyle.fontFamilyFallback,
          ],
          fontWeight: FontWeight.w400,
          fontStyle: FontStyle.normal,
        );
      }

      // Flutter does not draw an underline below a space which is not between
      // other regular characters. As only single characters are drawn, this
      // will never produce an underline below a space in the terminal. As a
      // workaround the regular space CodePoint 0x20 is replaced with
      // the CodePoint 0xA0. This is a non breaking space and a underline can be
      // drawn below it.
      var char = cluster ?? String.fromCharCode(charCode);
      if ((styleFlags &
                  (ParagraphCache.underline | ParagraphCache.strikethrough)) !=
              0 &&
          charCode == 0x20) {
        char = String.fromCharCode(0xA0);
      }

      final laidOut = ParagraphCache.layout(
        char,
        style,
        _textScaler,
        paragraphStyle: _paragraphStyle,
      );
      paragraph = cluster == null
          ? _paragraphCache.putGlyph(glyphKey, laidOut)
          : _paragraphCache.putCluster(cluster, clusterStyle, laidOut);
    }

    return paragraph;
  }

  void _paintNerdGlyph(
    Canvas canvas,
    Paragraph paragraph,
    Rect cell,
    double right,
  ) {
    final width = paragraph.maxIntrinsicWidth;
    if (width <= 0 || right <= cell.left) return;
    final scale = math.min(1.0, (right - cell.left) / width);
    final x = snapToPhysicalPixel(
      cell.left + math.max(0.0, (cell.width - width * scale) / 2),
    );
    final y = snapToPhysicalPixel(
      cell.top + (cell.height - paragraph.height * scale) / 2,
    );
    canvas
      ..save()
      ..clipRect(
        Rect.fromLTRB(cell.left, cell.top, right, cell.bottom),
        doAntiAlias: false,
      )
      ..translate(x, y)
      ..scale(scale)
      ..drawParagraph(paragraph, Offset.zero)
      ..restore();
  }

  /// ARGB32 value of [cellColor]; [fallback] is used for the default color.
  @pragma('vm:prefer-inline')
  int _colorValue(int cellColor, int fallback) {
    final colorValue = cellColor & CellColor.valueMask;
    switch (cellColor & CellColor.typeMask) {
      case CellColor.normal:
        return fallback;
      case CellColor.named:
      case CellColor.palette:
        return _paletteValues[colorValue];
      default:
        return colorValue | 0xFF000000;
    }
  }

  /// Get the effective foreground color for a cell from information encoded in
  /// [cellColor].
  @pragma('vm:prefer-inline')
  Color resolveForegroundColor(int cellColor) =>
      _resolveColor(cellColor, _theme.foreground);

  /// Get the effective background color for a cell from information encoded in
  /// [cellColor].
  @pragma('vm:prefer-inline')
  Color resolveBackgroundColor(int cellColor) =>
      _resolveColor(cellColor, _theme.background);

  Color _resolveColor(int cellColor, Color fallback) {
    final colorType = cellColor & CellColor.typeMask;
    final colorValue = cellColor & CellColor.valueMask;

    switch (colorType) {
      case CellColor.normal:
        return fallback;
      case CellColor.named:
      case CellColor.palette:
        return _colorPalette[colorValue];
      case CellColor.rgb:
      default:
        return Color(colorValue | 0xFF000000);
    }
  }
}
