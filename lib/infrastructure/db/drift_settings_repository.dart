import 'dart:convert';
import 'dart:io' show Platform;

import '../../domain/entities/app_proxy_settings.dart';
import '../../domain/entities/app_theme_mode.dart';
import '../../domain/entities/glass_style.dart';
import '../../domain/entities/global_dynamic_proxy_config.dart';
import '../../domain/entities/global_port_forward_config.dart';
import '../../domain/entities/host_label_catalog.dart';
import '../../domain/entities/shortcut_chord.dart';
import '../../domain/entities/sidebar_state.dart';
import '../../domain/entities/terminal_appearance.dart';
import '../../domain/entities/workspace_preferences.dart';
import '../../domain/repositories/settings_repository.dart';
import '../../domain/terminal/quick_command.dart';
import '../../domain/terminal/terminal_recording.dart';
import '../../domain/window/window_placement.dart';
import 'app_database.dart';

// The startup query is exactly this set. Recordings and chat bodies
// share app_settings, but are deliberately read on demand.
enum _Preference {
  initialSetupCompleted('initial_setup_completed'),
  experimentalCodeProjects('experimental_code_projects'),
  themeMode('theme_mode'),
  workspacePreferences('workspace_preferences'),
  glassStyle('glass_style'),
  languageCode('language_code'),
  shortcutOverrides('shortcut_overrides'),
  recentLocalDirectories('recent_local_directories'),
  sidebarState('sidebar_state'),
  terminalAppearance('terminal_appearance'),
  closeTerminalOnDisconnect('close_terminal_on_disconnect'),
  minimizeToTrayOnClose('minimize_to_tray_on_close'),
  rdpPerformanceMode('rdp_performance_mode'),
  rdpHardwareAcceleration('rdp_hardware_acceleration'),
  rdpAudioPlayback('rdp_audio_playback'),
  rdpStartFullscreen('rdp_start_fullscreen'),
  sshAgentEndpoint('ssh_agent_endpoint'),
  legacyRdpGpuAcceleration('rdp_gpu_acceleration'),
  legacyRdpH264HardwareDecoding('rdp_h264_hardware_decoding'),
  automaticUpdates('automatic_updates'),
  proxySettings('proxy_settings'),
  customQuickCommands('custom_quick_commands'),
  globalDynamicProxy('global_dynamic_proxy_config'),
  globalPortForward('global_port_forward_config'),
  x11ServiceIds('x11_service_ids'),
  hostLabelCatalog('host_label_catalog'),
  windowPlacement('window_placement'),
  experimentalMosh('experimental_mosh'),
  experimentalRemoteCode('experimental_remote_code'),
  experimentalDesktopControl('experimental_desktop_control');

  const _Preference(this.key);
  final String key;
}

