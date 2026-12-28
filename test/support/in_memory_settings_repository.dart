import 'package:pagashell/domain/entities/app_proxy_settings.dart';
import 'package:pagashell/domain/entities/app_theme_mode.dart';
import 'package:pagashell/domain/entities/glass_style.dart';
import 'package:pagashell/domain/entities/global_dynamic_proxy_config.dart';
import 'package:pagashell/domain/entities/global_port_forward_config.dart';
import 'package:pagashell/domain/entities/host_label_catalog.dart';
import 'package:pagashell/domain/entities/shortcut_chord.dart';
import 'package:pagashell/domain/entities/sidebar_state.dart';
import 'package:pagashell/domain/entities/terminal_appearance.dart';
import 'package:pagashell/domain/entities/workspace_preferences.dart';
import 'package:pagashell/domain/repositories/settings_repository.dart';
import 'package:pagashell/domain/terminal/quick_command.dart';

class InMemorySettingsRepository implements SettingsRepository {
  InMemorySettingsRepository({
    this.initialSetupCompleted = true,
    this.themeMode = AppThemeMode.system,
    this.workspacePreferences = const WorkspacePreferences(),
    this.glassStyle = const GlassStyle(),
    this.languageCode,
    this.shortcutOverrides = const {},
    this.recentLocalDirectories = const [],
    this.automaticUpdates = true,
    this.closeTerminalOnDisconnect = false,
    this.minimizeToTrayOnClose = false,
    this.rdpPerformanceMode,
    this.rdpHardwareAcceleration,
    this.rdpAudioPlayback,
    this.rdpStartFullscreen = false,
    this.proxySettings = const AppProxySettings(),
    this.customQuickCommandGroups = const [],
    this.globalDynamicProxyConfig,
    this.globalPortForwardConfig,
    this.hostLabelCatalog = const HostLabelCatalog.empty(),
    this.terminalAppearance,
    SidebarState? sidebarState,
  }) : sidebarState = sidebarState ?? SidebarState();

  // Most widget fixtures start in the workspace. First-run tests opt in.
  bool initialSetupCompleted;
  AppThemeMode themeMode;
  WorkspacePreferences workspacePreferences;
  GlassStyle glassStyle;
  String? languageCode;
  Map<String, ShortcutChord> shortcutOverrides;
  List<String> recentLocalDirectories;
  bool automaticUpdates;
  bool closeTerminalOnDisconnect;
  bool minimizeToTrayOnClose;
  final experimental = <ExperimentalFeature, bool>{};

  @override
  Future<bool> readInitialSetupCompleted() async => initialSetupCompleted;

  @override
  Future<void> markInitialSetupCompleted() async =>
      initialSetupCompleted = true;

  @override
  Future<bool> readExperimentalFeature(ExperimentalFeature feature) async =>
      experimental[feature] ?? feature.enabledByDefault;

  @override
  Future<void> saveExperimentalFeature(
    ExperimentalFeature feature,
    bool enabled,
  ) async {
    experimental[feature] = enabled;
  }

  bool? rdpPerformanceMode;
  bool? rdpHardwareAcceleration;
  bool? rdpAudioPlayback;
  bool rdpStartFullscreen;
  AppProxySettings proxySettings;
  List<QuickCommandCategory> customQuickCommandGroups;
  GlobalDynamicProxyConfig? globalDynamicProxyConfig;
  GlobalPortForwardConfig? globalPortForwardConfig;
  List<String> x11ServiceIds = const [];
  HostLabelCatalog hostLabelCatalog;

  @override
  Future<bool> readAutomaticUpdates() async => automaticUpdates;

  @override
  Future<void> saveAutomaticUpdates(bool enabled) async =>
      automaticUpdates = enabled;
  SidebarState sidebarState;
  TerminalAppearance? terminalAppearance;

  @override
  Future<AppThemeMode> readThemeMode() async => themeMode;

  @override
  Future<void> saveThemeMode(AppThemeMode mode) async => themeMode = mode;

  @override
  Future<WorkspacePreferences> readWorkspacePreferences() async =>
      workspacePreferences;

  @override
  Future<void> saveWorkspacePreferences(
    WorkspacePreferences preferences,
  ) async => workspacePreferences = preferences;

  @override
  Future<GlassStyle> readGlassStyle() async => glassStyle;

  @override
  Future<void> saveGlassStyle(GlassStyle style) async => glassStyle = style;

