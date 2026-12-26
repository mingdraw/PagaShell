import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:get/get.dart';

import '../../domain/entities/app_proxy_settings.dart';
import '../../domain/entities/app_theme_mode.dart';
import '../../domain/entities/glass_style.dart';
import '../../domain/entities/host_label_catalog.dart';
import '../../domain/entities/shortcut_chord.dart';
import '../../domain/entities/sidebar_state.dart';
import '../../domain/entities/terminal_appearance.dart';
import '../../domain/entities/workspace_preferences.dart';
import '../../domain/rdp/rdp_preferences.dart';
import '../../domain/repositories/settings_repository.dart';
import '../../domain/terminal/quick_command.dart';
import '../../domain/terminal/system_font_provider.dart';
import '../../domain/vault/secret_store.dart';
import 'app_shortcuts.dart';
import 'settings_load_error.dart';

class ProxySettingsException implements Exception {
  const ProxySettingsException(this.message);
  final String message;
  @override
  String toString() => message;
}

class QuickCommandsException implements Exception {
  const QuickCommandsException(this.message);
  final String message;
  @override
  String toString() => message;
}

class SettingsController extends GetxController {
  SettingsController({
    required this._repository,
    this._secretStore,
    this._systemFontProvider,
    RdpPreferences rdpDefaults = const RdpPreferences(),
  }) : _platform = defaultTargetPlatform,
       rdpPerformanceMode = rdpDefaults.performanceMode.obs,
       rdpAudioPlayback = rdpDefaults.audioPlayback.obs,
       rdpHardwareAcceleration = rdpDefaults.hardwareAcceleration.obs;

  final SettingsRepository _repository;
  final SecretStore? _secretStore;
  final SystemFontProvider? _systemFontProvider;
  final TargetPlatform _platform;
  final themeMode = AppThemeMode.system.obs;
  final workspacePreferences = const WorkspacePreferences().obs;
  bool get isAiMode => workspacePreferences.value.mode == WorkspaceMode.ai;
  bool get isGlassTheme => themeMode.value == AppThemeMode.glass;

  GlassStyle _savedGlassStyle = const GlassStyle();
  int _glassRevision = 0;
  late final glassStyle = _savedGlassStyle.obs;
  // 由当前窗口报告，不能随外观偏好跨设备保存。
  final desktopBlurSupported = false.obs;
  final languageCode = RxnString();
  final savingLanguage = false.obs;
  final _shortcutOverrides = Rx<Map<String, ShortcutChord>>(const {});
  final savingShortcuts = false.obs;
  static const _localDirectoryHistoryLimit = 10;
  final _recentLocalDirectories = Rx<List<String>>(const []);
  final sidebarState = SidebarState().obs;

  /// 侧边栏是否显示，从 [sidebarState] 派生。标题栏、标签栏、AI 工作区等
  /// 只关心显隐，单独订阅它，展开/折叠文件夹时不再跟着重建。
  final sidebarVisible = true.obs;
  final sidebarWidth = SidebarState.defaultWidth.obs;
  final terminalSidePanelWidth = RxnDouble();
  final terminalBottomPanelHeight = RxnDouble();
  double get defaultTerminalFontSize => _platform == TargetPlatform.windows
      ? SidebarState.windowsDefaultTerminalFontSize
      : SidebarState.defaultTerminalFontSize;
  late final terminalFontSize = defaultTerminalFontSize.obs;
  late TerminalAppearance _savedTerminalAppearance = TerminalAppearance(
    fontFamily:
        _platform == TargetPlatform.macOS || _platform == TargetPlatform.linux
        ? TerminalAppearance.jetBrainsMono
        : TerminalAppearance.cascadiaMono,
  );
  late final terminalAppearance = _savedTerminalAppearance.obs;
  final _sidebarSections = {
    for (final section in SidebarSection.values) section: true.obs,
  };
  final _sidebarRecent = Rx<List<String>>(const []);

  bool isSidebarSectionExpanded(SidebarSection section) =>
      _sidebarSections[section]!.value;
  List<String> get sidebarRecentHostIds => _sidebarRecent.value;
  List<String> get recentLocalDirectories => _recentLocalDirectories.value;

  final closeTerminalOnDisconnect = false.obs;
  final savingCloseTerminalOnDisconnect = false.obs;
  final minimizeToTrayOnClose = false.obs;
  final savingMinimizeToTrayOnClose = false.obs;
  final sshAgentEndpointRevision = 0.obs;
  // 加载完成前不开放实验功能，避免短暂覆盖用户已保存的关闭选择。
  final experimentalMosh = false.obs;
  final experimentalRemoteCode = false.obs;
  final savingExperimentalMosh = false.obs;
  final savingExperimentalRemoteCode = false.obs;
  final RxBool rdpPerformanceMode;
  final RxBool rdpHardwareAcceleration;
  final RxBool rdpAudioPlayback;
  final rdpStartFullscreen = false.obs;
  final savingRdpPerformanceMode = false.obs;
  final savingRdpHardwareAcceleration = false.obs;
  final savingRdpAudioPlayback = false.obs;
  final savingRdpStartFullscreen = false.obs;
  final isLoaded = false.obs;
  final automaticUpdates = true.obs;
  final savingAutomaticUpdates = false.obs;
  final proxySettings = const AppProxySettings().obs;
  final proxyLoadFailed = false.obs;
  final proxyLoadError = Rxn<SettingsLoadError>();
  final savingProxySettings = false.obs;
  final customQuickCommandGroups = <QuickCommandCategory>[].obs;
  final quickCommandsLoadFailed = false.obs;
  final quickCommandsLoadError = Rxn<SettingsLoadError>();
  final savingQuickCommands = false.obs;
  final hostLabelCatalog = const HostLabelCatalog.empty().obs;
  late final Future<void> ready = _load();
  Future<void> _pendingSave = Future<void>.value();
  Future<void> _pendingSidebarSave = Future<void>.value();
  Future<void> _pendingTerminalAppearanceSave = Future<void>.value();
  Future<void> _pendingProxySave = Future<void>.value();
  Future<void> _pendingQuickCommandsSave = Future<void>.value();
  Future<void> _pendingLocalDirectoryHistorySave = Future<void>.value();
  Future<void> _pendingHostLabelCatalogSave = Future<void>.value();
  final _sidebarFolders = <SidebarSection, RxSet<String>>{};
  final _sidebarWorkers = <Worker>[];

