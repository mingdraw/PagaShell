enum SidebarSection { services, identities, gateways }

/// 侧边栏的显示偏好，目录空间彼此独立；未设置时根组展开、文件夹折叠。
class SidebarState {
  static const int maxRecentHosts = 8;
  static const double defaultWidth = 264;
  static const double minWidth = 200;
  static const double maxWidth = 420;

  /// 终端字号（单位：pt）。
  static const double defaultTerminalFontSize = 13;
  static const double windowsDefaultTerminalFontSize = 12;
  static const double minTerminalFontSize = 8;
  static const double maxTerminalFontSize = 24;
  static const double defaultTerminalSidePanelWidth = 320;
  static const double minTerminalSidePanelWidth = 220;
  static const double maxTerminalSidePanelWidth = 520;
  static const double defaultTerminalBottomPanelHeight = 200;
  static const double minTerminalBottomPanelHeight = 128;
  static const double maxTerminalBottomPanelHeight = 420;

  SidebarState({
    this.visible = true,
    double width = defaultWidth,
    double? terminalFontSize,
    double? terminalSidePanelWidth,
    double? terminalBottomPanelHeight,
    Map<SidebarSection, bool> sections = const {},
    Map<SidebarSection, Set<String>> folders = const {},
    List<String> recentHostIds = const [],
  }) : width = width.clamp(minWidth, maxWidth),
       savedTerminalFontSize = terminalFontSize?.clamp(
         minTerminalFontSize,
         maxTerminalFontSize,
       ),
       terminalSidePanelWidth = _panelSize(
         terminalSidePanelWidth,
         minTerminalSidePanelWidth,
         maxTerminalSidePanelWidth,
       ),
       terminalBottomPanelHeight = _panelSize(
         terminalBottomPanelHeight,
         minTerminalBottomPanelHeight,
         maxTerminalBottomPanelHeight,
       ),
       sections = Map.unmodifiable(sections),
       folders = Map.unmodifiable({
         for (final entry in folders.entries)
           entry.key: Set<String>.unmodifiable(entry.value),
       }),
       recentHostIds = List.unmodifiable(recentHostIds);

  final Map<SidebarSection, bool> sections;
  final Map<SidebarSection, Set<String>> folders;
  final List<String> recentHostIds;
  final bool visible;
  final double width;
  final double? terminalSidePanelWidth;
  final double? terminalBottomPanelHeight;

  static double? _panelSize(double? size, double min, double max) =>
      size == null || !size.isFinite ? null : size.clamp(min, max);

  /// 未选择过字号时，保留空值，由应用使用当前平台的默认值。
  final double? savedTerminalFontSize;
  double get terminalFontSize =>
      savedTerminalFontSize ?? defaultTerminalFontSize;

  SidebarState _copy({
    bool? visible,
    double? width,
    double? terminalFontSize,
    double? terminalSidePanelWidth,
    double? terminalBottomPanelHeight,
    Map<SidebarSection, bool>? sections,
    Map<SidebarSection, Set<String>>? folders,
    List<String>? recentHostIds,
  }) => SidebarState(
    visible: visible ?? this.visible,
    width: width ?? this.width,
    terminalFontSize: terminalFontSize ?? savedTerminalFontSize,
    terminalSidePanelWidth:
        terminalSidePanelWidth ?? this.terminalSidePanelWidth,
    terminalBottomPanelHeight:
        terminalBottomPanelHeight ?? this.terminalBottomPanelHeight,
    sections: sections ?? this.sections,
    folders: folders ?? this.folders,
    recentHostIds: recentHostIds ?? this.recentHostIds,
  );

  SidebarState withVisibility(bool visible) => _copy(visible: visible);
  SidebarState withWidth(double width) => _copy(width: width);
  SidebarState withTerminalFontSize(double fontSize) =>
      _copy(terminalFontSize: fontSize);
  SidebarState withTerminalSidePanelWidth(double width) =>
      _copy(terminalSidePanelWidth: width);
  SidebarState withTerminalBottomPanelHeight(double height) =>
      _copy(terminalBottomPanelHeight: height);

  bool isSectionExpanded(SidebarSection section) => sections[section] ?? true;

  Set<String> expandedFolders(SidebarSection section) => folders[section] ?? {};

  SidebarState withSection(SidebarSection section, bool expanded) =>
      _copy(sections: {...sections, section: expanded});

  SidebarState withFolders(SidebarSection section, Set<String> expanded) =>
      _copy(folders: {...folders, section: expanded});

  SidebarState withRecentHost(String hostId) {
    final next = [
      hostId,
      for (final id in recentHostIds)
        if (id != hostId) id,
    ];
    if (next.length > maxRecentHosts) {
      next.removeRange(maxRecentHosts, next.length);
    }
    return _copy(recentHostIds: next);
  }
}
