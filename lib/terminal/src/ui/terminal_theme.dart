import 'package:flutter/widgets.dart';

class const TerminalTheme({
  required final Color cursor,
  required final Color selection,
  required final Color foreground,
  required final Color background,
  required final Color black,
  required final Color white,
  required final Color red,
  required final Color green,
  required final Color yellow,
  required final Color blue,
  required final Color magenta,
  required final Color cyan,
  required final Color brightBlack,
  required final Color brightRed,
  required final Color brightGreen,
  required final Color brightYellow,
  required final Color brightBlue,
  required final Color brightMagenta,
  required final Color brightCyan,
  required final Color brightWhite,
  required final Color searchHitBackground,
  required final Color searchHitBackgroundCurrent,
  required final Color searchHitForeground,
}) {
  /// Selection overlays the cached row, so leave the glyphs and ANSI
  /// backgrounds visible even when the palette specifies an opaque color.
  Color get selectionOverlay =>
      selection.a > .4 ? selection.withValues(alpha: .4) : selection;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is TerminalTheme &&
          cursor == other.cursor &&
          selection == other.selection &&
          foreground == other.foreground &&
          background == other.background &&
          black == other.black &&
          red == other.red &&
          green == other.green &&
          yellow == other.yellow &&
          blue == other.blue &&
          magenta == other.magenta &&
          cyan == other.cyan &&
          white == other.white &&
          brightBlack == other.brightBlack &&
          brightRed == other.brightRed &&
          brightGreen == other.brightGreen &&
          brightYellow == other.brightYellow &&
          brightBlue == other.brightBlue &&
          brightMagenta == other.brightMagenta &&
          brightCyan == other.brightCyan &&
          brightWhite == other.brightWhite &&
          searchHitBackground == other.searchHitBackground &&
          searchHitBackgroundCurrent == other.searchHitBackgroundCurrent &&
          searchHitForeground == other.searchHitForeground;

  @override
  int get hashCode => Object.hashAll([
    cursor,
    selection,
    foreground,
    background,
    black,
    red,
    green,
    yellow,
    blue,
    magenta,
    cyan,
    white,
    brightBlack,
    brightRed,
    brightGreen,
    brightYellow,
    brightBlue,
    brightMagenta,
    brightCyan,
    brightWhite,
    searchHitBackground,
    searchHitBackgroundCurrent,
    searchHitForeground,
  ]);
}
