import '../entities/app_proxy_settings.dart';
import '../entities/app_theme_mode.dart';
import '../entities/glass_style.dart';
import '../entities/global_dynamic_proxy_config.dart';
import '../entities/global_port_forward_config.dart';
import '../entities/host_label_catalog.dart';
import '../entities/shortcut_chord.dart';
import '../entities/sidebar_state.dart';
import '../entities/terminal_appearance.dart';
import '../entities/workspace_preferences.dart';
import '../terminal/quick_command.dart';
import '../window/window_placement.dart';

enum ExperimentalFeature {
  mosh(enabledByDefault: true),
  remoteCode(enabledByDefault: true),
  desktopControl(enabledByDefault: true);

  const ExperimentalFeature({required this.enabledByDefault});
  final bool enabledByDefault;
}

abstract interface class BatchSettingsSnapshot {
  Future<void> runWithSnapshot(
    Future<void> Function(SettingsRepository snapshot) read,
  );
}

abstract interface class WindowPlacementRepository {
  Future<WindowPlacement?> readWindowPlacement();
  Future<void> saveWindowPlacement(WindowPlacement placement);
}

abstract interface class SettingsRepository {
  Future<bool> readInitialSetupCompleted();

  Future<void> markInitialSetupCompleted();

  Future<bool> readExperimentalFeature(ExperimentalFeature feature);

  Future<void> saveExperimentalFeature(
    ExperimentalFeature feature,
    bool enabled,
  );

  Future<AppThemeMode> readThemeMode();

  Future<void> saveThemeMode(AppThemeMode mode);

  Future<WorkspacePreferences> readWorkspacePreferences();

  Future<void> saveWorkspacePreferences(WorkspacePreferences preferences);

  Future<GlassStyle> readGlassStyle();

  Future<void> saveGlassStyle(GlassStyle style);

  Future<String?> readLanguageCode();

  Future<void> saveLanguageCode(String code);

  Future<Map<String, ShortcutChord>> readShortcutOverrides();

  Future<void> saveShortcutOverrides(Map<String, ShortcutChord> overrides);

  Future<List<String>> readRecentLocalDirectories();

  Future<void> saveRecentLocalDirectories(List<String> directories);

  Future<SidebarState> readSidebarState();

  Future<void> saveSidebarState(SidebarState state);

  Future<TerminalAppearance?> readTerminalAppearance();

  Future<void> saveTerminalAppearance(TerminalAppearance appearance);

  Future<bool> readCloseTerminalOnDisconnect();

  Future<void> saveCloseTerminalOnDisconnect(bool enabled);

  Future<bool> readMinimizeToTrayOnClose();

  Future<void> saveMinimizeToTrayOnClose(bool enabled);

  Future<bool?> readRdpPerformanceMode();

  Future<void> saveRdpPerformanceMode(bool enabled);

  Future<bool?> readRdpHardwareAcceleration();

  Future<void> saveRdpHardwareAcceleration(bool enabled);

  Future<bool?> readRdpAudioPlayback();

  Future<void> saveRdpAudioPlayback(bool enabled);

  Future<bool> readRdpStartFullscreen();

  Future<void> saveRdpStartFullscreen(bool enabled);

  Future<String?> readSshAgentEndpoint();

  Future<void> saveSshAgentEndpoint(String endpoint);

  Future<bool> readAutomaticUpdates();

  Future<void> saveAutomaticUpdates(bool enabled);

  Future<AppProxySettings> readProxySettings();

  Future<void> saveProxySettings(AppProxySettings settings);

  Future<List<QuickCommandCategory>> readCustomQuickCommandGroups();

  Future<void> saveCustomQuickCommandGroups(List<QuickCommandCategory> groups);

  Future<GlobalDynamicProxyConfig?> readGlobalDynamicProxyConfig();

  Future<void> saveGlobalDynamicProxyConfig(GlobalDynamicProxyConfig config);

  Future<GlobalPortForwardConfig?> readGlobalPortForwardConfig();

  Future<void> saveGlobalPortForwardConfig(GlobalPortForwardConfig config);

  /// Only the ordered service IDs are saved. Display access is per terminal.
  Future<List<String>> readX11ServiceIds();

  Future<void> saveX11ServiceIds(List<String> ids);

  Future<HostLabelCatalog> readHostLabelCatalog();

  Future<void> saveHostLabelCatalog(HostLabelCatalog catalog);
}
