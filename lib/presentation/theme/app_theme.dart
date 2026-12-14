import 'package:flutter/widgets.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../domain/entities/host_label_catalog.dart';
import '../../domain/entities/sidebar_state.dart';

class HostTagPillStyle {
  const HostTagPillStyle({
    required this.background,
    required this.border,
    required this.foreground,
  });

  final Color background;
  final Color border;
  final Color foreground;
}

class WelcomeHostIconStyle {
  const WelcomeHostIconStyle({
    required this.background,
    required this.border,
    required this.foreground,
    this.accent,
  });

  final Color background;
  final Color border;
  final Color foreground;
  final Color? accent;
}

/// 应用外壳使用 shadcn Neutral 主题；终端配色独立。
abstract final class AppTheme {
  static const Color terminalBackground = Color(0xFF09090B);
  static const Color terminalForeground = Color(0xFFCDD2DA);
  static const Color terminalMutedForeground = Color(0xFF8B939F);
  static const Color terminalSearchMatch = Color(0x4460A5FA);
  static const Color terminalSearchSelected = Color(0xFFE8B93E);
  static const Color terminalSearchOption = Color(0xFF93C5FD);
  static const Color terminalBorder = Color(0xFF24282F);
  static const Color terminalSelectedBorder = Color(0xFF536A80);
  static const Color terminalControlBackground = Color(0xFF181C22);
  static const Color serverStatusCpuColor = Color(0xFF69CBA5);
  static const Color serverStatusLoadColor = Color(0xFFE2A66D);
  static const Color serverStatusMemoryColor = Color(0xFF83A9ED);
  static const Color serverStatusDiskColor = Color(0xFFB59BE3);
  static const Color serverStatusWarningColor = Color(0xFFE3B76A);

  static final shadcn.ColorScheme terminalColors = shadcn.ColorSchemes.darkZinc
      .copyWith(
        background: () => terminalBackground,
        foreground: () => terminalForeground,
        card: () => terminalBackground,
        cardForeground: () => terminalForeground,
        popover: () => terminalControlBackground,
        popoverForeground: () => terminalForeground,
        primary: () => terminalForeground,
        primaryForeground: () => terminalBackground,
        secondary: () => terminalControlBackground,
        secondaryForeground: () => terminalForeground,
        muted: () => terminalControlBackground,
        mutedForeground: () => terminalMutedForeground,
        accent: () => terminalControlBackground,
        accentForeground: () => terminalForeground,
        border: () => terminalBorder,
        destructive: () => StatusColors.failed,
      );

  /// 终端工作区只继承平台、字体与缩放，配色固定为终端深色。
  static shadcn.ThemeData terminalTheme(BuildContext context) =>
      shadcn.Theme.of(context).copyWith(colorScheme: () => terminalColors);

  static Color background(BuildContext context) =>
      shadcn.Theme.of(context).colorScheme.background;

  static Color surface(BuildContext context) =>
      shadcn.Theme.of(context).colorScheme.brightness == Brightness.dark
      ? const Color(0xFF18181B)
      : const Color(0xFFF4F4F5);

  static Color sidebar(BuildContext context) =>
      shadcn.Theme.of(context).colorScheme.brightness == Brightness.dark
      ? const Color(0xFF111113)
      : const Color(0xFFFAFAFA);

  static Color border(BuildContext context) =>
      shadcn.Theme.of(context).colorScheme.border;

  static Color fileSelectionBackground(BuildContext context) =>
      shadcn.Theme.of(context).colorScheme.brightness == Brightness.dark
      ? const Color(0xFF1E3A5F)
      : const Color(0xFFDBEAFE);

  static Color fileSelectionForeground(BuildContext context) =>
      shadcn.Theme.of(context).colorScheme.brightness == Brightness.dark
      ? const Color(0xFFEFF6FF)
      : const Color(0xFF1E3A8A);

  static Color menuDanger(BuildContext context) =>
      shadcn.Theme.of(context).colorScheme.brightness == Brightness.dark
      ? const Color(0xFFF87171)
      : const Color(0xFFB91C1C);

  static Color agentMentionForeground(BuildContext context) =>
      shadcn.Theme.of(context).colorScheme.brightness == Brightness.dark
      ? const Color(0xFF93C5FD)
      : const Color(0xFF1D4ED8);