  /// 当前已排队的显示偏好写入，用于退出或测试时等待落盘。
  Future<void> get sidebarSaved => _pendingSidebarSave;
  Future<void> get workspacePreferencesSaved => _pendingSave;

  Future<List<String>> listSystemMonospaceFonts() =>
      _systemFontProvider?.listMonospaceFonts() ?? Future.value(const []);

  Future<String?> readSshAgentEndpoint() => _repository.readSshAgentEndpoint();

  Future<void> saveSshAgentEndpoint(String endpoint) async {
    await _repository.saveSshAgentEndpoint(endpoint.trim());
    if (!isClosed) sshAgentEndpointRevision.value++;
  }

  @override
  void onInit() {
    super.onInit();
    unawaited(ready);
  }

  Future<void> _load() async {
    final repository = _repository;
    if (repository is BatchSettingsSnapshot) {
      await (repository as BatchSettingsSnapshot).runWithSnapshot(
        _loadPreferences,
      );
    } else {
      await _loadPreferences(repository);
    }
    if (isClosed) return;
    for (final entry in _sidebarFolders.entries) {
      entry.value.assignAll(sidebarState.value.expandedFolders(entry.key));
    }
    isLoaded.value = true;
    if (!proxyLoadFailed.value &&
        proxySettings.value.pendingSecretDeletes.isNotEmpty) {
      unawaited(_cleanProxySecrets().catchError((Object _) {}));
    }
  }

  Future<void> _loadPreferences(SettingsRepository repository) async {
    // 各项偏好相互独立，并行读取；各自失败只回退该项，不影响其他项与启动。
    await Future.wait<void>([
      repository.readWorkspacePreferences().then<void>((saved) {
        if (!isClosed) workspacePreferences.value = saved;
      }, onError: (Object _) {}),
      repository.readThemeMode().then<void>(
        (saved) {
          if (!isClosed) themeMode.value = saved;
        },
        // 偏好读取失败时使用自动模式，仍允许打开应用和重新选择。
        onError: (Object _) {},
      ),
      repository.readLanguageCode().then<void>((saved) {
        if (!isClosed) languageCode.value = saved;
      }, onError: (Object _) {}),
      repository.readGlassStyle().then<void>((saved) {
        if (isClosed) return;
        _savedGlassStyle = saved;
        glassStyle.value = saved;
      }, onError: (Object _) {}),
      repository.readShortcutOverrides().then<void>((saved) {
        if (!isClosed) {
          _shortcutOverrides.value = AppShortcutBindings(
            _platform,
            saved,
          ).validOverrides();
        }
      }, onError: (Object _) {}),
      repository.readRecentLocalDirectories().then<void>((saved) {
        if (!isClosed) {
          _recentLocalDirectories.value = List.unmodifiable(
            saved
                .where((path) => path.isNotEmpty)
                .toSet()
                .take(_localDirectoryHistoryLimit),
          );
        }
      }, onError: (Object _) {}),
      repository.readSidebarState().then<void>(
        (saved) {
          if (!isClosed) {
            sidebarState.value = saved;
            sidebarVisible.value = saved.visible;
            sidebarWidth.value = saved.width;
            terminalSidePanelWidth.value = saved.terminalSidePanelWidth;
            terminalBottomPanelHeight.value = saved.terminalBottomPanelHeight;
            terminalFontSize.value =
                saved.savedTerminalFontSize ?? defaultTerminalFontSize;
            for (final section in SidebarSection.values) {
              _sidebarSections[section]!.value = saved.isSectionExpanded(
                section,
              );
            }
            _sidebarRecent.value = saved.recentHostIds;
          }
        },
        // 显示偏好不可读时保留默认布局，不影响主题和启动。
        onError: (Object _) {},
      ),
      repository.readTerminalAppearance().then<void>((saved) {
        if (!isClosed && saved != null) {
          _savedTerminalAppearance = saved;
          terminalAppearance.value = saved;
        }
      }, onError: (Object _) {}),
      repository.readCloseTerminalOnDisconnect().then<void>((saved) {
        if (!isClosed) closeTerminalOnDisconnect.value = saved;
      }, onError: (Object _) {}),
      repository.readMinimizeToTrayOnClose().then<void>((saved) {
        if (!isClosed) minimizeToTrayOnClose.value = saved;
      }, onError: (Object _) {}),
      repository.readExperimentalFeature(ExperimentalFeature.mosh).then<void>((
        saved,
      ) {
        if (!isClosed) experimentalMosh.value = saved;
      }, onError: (Object _) {}),
      repository
          .readExperimentalFeature(ExperimentalFeature.remoteCode)
          .then<void>((saved) {
            if (!isClosed) experimentalRemoteCode.value = saved;
          }, onError: (Object _) {}),
      repository.readRdpPerformanceMode().then<void>((saved) {
        if (!isClosed && saved != null) rdpPerformanceMode.value = saved;
      }, onError: (Object _) {}),
      repository.readRdpHardwareAcceleration().then<void>((saved) {
        if (!isClosed && saved != null) rdpHardwareAcceleration.value = saved;
      }, onError: (Object _) {}),
      repository.readRdpAudioPlayback().then<void>(
        (saved) {
          if (!isClosed && saved != null) rdpAudioPlayback.value = saved;
        },
        onError: (Object _) {
          if (!isClosed) rdpAudioPlayback.value = false;
        },
      ),
      repository.readRdpStartFullscreen().then<void>((saved) {
        if (!isClosed) rdpStartFullscreen.value = saved;
      }, onError: (Object _) {}),
      repository.readAutomaticUpdates().then<void>(
        (saved) {
          if (!isClosed) automaticUpdates.value = saved;
        },
        // 无法确认已保存的选择时，不主动发起启动检查。
        onError: (Object _) {
          if (!isClosed) automaticUpdates.value = false;
        },
      ),
      repository.readProxySettings().then<void>(
        (saved) {
          if (!isClosed) {
            proxySettings.value = saved;
            proxyLoadError.value = null;
          }
        },
        onError: (Object error) {
          if (!isClosed) {
            proxyLoadFailed.value = true;
            proxyLoadError.value = SettingsLoadError.from(error);
          }
        },
      ),
      _loadQuickCommands(repository),
      repository.readHostLabelCatalog().then<void>((saved) {
        if (!isClosed) hostLabelCatalog.value = saved;
      }, onError: (Object _) {}),
    ]);
  }

