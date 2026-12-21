import 'dart:async';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/ai/agent_controller.dart';
import '../../application/daemon/daemon_sync_service.dart';
import '../../application/forward/global_port_forward_controller.dart';
import '../../application/forward/x11_forwarding_controller.dart';
import '../../application/gateways/gateway_controller.dart';
import '../../application/hosts/host_controller.dart';
import '../../application/identities/public_key_deploy_controller.dart';
import '../../application/mcp/mcp_server_controller.dart';
import '../../application/projects/code_projects_controller.dart';
import '../../application/projects/project_client.dart';
import '../../application/proxy/global_dynamic_proxy_controller.dart';
import '../../application/session/session.dart';
import '../../application/session/session_controller.dart';
import '../../application/settings/settings_controller.dart';
import '../../application/transfer/transfer_controller.dart';
import '../../application/tray/system_tray_controller.dart';
import '../../application/updates/app_update_controller.dart';
import '../../domain/entities/host.dart';
import '../../domain/entities/settings_tab.dart';
import '../../domain/proxy/system_proxy.dart';
import '../../domain/repositories/settings_repository.dart';
import '../../domain/ssh/host_key.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../../domain/window/app_window.dart';
import '../../domain/window/window_placement.dart';
import '../ai/agent_workspace.dart';
import '../components/app_dialog.dart';
import '../hosts/host_edit_dialog.dart';
import '../navigation/app_navigation.dart';
import '../navigation/app_notice.dart';
import '../projects/project_review.dart';
import '../rdp/rdp_fullscreen_scope.dart';
import '../settings/app_update_section.dart';
import '../settings/settings_page.dart';
import '../settings/shortcut_bindings.dart';
import '../terminal/terminal_pane_zoom_intent.dart';
import '../theme/app_theme.dart';
import 'agent_sidebar_scope.dart';
import 'command_palette.dart';
import 'connect_flow.dart';
import 'session_close_confirmation.dart';
import 'widgets/sidebar.dart';
import 'widgets/window_controls.dart';
import 'widgets/workspace.dart';
import 'window_close_confirmation.dart';
import 'workspace_visibility.dart';

enum _ExitCleanup { agent, mcp, projects, forward, x11, tray }

typedef _ExitIssue = ({String? reason, String consequence});

/// 应用主框架：左侧服务栏、中间会话工作区和独立 Agent 右栏。
///
/// 远程桌面（RDP/VNC）全屏时放行所有全局快捷键给远端桌面。
class ShellPage extends StatefulWidget {
  const ShellPage({super.key});

  @override
  State<ShellPage> createState() => _ShellPageState();
}

class _ShellPageState extends State<ShellPage> with AppWindowListener {
  static const _windowChannel = MethodChannel('pagashell/window');
  static const _exitCleanupTimeout = Duration(seconds: 5);
  static const _tunExitCleanupTimeout = Duration(seconds: 70);

  String? _fullscreenId;
  bool _fullscreenBusy = false;
  Session? _fullscreenOnConnect;
  Completer<void>? _nativeTransition;
  bool? _nativeTarget;
  late final Worker _sessionChanges;
  late final StreamSubscription<Session> _desktopConnections;
  late final AppLifecycleListener _lifecycle;
  final _monitoringVisible = ValueNotifier(true);
  bool _windowMinimized = false;
  bool _hiddenInTray = false;
  bool _hidingToTray = false;
  bool _detachingFromIdle = false;
  bool _promptingForTray = false;
  Timer? _trayIdleDetachTimer;
  Worker? _trayIdleSettingWorker;
  AppLifecycleState? _lifecycleState;
  final _exitCleanups = <_ExitCleanup, Future<void>>{};
  bool _allowExit = false;
  bool _destroying = false;
  bool _trayDisposing = false;
  SystemTrayController? _tray;
  CodeProjectsController? _projects;
  GlobalDynamicProxyController? _globalProxy;
  GlobalPortForwardController? _globalForward;
  AppUpdateController? _updates;
  late final Future<bool> Function(Future<void> Function()) _updateExit;
  final _shortcutKeys = <PhysicalKeyboardKey>{};
  final _sidebar = GlobalKey<SidebarStateView>();
  SessionController get _sessions => Get.find<SessionController>();
  late final AppWindow _window = Get.find<AppWindow>();

  int get _trayIdleExitMinutes => Get.isRegistered<SettingsController>()
      ? Get.find<SettingsController>().trayIdleExitMinutes.value
      : SettingsController.defaultTrayIdleExitMinutes;