class DriftSettingsRepository
    implements
        SettingsRepository,
        RecordingRepository,
        BatchSettingsSnapshot,
        WindowPlacementRepository {
  DriftSettingsRepository(this._db, {bool? isMacOS})
    : _isMacOS = isMacOS ?? Platform.isMacOS,
      _snapshot = null;

  DriftSettingsRepository._withSnapshot(
    this._db,
    this._isMacOS,
    this._snapshot,
  );

  final AppDatabase _db;
  final bool _isMacOS;
  final Map<String, String>? _snapshot;
  ({Map<String, String> values, DateTime loadedAt})? _readCache;
  static const _readCacheTtl = Duration(seconds: 2);
  static const _terminalFontSizeUnitPt = 'pt';
  static const _experimentalKeys = {
    ExperimentalFeature.mosh: _Preference.experimentalMosh,
    ExperimentalFeature.remoteCode: _Preference.experimentalRemoteCode,
    ExperimentalFeature.desktopControl: _Preference.experimentalDesktopControl,
  };
  static const _recordingDirectoryKey = 'recording_directory';
  static const _recordingsKey = 'recordings_v1';

  @override
  Future<String?> readRecordingDirectory() => _readRaw(_recordingDirectoryKey);

  @override
  Future<void> saveRecordingDirectory(String? directory) async {
    if (directory == null) {
      await (_db.delete(
        _db.appSettings,
      )..where((row) => row.key.equals(_recordingDirectoryKey))).go();
      return;
    }
    await _writeSetting(_recordingDirectoryKey, directory);
  }

  @override
  Future<List<RecordingEntry>> readRecordings() async {
    final saved = await _readRaw(_recordingsKey);
    if (saved == null) return const [];
    return [
      for (final row in jsonDecode(saved) as List<dynamic>)
        if (row case {
          'path': final String path,
          'added': final int added,
          'external': final bool external,
        })
          (
            path: path,
            added: DateTime.fromMillisecondsSinceEpoch(added),
            external: external,
          ),
    ];
  }

  @override
  Future<void> saveRecordings(List<RecordingEntry> entries) => _writeSetting(
    _recordingsKey,
    jsonEncode([
      for (final entry in entries)
        {
          'path': entry.path,
          'added': entry.added.millisecondsSinceEpoch,
          'external': entry.external,
        },
    ]),
  );

  @override
  Future<void> runWithSnapshot(
    Future<void> Function(SettingsRepository snapshot) read,
  ) async {
    final List<AppSetting> rows;
    try {
      rows =
          await (_db.select(_db.appSettings)..where(
                (setting) => setting.key.isIn(
                  _Preference.values.map((setting) => setting.key),
                ),
              ))
              .get();
    } on Exception {
      // Individual readers retain their existing error and fallback behavior.
      return read(this);
    }
    final map = {for (final row in rows) row.key: row.value};
    _readCache = (values: map, loadedAt: DateTime.now());
    return read(DriftSettingsRepository._withSnapshot(_db, _isMacOS, map));
  }

  Future<void> _putSetting(_Preference key, String value) async {
    _readCache = null;
    await _writeSetting(key.key, value);
  }

  // Recording writes never invalidate the startup preferences snapshot.
  Future<void> _writeSetting(String key, String value) => _db
      .into(_db.appSettings)
      .insertOnConflictUpdate(
        AppSettingsCompanion.insert(key: key, value: value),
      );

  Future<String?> _readSetting(_Preference preference) async {
    final key = preference.key;
    if (_snapshot case final values?) return values[key];
    final cache = _readCache;
    if (cache != null) {
      if (DateTime.now().difference(cache.loadedAt) < _readCacheTtl) {
        return cache.values[key];
      }
      _readCache = null;
    }
    return _readRaw(key);
  }

  Future<String?> _readRaw(String key) async {
    final row = await (_db.select(
      _db.appSettings,
    )..where((setting) => setting.key.equals(key))).getSingleOrNull();
    return row?.value;
  }

  Future<T> _readJson<T>(
    _Preference key,
    T fallback,
    T Function(Object?) parse,
  ) async {
    final saved = await _readSetting(key);
    if (saved == null) return fallback;
    try {
      return parse(jsonDecode(saved));
    } on FormatException {
      return fallback;
    }
  }

  @override
  Future<WindowPlacement?> readWindowPlacement() =>
      _readJson(.windowPlacement, null, WindowPlacement.fromJson);

  @override
  Future<void> saveWindowPlacement(WindowPlacement placement) =>
      _putSetting(.windowPlacement, jsonEncode(placement.toJson()));

  @override
  Future<bool> readInitialSetupCompleted() async =>
      await _readFlag(.initialSetupCompleted) ?? false;

  @override
  Future<void> markInitialSetupCompleted() =>
      _saveFlag(.initialSetupCompleted, true);

  @override
  Future<bool> readExperimentalFeature(ExperimentalFeature feature) async {
    final saved = await _readFlag(_experimentalKeys[feature]!);
    // An explicit SSH tool opt-out must survive consolidation of the two flags.
    if (saved != null) return saved;
    if (feature == ExperimentalFeature.remoteCode) {
      return await _readFlag(.experimentalCodeProjects) ??
          feature.enabledByDefault;
    }
    return feature.enabledByDefault;
  }

  @override
  Future<void> saveExperimentalFeature(
    ExperimentalFeature feature,
    bool enabled,
  ) => _saveFlag(_experimentalKeys[feature]!, enabled);

  @override
  Future<bool> readCloseTerminalOnDisconnect() async =>
      await _readFlag(.closeTerminalOnDisconnect) ?? false;

  @override
  Future<void> saveCloseTerminalOnDisconnect(bool enabled) =>
      _saveFlag(.closeTerminalOnDisconnect, enabled);

  @override
  Future<bool> readMinimizeToTrayOnClose() async =>
      await _readFlag(.minimizeToTrayOnClose) ?? false;

  @override
  Future<void> saveMinimizeToTrayOnClose(bool enabled) =>
      _saveFlag(.minimizeToTrayOnClose, enabled);

  @override
  Future<bool> readAutomaticUpdates() async =>
      await _readFlag(.automaticUpdates) ?? true;

  @override
  Future<bool?> readRdpPerformanceMode() => _readFlag(.rdpPerformanceMode);

  @override
  Future<void> saveRdpPerformanceMode(bool enabled) =>
      _saveFlag(.rdpPerformanceMode, enabled);

  @override
  Future<bool?> readRdpHardwareAcceleration() async {
    final saved = await _readFlag(.rdpHardwareAcceleration);
    if (saved != null) return saved;
    final legacyGpu = await _readFlag(.legacyRdpGpuAcceleration);
    final legacyH264 = await _readFlag(.legacyRdpH264HardwareDecoding);
    if (legacyGpu == null && legacyH264 == null) return null;
    return legacyGpu == true || legacyH264 == true;
  }

  @override
  Future<void> saveRdpHardwareAcceleration(bool enabled) =>
      _saveFlag(.rdpHardwareAcceleration, enabled);

  @override
  Future<bool?> readRdpAudioPlayback() => _readFlag(.rdpAudioPlayback);

  @override
  Future<void> saveRdpAudioPlayback(bool enabled) =>
      _saveFlag(.rdpAudioPlayback, enabled);

  @override
  Future<bool> readRdpStartFullscreen() async =>
      await _readFlag(.rdpStartFullscreen) ?? false;

  @override
  Future<void> saveRdpStartFullscreen(bool enabled) =>
      _saveFlag(.rdpStartFullscreen, enabled);

  @override
  Future<String?> readSshAgentEndpoint() => _readSetting(.sshAgentEndpoint);

  @override
  Future<void> saveSshAgentEndpoint(String endpoint) =>
      _putSetting(.sshAgentEndpoint, endpoint);

  Future<bool?> _readFlag(_Preference key) async {
    final saved = await _readSetting(key);
    return saved == null ? null : saved == 'true';
  }

  Future<void> _saveFlag(_Preference key, bool enabled) =>
      _putSetting(key, enabled.toString());

  @override
  Future<void> saveAutomaticUpdates(bool enabled) =>
      _saveFlag(.automaticUpdates, enabled);

  @override
  Future<AppThemeMode> readThemeMode() async {
    final saved = await _readSetting(.themeMode);
    return AppThemeMode.values.firstWhere(
      (mode) => mode.name == saved,
      orElse: () => AppThemeMode.system,
    );
  }

  @override
  Future<void> saveThemeMode(AppThemeMode mode) =>
      _putSetting(.themeMode, mode.name);

  @override
  Future<WorkspacePreferences> readWorkspacePreferences() => _readJson(
    .workspacePreferences,
    const WorkspacePreferences(),
    WorkspacePreferences.fromJson,
  );

  @override
  Future<void> saveWorkspacePreferences(WorkspacePreferences preferences) =>
      _putSetting(.workspacePreferences, jsonEncode(preferences));

  @override
  Future<GlassStyle> readGlassStyle() =>
      _readJson(.glassStyle, const GlassStyle(), GlassStyle.fromJson);

  @override
  Future<void> saveGlassStyle(GlassStyle style) =>
      _putSetting(.glassStyle, jsonEncode(style));

  @override
  Future<String?> readLanguageCode() => _readSetting(.languageCode);

  @override
  Future<void> saveLanguageCode(String code) =>
      _putSetting(.languageCode, code);

  @override
  Future<SidebarState> readSidebarState() async {
    return await _readJson<SidebarState?>(.sidebarState, null, (decoded) {
          if (decoded is! Map<String, dynamic>) return SidebarState();
          final sections = decoded['sections'];
          final folders = decoded['folders'];
          final recentHosts = decoded['recentHosts'];
          final width = decoded['width'];
          final terminalFontSize = decoded['terminalFontSize'];
          final terminalFontSizeUnit = decoded['terminalFontSizeUnit'];
          final resolvedTerminalFontSize =
              terminalFontSize is num && terminalFontSize.isFinite
              ? (terminalFontSizeUnit == _terminalFontSizeUnitPt || _isMacOS
                    ? terminalFontSize.toDouble()
                    : (terminalFontSize.toDouble() * 72.0 / 96.0)
                          .roundToDouble())
              : null;
          return SidebarState(
            visible: decoded['visible'] is bool
                ? decoded['visible'] as bool
                : true,
            width: width is num ? width.toDouble() : SidebarState.defaultWidth,
            terminalFontSize: resolvedTerminalFontSize,
            terminalSidePanelWidth: switch (decoded['terminalSidePanelWidth']) {
              final num size => size.toDouble(),
              _ => null,
            },
            terminalBottomPanelHeight:
                switch (decoded['terminalBottomPanelHeight']) {
                  final num size => size.toDouble(),
                  _ => null,
                },
            sections: {
              for (final section in SidebarSection.values)
                if (sections is Map<String, dynamic> &&
                    sections[section.name] is bool)
                  section: sections[section.name] as bool,
            },
            folders: {
              for (final section in SidebarSection.values)
                if (folders is Map<String, dynamic> &&
                    folders[section.name] is List)
                  section: (folders[section.name] as List<dynamic>)
                      .whereType<String>()
                      .toSet(),
            },
            recentHostIds: recentHosts is List
                ? recentHosts.whereType<String>().toList()
                : const [],
          );
        }) ??
        SidebarState();
  }

  @override
  Future<void> saveSidebarState(SidebarState state) => _putSetting(
    .sidebarState,
    jsonEncode({
      'visible': state.visible,
      'width': state.width,
      'terminalSidePanelWidth': ?state.terminalSidePanelWidth,
      'terminalBottomPanelHeight': ?state.terminalBottomPanelHeight,
      if (state.savedTerminalFontSize case final size?) ...{
        'terminalFontSize': size,
        'terminalFontSizeUnit': _terminalFontSizeUnitPt,
      },
      'sections': {
        for (final entry in state.sections.entries) entry.key.name: entry.value,
      },
      'folders': {
        for (final entry in state.folders.entries)
          entry.key.name: entry.value.toList(),
      },
      'recentHosts': state.recentHostIds,
    }),
  );

  @override
  Future<List<String>> readRecentLocalDirectories() => _readJson(
    .recentLocalDirectories,
    const <String>[],
    (decoded) => decoded is List
        ? decoded.whereType<String>().toList()
        : const <String>[],
  );

  @override
  Future<void> saveRecentLocalDirectories(List<String> directories) =>
      _putSetting(.recentLocalDirectories, jsonEncode(directories));

  @override
  Future<TerminalAppearance?> readTerminalAppearance() =>
      _readJson(.terminalAppearance, null, (decoded) {
        if (decoded is! Map<String, Object?>) return null;
        final family = decoded['fontFamily'];
        final lineHeight = decoded['lineHeight'];
        return TerminalAppearance(
          fontFamily: family is String && family.trim().isNotEmpty
              ? family.trim()
              : (_isMacOS
                    ? TerminalAppearance.jetBrainsMono
                    : TerminalAppearance.cascadiaMono),
          fontWeight:
              TerminalFontWeight.values
                  .where((weight) => weight.value == decoded['fontWeight'])
                  .firstOrNull ??
              TerminalFontWeight.regular,
          lineHeight:
              lineHeight is num &&
                  TerminalAppearance.lineHeights.contains(lineHeight)
              ? lineHeight.toDouble()
              : TerminalAppearance.defaultLineHeight,
          colorSchemeId:
              TerminalColorSchemeId.values
                  .where((scheme) => scheme.name == decoded['colorSchemeId'])
                  .firstOrNull ??
              TerminalColorSchemeId.pagaDark,
          cursorStyle:
              TerminalCursorStyle.values
                  .where((style) => style.name == decoded['cursorStyle'])
                  .firstOrNull ??
              TerminalCursorStyle.block,
        );
      });

  @override
  Future<void> saveTerminalAppearance(TerminalAppearance appearance) =>
      _putSetting(
        .terminalAppearance,
        jsonEncode({
          'fontFamily': appearance.fontFamily,
          'fontWeight': appearance.fontWeight.value,
          'lineHeight': appearance.lineHeight,
          'colorSchemeId': appearance.colorSchemeId.name,
          'cursorStyle': appearance.cursorStyle.name,
        }),
      );

  @override
  Future<AppProxySettings> readProxySettings() async {
    final saved = await _readSetting(.proxySettings);
    if (saved == null) return const AppProxySettings();
    final Object? decoded = jsonDecode(saved);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Invalid proxy settings');
    }
    T? byName<T extends Enum>(List<T> values, String key) =>
        values.where((value) => value.name == decoded[key]).firstOrNull;
    String text(String key) => switch (decoded[key]) {
      final String value => value,
      _ => '',
    };
    final mode = byName(AppProxyMode.values, 'mode');
    final protocol = byName(AppProxyProtocol.values, 'protocol');
    if (mode == null || protocol == null) {
      throw const FormatException('Invalid proxy settings');
    }
    return AppProxySettings(
      mode: mode,
      protocol: protocol,
      address: text('address'),
      username: text('username'),
      passwordSecretRef: text('passwordSecretRef'),
      pendingSecretDeletes: switch (decoded['pendingSecretDeletes']) {
        final List<Object?> list => list.whereType<String>().toList(),
        _ => const [],
      },
    );
  }

  @override
  Future<void> saveProxySettings(AppProxySettings settings) => _putSetting(
    .proxySettings,
    jsonEncode({
      'mode': settings.mode.name,
      'protocol': settings.protocol.name,
      'address': settings.address,
      'username': settings.username,
      'passwordSecretRef': settings.passwordSecretRef,
      'pendingSecretDeletes': settings.pendingSecretDeletes,
    }),
  );

  @override
  Future<List<QuickCommandCategory>> readCustomQuickCommandGroups() async {
    final saved = await _readSetting(.customQuickCommands);
    if (saved == null) return const [];
    final Object? decoded = jsonDecode(saved);
    if (decoded is! List) {
      throw const FormatException('Invalid quick command groups');
    }
    return List<QuickCommandCategory>.unmodifiable([
      for (final item in decoded)
        if (item is Map<String, dynamic>)
          QuickCommandCategory.fromJson(item)
        else
          throw const FormatException('Invalid quick command group'),
    ]);
  }

  @override
  Future<void> saveCustomQuickCommandGroups(
    List<QuickCommandCategory> groups,
  ) => _putSetting(
    .customQuickCommands,
    jsonEncode([for (final group in groups) group.toJson()]),
  );

  @override
  Future<Map<String, ShortcutChord>> readShortcutOverrides() =>
      _readJson(.shortcutOverrides, const <String, ShortcutChord>{}, (decoded) {
        if (decoded is! Map<String, dynamic>) {
          return const <String, ShortcutChord>{};
        }
        return Map.unmodifiable({
          for (final entry in decoded.entries)
            entry.key: ?ShortcutChord.fromJson(entry.value),
        });
      });

  @override
  Future<void> saveShortcutOverrides(Map<String, ShortcutChord> overrides) =>
      _putSetting(.shortcutOverrides, jsonEncode(overrides));

  // A damaged global configuration must still allow defaults or migration.
  Future<T> _readConfig<T>(
    _Preference key,
    T fallback,
    T Function(Map<String, dynamic>) parse,
  ) async {
    final saved = await _readSetting(key);
    if (saved == null) return fallback;
    try {
      final Object? decoded = jsonDecode(saved);
      return decoded is Map<String, dynamic> ? parse(decoded) : fallback;
    } on Object {
      return fallback;
    }
  }

  @override
  Future<GlobalDynamicProxyConfig?> readGlobalDynamicProxyConfig() =>
      _readConfig(.globalDynamicProxy, null, GlobalDynamicProxyConfig.fromJson);

  @override
  Future<void> saveGlobalDynamicProxyConfig(GlobalDynamicProxyConfig config) {
    config.validate();
    return _putSetting(.globalDynamicProxy, jsonEncode(config.toJson()));
  }

  @override
  Future<GlobalPortForwardConfig?> readGlobalPortForwardConfig() =>
      _readConfig(.globalPortForward, null, GlobalPortForwardConfig.fromJson);

  @override
  Future<void> saveGlobalPortForwardConfig(GlobalPortForwardConfig config) {
    config.validate();
    return _putSetting(.globalPortForward, jsonEncode(config.toJson()));
  }

  @override
  Future<List<String>> readX11ServiceIds() =>
      _readJson(.x11ServiceIds, const <String>[], (decoded) {
        if (decoded is! List<Object?>) return const <String>[];
        return decoded
            .whereType<String>()
            .where((id) => id.trim().isNotEmpty)
            .toSet()
            .toList();
      });

  @override
  Future<void> saveX11ServiceIds(List<String> ids) =>
      _putSetting(.x11ServiceIds, jsonEncode(ids));

  @override
  Future<HostLabelCatalog> readHostLabelCatalog() => _readConfig(
    .hostLabelCatalog,
    const HostLabelCatalog.empty(),
    HostLabelCatalog.fromJson,
  );

  @override
  Future<void> saveHostLabelCatalog(HostLabelCatalog catalog) =>
      _putSetting(.hostLabelCatalog, jsonEncode(catalog.toJson()));
}