  AppShortcutBindings shortcutBindings(TargetPlatform platform) =>
      AppShortcutBindings(platform, _shortcutOverrides.value);

  Future<void> updateShortcut(AppShortcut command, ShortcutChord? chord) =>
      _saveShortcuts((current) {
        final issue = AppShortcutBindings(
          _platform,
          current,
        ).issueFor(command, chord);
        if (issue != null) throw issue;
        final next = Map<String, ShortcutChord>.of(current);
        if (chord == null) {
          next.remove(command.id);
        } else {
          next[command.id] = chord;
        }
        return next;
      });

  Future<void> resetShortcuts() => _saveShortcuts((_) => const {});

  Future<void> _saveShortcuts(
    Map<String, ShortcutChord> Function(Map<String, ShortcutChord>) edit,
  ) async {
    if (savingShortcuts.value) throw StateError('Shortcut save in progress');
    savingShortcuts.value = true;
    try {
      await ready;
      if (isClosed) return;
      final next = Map<String, ShortcutChord>.unmodifiable(
        edit(_shortcutOverrides.value),
      );
      await _repository.saveShortcutOverrides(next);
      if (!isClosed) _shortcutOverrides.value = next;
    } finally {
      if (!isClosed) savingShortcuts.value = false;
    }
  }

  /// 追踪共享目录控制器的展开集合，覆盖点击、新建与拖入后的自动展开。
  /// 启动恢复完成前的赋值不会触发写入，避免默认值覆盖已保存的布局。
  void trackSidebarFolders(SidebarSection section, RxSet<String> expanded) {
    _sidebarFolders[section] = expanded;
    if (isLoaded.value) {
      expanded.assignAll(sidebarState.value.expandedFolders(section));
    }
    _sidebarWorkers.add(
      ever(expanded, (_) {
        if (!isLoaded.value) return;
        final next = sidebarState.value.withFolders(section, expanded.toSet());
        unawaited(
          _saveSidebarState(next).catchError((Object _) {
            // 保留当前显示；后续展开/折叠会重新保存完整快照。
          }),
        );
      }),
    );
  }

  Future<void> setSidebarVisible(bool visible) {
    if (sidebarState.value.visible == visible) return _pendingSidebarSave;
    return _saveSidebarState(sidebarState.value.withVisibility(visible));
  }

  Future<void> setSidebarWidth(double width) {
    final next = sidebarState.value.withWidth(width);
    if (sidebarState.value.width == next.width) return _pendingSidebarSave;
    return _saveSidebarState(next);
  }

  Future<void> setTerminalFontSize(double fontSize) {
    final next = sidebarState.value.withTerminalFontSize(fontSize);
    if (sidebarState.value.savedTerminalFontSize ==
        next.savedTerminalFontSize) {
      return _pendingSidebarSave;
    }
    return _saveSidebarState(next);
  }

  Future<void> setTerminalSidePanelWidth(double width) async {
    await ready;
    if (isClosed || !width.isFinite) return;
    final state = sidebarState.value;
    final next = state.withTerminalSidePanelWidth(width);
    if (state.terminalSidePanelWidth != next.terminalSidePanelWidth) {
      await _saveSidebarState(next);
    }
  }