  @override
  void initState() {
    super.initState();
    _windowChannel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'showSettings':
          if (_hiddenInTray) await _showFromTray();
          _openSettings();
        case 'showQuickConnect':
          if (_hiddenInTray) await _showFromTray();
          _openQuickConnect();
        case 'newService':
          if (_hiddenInTray) await _showFromTray();
          _newService();
        case 'closeActiveTab':
          _closeActiveTab();
        case 'windowReopened':
          _onWindowReopenedFromNative();
        default:
          throw MissingPluginException();
      }
    });
    FocusManager.instance.addEarlyKeyEventHandler(_handleShortcut);
    _window.addListener(this);
    _lifecycleState = WidgetsBinding.instance.lifecycleState;
    _updateMonitoringVisibility();
    _lifecycle = AppLifecycleListener(
      onInactive: _shortcutKeys.clear,
      onStateChange: (state) {
        _lifecycleState = state;
        _updateMonitoringVisibility();
      },
      onExitRequested: () async {
        if (_allowExit || await _exitApplication(fromSystem: true)) {
          return AppExitResponse.exit;
        }
        return AppExitResponse.cancel;
      },
    );
    _sessionChanges = everAll([_sessions.sessions, _sessions.activeSessionId], (
      _,
    ) {
      final id = _fullscreenId;
      if (id != null && !_isDesktopReady(id)) unawaited(_exitFullscreen());
      _maybeEnterDefaultFullscreen();
    });
    _desktopConnections = _sessions.desktopConnected.listen((session) {
      unawaited(_onDesktopConnected(session));
    });
    if (Get.isRegistered<GlobalDynamicProxyController>()) {
      final globalProxy = _globalProxy =
          Get.find<GlobalDynamicProxyController>();
      globalProxy.onOpenProxyCenter = _openGlobalProxyCenter;
      globalProxy.onResolveGatewayCredentials =
          _resolveGlobalProxyGatewayCredentials;
      globalProxy.onReviewHostKey = _reviewGlobalProxyHostKey;
    }
    if (Get.isRegistered<GlobalPortForwardController>()) {
      final globalForward = _globalForward =
          Get.find<GlobalPortForwardController>();
      globalForward.onOpenForwardCenter = _openGlobalForwardCenter;
      globalForward.onResolveTarget = _resolveGlobalForwardTarget;
      globalForward.onReviewHostKey = _reviewGlobalProxyHostKey;
    }
    if (Get.isRegistered<CodeProjectsController>()) {
      _projects = Get.find<CodeProjectsController>()..onReview = _reviewProject;
    }
    if (Get.isRegistered<SystemTrayController>()) {
      final tray = _tray = Get.find<SystemTrayController>();
      tray.onShowWindow = _showFromTray;
      tray.onHideWindow = _hideToTray;
      tray.onOpenQuickConnect = _openQuickConnectFromTray;
      tray.onOpenSettings = _openSettingsFromTray;
      tray.onOpenX11 = _openX11FromTray;
      tray.onFocusSession = _focusSessionFromTray;
      tray.onQuitRequested = _exitApplication;
      tray.onNoticeSuccess = AppNotice.success;
      tray.onNoticeError = AppNotice.error;
      tray.setWindowHiddenInTray(false);
    }
    if (Get.isRegistered<SettingsController>()) {
      _trayIdleSettingWorker = ever<int>(
        Get.find<SettingsController>().trayIdleExitMinutes,
        (_) => _onTrayIdleExitSettingChanged(),
      );
    }
    if (Get.isRegistered<DaemonSyncService>()) {
      unawaited(Get.find<DaemonSyncService>().markUiReady());
    }
    if (Get.isRegistered<AppUpdateController>()) {
      final updates = _updates = Get.find<AppUpdateController>();
      _updateExit = (commit) => _exitApplication(beforeDestroy: commit);
      updates.exitForUpdate = _updateExit;
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => unawaited(_checkForUpdates()),
      );
    }
  }

  Future<void> _checkForUpdates() async {
    final updates = _updates!;
    final release = await updates.checkOnStartup();
    if (release == null) return;
    // Delay the prompt until the current form or remote desktop is closed.
    while (mounted &&
        !_destroying &&
        (_hiddenInTray || Get.isDialogOpen == true || _fullscreenId != null)) {
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    if (mounted &&
        !_destroying &&
        Get.find<SettingsController>().automaticUpdates.value) {
      await showAppUpdateDialog(updates, release, automatic: true);
    }
  }

  Session? get _activeDesktop {
    final session = _sessions.activeSession;
    return session != null &&
            session.kind == SessionKind.remoteDesktop &&
            session.phase == SessionPhase.ready &&
            session.desktopSession != null
        ? session
        : null;
  }

  bool _isDesktopReady(String id) => _activeDesktop?.id == id;

  Future<void> _onDesktopConnected(Session session) async {
    if (!mounted || _sessions.activeSessionId.value != session.id) return;
    final settings = Get.find<SettingsController>();
    await settings.ready;
    if (!mounted || !settings.rdpStartFullscreen.value) return;
    _fullscreenOnConnect = session;
    _maybeEnterDefaultFullscreen();
  }

  void _maybeEnterDefaultFullscreen() {
    final pending = _fullscreenOnConnect;
    if (pending == null) return;
    final current = _activeDesktop;
    if (_destroying ||
        _windowMinimized ||
        _hiddenInTray ||
        _hidingToTray ||
        current?.id != pending.id ||
        !identical(current?.desktopSession, pending.desktopSession) ||
        !Get.find<SettingsController>().rdpStartFullscreen.value) {
      _fullscreenOnConnect = null;
      return;
    }
    // A reconnect may finish before the previous native exit animation does.
    if (_fullscreenBusy) return;
    _fullscreenOnConnect = null;
    if (_fullscreenId == null) unawaited(_enterFullscreen(pending.id));
  }

  Future<void> _setNativeFullscreen(bool fullscreen) async {
    // The method returns before AppKit/GTK finish their animation. Serialize
    // transitions using the native completion event, with a state fallback for
    // window managers that omit an event when already in the requested state.
    final transition = Completer<void>();
    _nativeTransition = transition;
    _nativeTarget = fullscreen;
    try {
      await _window.setFullScreen(fullscreen);
      if (!mounted) return;
      await transition.future.timeout(
        const Duration(seconds: 3),
        onTimeout: () async {
          if (await _window.isFullScreen() != fullscreen) {
            throw StateError('Window full screen transition was not confirmed');
          }
        },
      );
    } finally {
      if (identical(_nativeTransition, transition)) {
        _nativeTransition = null;
        _nativeTarget = null;
      }
    }
  }

  Future<void> _enterFullscreen(String id) async {
    if (_fullscreenBusy || !_isDesktopReady(id)) return;
    setState(() {
      _fullscreenId = id;
      _fullscreenBusy = true;
    });
    try {
      await _setNativeFullscreen(true);
    } on Object {
      if (mounted && _fullscreenId == id) {
        setState(() => _fullscreenId = null);
        AppNotice.error('无法进入全屏，请重试'.tr);
      }
    } finally {
      if (mounted) {
        setState(() => _fullscreenBusy = false);
        if (_fullscreenId != null && !_isDesktopReady(_fullscreenId!)) {
          unawaited(_exitFullscreen());
        }
        _maybeEnterDefaultFullscreen();
      }
    }
  }

  Future<void> _exitFullscreen({String? closeSessionId}) async {
    if (_fullscreenBusy ||
        _fullscreenId == null ||
        (closeSessionId != null && _fullscreenId != closeSessionId)) {
      return;
    }
    setState(() => _fullscreenBusy = true);
    try {
      await _setNativeFullscreen(false);
      if (mounted) setState(() => _fullscreenId = null);
    } on Object {
      if (mounted) AppNotice.error('无法退出全屏，请重试'.tr);
      return;
    } finally {
      if (mounted) {
        setState(() => _fullscreenBusy = false);
        if (closeSessionId != null &&
            _fullscreenOnConnect?.id == closeSessionId) {
          _fullscreenOnConnect = null;
        }
        _maybeEnterDefaultFullscreen();
      }
    }
    if (mounted && !_destroying && closeSessionId != null) {
      await requestSessionTabClose(_sessions, [closeSessionId]);
    }
  }

  void _toggleFullscreen() {
    if (_fullscreenId != null) {
      unawaited(_exitFullscreen());
    } else {
      final id = _sessions.activeSessionId.value;
      if (id != null) unawaited(_enterFullscreen(id));
    }
  }

  @override
  void onWindowCloseRequested(AppWindowCloseRequest request) {
    request.cancel();
    if (_destroying || _promptingForTray || _hidingToTray) return;
    final id = _fullscreenId;
    if (id != null &&
        shadcn.Theme.of(context).platform == TargetPlatform.macOS) {
      unawaited(_exitFullscreen(closeSessionId: id));
      return;
    }
    if (_trayDisposing || !Get.isRegistered<SettingsController>()) {
      unawaited(_exitApplication());
      return;
    }
    final settings = Get.find<SettingsController>();
    if (settings.minimizeToTrayOnClose.value) {
      unawaited(_hideToTray());
      return;
    }
    final services = _tray?.runningServices;
    if (services != null && services.isNotEmpty) {
      unawaited(_promptForTrayOnClose(settings, services));
    } else {
      unawaited(_exitApplication());
    }
  }

  Future<void> _promptForTrayOnClose(
    SettingsController settings,
    Set<BackgroundService> services,
  ) async {
    _promptingForTray = true;
    try {
      if (_hiddenInTray || _windowMinimized) await _revealForExitPrompt();
      if (!mounted || _destroying) return;
      final action = await confirmBackgroundServicesOnClose(services);
      if (!mounted || _destroying || action == null) return;
      if (action == WindowCloseAction.quit) {
        await _exitApplication();
        return;
      }
      try {
        await settings.setMinimizeToTrayOnClose(true);
      } on Object {
        if (mounted && !_destroying) AppNotice.error('保存失败，请重试');
        return;
      }
      if (mounted && settings.minimizeToTrayOnClose.value) await _hideToTray();
    } finally {
      _promptingForTray = false;
    }
  }

  static const _statelessCenterSessionIds = <String>{
    SessionController.globalDynamicProxySessionId,
    SessionController.globalPortForwardSessionId,
    SessionController.globalX11SessionId,
    SessionController.settingsSessionId,
    SessionController.remoteCodeSessionId,
    SessionController.recordingsSessionId,
  };

  bool _canDetachUiToTray() {
    if (!Get.isRegistered<DaemonSyncService>()) return false;
    if (_promptingForTray || _destroying || Get.isDialogOpen == true) {
      return false;
    }
    if (Get.isRegistered<PublicKeyDeployController>() &&
        Get.find<PublicKeyDeployController>().isDeploying.value) {
      return false;
    }
    for (final session in _sessions.sessions) {
      if (_statelessCenterSessionIds.contains(session.id) ||
          session.kind.isToolPage ||
          session.id == SessionController.globalPublicKeyDeploySessionId) {
        continue;
      }
      if (session.phase.isAlive || _sessions.proxyNeedsCleanup(session.id)) {
        return false;
      }
    }
    if (Get.isRegistered<TransferController>() &&
        Get.find<TransferController>().tasks.any(
          (t) => t.status.value.active,
        )) {
      return false;
    }
    if (Get.isRegistered<AgentController>() &&
        !Get.isPrepared<AgentController>() &&
        Get.find<AgentController>().busy.value) {
      return false;
    }
    if (Get.isRegistered<AppUpdateController>()) {
      final updatePhase = Get.find<AppUpdateController>().phase.value;
      if (updatePhase != UpdatePhase.idle &&
          updatePhase != UpdatePhase.checking) {
        return false;
      }
    }
    return true;
  }

  Future<void> _flushPendingConfigSaves() async {
    try {
      await Future.wait([
        if (Get.isRegistered<GlobalDynamicProxyController>())
          Get.find<GlobalDynamicProxyController>().configSaved,
        if (Get.isRegistered<GlobalPortForwardController>())
          Get.find<GlobalPortForwardController>().configSaved,
      ]).timeout(const Duration(seconds: 2));
    } on Object {
      // Best-effort save flush before UI detach.
    }
  }

  Future<void> _hideToTray() async {
    if (_destroying || _trayDisposing || _hiddenInTray || _hidingToTray) return;
    _hidingToTray = true;
    _cancelTrayIdleDetachTimer();
    try {
      if (_fullscreenId != null) {
        await _exitFullscreen();
      } else if (await _window.isFullScreen()) {
        await _setNativeFullscreen(false);
      }
      if (!mounted || _destroying) return;
      _shortcutKeys.clear();
      if (_trayIdleExitMinutes == 0 && _canDetachUiToTray()) {
        if (await _detachUiToTrayNow()) return;
      }
      _hiddenInTray = true;
      _updateMonitoringVisibility();
      _tray?.setWindowHiddenInTray(true);
      await _window.hide();
      if (mounted && !_destroying && _hiddenInTray) {
        _scheduleTrayIdleDetach();
      }
    } on Object {
      if (mounted && !_destroying) {
        _cancelTrayIdleDetachTimer();
        _hiddenInTray = false;
        _updateMonitoringVisibility();
        _tray?.setWindowHiddenInTray(false);
      }
    } finally {
      _hidingToTray = false;
    }
  }

  void _cancelTrayIdleDetachTimer() {
    _trayIdleDetachTimer?.cancel();
    _trayIdleDetachTimer = null;
  }

  void _onTrayIdleExitSettingChanged() {
    if (!mounted ||
        _destroying ||
        _trayDisposing ||
        _hidingToTray ||
        _detachingFromIdle ||
        !_hiddenInTray) {
      return;
    }
    _cancelTrayIdleDetachTimer();
    if (_trayIdleExitMinutes == 0) {
      unawaited(_attemptIdleDetachToTray());
      return;
    }
    _scheduleTrayIdleDetach();
  }

  void _scheduleTrayIdleDetach({Duration? overrideDelay}) {
    _cancelTrayIdleDetachTimer();
    if (!mounted || _destroying || _trayDisposing || !_hiddenInTray) return;
    final minutes = _trayIdleExitMinutes;
    if (overrideDelay == null && minutes < 0) return;
    final delay =
        overrideDelay ?? Duration(minutes: minutes <= 0 ? 1 : minutes);
    _trayIdleDetachTimer = Timer(delay, () {
      _trayIdleDetachTimer = null;
      unawaited(_attemptIdleDetachToTray());
    });
  }

  Future<void> _attemptIdleDetachToTray() async {
    if (!mounted ||
        _destroying ||
        _trayDisposing ||
        !_hiddenInTray ||
        _hidingToTray ||
        _detachingFromIdle) {
      return;
    }
    if (_trayIdleExitMinutes < 0) return;
    if (!_canDetachUiToTray()) {
      _scheduleTrayIdleDetach(overrideDelay: const Duration(minutes: 1));
      return;
    }
    _detachingFromIdle = true;
    try {
      final detached = await _detachUiToTrayNow();
      if (!detached && mounted && !_destroying && _hiddenInTray) {
        _scheduleTrayIdleDetach(overrideDelay: const Duration(minutes: 1));
      }
    } on Object {
      if (mounted && !_destroying && _hiddenInTray) {
        _scheduleTrayIdleDetach(overrideDelay: const Duration(minutes: 1));
      }
    } finally {
      _detachingFromIdle = false;
    }
  }

  Future<bool> _detachUiToTrayNow() async {
    if (!_canDetachUiToTray()) return false;
    if (Get.isRegistered<AgentController>() &&
        !Get.isPrepared<AgentController>()) {
      try {
        await Get.find<AgentController>().prepareForExit().timeout(
          const Duration(seconds: 2),
        );
      } on Object {
        // Best-effort save before detaching UI.
      }
    }
    await _flushPendingConfigSaves();
    if (!mounted || _destroying) return false;
    if (!_canDetachUiToTray() || (_detachingFromIdle && !_hiddenInTray)) {
      return false;
    }
    final detached = await Get.find<DaemonSyncService>().detachToTray();
    if (!mounted || _destroying || !detached) return false;
    _trayDisposing = true;
    try {
      await _tray?.disposeTray().timeout(const Duration(seconds: 1));
    } on Object {
      // Daemon already owns the tray; proxy cleanup must not block UI exit.
    }
    _destroying = true;
    _allowExit = true;
    try {
      await _saveWindowPlacement();
      await _window.exitToTray();
      return true;
    } on Object {
      _allowExit = false;
      _destroying = false;
      _trayDisposing = false;
      rethrow;
    }
  }

  Future<bool> _reviewProject(ProjectReview review) async {
    if (_hiddenInTray) await _showFromTray();
    if (!mounted || _destroying || _fullscreenId != null) return false;
    return showProjectReview(review);
  }

  Future<void> _showFromTray() async {
    if (_destroying) return;
    _cancelTrayIdleDetachTimer();
    _hiddenInTray = false;
    _windowMinimized = false;
    _updateMonitoringVisibility();
    _tray?.setWindowHiddenInTray(false);
    await _window.show();
  }

  void _onWindowReopenedFromNative() {
    if (_destroying) return;
    _cancelTrayIdleDetachTimer();
    _hiddenInTray = false;
    _windowMinimized = false;
    _updateMonitoringVisibility();
    _tray?.setWindowHiddenInTray(false);
  }

  Future<void> _focusSessionFromTray(String sessionId) async {
    await _showFromTray();
    if (!mounted || _destroying) return;
    if (_fullscreenId != null && _fullscreenId != sessionId) {
      await _exitFullscreen();
    }
    if (!mounted || _destroying) return;
    _sessions.activate(sessionId);
  }

  Future<void> _openQuickConnectFromTray() async {
    await _showFromTray();
    if (!mounted || _destroying) return;
    _openQuickConnect();
  }

  Future<void> _openSettingsFromTray({bool ai = false}) async {
    await _showFromTray();
    if (!mounted || _destroying) return;
    if (_fullscreenId != null) await _exitFullscreen();
    if (!mounted || _destroying) return;
    _openSettings(tab: ai ? SettingsTab.ai : null);
  }

  Future<void> _openX11FromTray({String? startHostId}) async {
    await _showFromTray();
    if (!mounted || _destroying) return;
    if (_fullscreenId != null) await _exitFullscreen();
    if (!mounted || _destroying) return;
    if (startHostId == null) {
      Get.find<X11ForwardingController>().openCenter();
    } else {
      await connectX11Terminal(context, startHostId, checkDisplayFirst: true);
    }
  }

  Future<void> _openGlobalProxyCenter({String? gatewayId}) async {
    if (_hiddenInTray) await _showFromTray();
    if (!mounted || _destroying) return;
    if (_fullscreenId != null) {
      await _exitFullscreen();
    }
    if (!mounted || _destroying) return;
    _sessions.openGlobalDynamicProxy();
  }

  Future<void> _openGlobalForwardCenter({String? hostId}) async {
    if (_hiddenInTray) await _showFromTray();
    if (!mounted || _destroying) return;
    if (_fullscreenId != null) {
      await _exitFullscreen();
    }
    if (!mounted || _destroying) return;
    _sessions.openGlobalPortForward();
  }

  Future<PortForwardTarget?> _resolveGlobalForwardTarget(Host service) async {
    if (_hiddenInTray) await _showFromTray();
    if (!mounted || _destroying) return null;
    if (!Get.isRegistered<HostController>()) return null;
    final hosts = Get.find<HostController>();
    final fresh = await hosts.findSaved(service.id) ?? service;
    if (!mounted || _destroying) return null;
    return prepareHostConnection(context, fresh, hosts);
  }

  Future<SshGateway?> _resolveGlobalProxyGatewayCredentials(
    Host endpoint,
  ) async {
    if (_hiddenInTray) await _showFromTray();
    if (!mounted || _destroying) return null;
    if (!Get.isRegistered<GatewayController>()) return null;
    final gateways = Get.find<GatewayController>();
    final fresh = await gateways.findSaved(endpoint.id) ?? endpoint;
    if (!mounted || _destroying) return null;
    return prepareGatewayCredentials(context, fresh, gateways);
  }

  Future<bool> _reviewGlobalProxyHostKey(
    Host gateway,
    HostKeyReview review,
  ) async {
    if (_hiddenInTray) await _showFromTray();
    if (!mounted || _destroying) return false;
    return showGatewayHostKeyReviewDialog(context, gateway, review);
  }

  Future<bool> _exitApplication({
    Future<void> Function()? beforeDestroy,
    bool fromSystem = false,
  }) async {
    if (_destroying) return false;
    _cancelTrayIdleDetachTimer();
    _destroying = true;
    try {
      if (!await _prepareExit()) return false;
      await _saveWindowPlacement();
      if (Get.isRegistered<DaemonSyncService>()) {
        await Get.find<DaemonSyncService>().shutdownDaemonForExit();
      }
      await beforeDestroy?.call();
      _allowExit = true;
      if (fromSystem) return true;
      if (defaultTargetPlatform == TargetPlatform.windows) {
        // window_manager.destroy() posts WM_QUIT on Windows. The runner must
        // destroy the view/plugins before its message loop and COM shut down.
        await _windowChannel.invokeMethod<void>('destroy');
      } else {
        await _window.destroy();
      }
      return true;
    } on Object {
      _allowExit = false;
      rethrow;
    } finally {
      if (!_allowExit) _destroying = false;
    }
  }

  Future<void> _saveWindowPlacement() async {
    if (defaultTargetPlatform != TargetPlatform.windows ||
        !Get.isRegistered<SettingsRepository>()) {
      return;
    }
    final repository = Get.find<SettingsRepository>();
    if (repository is! WindowPlacementRepository) return;
    try {
      final data = await _windowChannel
          .invokeMethod<Object?>('getWindowPlacement')
          .timeout(const Duration(seconds: 1));
      final placement = WindowPlacement.fromJson(data);
      if (placement != null) {
        await (repository as WindowPlacementRepository)
            .saveWindowPlacement(placement)
            .timeout(const Duration(seconds: 1));
      }
    } on Object {
      // Window geometry is optional and must not prevent shutdown.
    }
  }

  Future<bool> _prepareExit() async {
    if (Get.isRegistered<AgentController>() &&
        !Get.isPrepared<AgentController>()) {
      final agent = Get.find<AgentController>();
      final failure = await _runExitCleanup(_ExitCleanup.agent, () async {
        if (!await agent.prepareForExit()) {
          throw StateError('Agent save failed');
        }
      });
      if (failure != null &&
          !await _confirmExit([
            (
              reason: null,
              consequence: failure is TimeoutException
                  ? '等待保存 Agent 数据超时。继续退出可能丢失尚未保存的记录和偏好设置。'.tr
                  : '本地保存失败，可取消退出后重试。仍然退出将丢失尚未保存的记录和偏好设置。'.tr,
            ),
          ], agentSave: true)) {
        return false;
      }
    }

    if (_projects case final projects?) {
      final failure = await _runExitCleanup(
        _ExitCleanup.projects,
        projects.stopForExit,
      );
      if (failure != null &&
          !await _confirmExit([
            _cleanupIssue('停止项目 MCP 服务', '正在通过 MCP 执行的请求可能被中断。', failure),
          ])) {
        return false;
      }
    }
    if (Get.isRegistered<McpServerController>()) {
      final failure = await _runExitCleanup(
        _ExitCleanup.mcp,
        Get.find<McpServerController>().stopForExit,
      );
      if (failure != null &&
          !await _confirmExit([
            _cleanupIssue('停止本地 MCP 服务', '正在通过 MCP 执行的请求可能被中断。', failure),
          ])) {
        return false;
      }
    }

    if (Get.isRegistered<GlobalPortForwardController>()) {
      final globalForward = Get.find<GlobalPortForwardController>();
      if (globalForward.hasActiveOrCleaningUp) {
        final failure = await _runExitCleanup(
          _ExitCleanup.forward,
          globalForward.shutdownForExit,
        );
        if (failure != null &&
            !await _confirmExit([
              _cleanupIssue('停止端口转发', '通过端口转发的连接会中断。', failure),
            ])) {
          return false;
        }
      }
    }

    if (Get.isRegistered<X11ForwardingController>()) {
      final x11 = Get.find<X11ForwardingController>();
      if (x11.hasActiveDaemonTunnels || x11.hasPending) {
        final failure = await _runExitCleanup(_ExitCleanup.x11, x11.stopAll);
        if (failure != null &&
            !await _confirmExit([
              _cleanupIssue('停止 X11 转发', '通过 X11 转发的图形窗口将会关闭。', failure),
            ])) {
          return false;
        }
      }
    }

    if (Get.isRegistered<GlobalDynamicProxyController>()) {
      final globalProxy = Get.find<GlobalDynamicProxyController>();
      if (globalProxy.isActiveOrCleaningUp) {
        final hadTun = globalProxy.virtualAdapterInUse;
        final failure = await _waitForExitCleanup(
          Future<void>.sync(() async {
            final restoreError = await globalProxy.shutdownForExit();
            if (restoreError != null) {
              throw SystemProxyException(restoreError);
            }
          }),
          timeout: hadTun ? _tunExitCleanupTimeout : _exitCleanupTimeout,
        );
        if (failure != null &&
            !await _confirmExit([
              (
                reason: failure is SystemProxyException
                    ? failure.message.tr
                    : _cleanupReason(hadTun ? '恢复虚拟网卡' : '停止动态代理', failure),
                consequence:
                    (globalProxy.virtualAdapterInUse || hadTun
                            ? '虚拟网卡路由或 DNS 可能仍在生效，建议取消退出后重试停止代理。'
                            : globalProxy.systemProxyNeedsRestore ||
                                  globalProxy.systemProxyActive
                            ? '系统代理可能仍指向已停止的 PagaShell，导致浏览器等应用无法联网。可在系统设置中移除 PagaShell 的代理。'
                            : '仍在使用动态代理的连接会中断。')
                        .tr,
              ),
            ])) {
          return false;
        }
      }
    }

    // Take a fresh snapshot after a canceled exit; individual session closes
    // are shared by the controller if their earlier cleanup is still running.
    final failure = await _waitForExitCleanup(
      Future<void>.sync(_sessions.closeForExit),
      timeout: _sessions.hasProxyTunLease
          ? _tunExitCleanupTimeout
          : _exitCleanupTimeout,
    );
    if (failure != null && !await _confirmExit(_sessionExitIssues(failure))) {
      return false;
    }

    if (_tray case final tray?) {
      _trayDisposing = true;
      final failure = await _runExitCleanup(
        _ExitCleanup.tray,
        tray.disposeTray,
      );
      if (failure != null &&
          !await _confirmExit([
            _cleanupIssue('清理系统托盘', '系统托盘可能暂时保留一个无效的 PagaShell 图标。', failure),
          ])) {
        return false;
      }
    }
    return true;
  }

  Future<Object?> _runExitCleanup(
    _ExitCleanup step,
    Future<void> Function() cleanup,
  ) => _waitForExitCleanup(
    _exitCleanups[step] ??= Future<void>.sync(cleanup).whenComplete(() {
      _exitCleanups.remove(step);
    }),
  );

  Future<Object?> _waitForExitCleanup(
    Future<void> cleanup, {
    Duration timeout = _exitCleanupTimeout,
  }) async {
    try {
      await cleanup.timeout(timeout);
      return null;
    } on Object catch (failure) {
      return failure;
    }
  }

  String _cleanupReason(String step, Object failure) =>
      (failure is TimeoutException ? '@step：等待超时' : '@step：失败').trParams({
        'step': step.tr,
      });

  _ExitIssue _cleanupIssue(String step, String consequence, Object failure) =>
      (reason: _cleanupReason(step, failure), consequence: consequence.tr);

  List<_ExitIssue> _sessionExitIssues(Object failure) {
    final steps = _sessions.pendingCloseSteps;
    final proxyError = failure is SystemProxyException
        ? failure.message
        : _sessions.systemProxyRestoreError;
    if (proxyError != null) steps.add(SessionCloseStep.systemProxy);
    if (steps.isEmpty) steps.add(SessionCloseStep.connection);
    return [
      for (final step in SessionCloseStep.values.where(steps.contains))
        switch (step) {
          SessionCloseStep.systemProxy => (
            reason: proxyError?.tr ?? _cleanupReason('恢复系统代理', failure),
            consequence:
                (_sessions.hasProxyTunLease
                        ? '虚拟网卡路由或 DNS 可能仍在生效，建议取消退出后重试停止代理。'
                        : '系统代理可能仍指向已停止的 PagaShell，导致浏览器等应用无法联网。可在系统设置中移除 PagaShell 的代理。')
                    .tr,
          ),
          SessionCloseStep.dynamicProxy => _cleanupIssue(
            '停止动态代理',
            '仍在使用动态代理的连接会中断。',
            failure,
          ),
          SessionCloseStep.portForward => _cleanupIssue(
            '停止端口转发',
            '通过端口转发的连接会中断。',
            failure,
          ),
          SessionCloseStep.fileTransfer => _cleanupIssue(
            '停止文件传输',
            '传输会中断，目标端可能留下未传完的文件。',
            failure,
          ),
          SessionCloseStep.connection => _cleanupIssue(
            '关闭会话',
            '远程会话会中断，未完成的任务或传输可能受影响。',
            failure,
          ),
        },
    ];
  }

  Future<bool> _confirmExit(
    List<_ExitIssue> issues, {
    bool agentSave = false,
  }) async {
    if (!mounted) return false;
    if (_hiddenInTray || _windowMinimized) await _revealForExitPrompt();
    if (!mounted) return false;
    return await AppNavigation.dialog<bool>(
          AppDialog(
            title: Text((agentSave ? 'Agent 数据尚未保存' : '退出前有步骤未完成').tr),
            scrollable: true,
            content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 8,
              children: [
                for (final issue in issues) ...[
                  if (issue.reason case final reason?) Text(reason),
                  Text(issue.consequence),
                ],
              ],
            ),
            actions: [
              shadcn.OutlineButton(
                onPressed: () => AppNavigation.closeDialog(result: false),
                child: Text('取消'.tr),
              ),
              shadcn.DestructiveButton(
                key: ValueKey(
                  agentSave
                      ? 'agent-exit-without-saving'
                      : 'exit-with-incomplete-cleanup',
                ),
                onPressed: () => AppNavigation.closeDialog(result: true),
                child: Text('仍然退出'.tr),
              ),
            ],
          ),
        ) ==
        true;
  }

  Future<void> _revealForExitPrompt() async {
    _cancelTrayIdleDetachTimer();
    _hiddenInTray = false;
    _windowMinimized = false;
    _updateMonitoringVisibility();
    _tray?.setWindowHiddenInTray(false);
    await _window.show();
  }

  @override
  void onWindowEnterFullScreen() {
    if (_nativeTarget == true && !(_nativeTransition?.isCompleted ?? true)) {
      _nativeTransition!.complete();
    }
  }

  @override
  void onWindowLeaveFullScreen() {
    if (_nativeTarget == false && !(_nativeTransition?.isCompleted ?? true)) {
      _nativeTransition!.complete();
    }
    if (mounted && _fullscreenId != null) setState(() => _fullscreenId = null);
  }

  @override
  void dispose() {
    _cancelTrayIdleDetachTimer();
    _trayIdleSettingWorker?.dispose();
    if (_projects?.onReview == _reviewProject) _projects?.onReview = null;
    if (_globalForward case final globalForward?) {
      if (globalForward.onOpenForwardCenter == _openGlobalForwardCenter) {
        globalForward.onOpenForwardCenter = null;
      }
      if (globalForward.onResolveTarget == _resolveGlobalForwardTarget) {
        globalForward.onResolveTarget = null;
      }
      if (globalForward.onReviewHostKey == _reviewGlobalProxyHostKey) {
        globalForward.onReviewHostKey = null;
      }
    }
    if (_globalProxy case final globalProxy?) {
      if (globalProxy.onOpenProxyCenter == _openGlobalProxyCenter) {
        globalProxy.onOpenProxyCenter = null;
      }
      if (globalProxy.onResolveGatewayCredentials ==
          _resolveGlobalProxyGatewayCredentials) {
        globalProxy.onResolveGatewayCredentials = null;
      }
      if (globalProxy.onReviewHostKey == _reviewGlobalProxyHostKey) {
        globalProxy.onReviewHostKey = null;
      }
    }
    if (_tray case final tray?) {
      if (tray.onShowWindow == _showFromTray) tray.onShowWindow = null;
      if (tray.onHideWindow == _hideToTray) tray.onHideWindow = null;
      if (tray.onOpenQuickConnect == _openQuickConnectFromTray) {
        tray.onOpenQuickConnect = null;
      }
      if (tray.onOpenSettings == _openSettingsFromTray) {
        tray.onOpenSettings = null;
      }
      if (tray.onOpenX11 == _openX11FromTray) tray.onOpenX11 = null;
      if (tray.onFocusSession == _focusSessionFromTray) {
        tray.onFocusSession = null;
      }
      if (tray.onQuitRequested == _exitApplication) tray.onQuitRequested = null;
      if (tray.onNoticeSuccess == AppNotice.success) {
        tray.onNoticeSuccess = null;
      }
      if (tray.onNoticeError == AppNotice.error) tray.onNoticeError = null;
    }
    if (_updates != null && identical(_updates!.exitForUpdate, _updateExit)) {
      _updates!.exitForUpdate = null;
    }
    _windowChannel.setMethodCallHandler(null);
    FocusManager.instance.removeEarlyKeyEventHandler(_handleShortcut);
    _lifecycle.dispose();
    _monitoringVisible.dispose();
    _sessionChanges.dispose();
    unawaited(_desktopConnections.cancel());
    _window.removeListener(this);
    if (!(_nativeTransition?.isCompleted ?? true)) {
      _nativeTransition!.complete();
    }
    super.dispose();
  }

  bool get _canRunWorkspaceCommand =>
      mounted &&
      _fullscreenId == null &&
      Get.isDialogOpen != true &&
      ModalRoute.of(context)?.isCurrent == true;

  void _openQuickConnect() {
    if (_canRunWorkspaceCommand) {
      unawaited(showCommandPalette(_sidebar.currentContext ?? context));
    }
  }

  void _newService() {
    if (_canRunWorkspaceCommand) unawaited(showHostEditDialog(context));
  }

  void _closeActiveTab() {
    final id = _sessions.activeSessionId.value;
    if (_canRunWorkspaceCommand && id != null) {
      unawaited(requestSessionTabClose(_sessions, [id]));
    }
  }

  void _openSettings({SettingsTab? tab}) {
    if (_canRunWorkspaceCommand) openSettingsPage(tab: tab);
  }

  @override
  void onWindowBlur() => _shortcutKeys.clear();

  @override
  void onWindowMinimized() {
    _windowMinimized = true;
    _updateMonitoringVisibility();
  }

  @override
  void onWindowRestored() {
    _cancelTrayIdleDetachTimer();
    _windowMinimized = false;
    if (_hiddenInTray) {
      _hiddenInTray = false;
      _tray?.setWindowHiddenInTray(false);
    }
    _updateMonitoringVisibility();
  }

  void _updateMonitoringVisibility() {
    _monitoringVisible.value =
        !_hiddenInTray &&
        !_windowMinimized &&
        _lifecycleState != AppLifecycleState.hidden &&
        _lifecycleState != AppLifecycleState.paused;
  }

  void _cycleTab(int step) {
    final tabs = _sessions.tabs;
    if (tabs.isEmpty) return;
    final current = tabs.indexWhere((tab) => tab.id == _sessions.activeTabId);
    final index = current < 0
        ? (step > 0 ? 0 : tabs.length - 1)
        : (current + step) % tabs.length;
    _sessions.activateTab(tabs[index].id);
  }

  void _selectTabAt(int index) {
    final tabs = _sessions.tabs;
    if (index < tabs.length) _sessions.activateTab(tabs[index].id);
  }

  Future<void> _focusSidebarSearch() async {
    final sidebarContext = _sidebar.currentContext;
    if (sidebarContext == null) return;
    final scope = AgentSidebarScope.maybeOf(sidebarContext);
    try {
      if (scope?.sidebarHiddenForSpace ?? false) {
        await scope!.showSidebar();
      } else {
        await Get.find<SettingsController>().setSidebarVisible(true);
      }
      if (!mounted) return;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_canRunWorkspaceCommand) _sidebar.currentState?.focusSearch();
      });
      WidgetsBinding.instance.ensureVisualUpdate();
    } on Object {
      if (mounted) AppNotice.error('保存失败，请重试');
    }
  }

  Future<void> _locateService(String id, bool gateway) async {
    final sidebarContext = _sidebar.currentContext;
    if (sidebarContext == null || _fullscreenId != null) return;
    final scope = AgentSidebarScope.maybeOf(sidebarContext);
    try {
      if (scope?.sidebarHiddenForSpace ?? false) {
        await scope!.showSidebar();
      } else {
        await Get.find<SettingsController>().setSidebarVisible(true);
      }
      if (mounted) {
        await _sidebar.currentState?.locateHost(id, gateway: gateway);
      }
    } on Object {
      if (mounted) AppNotice.error('无法在侧栏中定位该服务');
    }
  }

  KeyEventResult _handleShortcut(KeyEvent event) {
    // Consume the complete shortcut key sequence, including repeats and key-up,
    // so terminal/RDP input cannot intercept or forward it to the remote host.
    if (_fullscreenId != null) {
      _shortcutKeys.clear();
      return KeyEventResult.ignored;
    }
    if (event is KeyDownEvent) {
      _shortcutKeys.remove(event.physicalKey);
    }
    if ((event is KeyRepeatEvent || event is KeyUpEvent) &&
        _shortcutKeys.contains(event.physicalKey)) {
      if (event is KeyUpEvent) _shortcutKeys.remove(event.physicalKey);
      return KeyEventResult.handled;
    }
    if (!_canRunWorkspaceCommand || event is! KeyDownEvent) {
      return KeyEventResult.ignored;
    }
    final inSettings =
        _sessions.activeSessionId.value == SessionController.settingsSessionId;
    final command = shortcutBindingsOf(context).match(
      event,
      inSettings ? ShortcutScope.settings : ShortcutScope.terminal,
      includeWorkspace: true,
    );
    if (command == null) return KeyEventResult.ignored;
    if (command.isTool) {
      // Only a focused terminal or its own tool panel supplies this action.
      final target = FocusManager.instance.primaryFocus?.context;
      if (target == null ||
          Actions.maybeInvoke(target, TerminalToolIntent(command)) != true) {
        return KeyEventResult.ignored;
      }
    } else {
      switch (command) {
        case AppShortcut.nextTab:
          _cycleTab(1);
        case AppShortcut.previousTab:
          _cycleTab(-1);
        case AppShortcut.closeSettings:
          _closeActiveTab();
        case AppShortcut.sidebarSearch:
          unawaited(_focusSidebarSearch());
        case AppShortcut.localTerminal:
          if (!_sessions.canOpenLocalTerminal()) return KeyEventResult.ignored;
          unawaited(_sessions.openLocalTerminal());
        case AppShortcut.palette:
          _openQuickConnect();
        case AppShortcut.newService:
          _newService();
        case AppShortcut.settings:
          _openSettings();
        case AppShortcut(:final tabIndex?):
          _selectTabAt(tabIndex);
        default:
          return KeyEventResult.ignored;
      }
    }
    _shortcutKeys.add(event.physicalKey);
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    return Focus(
      autofocus: true,
      onKeyEvent: (_, event) {
        final id = _sessions.activeSessionId.value;
        if (id == null ||
            !_isDesktopReady(id) ||
            !shortcutBindingsOf(context)
                .accepts(AppShortcut.desktopFullscreen, event)) {
          return KeyEventResult.ignored;
        }
        _toggleFullscreen();
        return KeyEventResult.handled;
      },
      child: RdpFullscreenScope(
        sessionId: _fullscreenId,
        busy: _fullscreenBusy,
        enter: _enterFullscreen,
        exit: _exitFullscreen,
        closeTab: (id) => _exitFullscreen(closeSessionId: id),
        child: shadcn.Scaffold(
          child: AgentWorkspace(
            sidebar: _SidebarPanel(sidebarKey: _sidebar),
            child: WorkspaceVisibility(
              notifier: _monitoringVisible,
              child: Workspace(onLocateService: _locateService),
            ),
          ),
        ),
      ),
    );
  }
}

class _SidebarPanel extends StatelessWidget {
  const _SidebarPanel({required this.sidebarKey});
  final GlobalKey<SidebarStateView> sidebarKey;

  @override
  Widget build(BuildContext context) {
    final isMac = shadcn.Theme.of(context).platform == TargetPlatform.macOS;
    return ColoredBox(
      color: AppTheme.sidebar(context),
      child: Column(
        children: [
          SizedBox(
            height: AppTheme.windowHeaderHeight,
            child: Row(
              children: [
                if (isMac)
                  const SizedBox(width: AppTheme.macWindowControlsWidth),
                const Expanded(child: WindowDragArea()),
              ],
            ),
          ),
          Expanded(child: Sidebar(key: sidebarKey)),
        ],
      ),
    );
  }
}