  static Color localForwardAccent(BuildContext context) =>
      shadcn.Theme.of(context).colorScheme.brightness == Brightness.dark
      ? const Color(0xFF60A5FA)
      : const Color(0xFF2563EB);

  static Color remoteForwardAccent(BuildContext context) =>
      shadcn.Theme.of(context).colorScheme.brightness == Brightness.dark
      ? const Color(0xFFC084FC)
      : const Color(0xFF7C3AED);

  static const double sessionPaneTopMargin = 4;
  static const double sessionTabBarHeight =
      windowHeaderHeight - sessionPaneTopMargin;
  static const double sessionTabMinWidth = 150;
  static const Duration sessionTabScrollDuration = Duration(milliseconds: 180);
  static const double macSessionPaneRadius = 16;

  static BorderRadius sessionPaneRadius(BuildContext context) {
    final theme = shadcn.Theme.of(context);
    // 内容四角统一；macOS 使用贴近窗口轮廓的尺寸，其余平台沿用主题。
    return theme.platform == TargetPlatform.macOS
        ? BorderRadius.circular(macSessionPaneRadius)
        : theme.borderRadiusLg;
  }

  static const double windowHeaderHeight = 36;
  static const double windowToolbarButtonSize = 28;
  static const double macWindowControlsWidth = 76;
  static const double macWindowToolbarRightInset = 4;
  static const double windowButtonWidth = 46;

  static double captionButtonWidth(BuildContext context) =>
      shadcn.Theme.of(context).platform == TargetPlatform.windows
      ? windowButtonWidth
      : 44;

  static double sidebarDetailFontSize(BuildContext context) =>
      shadcn.Theme.of(context).platform == TargetPlatform.windows ? 12 : 11;
  static const double windowDragWidth = 64;
  static const double toolbarIconSize = 15;
  static const double terminalToolbarHeight = 36;
  static const double terminalToolbarButtonSize = 28;
  static const double terminalPaneControlSize = 24;
  static const double terminalPaneControlsInset = 4;
  static const double terminalPaneControlsWidth = terminalPaneControlSize * 3;
  static const double terminalPaneMinWidth = 160;
  static const double terminalDisconnectCompactWidth = 250;
  static const double terminalPaneMinHeight = 100;
  static const double terminalPaneDividerSize = 1;
  static const double terminalPaneDividerHitSize = 12;
  static const double terminalSelectionEdgeExtent = 24;
  static const Duration terminalSelectionScrollInterval = Duration(
    milliseconds: 40,
  );
  static const double serverStatusCoreLabelWidth = 48;
  static const double serverStatusCoreValueWidth = 44;
  static const double serverStatusDefaultWidth =
      SidebarState.defaultTerminalSidePanelWidth;
  static const double serverStatusMinWidth =
      SidebarState.minTerminalSidePanelWidth;
  static const double serverStatusMaxWidth =
      SidebarState.maxTerminalSidePanelWidth;
  static const double terminalInspectorMinWidth = 250;
  static const double terminalInspectorWidth = 320;
  static const double terminalInspectorStackMinHeight = 300;
  static const double terminalQuickCommandsDefaultHeight =
      SidebarState.defaultTerminalBottomPanelHeight;
  static const double terminalQuickCommandsMinHeight =
      SidebarState.minTerminalBottomPanelHeight;
  static const double terminalQuickCommandsMaxHeight =
      SidebarState.maxTerminalBottomPanelHeight;
  static const double terminalQuickCommandsExpandMinHeight = 240;
  static const double fileSizeColumnWidth = 64;
  static const double fileModifiedColumnWidth = 140;
  static const double fileSizeColumnMinPaneWidth = 260;
  static const double fileModifiedColumnMinPaneWidth = 360;
  static const double fileBrowserToolbarRowHeight = 34;
  static const double fileToolbarCompactWidth = 420;
  static const double fileToolbarButtonSize = 28;
  static const double fileToolbarCompactButtonSize = 22;
  static const double filePathRecentLabelMinWidth = 220;
  static const double fileToolbarBadgeWidth = 40;
  static const double fileBrowserMinHeight = 180;
  static const double fileSelectionGutter = 8;
  static const double fileSelectionDragThreshold = 4;
  static const double fileSelectionEdgeExtent = 24;
  static const Duration fileSelectionScrollInterval = Duration(
    milliseconds: 40,
  );
  static const double transferProgressCollapsedHeight = 36;
  static const double transferProgressDefaultHeight = 240;
  static const double transferProgressMinHeight = 96;
  static const double transferProgressRowHeight = 50;
  static const double sidebarWidth = 264;
  static const double sidebarSearchResultHeight = 40;
  static const hostColorPresets = <int, String>{
    0xFFDC2626: '红色',
    0xFFEA580C: '橙色',
    0xFF2563EB: '蓝色',
    0xFF059669: '绿色',
    0xFF7C3AED: '紫色',
  };