  Future<void> setTerminalBottomPanelHeight(double height) async {
    await ready;
    if (isClosed || !height.isFinite) return;
    final state = sidebarState.value;
    final next = state.withTerminalBottomPanelHeight(height);
    if (state.terminalBottomPanelHeight != next.terminalBottomPanelHeight) {
      await _saveSidebarState(next);
    }
  }

  Future<void> updateTerminalAppearance(
    TerminalAppearance Function(TerminalAppearance) update,
  ) async {
    await ready;
    if (isClosed) return;
    final next = update(terminalAppearance.value);
    if (next == terminalAppearance.value) return;
    terminalAppearance.value = next;
    final save = _pendingTerminalAppearanceSave.then((_) async {
      await _repository.saveTerminalAppearance(next);
      _savedTerminalAppearance = next;
    });
    _pendingTerminalAppearanceSave = save.then<void>(
      (_) {},
      onError: (Object _) {},
    );
    try {
      await save;
    } on Object {
      if (!isClosed && identical(terminalAppearance.value, next)) {
        terminalAppearance.value = _savedTerminalAppearance;
      }
      rethrow;
    }
  }

  Future<void> setSidebarSectionExpanded(
    SidebarSection section,
    bool expanded,
  ) {
    if (sidebarState.value.isSectionExpanded(section) == expanded) {
      return _pendingSidebarSave;
    }
    _sidebarSections[section]!.value = expanded;
    return _saveSidebarState(sidebarState.value.withSection(section, expanded));
  }

  Future<void> recordRecentHost(String hostId) {
    final current = sidebarState.value.recentHostIds;
    if (current.isNotEmpty && current.first == hostId) {
      return _pendingSidebarSave;
    }
    final next = sidebarState.value.withRecentHost(hostId);
    _sidebarRecent.value = next.recentHostIds;
    return _saveSidebarState(next);
  }

  static String _localDirectoryKey(String value) {
    if (!Platform.isWindows) return value;
    var normalized = value.replaceAll('/', '\\');
    while (normalized.length > 3 && normalized.endsWith('\\')) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    return normalized.toLowerCase();
  }

  /// 本机文件传输的历史由所有标签共用；各窗格的当前目录仍独立。
  Future<void> recordRecentLocalDirectory(String path) async {
    await ready;
    if (isClosed || path.isEmpty) return;
    final current = recentLocalDirectories;
    if (current.firstOrNull == path) return _pendingLocalDirectoryHistorySave;
    final pathKey = _localDirectoryKey(path);
    final next = List<String>.unmodifiable([
      path,
      ...current
          .where((item) => _localDirectoryKey(item) != pathKey)
          .take(_localDirectoryHistoryLimit - 1),
    ]);
    _recentLocalDirectories.value = next;
    // 按顺序写入，避免不同服务的下载同时结束时覆盖较新的记录。
    _pendingLocalDirectoryHistorySave = _pendingLocalDirectoryHistorySave
        .then((_) => _repository.saveRecentLocalDirectories(next))
        .catchError((Object _) {});
    await _pendingLocalDirectoryHistorySave;
  }

  Future<void> _saveSidebarState(SidebarState state) {
    final previous = sidebarState.value;
    sidebarState.value = state;
    if (previous.visible != state.visible) {
      sidebarVisible.value = state.visible;
    }
    if (previous.width != state.width) {
      sidebarWidth.value = state.width;
    }
    if (previous.terminalSidePanelWidth != state.terminalSidePanelWidth) {
      terminalSidePanelWidth.value = state.terminalSidePanelWidth;
    }
    if (previous.terminalBottomPanelHeight != state.terminalBottomPanelHeight) {
      terminalBottomPanelHeight.value = state.terminalBottomPanelHeight;
    }
    if (previous.savedTerminalFontSize != state.savedTerminalFontSize) {
      terminalFontSize.value =
          state.savedTerminalFontSize ?? defaultTerminalFontSize;
    }
    // 点击立即更新界面，快照按顺序写入，避免快速操作后旧状态覆盖新状态。
    final save = _pendingSidebarSave.then((_) async {
      await ready;
      await _repository.saveSidebarState(state);
    });
    _pendingSidebarSave = save.then<void>(
      (_) {},
      onError: (Object error, StackTrace stackTrace) {},
    );
    return save;
  }

  @override
  void onClose() {
    for (final worker in _sidebarWorkers) {
      worker.dispose();
    }
    super.onClose();
  }

  Future<void> setCloseTerminalOnDisconnect(bool enabled) async {
    if (isClosed || savingCloseTerminalOnDisconnect.value) return;
    savingCloseTerminalOnDisconnect.value = true;
    try {
      await ready;
      if (isClosed || closeTerminalOnDisconnect.value == enabled) return;
      await _repository.saveCloseTerminalOnDisconnect(enabled);
      if (!isClosed) closeTerminalOnDisconnect.value = enabled;
    } finally {
      if (!isClosed) savingCloseTerminalOnDisconnect.value = false;
    }
  }

  Future<void> setMinimizeToTrayOnClose(bool enabled) async {
    if (isClosed || savingMinimizeToTrayOnClose.value) return;
    savingMinimizeToTrayOnClose.value = true;
    try {
      await ready;
      if (isClosed || minimizeToTrayOnClose.value == enabled) return;
      await _repository.saveMinimizeToTrayOnClose(enabled);
      if (!isClosed) minimizeToTrayOnClose.value = enabled;
    } finally {
      if (!isClosed) savingMinimizeToTrayOnClose.value = false;
    }
  }

