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
import '../../domain/repositories/settings_repository.dart';
import '../../domain/terminal/quick_command.dart';
import '../../domain/terminal/terminal_recording.dart';
import '../../domain/window/window_placement.dart';
import 'app_database.dart';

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
  static const _terminalFontSizeUnitPt = 'pt';
  static const _themeModeKey = 'theme_mode';
  static const _glassStyleKey = 'glass_style';
  static const _languageCodeKey = 'language_code';
  static const _shortcutOverridesKey = 'shortcut_overrides';
  static const _recentLocalDirectoriesKey = 'recent_local_directories';
  static const _sidebarStateKey = 'sidebar_state';
  static const _terminalAppearanceKey = 'terminal_appearance';
  static const _closeTerminalOnDisconnectKey = 'close_terminal_on_disconnect';
  static const _minimizeToTrayOnCloseKey = 'minimize_to_tray_on_close';
  static const _trayIdleExitMinutesKey = 'tray_idle_exit_minutes';
  static const _experimentalKeys = {
    ExperimentalFeature.mosh: 'experimental_mosh',
    ExperimentalFeature.remoteCode: 'experimental_remote_code',
  };
  static const _rdpPerformanceModeKey = 'rdp_performance_mode';
  static const _rdpHardwareAccelerationKey = 'rdp_hardware_acceleration';
  static const _rdpAudioPlaybackKey = 'rdp_audio_playback';
  static const _rdpStartFullscreenKey = 'rdp_start_fullscreen';
  static const _sshAgentEndpointKey = 'ssh_agent_endpoint';
  static const _legacyRdpGpuAccelerationKey = 'rdp_gpu_acceleration';
  static const _legacyRdpH264HardwareDecodingKey = 'rdp_h264_hardware_decoding';
  static const _automaticUpdatesKey = 'automatic_updates';
  static const _proxySettingsKey = 'proxy_settings';
  static const _customQuickCommandsKey = 'custom_quick_commands';
  static const _globalDynamicProxyKey = 'global_dynamic_proxy_config';
  static const _globalPortForwardKey = 'global_port_forward_config';
  static const _x11ServiceIdsKey = 'x11_service_ids';
  static const _hostLabelCatalogKey = 'host_label_catalog';
  static const _windowPlacementKey = 'window_placement';
  static const _recordingDirectoryKey = 'recording_directory';
  static const _recordingsKey = 'recordings_v1';

  @override
  Future<String?> readRecordingDirectory() =>
      _readSetting(_recordingDirectoryKey);

  @override
  Future<void> saveRecordingDirectory(String? directory) async {
    if (directory == null) {
      await (_db.delete(
        _db.appSettings,
      )..where((row) => row.key.equals(_recordingDirectoryKey))).go();
      return;
    }
    await _db
        .into(_db.appSettings)
        .insertOnConflictUpdate(
          AppSettingsCompanion.insert(
            key: _recordingDirectoryKey,
            value: directory,
          ),
        );
  }

  @override
  Future<List<RecordingEntry>> readRecordings() async {
    final saved = await _readSetting(_recordingsKey);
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
  Future<void> saveRecordings(List<RecordingEntry> entries) => _db
      .into(_db.appSettings)
      .insertOnConflictUpdate(
        AppSettingsCompanion.insert(
          key: _recordingsKey,
          value: jsonEncode([
            for (final entry in entries)
              {
                'path': entry.path,
                'added': entry.added.millisecondsSinceEpoch,
                'external': entry.external,
              },
          ]),
        ),
      );

  // app_settings is shared with other repositories, including potentially
  // large conversation bodies. Fetch only the preferences this repository reads.
  static final _snapshotKeys = {
    ..._experimentalKeys.values,
    _themeModeKey,
    _glassStyleKey,
    _languageCodeKey,
    _shortcutOverridesKey,
    _recentLocalDirectoriesKey,
    _sidebarStateKey,
    _terminalAppearanceKey,
    _closeTerminalOnDisconnectKey,
    _minimizeToTrayOnCloseKey,
    _trayIdleExitMinutesKey,
    _rdpPerformanceModeKey,
    _rdpHardwareAccelerationKey,
    _rdpAudioPlaybackKey,
    _rdpStartFullscreenKey,
    _sshAgentEndpointKey,
    _legacyRdpGpuAccelerationKey,
    _legacyRdpH264HardwareDecodingKey,
    _automaticUpdatesKey,
    _proxySettingsKey,
    _customQuickCommandsKey,
    _globalDynamicProxyKey,
    _globalPortForwardKey,
    _x11ServiceIdsKey,
    _hostLabelCatalogKey,
    _windowPlacementKey,
  };

  @override
  Future<void> runWithSnapshot(
    Future<void> Function(SettingsRepository snapshot) read,
  ) async {
    final List<AppSetting> rows;
    try {
      rows = await (_db.select(
        _db.appSettings,
      )..where((setting) => setting.key.isIn(_snapshotKeys))).get();
    } on Exception {
      // Individual readers retain their existing error and fallback behavior.
      return read(this);
    }
    return read(
      DriftSettingsRepository._withSnapshot(_db, _isMacOS, {
        for (final row in rows) row.key: row.value,
      }),
    );
  }

  Future<String?> _readSetting(String key) async {
    final snapshot = _snapshot;
    if (snapshot != null && _snapshotKeys.contains(key)) return snapshot[key];
    final row = await (_db.select(
      _db.appSettings,
    )..where((setting) => setting.key.equals(key))).getSingleOrNull();
    return row?.value;
  }

  @override
  Future<WindowPlacement?> readWindowPlacement() async {
    final saved = await _readSetting(_windowPlacementKey);
    if (saved == null) return null;
    try {
      return WindowPlacement.fromJson(jsonDecode(saved));
    } on FormatException {
      return null;
    }
  }

  @override
  Future<void> saveWindowPlacement(WindowPlacement placement) => _db
      .into(_db.appSettings)
      .insertOnConflictUpdate(
        AppSettingsCompanion.insert(
          key: _windowPlacementKey,
          value: jsonEncode(placement.toJson()),
        ),
      );

  @override
  Future<bool> readExperimentalFeature(ExperimentalFeature feature) async {
    final saved = await _readFlag(_experimentalKeys[feature]!);
    // An explicit SSH tool opt-out must survive consolidation of the two flags.
    if (saved != null) return saved;
    if (feature == ExperimentalFeature.remoteCode) {
      return await _readFlag('experimental_code_projects') ??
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
      await _readSetting(_closeTerminalOnDisconnectKey) == 'true';

  @override
  Future<void> saveCloseTerminalOnDisconnect(bool enabled) => _db
      .into(_db.appSettings)
      .insertOnConflictUpdate(
        AppSettingsCompanion.insert(
          key: _closeTerminalOnDisconnectKey,
          value: enabled.toString(),
        ),
      );

  @override
  Future<bool> readMinimizeToTrayOnClose() async =>
      await _readSetting(_minimizeToTrayOnCloseKey) == 'true';

  @override
  Future<void> saveMinimizeToTrayOnClose(bool enabled) => _db
      .into(_db.appSettings)
      .insertOnConflictUpdate(
        AppSettingsCompanion.insert(
          key: _minimizeToTrayOnCloseKey,
          value: enabled.toString(),
        ),
      );

  @override
  Future<int> readTrayIdleExitMinutes() async {
    final raw = await _readSetting(_trayIdleExitMinutesKey);
    if (raw == null) return 5;
    final parsed = int.tryParse(raw.trim());
    if (parsed == null) return 5;
    return parsed < 0 ? -1 : parsed;
  }

  @override
  Future<void> saveTrayIdleExitMinutes(int minutes) => _db
      .into(_db.appSettings)
      .insertOnConflictUpdate(
        AppSettingsCompanion.insert(
          key: _trayIdleExitMinutesKey,
          value: (minutes < 0 ? -1 : minutes).toString(),
        ),
      );

  @override
  Future<bool> readAutomaticUpdates() async {
    final saved = await _readSetting(_automaticUpdatesKey);
    return saved == null || saved == 'true';
  }

  @override
  Future<bool?> readRdpPerformanceMode() => _readFlag(_rdpPerformanceModeKey);

  @override
  Future<void> saveRdpPerformanceMode(bool enabled) =>
      _saveFlag(_rdpPerformanceModeKey, enabled);

  @override
  Future<bool?> readRdpHardwareAcceleration() async {
    final saved = await _readFlag(_rdpHardwareAccelerationKey);
    if (saved != null) return saved;
    final legacyGpu = await _readFlag(_legacyRdpGpuAccelerationKey);
    final legacyH264 = await _readFlag(_legacyRdpH264HardwareDecodingKey);
    if (legacyGpu == null && legacyH264 == null) return null;
    return legacyGpu == true || legacyH264 == true;
  }

  @override
  Future<void> saveRdpHardwareAcceleration(bool enabled) =>
      _saveFlag(_rdpHardwareAccelerationKey, enabled);

  @override
  Future<bool?> readRdpAudioPlayback() => _readFlag(_rdpAudioPlaybackKey);

  @override
  Future<void> saveRdpAudioPlayback(bool enabled) =>
      _saveFlag(_rdpAudioPlaybackKey, enabled);

  @override
  Future<bool> readRdpStartFullscreen() async =>
      await _readFlag(_rdpStartFullscreenKey) ?? false;

  @override
  Future<void> saveRdpStartFullscreen(bool enabled) =>
      _saveFlag(_rdpStartFullscreenKey, enabled);

  @override
  Future<String?> readSshAgentEndpoint() => _readSetting(_sshAgentEndpointKey);

  @override
  Future<void> saveSshAgentEndpoint(String endpoint) => _db
      .into(_db.appSettings)
      .insertOnConflictUpdate(
        AppSettingsCompanion.insert(key: _sshAgentEndpointKey, value: endpoint),
      );

  Future<bool?> _readFlag(String key) async {
    final saved = await _readSetting(key);
    return saved == null ? null : saved == 'true';
  }

  Future<void> _saveFlag(String key, bool enabled) => _db
      .into(_db.appSettings)
      .insertOnConflictUpdate(
        AppSettingsCompanion.insert(key: key, value: enabled.toString()),
      );

  @override
  Future<void> saveAutomaticUpdates(bool enabled) => _db
      .into(_db.appSettings)
      .insertOnConflictUpdate(
        AppSettingsCompanion.insert(
          key: _automaticUpdatesKey,
          value: enabled.toString(),
        ),
      );

  @override
  Future<AppThemeMode> readThemeMode() async {
    final saved = await _readSetting(_themeModeKey);
    return AppThemeMode.values.firstWhere(
      (mode) => mode.name == saved,
      orElse: () => AppThemeMode.system,
    );
  }

  @override
  Future<void> saveThemeMode(AppThemeMode mode) => _db
      .into(_db.appSettings)
      .insertOnConflictUpdate(
        AppSettingsCompanion.insert(key: _themeModeKey, value: mode.name),
      );

  @override
  Future<GlassStyle> readGlassStyle() async {
    final saved = await _readSetting(_glassStyleKey);
    if (saved == null) return const GlassStyle();
    try {
      return GlassStyle.fromJson(jsonDecode(saved));
    } on FormatException {
      return const GlassStyle();
    }
  }

  @override
  Future<void> saveGlassStyle(GlassStyle style) => _db
      .into(_db.appSettings)
      .insertOnConflictUpdate(
        AppSettingsCompanion.insert(
          key: _glassStyleKey,
          value: jsonEncode(style),
        ),
      );

  @override
  Future<String?> readLanguageCode() => _readSetting(_languageCodeKey);

  @override
  Future<void> saveLanguageCode(String code) => _db
      .into(_db.appSettings)
      .insertOnConflictUpdate(
        AppSettingsCompanion.insert(key: _languageCodeKey, value: code),
      );

  @override
  Future<SidebarState> readSidebarState() async {
    final saved = await _readSetting(_sidebarStateKey);
    if (saved == null) return SidebarState();
    try {
      final Object? decoded = jsonDecode(saved);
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
                : (terminalFontSize.toDouble() * 72.0 / 96.0).roundToDouble())
          : null;
      return SidebarState(
        visible: decoded['visible'] is bool ? decoded['visible'] as bool : true,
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
    } on FormatException {
      return SidebarState();
    }
  }

  @override
  Future<void> saveSidebarState(SidebarState state) => _db
      .into(_db.appSettings)
      .insertOnConflictUpdate(
        AppSettingsCompanion.insert(
          key: _sidebarStateKey,
          value: jsonEncode({
            'visible': state.visible,
            'width': state.width,
            'terminalSidePanelWidth': ?state.terminalSidePanelWidth,
            'terminalBottomPanelHeight': ?state.terminalBottomPanelHeight,
            if (state.savedTerminalFontSize case final size?) ...{
              'terminalFontSize': size,
              'terminalFontSizeUnit': _terminalFontSizeUnitPt,
            },
            'sections': {
              for (final entry in state.sections.entries)
                entry.key.name: entry.value,
            },
            'folders': {
              for (final entry in state.folders.entries)
                entry.key.name: entry.value.toList(),
            },
            'recentHosts': state.recentHostIds,
          }),
        ),
      );

  @override
  Future<List<String>> readRecentLocalDirectories() async {
    final saved = await _readSetting(_recentLocalDirectoriesKey);
    if (saved == null) return const [];
    try {
      final Object? decoded = jsonDecode(saved);
      return decoded is List ? decoded.whereType<String>().toList() : const [];
    } on FormatException {
      return const [];
    }
  }

  @override
  Future<void> saveRecentLocalDirectories(List<String> directories) => _db
      .into(_db.appSettings)
      .insertOnConflictUpdate(
        AppSettingsCompanion.insert(
          key: _recentLocalDirectoriesKey,
          value: jsonEncode(directories),
        ),
      );

  @override
  Future<TerminalAppearance?> readTerminalAppearance() async {
    final saved = await _readSetting(_terminalAppearanceKey);
    if (saved == null) return null;
    try {
      final Object? decoded = jsonDecode(saved);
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
    } on FormatException {
      return null;
    }
  }

  @override
  Future<void> saveTerminalAppearance(TerminalAppearance appearance) => _db
      .into(_db.appSettings)
      .insertOnConflictUpdate(
        AppSettingsCompanion.insert(
          key: _terminalAppearanceKey,
          value: jsonEncode({
            'fontFamily': appearance.fontFamily,
            'fontWeight': appearance.fontWeight.value,
            'lineHeight': appearance.lineHeight,
            'colorSchemeId': appearance.colorSchemeId.name,
            'cursorStyle': appearance.cursorStyle.name,
          }),
        ),
      );

  @override
  Future<AppProxySettings> readProxySettings() async {
    final saved = await _readSetting(_proxySettingsKey);
    if (saved == null) return const AppProxySettings();
    final Object? decoded = jsonDecode(saved);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('Invalid proxy settings');
    }
    final modeName = decoded['mode'];
    final protocolName = decoded['protocol'];
    final mode = AppProxyMode.values
        .where((value) => value.name == modeName)
        .firstOrNull;
    final protocol = AppProxyProtocol.values
        .where((value) => value.name == protocolName)
        .firstOrNull;
    if (mode == null || protocol == null) {
      throw const FormatException('Invalid proxy settings');
    }
    return AppProxySettings(
      mode: mode,
      protocol: protocol,
      address: decoded['address'] is String ? decoded['address'] as String : '',
      username: decoded['username'] is String
          ? decoded['username'] as String
          : '',
      passwordSecretRef: decoded['passwordSecretRef'] is String
          ? decoded['passwordSecretRef'] as String
          : '',
      pendingSecretDeletes: decoded['pendingSecretDeletes'] is List
          ? (decoded['pendingSecretDeletes'] as List<dynamic>)
                .whereType<String>()
                .toList()
          : const [],
    );
  }

  @override
  Future<void> saveProxySettings(AppProxySettings settings) => _db
      .into(_db.appSettings)
      .insertOnConflictUpdate(
        AppSettingsCompanion.insert(
          key: _proxySettingsKey,
          value: jsonEncode({
            'mode': settings.mode.name,
            'protocol': settings.protocol.name,
            'address': settings.address,
            'username': settings.username,
            'passwordSecretRef': settings.passwordSecretRef,
            'pendingSecretDeletes': settings.pendingSecretDeletes,
          }),
        ),
      );

  @override
  Future<List<QuickCommandCategory>> readCustomQuickCommandGroups() async {
    final saved = await _readSetting(_customQuickCommandsKey);
    if (saved == null) return const [];
    final Object? decoded = jsonDecode(saved);
    if (decoded is! List) {
      throw const FormatException('Invalid quick command groups');
    }
    final groups = <QuickCommandCategory>[];
    for (final item in decoded) {
      if (item is! Map<String, dynamic>) {
        throw const FormatException('Invalid quick command group');
      }
      groups.add(QuickCommandCategory.fromJson(item));
    }
    return List.unmodifiable(groups);
  }

  @override
  Future<void> saveCustomQuickCommandGroups(
    List<QuickCommandCategory> groups,
  ) => _db
      .into(_db.appSettings)
      .insertOnConflictUpdate(
        AppSettingsCompanion.insert(
          key: _customQuickCommandsKey,
          value: jsonEncode([for (final group in groups) group.toJson()]),
        ),
      );

  @override
  Future<Map<String, ShortcutChord>> readShortcutOverrides() async {
    final saved = await _readSetting(_shortcutOverridesKey);
    if (saved == null) return const {};
    try {
      final Object? decoded = jsonDecode(saved);
      if (decoded is Map<String, dynamic>) {
        return Map.unmodifiable({
          for (final entry in decoded.entries)
            entry.key: ?ShortcutChord.fromJson(entry.value),
        });
      }
    } on FormatException {
      // Missing or invalid shortcut preferences leave the defaults available.
    }
    return const {};
  }

  @override
  Future<void> saveShortcutOverrides(Map<String, ShortcutChord> overrides) =>
      _db
          .into(_db.appSettings)
          .insertOnConflictUpdate(
            AppSettingsCompanion.insert(
              key: _shortcutOverridesKey,
              value: jsonEncode({
                for (final entry in overrides.entries)
                  entry.key: entry.value.toJson(),
              }),
            ),
          );

  @override
  Future<GlobalDynamicProxyConfig?> readGlobalDynamicProxyConfig() async {
    final saved = await _readSetting(_globalDynamicProxyKey);
    if (saved == null) return null;
    try {
      final Object? decoded = jsonDecode(saved);
      if (decoded is Map<String, dynamic>) {
        return GlobalDynamicProxyConfig.fromJson(decoded);
      }
    } on Object {
      // Fall back to defaults / migration if stored JSON was corrupted.
    }
    return null;
  }

  @override
  Future<void> saveGlobalDynamicProxyConfig(GlobalDynamicProxyConfig config) {
    config.validate();
    return _db
        .into(_db.appSettings)
        .insertOnConflictUpdate(
          AppSettingsCompanion.insert(
            key: _globalDynamicProxyKey,
            value: jsonEncode(config.toJson()),
          ),
        );
  }

  @override
  Future<GlobalPortForwardConfig?> readGlobalPortForwardConfig() async {
    final saved = await _readSetting(_globalPortForwardKey);
    if (saved == null) return null;
    try {
      final Object? decoded = jsonDecode(saved);
      if (decoded is Map<String, dynamic>) {
        return GlobalPortForwardConfig.fromJson(decoded);
      }
    } on Object {
      // Fall back to defaults / migration if stored JSON was corrupted.
    }
    return null;
  }

  @override
  Future<void> saveGlobalPortForwardConfig(GlobalPortForwardConfig config) {
    config.validate();
    return _db
        .into(_db.appSettings)
        .insertOnConflictUpdate(
          AppSettingsCompanion.insert(
            key: _globalPortForwardKey,
            value: jsonEncode(config.toJson()),
          ),
        );
  }

  @override
  Future<List<String>> readX11ServiceIds() async {
    final saved = await _readSetting(_x11ServiceIdsKey);
    if (saved == null) return const [];
    try {
      final Object? decoded = jsonDecode(saved);
      if (decoded is List<Object?>) {
        return decoded
            .whereType<String>()
            .where((id) => id.trim().isNotEmpty)
            .toSet()
            .toList();
      }
    } on FormatException {
      // Ignore a damaged preference without affecting SSH connections.
    }
    return const [];
  }

  @override
  Future<void> saveX11ServiceIds(List<String> ids) => _db
      .into(_db.appSettings)
      .insertOnConflictUpdate(
        AppSettingsCompanion.insert(
          key: _x11ServiceIdsKey,
          value: jsonEncode(ids),
        ),
      );

  @override
  Future<HostLabelCatalog> readHostLabelCatalog() async {
    final saved = await _readSetting(_hostLabelCatalogKey);
    if (saved == null) return const HostLabelCatalog.empty();
    try {
      final Object? decoded = jsonDecode(saved);
      return HostLabelCatalog.fromJson(decoded);
    } on Object {
      return const HostLabelCatalog.empty();
    }
  }

  @override
  Future<void> saveHostLabelCatalog(HostLabelCatalog catalog) => _db
      .into(_db.appSettings)
      .insertOnConflictUpdate(
        AppSettingsCompanion.insert(
          key: _hostLabelCatalogKey,
          value: jsonEncode(catalog.toJson()),
        ),
      );
}
