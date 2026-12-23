import 'package:flutter/widgets.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../domain/entities/host.dart';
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
  static const double sessionTabCompactMinWidth = 96;
  static const double sessionTabMaxWidth = 200;
  static const double sessionTabOverflowMaxWidth = 140;
  static const double sessionTabRdpMinMaxWidth = 156;
  static const double workbenchTabWidth = 48;
  static const double workbenchTabGap = 6;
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

  static const double workbenchMaxWidth = 1200;
  static const double workbenchTwoPaneBreakpoint = 900;
  static const double workbenchRailWidth = 304;
  static const double workbenchPanelRadius = 12;
  static const double workbenchSectionHeight = 44;
  static const double workbenchRowHeight = 54;
  static const double workbenchCompactRowHeight = 46;
  static const int workbenchVisibleRows = 8;
  static const double workbenchRowActionSize = 26;
  static const double workbenchRowActionGap = 8;
  static const double workbenchSuggestionHeight = 48;
  static const double workbenchSuggestionGap = 6;
  static const int workbenchSuggestionVisibleRows = 6;
  static const double workbenchOptionGap = 4;
  static const double workbenchLabelWidth = 188;
  static const double workbenchLabelBreakpoint = 560;
  static const double workbenchLabelHeaderHeight = 40;
  static const double workbenchTrackerHeight = 36;
  static const double workbenchTrackerHoverGap = 8;

  static double workbenchHorizontalPadding(double width) => width < 480
      ? 14.0
      : width < 900
      ? 20.0
      : 28.0;

  static double workbenchTopPadding(double width) => width < 480 ? 12.0 : 20.0;

  static bool _isDark(BuildContext context) =>
      shadcn.Theme.of(context).brightness == Brightness.dark;

  // 工作区的操作色来自应用图标的连接线，服务色标和运行状态独立保留。
  static Color launchAccent(Brightness brightness) =>
      brightness == Brightness.dark
      ? const Color(0xFF72D6BD)
      : const Color(0xFF087466);

  static Color launchCanvas(Brightness brightness) =>
      brightness == Brightness.dark
      ? const Color(0xFF0E1013)
      : const Color(0xFFF7F9FB);

  static Color workbenchAccent(BuildContext context) =>
      launchAccent(shadcn.Theme.of(context).brightness);

  static Color workbenchTint(BuildContext context, {bool selected = false}) =>
      workbenchAccent(context).withValues(
        alpha: _isDark(context)
            ? (selected ? 0.14 : 0.075)
            : (selected ? 0.10 : 0.05),
      );

  static Color workbenchCanvas(BuildContext context) =>
      launchCanvas(shadcn.Theme.of(context).brightness);

  // 页头与选中的固定标签相接，交界处使用完全相同的不透明底色。
  static Color workbenchHeader(BuildContext context) =>
      _isDark(context) ? const Color(0xFF152C2B) : const Color(0xFFE1F2ED);

  static Color workbenchSurface(BuildContext context) =>
      _isDark(context) ? const Color(0xFF16191E) : const Color(0xFFFFFFFF);

  static Color workbenchCommandSurface(BuildContext context) =>
      _isDark(context) ? const Color(0xFF191D22) : const Color(0xFFFFFFFF);

  static Color workbenchSurfaceMuted(BuildContext context) =>
      _isDark(context) ? const Color(0xFF1B1F25) : const Color(0xFFF9FAFC);

  static Color workbenchIconWell(BuildContext context) =>
      _isDark(context) ? const Color(0xFF252B33) : const Color(0xFFF0F3F7);

  static Color workbenchTrack(BuildContext context) =>
      _isDark(context) ? const Color(0xFF111419) : const Color(0xFFEBEFF3);

  static Color workbenchTrackerEmpty(BuildContext context) =>
      _isDark(context) ? const Color(0xFF272E38) : const Color(0xFFE4E9F0);

  static Color workbenchHoverCard(BuildContext context) =>
      _isDark(context) ? const Color(0xFF20252E) : const Color(0xFFFFFFFF);

  static List<Color> workbenchHeatRamp(BuildContext context, Color accent) {
    final base = workbenchSurfaceMuted(context);
    return [
      for (final stop in const [0.30, 0.52, 0.76, 1.0])
        Color.lerp(base, accent, stop)!,
    ];
  }

  static Color workbenchBorder(BuildContext context) =>
      _isDark(context) ? const Color(0xFF2C323B) : const Color(0xFFDFE5EB);

  static Color workbenchSubtleBorder(BuildContext context) =>
      _isDark(context) ? const Color(0xFF292F37) : const Color(0xFFE9EDF2);

  static Color workbenchRowDivider(BuildContext context) =>
      _isDark(context) ? const Color(0xFF242930) : const Color(0xFFEEF1F4);

  static Color workbenchSecondary(BuildContext context) =>
      _isDark(context) ? const Color(0xFFABB6C4) : const Color(0xFF5E6A79);

  static Color workbenchPrimaryFg(BuildContext context) =>
      _isDark(context) ? const Color(0xFF092F29) : const Color(0xFFFFFFFF);

  static Color workbenchToolBlue(BuildContext context) =>
      _isDark(context) ? const Color(0xFF90B6F2) : const Color(0xFF396CA8);

  static Color workbenchToolIndigo(BuildContext context) =>
      _isDark(context) ? const Color(0xFFB1A5ED) : const Color(0xFF6555AB);

  static List<BoxShadow> workbenchCardShadow(BuildContext context) =>
      _isDark(context)
      ? const []
      : const [
          BoxShadow(
            color: Color(0x071A324E),
            blurRadius: 7,
            offset: Offset(0, 2),
          ),
          BoxShadow(
            color: Color(0x051A324E),
            blurRadius: 1,
            offset: Offset(0, 1),
          ),
        ];

  static List<BoxShadow> workbenchCommandShadow(
    BuildContext context, {
    required bool focused,
  }) => [
    if (focused)
      BoxShadow(
        color: workbenchTint(context, selected: true),
        spreadRadius: 2.5,
      ),
    ...workbenchCardShadow(context),
  ];

  static Color workbenchPending(BuildContext context) =>
      _isDark(context) ? const Color(0xFFFFC56F) : const Color(0xFF995206);

  static List<BoxShadow> workbenchPopoverShadow(BuildContext context) => [
    BoxShadow(
      color: _isDark(context)
          ? const Color(0x73000000)
          : const Color(0x1A000000),
      blurRadius: 16,
      offset: const Offset(0, 6),
    ),
  ];

  static Color hostIconColor(BuildContext context, Host host) =>
      host.colorValue == null
      ? shadcn.Theme.of(context).colorScheme.primary
      : Color(normalizeOpaqueArgb(host.colorValue!));

  static const double sidebarMinWidth = 200;
  static const double sidebarMaxWidth = 420;
  static const double sidebarResizeWidth = 10;
  static const double settingsNavWidth = 176;
  static const double settingsCompactBreakpoint = 640;
  static const double settingsContentMaxWidth = 720;
  static const double settingsWideContentMaxWidth = 840;
  static const double settingsAboutHeaderMinWidth = 400;
  static const double proxyExportDialogMaxWidth = 840;
  static const double agentMinWidth = 300;
  static const double agentMaxWidth = 640;
  static const double agentMinWorkspaceWidth = 540;
  static const double agentResizeWidth = 5;
  static const Duration sidebarTransitionDuration = Duration(milliseconds: 220);
  static const double sidebarItemHeight = 34;
  static const double hostTooltipMaxWidth = 320;
  static const hostTooltipTheme = shadcn.TooltipTheme(
    backgroundColor: Color(0xFF34363B),
    padding: EdgeInsets.symmetric(horizontal: 12, vertical: 9),
    borderRadius: BorderRadius.all(Radius.circular(6)),
  );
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
  static const double crontabDialogMaxWidth = 520;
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