  Future<RdpPreferences> readRdpPreferences() async {
    await ready;
    return RdpPreferences(
      performanceMode: rdpPerformanceMode.value,
      hardwareAcceleration: rdpHardwareAcceleration.value,
      audioPlayback: rdpAudioPlayback.value,
    );
  }

  Future<void> setExperimentalMosh(bool enabled) => _setFlag(
    enabled,
    experimentalMosh,
    savingExperimentalMosh,
    (value) =>
        _repository.saveExperimentalFeature(ExperimentalFeature.mosh, value),
  );

  Future<void> setExperimentalRemoteCode(bool enabled) => _setFlag(
    enabled,
    experimentalRemoteCode,
    savingExperimentalRemoteCode,
    (value) => _repository.saveExperimentalFeature(
      ExperimentalFeature.remoteCode,
      value,
    ),
  );

  Future<void> setRdpPerformanceMode(bool enabled) => _setFlag(
    enabled,
    rdpPerformanceMode,
    savingRdpPerformanceMode,
    _repository.saveRdpPerformanceMode,
  );

  Future<void> setRdpHardwareAcceleration(bool enabled) => _setFlag(
    enabled,
    rdpHardwareAcceleration,
    savingRdpHardwareAcceleration,
    _repository.saveRdpHardwareAcceleration,
  );

  Future<void> setRdpAudioPlayback(bool enabled) => _setFlag(
    enabled,
    rdpAudioPlayback,
    savingRdpAudioPlayback,
    _repository.saveRdpAudioPlayback,
  );

  Future<void> setRdpStartFullscreen(bool enabled) => _setFlag(
    enabled,
    rdpStartFullscreen,
    savingRdpStartFullscreen,
    _repository.saveRdpStartFullscreen,
  );

  /// 保存成功后再应用开关；写入期间禁用重复操作。
  Future<void> _setFlag(
    bool enabled,
    RxBool value,
    RxBool saving,
    Future<void> Function(bool) save,
  ) async {
    if (isClosed || saving.value) return;
    saving.value = true;
    try {
      await ready;
      if (isClosed || value.value == enabled) return;
      await save(enabled);
      if (!isClosed) value.value = enabled;
    } finally {
      if (!isClosed) saving.value = false;
    }
  }

  Future<void> setAutomaticUpdates(bool enabled) async {
    if (savingAutomaticUpdates.value) return;
    savingAutomaticUpdates.value = true;
    try {
      await ready;
      await _repository.saveAutomaticUpdates(enabled);
      if (!isClosed) automaticUpdates.value = enabled;
    } finally {
      if (!isClosed) savingAutomaticUpdates.value = false;
    }
  }

  /// 顺序保存快速连续的选择；保存成功后再应用，失败时保留原模式。
  Future<void> setThemeMode(AppThemeMode mode) {
    final save = _pendingSave.then((_) async {
      await ready;
      if (isClosed || themeMode.value == mode) return;
      await _repository.saveThemeMode(mode);
      if (!isClosed) themeMode.value = mode;
    });
    _pendingSave = save.then<void>(
      (_) {},
      onError: (Object error, StackTrace stackTrace) {},
    );
    return save;
  }

  /// 在队列里读取上一次成功保存的值，避免拖动分栏和切换模式相互覆盖。
  Future<void> setWorkspacePreferences({
    WorkspaceMode? mode,
    bool? aiSidebarVisible,
    double? aiSidebarWidth,
    double? aiWorkspaceWidth,
    String? lastConversationId,
  }) {
    final save = _pendingSave.then((_) async {
      await ready;
      if (isClosed) return;
      final current = workspacePreferences.value;
      final next = current.copyWith(
        mode: mode,
        aiSidebarVisible: aiSidebarVisible,
        aiSidebarWidth: aiSidebarWidth,
        aiWorkspaceWidth: aiWorkspaceWidth,
        lastConversationId: lastConversationId,
      );
      if (current.mode == next.mode &&
          current.aiSidebarVisible == next.aiSidebarVisible &&
          current.aiSidebarWidth == next.aiSidebarWidth &&
          current.aiWorkspaceWidth == next.aiWorkspaceWidth &&
          current.lastConversationId == next.lastConversationId) {
        return;
      }
      await _repository.saveWorkspacePreferences(next);
      if (!isClosed) workspacePreferences.value = next;
    });
    _pendingSave = save.catchError((Object _) {});
    return save;
  }

  /// 拖动停顿时只预览。松手或恢复默认时保存参数，失败时恢复上次成功值。
  void previewGlassStyle(GlassStyle style) {
    if (isClosed) return;
    _glassRevision++;
    glassStyle.value = style;
  }

  Future<void> setGlassStyle(GlassStyle style) async {
    if (!isLoaded.value) await ready;
    if (isClosed) return;
    previewGlassStyle(style);
    final revision = _glassRevision;
    final save = _pendingSave.then((_) async {
      if (isClosed || style == _savedGlassStyle) return;
      try {
        await _repository.saveGlassStyle(style);
        _savedGlassStyle = style;
      } on Object {
        if (!isClosed && revision == _glassRevision) {
          glassStyle.value = _savedGlassStyle;
        }
        rethrow;
      }
    });
    _pendingSave = save.catchError((Object _) {});
    return save;
  }