  static HostTagPillStyle hostTagStyle(BuildContext context, int? colorValue) {
    final theme = shadcn.Theme.of(context);
    final colors = theme.colorScheme;
    if (colorValue == null) {
      return HostTagPillStyle(
        background: colors.muted.withValues(alpha: 0.72),
        border: border(context),
        foreground: colors.mutedForeground,
      );
    }
    final dark = theme.brightness == Brightness.dark;
    final base = Color(normalizeOpaqueArgb(colorValue));
    final hsl = HSLColor.fromColor(base);
    final foreground = dark
        ? hsl.withLightness((hsl.lightness + 0.22).clamp(0.68, 0.86)).toColor()
        : hsl.withLightness((hsl.lightness * 0.68).clamp(0.22, 0.42)).toColor();
    return HostTagPillStyle(
      background: base.withValues(alpha: dark ? 0.18 : 0.12),
      border: base.withValues(alpha: dark ? 0.38 : 0.30),
      foreground: foreground,
    );
  }

  static const double welcomeMaxWidth = 680;
  static const double welcomeRecentTwoColumnMinWidth = 460;
  static const double welcomeHostCardRadius = 12;
  static const double welcomeBrandIconSize = 52;
  static const Duration welcomeHoverDuration = Duration(milliseconds: 160);

  static Color welcomeBackdropGlow(BuildContext context) =>
      shadcn.Theme.of(context).colorScheme.brightness == Brightness.dark
      ? const Color(0x0E34D399)
      : const Color(0x0C10B981);

  static Color welcomeBackdropSecondaryGlow(BuildContext context) =>
      shadcn.Theme.of(context).colorScheme.brightness == Brightness.dark
      ? const Color(0x0A60A5FA)
      : const Color(0x083B82F6);

  static Color welcomeBackdropDot(BuildContext context) =>
      shadcn.Theme.of(context).colorScheme.brightness == Brightness.dark
      ? const Color(0x10FFFFFF)
      : const Color(0x0E0A0A0A);

  static List<BoxShadow> welcomeBrandFrameShadow(BuildContext context) =>
      shadcn.Theme.of(context).colorScheme.brightness == Brightness.dark
      ? const [
          BoxShadow(color: Color(0x2834D399), blurRadius: 28),
          BoxShadow(
            color: Color(0x55000000),
            blurRadius: 16,
            offset: Offset(0, 6),
          ),
        ]
      : const [
          BoxShadow(
            color: Color(0x14000000),
            blurRadius: 8,
            offset: Offset(0, 2),
          ),
          BoxShadow(
            color: Color(0x12000000),
            blurRadius: 24,
            offset: Offset(0, 10),
          ),
        ];

  static Color welcomeCommandBarBackground(
    BuildContext context, {
    required bool hovered,
  }) => shadcn.Theme.of(context).colorScheme.brightness == Brightness.dark
      ? (hovered ? const Color(0xFF19191E) : const Color(0xFF141417))
      : const Color(0xFFFFFFFF);

  static Color welcomeCommandBarBorder(
    BuildContext context, {
    required bool hovered,
  }) => shadcn.Theme.of(context).colorScheme.brightness == Brightness.dark
      ? (hovered ? const Color(0xFF3F3F48) : const Color(0xFF2A2A30))
      : (hovered ? const Color(0xFFBCBCC4) : const Color(0xFFE2E2E6));

