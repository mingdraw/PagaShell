import 'dart:async';
import 'dart:io' show Platform;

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
import '../../src/serial_queue.dart';
import 'app_shortcuts.dart';
import 'settings_load_error.dart';
import 'src/stored_settings.dart';

class const ProxySettingsException(final String message) implements Exception {
  @override
  String toString() => message;
}

class const QuickCommandsException(final String message) implements Exception {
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
  bool _needsInitialSetup = false;
  bool get needsInitialSetup => _needsInitialSetup;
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
  final experimentalDesktopControl = false.obs;
  final savingExperimentalMosh = false.obs;
  final savingExperimentalRemoteCode = false.obs;
  final savingExperimentalDesktopControl = false.obs;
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
  // 主题、玻璃和工作区共享写入顺序。其余目标按各自的顺序落盘。
  final _appearance = SerialQueue();
  final _sidebar = SerialQueue();
  final _terminal = SerialQueue();
  final _proxy = SerialQueue();
  final _commands = SerialQueue();
  final _directories = SerialQueue();
  final _labels = SerialQueue();
  final _pendingFolders = <SidebarSection, RxSet<String>>{};
  final _sidebarWorkers = <Worker>[];

  /// 当前已排队的显示偏好写入，用于退出或测试时等待落盘。
  Future<void> get sidebarSaved => _sidebar.done;
  Future<void> get workspacePreferencesSaved => _appearance.done;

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
    for (final entry in _pendingFolders.entries) {
      entry.value.assignAll(sidebarState.value.expandedFolders(entry.key));
    }
    _pendingFolders.clear();
    isLoaded.value = true;
    if (!proxyLoadFailed.value &&
        proxySettings.value.pendingSecretDeletes.isNotEmpty) {
      unawaited(_cleanProxySecrets().catchError((Object _) {}));
    }
  }

  Future<void> _loadPreferences(SettingsRepository repository) async {
    // 只捕获各自的读取错误。应用已有值时出现的异常仍交给调用方。
    Future<void> load<T>(
      Future<T> source,
      void Function(T) apply, {
      void Function(Object)? onError,
    }) => source.then<void>(
      (saved) {
        if (!isClosed) apply(saved);
      },
      onError: (Object error) {
        if (!isClosed) onError?.call(error);
      },
    );

    Future<void> flag(
      Future<bool?> source,
      RxBool target, {
      bool disableOnError = false,
    }) => load(
      source,
      (saved) {
        if (saved != null) target.value = saved;
      },
      onError: (_) {
        if (disableOnError) target.value = false;
      },
    );

    await Future.wait<void>([
      // 首次安装和旧版升级都没有完成标记。读取失败时先放行，避免阻塞启动。
      load(
        repository.readInitialSetupCompleted(),
        (completed) => _needsInitialSetup = !completed,
      ),
      load(
        repository.readWorkspacePreferences(),
        (v) => workspacePreferences.value = v,
      ),
      load(repository.readThemeMode(), (v) => themeMode.value = v),
      load(repository.readLanguageCode(), (v) => languageCode.value = v),
      load(repository.readGlassStyle(), (saved) {
        _savedGlassStyle = saved;
        glassStyle.value = saved;
      }),
      load(repository.readShortcutOverrides(), (saved) {
        _shortcutOverrides.value = AppShortcutBindings(
          _platform,
          saved,
        ).validOverrides();
      }),
      load(repository.readRecentLocalDirectories(), (saved) {
        _recentLocalDirectories.value = List.unmodifiable(
          saved
              .where((path) => path.isNotEmpty)
              .toSet()
              .take(_localDirectoryHistoryLimit),
        );
      }),
      load(repository.readSidebarState(), (saved) {
        _applySidebar(saved, initial: true);
        for (final section in SidebarSection.values) {
          _sidebarSections[section]!.value = saved.isSectionExpanded(section);
        }
        _sidebarRecent.value = saved.recentHostIds;
      }),
      load(repository.readTerminalAppearance(), (saved) {
        if (saved == null) return;
        _savedTerminalAppearance = saved;
        terminalAppearance.value = saved;
      }),
      flag(
        repository.readCloseTerminalOnDisconnect(),
        closeTerminalOnDisconnect,
      ),
      flag(repository.readMinimizeToTrayOnClose(), minimizeToTrayOnClose),
      flag(
        repository.readExperimentalFeature(ExperimentalFeature.mosh),
        experimentalMosh,
      ),
      flag(
        repository.readExperimentalFeature(ExperimentalFeature.remoteCode),
        experimentalRemoteCode,
      ),
      flag(
        repository.readExperimentalFeature(ExperimentalFeature.desktopControl),
        experimentalDesktopControl,
      ),
      flag(repository.readRdpPerformanceMode(), rdpPerformanceMode),
      flag(repository.readRdpHardwareAcceleration(), rdpHardwareAcceleration),
      flag(
        repository.readRdpAudioPlayback(),
        rdpAudioPlayback,
        disableOnError: true,
      ),
      flag(repository.readRdpStartFullscreen(), rdpStartFullscreen),
      // 无法确认已保存的选择时，不主动发起启动检查。
      flag(
        repository.readAutomaticUpdates(),
        automaticUpdates,
        disableOnError: true,
      ),
      load(
        repository.readProxySettings(),
        (saved) {
          proxySettings.value = saved;
          proxyLoadError.value = null;
        },
        onError: (error) {
          proxyLoadFailed.value = true;
          proxyLoadError.value = SettingsLoadError.from(error);
        },
      ),
      _loadQuickCommands(repository),
      load(
        repository.readHostLabelCatalog(),
        (v) => hostLabelCatalog.value = v,
      ),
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
    if (isLoaded.value) {
      expanded.assignAll(sidebarState.value.expandedFolders(section));
    } else {
      _pendingFolders[section] = expanded;
    }
    _sidebarWorkers.add(
      ever(expanded, (_) {
        if (!isLoaded.value) return;
        final next = sidebarState.value.withFolders(section, expanded.toSet());
        unawaited(
          _saveSidebarState(next).catchError((Object _) {
            // 保留当前显示，后续展开或折叠时重试。
          }),
        );
      }),
    );
  }

  Future<void> setSidebarVisible(bool visible) {
    if (sidebarState.value.visible == visible) return _sidebar.done;
    return _saveSidebarState(sidebarState.value.withVisibility(visible));
  }

  Future<void> setSidebarWidth(double width) {
    final next = sidebarState.value.withWidth(width);
    if (sidebarState.value.width == next.width) return _sidebar.done;
    return _saveSidebarState(next);
  }

  Future<void> setTerminalFontSize(double fontSize) {
    final next = sidebarState.value.withTerminalFontSize(fontSize);
    if (sidebarState.value.savedTerminalFontSize ==
        next.savedTerminalFontSize) {
      return _sidebar.done;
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
    try {
      await _terminal.run(() async {
        await _repository.saveTerminalAppearance(next);
        _savedTerminalAppearance = next;
      });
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
      return _sidebar.done;
    }
    _sidebarSections[section]!.value = expanded;
    return _saveSidebarState(sidebarState.value.withSection(section, expanded));
  }

  Future<void> recordRecentHost(String hostId) {
    final current = sidebarState.value.recentHostIds;
    if (current.isNotEmpty && current.first == hostId) {
      return _sidebar.done;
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
    if (current.firstOrNull == path) return _directories.done;
    final pathKey = _localDirectoryKey(path);
    final next = List<String>.unmodifiable([
      path,
      ...current
          .where((item) => _localDirectoryKey(item) != pathKey)
          .take(_localDirectoryHistoryLimit - 1),
    ]);
    _recentLocalDirectories.value = next;
    // 按顺序写入，避免不同服务的下载同时结束时覆盖较新的记录。
    unawaited(
      _directories.run(() => _repository.saveRecentLocalDirectories(next)),
    );
    await _directories.done;
  }

  void _applySidebar(SidebarState state, {bool initial = false}) {
    final previous = sidebarState.value;
    sidebarState.value = state;
    if (initial || previous.visible != state.visible) {
      sidebarVisible.value = state.visible;
    }
    if (initial || previous.width != state.width) {
      sidebarWidth.value = state.width;
    }
    if (initial ||
        previous.terminalSidePanelWidth != state.terminalSidePanelWidth) {
      terminalSidePanelWidth.value = state.terminalSidePanelWidth;
    }
    if (initial ||
        previous.terminalBottomPanelHeight != state.terminalBottomPanelHeight) {
      terminalBottomPanelHeight.value = state.terminalBottomPanelHeight;
    }
    if (initial ||
        previous.savedTerminalFontSize != state.savedTerminalFontSize) {
      terminalFontSize.value =
          state.savedTerminalFontSize ?? defaultTerminalFontSize;
    }
  }

  Future<void> _saveSidebarState(SidebarState state) {
    _applySidebar(state);
    // 点击立即更新界面，快照按顺序写入，避免快速操作后旧状态覆盖新状态。
    return _sidebar.run(() async {
      await ready;
      await _repository.saveSidebarState(state);
    });
  }

  @override
  void onClose() {
    for (final worker in _sidebarWorkers) {
      worker.dispose();
    }
    super.onClose();
  }

  Future<void> setCloseTerminalOnDisconnect(bool enabled) => _setFlag(
    enabled,
    closeTerminalOnDisconnect,
    savingCloseTerminalOnDisconnect,
    _repository.saveCloseTerminalOnDisconnect,
  );

  Future<void> setMinimizeToTrayOnClose(bool enabled) => _setFlag(
    enabled,
    minimizeToTrayOnClose,
    savingMinimizeToTrayOnClose,
    _repository.saveMinimizeToTrayOnClose,
  );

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

  Future<void> setExperimentalDesktopControl(bool enabled) => _setFlag(
    enabled,
    experimentalDesktopControl,
    savingExperimentalDesktopControl,
    (value) => _repository.saveExperimentalFeature(
      ExperimentalFeature.desktopControl,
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

  Future<void> completeInitialSetup({required String language}) =>
      _appearance.run(() async {
        await ready;
        if (isClosed || !_needsInitialSetup) return;
        // 没有显式语言时，记住用户确认的系统初始语言。读取异常不能覆盖旧值。
        if (languageCode.value == null &&
            await _repository.readLanguageCode() == null) {
          await setLanguageCode(language);
        }
        if (isClosed) return;
        await _repository.markInitialSetupCompleted();
        if (!isClosed) _needsInitialSetup = false;
      });

  /// 顺序保存快速连续的选择；保存成功后再应用，失败时保留原模式。
  Future<void> setThemeMode(AppThemeMode mode) => _appearance.run(() async {
    await ready;
    if (isClosed || themeMode.value == mode) return;
    await _repository.saveThemeMode(mode);
    if (!isClosed) themeMode.value = mode;
  });

  /// 在队列里读取上一次成功保存的值，避免拖动分栏和切换模式相互覆盖。
  Future<void> setWorkspacePreferences({
    WorkspaceMode? mode,
    bool? aiSidebarVisible,
    double? aiSidebarWidth,
    double? aiWorkspaceWidth,
    String? lastConversationId,
  }) => _appearance.run(() async {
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
    return _appearance.run(() async {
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
      await _commitProxy(current.copyWith(mode: mode));
      return;
    }

    final nextProtocol = protocol ?? current.protocol;
    final trimmedAddress = (address ?? current.address).trim();
    final nextUsername = (username ?? current.username).trim();
    final rawPassword = password ?? '';
    final validation =
        AppProxySettings.validateAddress(trimmedAddress) ??
        AppProxySettings.validateCredential(nextUsername) ??
        (rawPassword.isEmpty
            ? null
            : AppProxySettings.validateCredential(rawPassword));
    if (validation != null) throw ProxySettingsException(validation);

    final replacingPassword = rawPassword.isNotEmpty;
    final old = current.passwordSecretRef;
    final nextRef = replacingPassword
        ? 'proxy-auth-${newSettingsId()}'
        : clearPassword
        ? ''
        : old;
    final pending = [...current.pendingSecretDeletes];
    if (replacingPassword) {
      if (_secretStore == null) {
        throw const ProxySettingsException('代理设置保存失败，请重试');
      }
      await _commitProxy(
        current.copyWith(pendingSecretDeletes: [...pending, nextRef]),
      );
    }
    try {
      if (replacingPassword) await _secretStore!.put(nextRef, rawPassword);
      await _commitProxy(
        AppProxySettings(
          mode: mode,
          protocol: nextProtocol,
          address: trimmedAddress,
          username: nextUsername,
          passwordSecretRef: nextRef,
          pendingSecretDeletes: [
            ...pending.where((ref) => ref != nextRef),
            if (old.isNotEmpty && old != nextRef) old,
          ],
        ),
      );
    } on Object {
      if (replacingPassword) await _cleanProxySecrets();
      rethrow;
    }
    await _cleanProxySecrets();
  });

  Future<void> _queueProxy(
    Future<void> Function() action, {
    bool allowFailedLoad = false,
  }) => _proxy.run(() async {
    await ready;
    if (isClosed) return;
    savingProxySettings.value = true;
    try {
      if (proxyLoadFailed.value && !allowFailedLoad) {
        throw const ProxySettingsException('代理设置读取失败，请重试');
      }
      await action();
    } on ProxySettingsException {
      rethrow;
    } on Object {
      throw const ProxySettingsException('代理设置保存失败，请重试');
    } finally {
      if (!isClosed) savingProxySettings.value = false;
    }
  });

  Future<void> _commitProxy(AppProxySettings next) async {
    await _repository.saveProxySettings(next);
    if (!isClosed) proxySettings.value = next;
  }

  Future<void> _cleanProxySecrets() {
    final current = proxySettings.value;
    return cleanPendingSecrets(
      _secretStore,
      current.pendingSecretDeletes,
      inUse: (ref) => ref == current.passwordSecretRef,
      save: (refs) => _commitProxy(
        proxySettings.value.copyWith(pendingSecretDeletes: refs),
      ),
    );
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
          id: 'qcg-${newSettingsId()}',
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
      id: previous?.id ?? 'qc-${newSettingsId()}',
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
  }) => _commands.run(() async {
    await ready;
    if (isClosed) {
      throw const QuickCommandsException('常用指令保存失败，请重试');
    }
    savingQuickCommands.value = true;
    try {
      if (quickCommandsLoadFailed.value && !allowFailedLoad) {
        throw const QuickCommandsException('常用指令读取失败，请重试');
      }
      return await action();
    } on QuickCommandsException {
      rethrow;
    } on Object {
      throw const QuickCommandsException('常用指令保存失败，请重试');
    } finally {
      if (!isClosed) savingQuickCommands.value = false;
    }
  });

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
  ) => _labels.run(() async {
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
}