  Future<void> setLanguageCode(
    String code, {
    Future<void> Function()? prepare,
  }) async {
    if (isClosed || savingLanguage.value) return;
    savingLanguage.value = true;
    try {
      if (!isLoaded.value) await ready;
      if (isClosed || languageCode.value == code) return;
      if (prepare != null) await prepare();
      if (isClosed) return;
      await _repository.saveLanguageCode(code);
      if (!isClosed) languageCode.value = code;
    } finally {
      if (!isClosed) savingLanguage.value = false;
    }
  }

  Future<String?> readProxyPassword() async {
    await ready;
    final ref = proxySettings.value.passwordSecretRef;
    if (ref.isEmpty || _secretStore == null) return null;
    return _secretStore.read(ref);
  }

  Future<void> reloadProxySettings() => _queueProxy(() async {
    try {
      final saved = await _repository.readProxySettings();
      if (isClosed) return;
      proxySettings.value = saved;
      proxyLoadFailed.value = false;
      proxyLoadError.value = null;
      await _cleanProxySecrets();
    } on Object catch (error) {
      if (!isClosed) proxyLoadError.value = SettingsLoadError.from(error);
      rethrow;
    }
  }, allowFailedLoad: true);

  Future<void> saveProxySettings({
    required AppProxyMode mode,
    AppProxyProtocol? protocol,
    String? address,
    String? username,
    String? password,
    bool clearPassword = false,
  }) => _queueProxy(() async {
    final current = proxySettings.value;
    if (mode != AppProxyMode.manual) {
      final next = current.copyWith(mode: mode);
      await _repository.saveProxySettings(next);
      if (!isClosed) proxySettings.value = next;
      return;
    }

    final nextProtocol = protocol ?? current.protocol;
    final trimmedAddress = (address ?? current.address).trim();
    final addressError = AppProxySettings.validateAddress(trimmedAddress);
    if (addressError != null) {
      throw ProxySettingsException(addressError);
    }
    final nextUsername = (username ?? current.username).trim();
    final usernameError = AppProxySettings.validateCredential(nextUsername);
    if (usernameError != null) {
      throw ProxySettingsException(usernameError);
    }
    final rawPassword = password ?? '';
    if (rawPassword.isNotEmpty) {
      final passwordError = AppProxySettings.validateCredential(rawPassword);
      if (passwordError != null) {
        throw ProxySettingsException(passwordError);
      }
    }

    final replacingPassword = rawPassword.isNotEmpty;
    final removingPassword = clearPassword && !replacingPassword;
    var nextSecretRef = current.passwordSecretRef;
    final pendingDeletes = [...current.pendingSecretDeletes];
    if (replacingPassword) {
      final store = _secretStore;
      if (store == null) {
        throw const ProxySettingsException('代理设置保存失败，请重试');
      }
      final ref = 'proxy-auth-${_randomId()}';
      await _commitProxy(
        current.copyWith(pendingSecretDeletes: [...pendingDeletes, ref]),
      );
      try {
        await store.put(ref, rawPassword);
      } on Object {
        await _cleanProxySecrets();
        rethrow;
      }
      if (current.passwordSecretRef.isNotEmpty) {
        pendingDeletes.add(current.passwordSecretRef);
      }
      nextSecretRef = ref;
    } else if (removingPassword && current.passwordSecretRef.isNotEmpty) {
      pendingDeletes.add(current.passwordSecretRef);
      nextSecretRef = '';
    }

    final next = AppProxySettings(
      mode: AppProxyMode.manual,
      protocol: nextProtocol,
      address: trimmedAddress,
      username: nextUsername,
      passwordSecretRef: nextSecretRef,
      pendingSecretDeletes: pendingDeletes
          .where((ref) => ref != nextSecretRef)
          .toList(),
    );
    try {
      await _repository.saveProxySettings(next);
    } on Object {
      if (replacingPassword) await _cleanProxySecrets();
      rethrow;
    }
    if (!isClosed) proxySettings.value = next;
    await _cleanProxySecrets();
  });