  static List<BoxShadow> welcomeCommandBarShadow(
    BuildContext context, {
    required bool hovered,
  }) {
    final dark =
        shadcn.Theme.of(context).colorScheme.brightness == Brightness.dark;
    if (dark) {
      return hovered
          ? const [
              BoxShadow(color: Color(0x1634D399), blurRadius: 22),
              BoxShadow(
                color: Color(0x52000000),
                blurRadius: 20,
                offset: Offset(0, 8),
              ),
            ]
          : const [
              BoxShadow(
                color: Color(0x40000000),
                blurRadius: 18,
                offset: Offset(0, 6),
              ),
            ];
    }
    return hovered
        ? const [
            BoxShadow(
              color: Color(0x16000000),
              blurRadius: 24,
              offset: Offset(0, 8),
            ),
            BoxShadow(
              color: Color(0x0A000000),
              blurRadius: 4,
              offset: Offset(0, 1),
            ),
          ]
        : const [
            BoxShadow(
              color: Color(0x0E000000),
              blurRadius: 20,
              offset: Offset(0, 6),
            ),
            BoxShadow(
              color: Color(0x0A000000),
              blurRadius: 4,
              offset: Offset(0, 1),
            ),
          ];
  }

  static Color welcomeNewServiceAccent(BuildContext context) =>
      shadcn.Theme.of(context).colorScheme.brightness == Brightness.dark
      ? const Color(0xFF34D399)
      : const Color(0xFF059669);

  static Color welcomeLocalTerminalAccent(BuildContext context) =>
      shadcn.Theme.of(context).colorScheme.brightness == Brightness.dark
      ? const Color(0xFF60A5FA)
      : const Color(0xFF2563EB);

  static Color welcomeSettingsAccent(BuildContext context) =>
      shadcn.Theme.of(context).colorScheme.brightness == Brightness.dark
      ? const Color(0xFFA1A1AA)
      : const Color(0xFF52525B);

  static Color welcomeCardBackground(
    BuildContext context, {
    required bool hovered,
  }) => shadcn.Theme.of(context).colorScheme.brightness == Brightness.dark
      ? (hovered ? const Color(0xFF1F1F23) : const Color(0xFF18181B))
      : const Color(0xFFFFFFFF);

  static Color welcomeCardBorder(
    BuildContext context, {
    required bool hovered,
    Color? accent,
  }) {
    final dark =
        shadcn.Theme.of(context).colorScheme.brightness == Brightness.dark;
    if (hovered && accent != null) {
      return accent.withValues(alpha: dark ? 0.50 : 0.45);
    }
    if (hovered) {
      return dark ? const Color(0xFF3F3F46) : const Color(0xFFD4D4D8);
    }
    return border(context);
  }

  static List<BoxShadow> welcomeCardShadow(
    BuildContext context, {
    required bool hovered,
  }) {
    final dark =
        shadcn.Theme.of(context).colorScheme.brightness == Brightness.dark;
    if (dark) {
      return hovered
          ? const [
              BoxShadow(
                color: Color(0x38000000),
                blurRadius: 14,
                offset: Offset(0, 4),
              ),
            ]
          : const [];
    }
    return hovered
        ? const [
            BoxShadow(
              color: Color(0x14000000),
              blurRadius: 14,
              offset: Offset(0, 4),
            ),
          ]
        : const [
            BoxShadow(
              color: Color(0x07000000),
              blurRadius: 6,
              offset: Offset(0, 2),
            ),
          ];
  }

