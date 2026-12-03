import 'package:flutter/widgets.dart';
import 'package:pagashell/terminal/paga_terminal.dart';

import '../../domain/entities/terminal_appearance.dart';

extension TerminalAppearanceStyle on TerminalAppearance {
  TerminalStyle textStyle(
    double fontSizePt,
    TargetPlatform platform,
    double dpr,
  ) => TerminalStyle(
    fontSize: terminalFontSizeToLogicalPixels(
      fontSizePt,
      platform,
      devicePixelRatio: dpr,
    ),
    fontFamily: fontFamily,
    fontWeight: switch (fontWeight) {
      TerminalFontWeight.regular => FontWeight.w400,
      TerminalFontWeight.medium => FontWeight.w500,
      TerminalFontWeight.semiBold => FontWeight.w600,
    },
    height: lineHeight,
  );

  TerminalCursorType get cursorType => switch (cursorStyle) {
    TerminalCursorStyle.block => TerminalCursorType.block,
    TerminalCursorStyle.bar => TerminalCursorType.verticalBar,
    TerminalCursorStyle.underline => TerminalCursorType.underline,
  };
}

extension TerminalPalette on TerminalColorSchemeId {
  TerminalTheme get theme => switch (this) {
    TerminalColorSchemeId.pagaDark => TerminalThemes.pagaDark,
    TerminalColorSchemeId.campbell => TerminalThemes.campbell,
    TerminalColorSchemeId.oneHalfDark => TerminalThemes.oneHalfDark,
    TerminalColorSchemeId.catppuccinMocha => TerminalThemes.catppuccinMocha,
    TerminalColorSchemeId.tokyoNight => TerminalThemes.tokyoNight,
    TerminalColorSchemeId.pureBlack => TerminalThemes.pureBlack,
  };

  Color get toolbarBackground =>
      Color.lerp(theme.background, theme.foreground, 0.035)!;
  Color get toolbarBorder =>
      Color.lerp(theme.background, theme.foreground, 0.14)!;
}