  Future<void> _queueProxy(
    Future<void> Function() action, {
    bool allowFailedLoad = false,
  }) {
    final result = _pendingProxySave.then((_) async {
      await ready;
      if (isClosed) return;
      savingProxySettings.value = true;
      try {
        if (proxyLoadFailed.value && !allowFailedLoad) {
          throw const ProxySettingsException('代理设置读取失败，请重试');
        }
        try {
          await action();
        } on ProxySettingsException {
          rethrow;
        } on Object {
          throw const ProxySettingsException('代理设置保存失败，请重试');
        }
      } finally {
        if (!isClosed) savingProxySettings.value = false;
      }
    });
    _pendingProxySave = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  Future<void> _commitProxy(AppProxySettings next) async {
    await _repository.saveProxySettings(next);
    if (!isClosed) proxySettings.value = next;
  }

  Future<void> _cleanProxySecrets() async {
    final store = _secretStore;
    if (store == null) return;
    final current = proxySettings.value;
    if (current.pendingSecretDeletes.isEmpty) return;
    final remaining = <String>[];
    for (final ref in current.pendingSecretDeletes.toSet()) {
      if (ref == current.passwordSecretRef) continue;
      try {
        await store.delete(ref);
      } on Object {
        remaining.add(ref);
      }
    }
    if (remaining.length != current.pendingSecretDeletes.length) {
      try {
        await _commitProxy(
          proxySettings.value.copyWith(pendingSecretDeletes: remaining),
        );
      } on Object {
        /* 已保存待删引用，重启后重试。 */
      }
    }
  }

  Future<void> _loadQuickCommands(
    SettingsRepository repository, {
    bool retry = false,
  }) async {
    try {
      final saved = await repository.readCustomQuickCommandGroups();
      if (isClosed) return;
      customQuickCommandGroups.value = saved.toList();
      quickCommandsLoadFailed.value = false;
      quickCommandsLoadError.value = null;
    } on Object catch (error) {
      if (!isClosed) {
        quickCommandsLoadFailed.value = true;
        quickCommandsLoadError.value = SettingsLoadError.from(error);
      }
      if (retry) rethrow;
    }
  }

  Future<void> reloadCustomQuickCommandGroups() => _queueQuickCommands(
    () => _loadQuickCommands(_repository, retry: true),
    allowFailedLoad: true,
  );

  Future<void> _saveQuickCommands(List<QuickCommandCategory> next) async {
    await _repository.saveCustomQuickCommandGroups(next);
    if (!isClosed) customQuickCommandGroups.value = next;
  }

  int _groupIndex(String id) =>
      customQuickCommandGroups.indexWhere((group) => group.id == id);

  int _requireGroup(String id) {
    final index = _groupIndex(id);
    if (index < 0) throw const QuickCommandsException('分组不存在');
    return index;
  }

  String _groupTitle(String title, {String? except}) {
    final error = QuickCommandCategory.validateTitle(
      title,
      existingTitles: customQuickCommandGroups
          .where((g) => g.id != except)
          .map((g) => g.title),
    );
    if (error != null) throw QuickCommandsException(error);
    return title.trim();
  }

  Future<QuickCommandCategory> addQuickCommandGroup(String title) =>
      _queueQuickCommands<QuickCommandCategory>(() async {
        final created = QuickCommandCategory(
          id: 'qcg-${_randomId()}',
          title: _groupTitle(title),
          commands: const [],
        );
        await _saveQuickCommands([...customQuickCommandGroups, created]);
        return created;
      });

  Future<void> renameQuickCommandGroup(String groupId, String title) =>
      _queueQuickCommands<void>(() async {
        final index = _requireGroup(groupId);
        final trimmed = _groupTitle(title, except: groupId);
        if (customQuickCommandGroups[index].title == trimmed) return;
        final next = [...customQuickCommandGroups];
        next[index] = next[index].copyWith(title: trimmed);
        await _saveQuickCommands(next);
      });

  Future<void> deleteQuickCommandGroup(String groupId) =>
      _queueQuickCommands<void>(() async {
        final next = customQuickCommandGroups
            .where((group) => group.id != groupId)
            .toList();
        if (next.length == customQuickCommandGroups.length) return;
        await _saveQuickCommands(next);
      });

  Future<void> _replaceCommands(int index, List<QuickCommand> commands) {
    final next = [...customQuickCommandGroups];
    next[index] = next[index].copyWith(commands: commands);
    return _saveQuickCommands(next);
  }

  static QuickCommand _editedCommand(
    String command,
    String summary, [
    QuickCommand? previous,
  ]) {
    final error =
        QuickCommand.validateCommand(command) ??
        QuickCommand.validateSummary(summary);
    if (error != null) throw QuickCommandsException(error);
    return QuickCommand(
      id: previous?.id ?? 'qc-${_randomId()}',
      command: QuickCommand.normalizeCommand(command),
      summary: summary.trim(),
      keywords: previous?.keywords ?? const [],
      isBuiltIn: false,
    );
  }

  Future<QuickCommand> addQuickCommand(
    String groupId, {
    required String command,
    String summary = '',
  }) => _queueQuickCommands<QuickCommand>(() async {
    final index = _requireGroup(groupId);
    final created = _editedCommand(command, summary);
    await _replaceCommands(index, [
      ...customQuickCommandGroups[index].commands,
      created,
    ]);
    return created;
  });

  Future<void> updateQuickCommand(
    String groupId,
    String commandId, {
    required String command,
    String summary = '',
  }) => _queueQuickCommands<void>(() async {
    final groupIndex = _requireGroup(groupId);
    final targetGroup = customQuickCommandGroups[groupIndex];
    final commandIndex = targetGroup.commands.indexWhere(
      (item) => item.id == commandId,
    );
    if (commandIndex < 0) throw const QuickCommandsException('指令不存在');
    final current = targetGroup.commands[commandIndex];
    final edited = _editedCommand(command, summary, current);
    if (edited == current) return;
    final updatedCommands = [...targetGroup.commands];
    updatedCommands[commandIndex] = edited;
    await _replaceCommands(groupIndex, updatedCommands);
  });

  Future<void> deleteQuickCommand(String groupId, String commandId) =>
      _queueQuickCommands<void>(() async {
        final groupIndex = _groupIndex(groupId);
        if (groupIndex < 0) return;
        final targetGroup = customQuickCommandGroups[groupIndex];
        final updatedCommands = targetGroup.commands
            .where((item) => item.id != commandId)
            .toList(growable: false);
        if (updatedCommands.length == targetGroup.commands.length) return;
        await _replaceCommands(groupIndex, updatedCommands);
      });

  Future<void> reorderQuickCommandGroup(
    String draggedGroupId,
    String targetGroupId, {
    required bool after,
  }) => _queueQuickCommands<void>(() async {
    if (draggedGroupId == targetGroupId) return;
    final fromIndex = _groupIndex(draggedGroupId);
    if (fromIndex < 0) return;
    final targetIndex = _groupIndex(targetGroupId);
    if (targetIndex < 0) return;
    final insertAt =
        targetIndex + (after ? 1 : 0) - (fromIndex < targetIndex ? 1 : 0);
    if (insertAt == fromIndex) return;
    final next = [...customQuickCommandGroups];
    final dragged = next.removeAt(fromIndex);
    next.insert(insertAt, dragged);
    await _saveQuickCommands(next);
  });

  Future<void> moveQuickCommand(
    String fromGroupId,
    String commandId,
    String toGroupId, {
    String? targetCommandId,
    bool after = false,
  }) => _queueQuickCommands<void>(() async {
    if (fromGroupId == toGroupId && targetCommandId == commandId) return;
    final sameGroup = fromGroupId == toGroupId;
    final fromGroupIndex = _groupIndex(fromGroupId);
    final toGroupIndex = sameGroup ? fromGroupIndex : _groupIndex(toGroupId);
    if (fromGroupIndex < 0 || toGroupIndex < 0) return;
    final fromGroup = customQuickCommandGroups[fromGroupIndex];
    final fromCommandIndex = fromGroup.commands.indexWhere(
      (item) => item.id == commandId,
    );
    if (fromCommandIndex < 0) return;

    final toGroup = customQuickCommandGroups[toGroupIndex];
    final source = [...fromGroup.commands];
    final dragged = source.removeAt(fromCommandIndex);
    final target = sameGroup ? source : [...toGroup.commands];
    var insertAt = target.length;
    if (targetCommandId != null) {
      final index = target.indexWhere((item) => item.id == targetCommandId);
      // 同组目标消失时取消排序，跨组仍移到目标组末尾。
      if (index < 0 && sameGroup) return;
      if (index >= 0) insertAt = index + (after ? 1 : 0);
    }
    if (sameGroup && insertAt == fromCommandIndex) return;
    target.insert(insertAt, dragged);
    final next = [...customQuickCommandGroups];
    if (!sameGroup) next[fromGroupIndex] = fromGroup.copyWith(commands: source);
    next[toGroupIndex] = toGroup.copyWith(commands: target);
    await _saveQuickCommands(next);
  });

  Future<T> _queueQuickCommands<T>(
    Future<T> Function() action, {
    bool allowFailedLoad = false,
  }) {
    final result = _pendingQuickCommandsSave.then<T>((_) async {
      await ready;
      if (isClosed) {
        throw const QuickCommandsException('常用指令保存失败，请重试');
      }
      savingQuickCommands.value = true;
      try {
        if (quickCommandsLoadFailed.value && !allowFailedLoad) {
          throw const QuickCommandsException('常用指令读取失败，请重试');
        }
        try {
          return await action();
        } on QuickCommandsException {
          rethrow;
        } on Object {
          throw const QuickCommandsException('常用指令保存失败，请重试');
        }
      } finally {
        if (!isClosed) savingQuickCommands.value = false;
      }
    });
    _pendingQuickCommandsSave = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return result;
  }

  Future<void> addCustomHostColor(int colorValue) => _saveHostLabelCatalog(
    (current) => current.withCustomColorAdded(colorValue),
  );

  Future<void> updateCustomHostColor(int oldColor, int newColor) =>
      _saveHostLabelCatalog(
        (current) => current.withCustomColorUpdated(oldColor, newColor),
      );

  Future<void> removeCustomHostColor(int colorValue) => _saveHostLabelCatalog(
    (current) => current.withCustomColorRemoved(colorValue),
  );

  Future<void> ensureHostTagsRegistered(Iterable<String> names) =>
      _saveHostLabelCatalog((current) => current.withTagsEnsured(names));

  Future<void> setHostTagColor(String name, int? colorValue) =>
      _saveHostLabelCatalog(
        (current) => current.withTagColor(name, colorValue),
      );

  Future<void> renameHostTagInCatalog(String oldName, String newName) =>
      _saveHostLabelCatalog(
        (current) => current.withTagRenamed(oldName, newName),
      );

  Future<void> removeHostTagFromCatalog(String name) =>
      _saveHostLabelCatalog((current) => current.withTagRemoved(name));

  Future<void> _saveHostLabelCatalog(
    HostLabelCatalog Function(HostLabelCatalog current) transform,
  ) {
    final run = _pendingHostLabelCatalogSave.then<void>((_) async {
      await ready;
      if (isClosed) return;
      final previous = hostLabelCatalog.value;
      final next = transform(previous);
      if (next == previous) return;
      hostLabelCatalog.value = next;
      try {
        await _repository.saveHostLabelCatalog(next);
      } on Object {
        if (!isClosed && hostLabelCatalog.value == next) {
          hostLabelCatalog.value = previous;
        }
        rethrow;
      }
    });
    _pendingHostLabelCatalogSave = run.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return run;
  }

  static String _randomId() => base64UrlEncode(
    List<int>.generate(18, (_) => Random.secure().nextInt(256)),
  );
}