  static WelcomeHostIconStyle welcomeHostIconStyle(
    BuildContext context,
    int? colorValue, {
    required bool hovered,
  }) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final dark = colors.brightness == Brightness.dark;
    if (colorValue == null) {
      return WelcomeHostIconStyle(
        background: dark
            ? (hovered ? const Color(0xFF27272A) : const Color(0xFF222226))
            : (hovered ? const Color(0xFFEEEEF1) : const Color(0xFFF4F4F5)),
        border: dark
            ? (hovered ? const Color(0xFF3F3F46) : const Color(0xFF2E2E34))
            : (hovered ? const Color(0xFFD4D4D8) : const Color(0xFFE4E4E7)),
        foreground: colors.foreground.withValues(alpha: hovered ? 0.96 : 0.78),
      );
    }
    final accent = Color(normalizeOpaqueArgb(colorValue));
    return WelcomeHostIconStyle(
      background: accent.withValues(
        alpha: dark ? (hovered ? 0.22 : 0.16) : (hovered ? 0.15 : 0.10),
      ),
      border: accent.withValues(
        alpha: dark ? (hovered ? 0.44 : 0.30) : (hovered ? 0.36 : 0.22),
      ),
      foreground: accent,
      accent: accent,
    );
  }

  static Color welcomeKeycapBackground(BuildContext context) =>
      shadcn.Theme.of(context).colorScheme.brightness == Brightness.dark
      ? const Color(0xFF141417)
      : const Color(0xFFFFFFFF);

  static Color welcomeKeycapBorder(BuildContext context) =>
      shadcn.Theme.of(context).colorScheme.brightness == Brightness.dark
      ? const Color(0xFF323238)
      : const Color(0xFFDCDCE0);

  static Color welcomeKeycapShadow(BuildContext context) =>
      shadcn.Theme.of(context).colorScheme.brightness == Brightness.dark
      ? const Color(0x55000000)
      : const Color(0x14000000);

  static const double sidebarMinWidth = 200;
  static const double sidebarMaxWidth = 420;
  static const double sidebarResizeWidth = 5;
  static const double sidebarFooterHeight = 40;
  static const double settingsNavWidth = 176;
  static const double settingsCompactBreakpoint = 640;
  static const double settingsContentMaxWidth = 720;
  static const double settingsWideContentMaxWidth = 840;
  static const double settingsAboutHeaderMinWidth = 400;
  static const double proxyModeCardWidth = 320;
  static const double proxyExportDialogMaxWidth = 840;
  static const double agentMinWidth = 300;
  static const double agentMaxWidth = 640;
  static const double agentMinWorkspaceWidth = 540;
  static const double agentResizeWidth = 5;
  static const Duration sidebarTransitionDuration = Duration(milliseconds: 220);
  static const double sidebarItemHeight = 34;
  static const double sidebarIconSize = 16;
  static const double sidebarSearchFontSize = 12;
  static const double sidebarSearchIconSize = 13;
  static const BorderRadius sidebarSearchRadius = BorderRadius.all(
    Radius.circular(20),
  );
  static const EdgeInsets sidebarSearchPadding = EdgeInsets.symmetric(
    horizontal: 8,
    vertical: 5,
  );
  static const double dialogMaxWidth = 480;
  static const double configurationDialogMaxWidth = 480;
  static const double dialogFocusInset = 6;
  static const double dialogScrollbarGutter = 12;

  static EdgeInsetsDirectional dialogScrollPadding(BuildContext context) =>
      EdgeInsetsDirectional.fromSTEB(
        dialogFocusInset,
        dialogFocusInset,
        dialogFocusInset +
            dialogScrollbarGutter * shadcn.Theme.of(context).scaling,
        dialogFocusInset,
      );

  static const double fileConflictDialogMaxWidth = 400;
  static const double folderDialogMaxWidth = 320;
  static const double processDetailsDialogMaxWidth = 560;
  static const double inputIconSize = 16;
  static const double inputFontSize = 13;
  static const double inputMinHeight = 34;
  static const double inputCompactMinHeight = 28;
  static const double inputCompactFontSize = 11;
  static const EdgeInsets inputCompactPadding = EdgeInsets.symmetric(
    horizontal: 8,
    vertical: 4,
  );
  static const EdgeInsets typeRadioCardPadding = EdgeInsets.symmetric(
    horizontal: 10,
    vertical: 6,
  );
  static const EdgeInsets compactTypeRadioCardPadding = EdgeInsets.symmetric(
    horizontal: 5,
    vertical: 6,
  );
  static const double treeMenuMaxHeight = 260;

  static double treeOptionHeight(BuildContext context) {
    final scale = shadcn.Theme.of(context).scaling;
    final line = MediaQuery.textScalerOf(context).scale(20 * scale);
    return 16 * scale + (line < sidebarIconSize ? sidebarIconSize : line);
  }

  static const double treeDropGuideHeight = 2;
  static const double treeFolderDropEdgeFraction = 0.25;
  static const double treeDragFeedbackOpacity = 0.8;
  static const EdgeInsets menuItemPadding = EdgeInsets.symmetric(
    horizontal: 8,
    vertical: 6,
  );
  static const double menuItemRadius = 4;
  static const double commandPaletteSectionGap = 12;
  static const double commandPaletteItemGap = 8;
  static const double commandPaletteItemRadius = 8;
  static const EdgeInsets commandPaletteItemPadding = EdgeInsets.symmetric(
    horizontal: 14,
    vertical: 12,
  );

  static const List<String> _defaultUiFallback = [
    'PingFang SC',
    'Microsoft YaHei',
  ];

  static const List<String> _windowsUiFallback = [
    'Segoe UI',
    'Microsoft YaHei UI',
    'Microsoft YaHei',
    'Segoe UI Emoji',
    'packages/shadcn_flutter/GeistSans',
  ];

  static const List<String> _windowsMonoFallback = [
    'Consolas',
    'Microsoft YaHei UI',
    'Microsoft YaHei',
    'monospace',
  ];

  static const shadcn.Typography _defaultTypography = shadcn.Typography.geist(
    // 使用完整字体名，避免 package 属性给系统中文回退字体也加上包名前缀。
    sans: TextStyle(
      fontFamily: 'packages/shadcn_flutter/GeistSans',
      fontFamilyFallback: _defaultUiFallback,
    ),
    mono: TextStyle(
      fontFamily: 'packages/shadcn_flutter/GeistMono',
      fontFamilyFallback: _defaultUiFallback,
    ),
    base: TextStyle(fontSize: 14, fontFamilyFallback: _defaultUiFallback),
    inlineCode: TextStyle(
      fontFamily: 'packages/shadcn_flutter/GeistMono',
      fontFamilyFallback: _defaultUiFallback,
      fontSize: 14,
      fontWeight: FontWeight.w600,
    ),
  );

  // Windows 下 Flutter 使用灰度抗锯齿，shadcn 内置 Geist OTF(CFF) 在 125%/150%
  // 非整数缩放的小字号下较易发虚；优先使用系统界面字体，等宽字体使用内置 Cascadia Mono。
  static const shadcn.Typography _windowsTypography = shadcn.Typography.geist(
    sans: TextStyle(
      fontFamily: 'Segoe UI Variable Text',
      fontFamilyFallback: _windowsUiFallback,
    ),
    mono: TextStyle(
      fontFamily: 'Cascadia Mono',
      fontFamilyFallback: _windowsMonoFallback,
    ),
    base: TextStyle(fontSize: 14, fontFamilyFallback: _windowsUiFallback),
    inlineCode: TextStyle(
      fontFamily: 'Cascadia Mono',
      fontFamilyFallback: _windowsMonoFallback,
      fontSize: 14,
      fontWeight: FontWeight.w600,
    ),
  );

  static shadcn.Typography typographyFor(TargetPlatform platform) =>
      platform == TargetPlatform.windows
      ? _windowsTypography
      : _defaultTypography;

  static final shadcn.ThemeData shadcnDark = shadcn.ThemeData(
    colorScheme: shadcn.ColorSchemes.darkNeutral.neutral,
    radius: 0.5,
    typography: _defaultTypography,
  );

  static final shadcn.ThemeData shadcnLight = shadcnDark.copyWith(
    colorScheme: () => shadcn.ColorSchemes.lightNeutral.neutral,
  );

  static shadcn.ThemeData darkFor(
    TargetPlatform platform, {
    bool overridePlatform = false,
  }) {
    final base = platform == TargetPlatform.windows
        ? shadcnDark.copyWith(typography: () => _windowsTypography)
        : shadcnDark;
    return overridePlatform ? base.copyWith(platform: () => platform) : base;
  }

  static shadcn.ThemeData lightFor(
    TargetPlatform platform, {
    bool overridePlatform = false,
  }) {
    final base = platform == TargetPlatform.windows
        ? shadcnLight.copyWith(
            typography: () => _windowsTypography,
            colorScheme: () => shadcnLight.colorScheme.copyWith(
              mutedForeground: () => const Color(0xFF52525B),
            ),
          )
        : shadcnLight;
    return overridePlatform ? base.copyWith(platform: () => platform) : base;
  }
}

abstract final class StatusColors {
  static const Color connecting = Color(0xFFE8B93E);
  static const Color ready = Color(0xFF34D399);
  static const Color failed = Color(0xFFE5534B);
  static const Color closed = Color(0xFF8B949E);
}