  @override
  Future<String?> readLanguageCode() async => languageCode;

  @override
  Future<void> saveLanguageCode(String code) async => languageCode = code;

  @override
  Future<Map<String, ShortcutChord>> readShortcutOverrides() async =>
      Map.unmodifiable(shortcutOverrides);

  @override
  Future<void> saveShortcutOverrides(
    Map<String, ShortcutChord> overrides,
  ) async => shortcutOverrides = Map.unmodifiable(overrides);

  @override
  Future<List<String>> readRecentLocalDirectories() async =>
      recentLocalDirectories;

  @override
  Future<void> saveRecentLocalDirectories(List<String> directories) async =>
      recentLocalDirectories = List.unmodifiable(directories);

  @override
  Future<SidebarState> readSidebarState() async => sidebarState;

  @override
  Future<void> saveSidebarState(SidebarState state) async =>
      sidebarState = state;

  @override
  Future<TerminalAppearance?> readTerminalAppearance() async =>
      terminalAppearance;

  @override
  Future<void> saveTerminalAppearance(TerminalAppearance appearance) async =>
      terminalAppearance = appearance;

  @override
  Future<bool> readCloseTerminalOnDisconnect() async =>
      closeTerminalOnDisconnect;

  @override
  Future<void> saveCloseTerminalOnDisconnect(bool enabled) async =>
      closeTerminalOnDisconnect = enabled;

  @override
  Future<bool> readMinimizeToTrayOnClose() async => minimizeToTrayOnClose;

  @override
  Future<void> saveMinimizeToTrayOnClose(bool enabled) async =>
      minimizeToTrayOnClose = enabled;

  @override
  Future<bool?> readRdpPerformanceMode() async => rdpPerformanceMode;

  @override
  Future<void> saveRdpPerformanceMode(bool enabled) async =>
      rdpPerformanceMode = enabled;

  @override
  Future<bool?> readRdpHardwareAcceleration() async => rdpHardwareAcceleration;

  @override
  Future<void> saveRdpHardwareAcceleration(bool enabled) async =>
      rdpHardwareAcceleration = enabled;

  @override
  Future<bool?> readRdpAudioPlayback() async => rdpAudioPlayback;

  @override
  Future<void> saveRdpAudioPlayback(bool enabled) async =>
      rdpAudioPlayback = enabled;

  @override
  Future<bool> readRdpStartFullscreen() async => rdpStartFullscreen;

  @override
  Future<void> saveRdpStartFullscreen(bool enabled) async =>
      rdpStartFullscreen = enabled;

  String? sshAgentEndpoint;

  @override
  Future<String?> readSshAgentEndpoint() async => sshAgentEndpoint;

  @override
  Future<void> saveSshAgentEndpoint(String endpoint) async =>
      sshAgentEndpoint = endpoint;

  @override
  Future<AppProxySettings> readProxySettings() async => proxySettings;

  @override
  Future<void> saveProxySettings(AppProxySettings settings) async =>
      proxySettings = settings;

  @override
  Future<List<QuickCommandCategory>> readCustomQuickCommandGroups() async =>
      List.unmodifiable(customQuickCommandGroups);

  @override
  Future<void> saveCustomQuickCommandGroups(
    List<QuickCommandCategory> groups,
  ) async => customQuickCommandGroups = List.unmodifiable(groups);

  @override
  Future<GlobalDynamicProxyConfig?> readGlobalDynamicProxyConfig() async =>
      globalDynamicProxyConfig;

  @override
  Future<void> saveGlobalDynamicProxyConfig(
    GlobalDynamicProxyConfig config,
  ) async => globalDynamicProxyConfig = config;

  @override
  Future<GlobalPortForwardConfig?> readGlobalPortForwardConfig() async =>
      globalPortForwardConfig;

  @override
  Future<void> saveGlobalPortForwardConfig(
    GlobalPortForwardConfig config,
  ) async => globalPortForwardConfig = config;

  @override
  Future<List<String>> readX11ServiceIds() async => x11ServiceIds;

  @override
  Future<void> saveX11ServiceIds(List<String> ids) async =>
      x11ServiceIds = List.unmodifiable(ids);

  @override
  Future<HostLabelCatalog> readHostLabelCatalog() async => hostLabelCatalog;

  @override
  Future<void> saveHostLabelCatalog(HostLabelCatalog catalog) async =>
      hostLabelCatalog = catalog;
}
