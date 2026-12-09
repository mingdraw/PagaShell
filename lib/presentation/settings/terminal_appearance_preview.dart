import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:pagashell/terminal/paga_terminal.dart';
import 'package:pagashell/terminal/src/ui/painter.dart';

class TerminalAppearancePreview extends StatefulWidget {
  const TerminalAppearancePreview({
    required this.textStyle,
    required this.theme,
    required this.cursorType,
    super.key,
  });

  final TerminalStyle textStyle;
  final TerminalTheme theme;
  final TerminalCursorType cursorType;

  @override
  State<TerminalAppearancePreview> createState() =>
      _TerminalAppearancePreviewState();
}

class _TerminalAppearancePreviewState extends State<TerminalAppearancePreview> {
  TerminalPainter? _painter;

  @override
  Widget build(BuildContext context) {
    final scaler = MediaQuery.textScalerOf(context);
    final dpr = MediaQuery.devicePixelRatioOf(context);
    final painter = _painter ??= TerminalPainter(
      theme: widget.theme,
      textStyle: widget.textStyle,
      textScaler: scaler,
      devicePixelRatio: dpr,
    );
    painter
      ..theme = widget.theme
      ..textStyle = widget.textStyle
      ..textScaler = scaler
      ..devicePixelRatio = dpr;
    return ClipRRect(
      borderRadius: BorderRadius.circular(6),
      child: ColoredBox(
        color: widget.theme.background,
        child: SizedBox(
          width: double.infinity,
          height:
              painter.cellSize.height * _PreviewPainter.lines.length +
              TerminalPane.viewportPadding.vertical,
          child: CustomPaint(
            painter: _PreviewPainter(painter, widget.cursorType),
          ),
        ),
      ),
    );
  }

  @override
  void dispose() {
    _painter?.dispose();
    super.dispose();
  }
}

class _PreviewPainter extends CustomPainter {
  _PreviewPainter(this.painter, this.cursorType)
    : generation = painter.generation;

  final TerminalPainter painter;
  final TerminalCursorType cursorType;
  final int generation;

  static final lines = [
    _previewLine(const [_PreviewRun('Last login: Thu Dec 3 19:03')]),
    _previewLine(const [
      _PreviewRun('\uE0B6', foreground: 4),
      _PreviewRun('\uF179  ssh ', foreground: 0, background: 4, bold: true),
      _PreviewRun('\uE0B0', foreground: 4, background: 2),
      _PreviewRun(' ~ ', foreground: 0, background: 2),
      _PreviewRun('\uE0B0', foreground: 2, background: 5),
      _PreviewRun(' \uF017  19:03 ', foreground: 0, background: 5),
      _PreviewRun('\uE0B4', foreground: 5),
    ]),
    _previewLine(const [
      _PreviewRun('❯ ', foreground: 2),
      _PreviewRun('中文', wide: true),
      _PreviewRun(' / ABC 012 '),
    ]),
  ];

  @override
  void paint(Canvas canvas, Size size) {
    final left = painter.snapToPhysicalPixel(TerminalPane.viewportPadding.left);
    final top = painter.snapToPhysicalPixel(TerminalPane.viewportPadding.top);
    final cell = painter.cellSize;
    for (var i = 0; i < lines.length; i++) {
      painter.paintLine(canvas, Offset(left, top + cell.height * i), lines[i]);
    }
    painter.paintCursor(
      canvas,
      Offset(
        left + lines.last.length * cell.width,
        top + cell.height * (lines.length - 1),
      ),
      cursorType: cursorType,
    );
  }

  @override
  bool shouldRepaint(_PreviewPainter oldDelegate) =>
      oldDelegate.painter != painter ||
      oldDelegate.generation != generation ||
      oldDelegate.cursorType != cursorType;
}

class _PreviewRun {
  const _PreviewRun(
    this.text, {
    this.foreground,
    this.background,
    this.bold = false,
    this.wide = false,
  });

  final String text;
  final int? foreground;
  final int? background;
  final bool bold;
  final bool wide;
}

BufferLine _previewLine(List<_PreviewRun> runs) {
  int color(int? index) =>
      index == null ? CellColor.normal : CellColor.palette | index;
  final cells = <int>[
    for (final run in runs)
      for (final codepoint in run.text.runes) ...[
        color(run.foreground),
        color(run.background),
        run.bold ? CellFlags.bold : 0,
        ((run.wide ? 2 : 1) << CellContent.widthShift) | codepoint,
        if (run.wide) ...[0, 0, 0, 0],
      ],
  ];
  return BufferLine(cells.length ~/ 4, cells: Uint32List.fromList(cells));
}
