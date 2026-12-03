enum TerminalFontWeight {
  regular(400),
  medium(500),
  semiBold(600);

  const TerminalFontWeight(this.value);

  final int value;
}

enum TerminalColorSchemeId {
  pagaDark,
  campbell,
  oneHalfDark,
  catppuccinMocha,
  tokyoNight,
  pureBlack,
}

enum TerminalCursorStyle { block, bar, underline }

final class TerminalAppearance {
  const TerminalAppearance({
    this.fontFamily = cascadiaMono,
    this.fontWeight = TerminalFontWeight.regular,
    this.lineHeight = defaultLineHeight,
    this.colorSchemeId = TerminalColorSchemeId.pagaDark,
    this.cursorStyle = TerminalCursorStyle.block,
  });

  static const cascadiaMono = 'Cascadia Mono';
  static const jetBrainsMono = 'JetBrains Mono';
  static const builtInFonts = [cascadiaMono, jetBrainsMono];
  static const defaultLineHeight = 1.25;
  static const lineHeights = [1.15, 1.2, defaultLineHeight, 1.35];

  final String fontFamily;
  final TerminalFontWeight fontWeight;
  final double lineHeight;
  final TerminalColorSchemeId colorSchemeId;
  final TerminalCursorStyle cursorStyle;

  TerminalAppearance copyWith({
    String? fontFamily,
    TerminalFontWeight? fontWeight,
    double? lineHeight,
    TerminalColorSchemeId? colorSchemeId,
    TerminalCursorStyle? cursorStyle,
  }) => TerminalAppearance(
    fontFamily: fontFamily ?? this.fontFamily,
    fontWeight: fontWeight ?? this.fontWeight,
    lineHeight: lineHeight ?? this.lineHeight,
    colorSchemeId: colorSchemeId ?? this.colorSchemeId,
    cursorStyle: cursorStyle ?? this.cursorStyle,
  );

  @override
  bool operator ==(Object other) =>
      other is TerminalAppearance &&
      fontFamily == other.fontFamily &&
      fontWeight == other.fontWeight &&
      lineHeight == other.lineHeight &&
      colorSchemeId == other.colorSchemeId &&
      cursorStyle == other.cursorStyle;

  @override
  int get hashCode => Object.hash(
    fontFamily,
    fontWeight,
    lineHeight,
    colorSchemeId,
    cursorStyle,
  );
}
