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
import '../../application/projects/code_projects_controller.dart';
import '../../application/projects/project_client.dart';
import '../../application/proxy/global_dynamic_proxy_controller.dart';
import '../../application/session/session.dart';
import '../../application/session/session_controller.dart';
import '../../application/session/session_layout.dart';
import '../../application/settings/settings_controller.dart';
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
import '../components/src/confirmation_dialog.dart';
import '../hosts/host_edit_dialog.dart';
import '../navigation/app_navigation.dart';
import '../navigation/app_notice.dart';
import '../projects/project_review.dart';
import '../rdp/rdp_fullscreen_scope.dart';
import '../settings/app_update_section.dart';
import '../settings/initial_setup_dialog.dart';
import '../settings/settings_page.dart';
import '../settings/shortcut_bindings.dart';
import '../src/find_optional.dart';
import '../terminal/terminal_pane_zoom_intent.dart';
import '../theme/app_theme.dart';
import 'agent_sidebar_scope.dart';
import 'command_palette.dart';
import 'connect_flow.dart';
import 'session_close_confirmation.dart';
import 'session_presentation.dart';
import 'widgets/sidebar.dart';
import 'widgets/window_controls.dart';
import 'widgets/workspace.dart';
import 'window_close_confirmation.dart';
import 'workspace_visibility.dart';

enum _ExitPhase { idle, cleaning, confirmed }

enum _ExitCleanup { agent, projects, forward, x11, tray }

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
  ({bool target, Completer<void> done})? _nativeTransition;
  late final Worker _sessionChanges;
  late final StreamSubscription<Session> _desktopConnections;
  late final AppLifecycleListener _lifecycle;
  final _monitoringVisible = ValueNotifier(true);
  bool _windowMinimized = false;
  bool _hiddenInTray = false;
  bool _hidingToTray = false;
  bool _promptingForTray = false;
  final _exitCleanups = <_ExitCleanup, Future<void>>{};
  _ExitPhase _exitPhase = _ExitPhase.idle;
  bool get _destroying => _exitPhase != _ExitPhase.idle;
  bool _trayDisposing = false;
  late final _tray = findOptional<SystemTrayController>();
  late final _projects = findOptional<CodeProjectsController>();
  late final _proxy = findOptional<GlobalDynamicProxyController>();
  late final _forward = findOptional<GlobalPortForwardController>();
  late final _updates = findOptional<AppUpdateController>();
  final _shortcutKeys = <PhysicalKeyboardKey>{};
  final _sidebar = GlobalKey<SidebarStateView>();
  final _workspace = GlobalKey<WorkspaceState>();
  AgentSidebarScope? get _workspaceScope {
    final context = _workspace.currentContext;
    return context == null ? null : AgentSidebarScope.read(context);
  }

  bool get _workspaceVisible => _workspaceScope?.workspaceVisible ?? true;

  SessionController get _sessions => Get.find<SessionController>();
  late final AppWindow _window = Get.find<AppWindow>();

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
          if (!_destroying) _revealWindow();
        default:
          throw MissingPluginException();
      }
    });
    FocusManager.instance.addEarlyKeyEventHandler(_handleShortcut);
    _window.addListener(this);
    _updateMonitoringVisibility();
    _lifecycle = AppLifecycleListener(
      onInactive: _shortcutKeys.clear,
      onStateChange: (_) => _updateMonitoringVisibility(),
      onExitRequested: () async {
        if (_exitPhase == _ExitPhase.confirmed ||
            await _exitApplication(fromSystem: true)) {
          return AppExitResponse.exit;
        }
        return AppExitResponse.cancel;
      },
    );
    _sessionChanges = everAll([_sessions.sessions, _sessions.activeSessionId], (
      _,
    ) {
      final id = _fullscreenId;
      if (id != null && !_isDesktopReady(id)) unawaited(_changeFullscreen());
      _maybeEnterDefaultFullscreen();
    });
    _desktopConnections = _sessions.desktopConnected.listen(
      _onDesktopConnected,
    );
    _proxy
      ?..onOpenProxyCenter = _openGlobalProxyCenter
      ..onResolveGatewayCredentials = _resolveGlobalProxyGatewayCredentials
      ..onReviewHostKey = _reviewGlobalProxyHostKey;
    _forward
      ?..onOpenForwardCenter = _openGlobalForwardCenter
      ..onResolveTarget = _resolveGlobalForwardTarget
      ..onReviewHostKey = _reviewGlobalProxyHostKey;
    _projects?.onReview = _reviewProject;
    _tray
      ?..onShowWindow = _showFromTray
      ..onHideWindow = _hideToTray
      ..onOpenQuickConnect = _openQuickConnectFromTray
      ..onOpenSettings = _openSettingsFromTray
      ..onOpenX11 = _openX11FromTray
      ..onFocusSession = _focusSessionFromTray
      ..onQuitRequested = _exitApplication
      ..onNoticeError = AppNotice.error
      ..setWindowHiddenInTray(false);
    unawaited(findOptional<DaemonSyncService>()?.markUiReady());
    _updates?.exitForUpdate = _exitForUpdate;
    final settings = Get.find<SettingsController>();
    if (settings.needsInitialSetup || _updates != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        if (settings.needsInitialSetup) {
          if (!await _waitForStartupDialog()) return;
          await showInitialSetupDialog(settings);
        }
        if (!mounted || _destroying) return;
        if (_updates case final updates?) await _checkForUpdates(updates);
      });
    }
  }

  Future<bool> _exitForUpdate(Future<void> Function() commit) =>
      _exitApplication(beforeDestroy: commit);

  Future<bool> _waitForStartupDialog() async {
    while (mounted &&
        !_destroying &&
        (_hiddenInTray || Get.isDialogOpen == true || _fullscreenId != null)) {
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    return mounted && !_destroying;
  }

  Future<void> _checkForUpdates(AppUpdateController updates) async {
    final release = await updates.checkOnStartup();
    if (release == null || !await _waitForStartupDialog()) return;
    if (Get.find<SettingsController>().automaticUpdates.value) {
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
    if (_fullscreenId == null) {
      unawaited(_changeFullscreen(enterId: pending.id));
    }
  }

  Future<void> _setNativeFullscreen(bool fullscreen) async {
    // The method returns before AppKit/GTK finish their animation. Serialize
    // transitions using the native completion event, with a state fallback for
    // window managers that omit an event when already in the requested state.
    final transition = (target: fullscreen, done: Completer<void>());
    _nativeTransition = transition;
    try {
      await _window.setFullScreen(fullscreen);
      if (!mounted) return;
      await transition.done.future.timeout(
        const Duration(seconds: 3),
        onTimeout: () async {
          if (await _window.isFullScreen() != fullscreen) {
            throw StateError('Window full screen transition was not confirmed');
          }
        },
      );
    } finally {
      if (_nativeTransition == transition) _nativeTransition = null;
    }
  }

  Future<void> _changeFullscreen({
    String? enterId,
    String? closeSessionId,
  }) async {
    if (_fullscreenBusy) return;
    if (enterId != null) {
      if (!_isDesktopReady(enterId)) return;
    } else if (_fullscreenId == null ||
        (closeSessionId != null && _fullscreenId != closeSessionId)) {
      return;
    }
    setState(() {
      if (enterId != null) _fullscreenId = enterId;
      _fullscreenBusy = true;
    });
    try {
      await _setNativeFullscreen(enterId != null);
      if (mounted && enterId == null) _fullscreenId = null;
    } on Object {
      if (mounted && (enterId == null || _fullscreenId == enterId)) {
        if (enterId != null) _fullscreenId = null;
        AppNotice.error((enterId != null ? '无法进入全屏，请重试' : '无法退出全屏，请重试').tr);
      }
      return;
    } finally {
      if (mounted) {
        setState(() => _fullscreenBusy = false);
        // 进入时连接可能已经断开，退出期间重连则由 pending 请求接管。
        if (enterId != null &&
            _fullscreenId != null &&
            !_isDesktopReady(_fullscreenId!)) {
          unawaited(_changeFullscreen());
        }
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

  @override
  void onWindowCloseRequested(AppWindowCloseRequest request) {
    request.cancel();
    if (_destroying || _promptingForTray || _hidingToTray) return;
    final id = _fullscreenId;
    if (id != null &&
        shadcn.Theme.of(context).platform == TargetPlatform.macOS) {
      unawaited(_changeFullscreen(closeSessionId: id));
      return;
    }
    final settings = _trayDisposing ? null : findOptional<SettingsController>();
    if (settings == null) {
      unawaited(_exitApplication());
      return;
    }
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
      if (_hiddenInTray || _windowMinimized) await _showFromTray(forExit: true);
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

  Future<void> _hideToTray() async {
    if (_destroying || _trayDisposing || _hiddenInTray || _hidingToTray) return;
    _hidingToTray = true;
    try {
      if (_fullscreenId != null) {
        await _changeFullscreen();
      } else if (await _window.isFullScreen()) {
        await _setNativeFullscreen(false);
      }
      if (!mounted || _destroying) return;
      _shortcutKeys.clear();
      _setTrayHidden(true);
      await _window.hide();
    } on Object {
      if (mounted && !_destroying) _setTrayHidden(false);
    } finally {
      _hidingToTray = false;
    }
  }

  Future<bool> _reviewProject(ProjectReview review) async {
    if (_hiddenInTray) await _showFromTray();
    if (!mounted || _destroying || _fullscreenId != null) return false;
    return showProjectReview(review);
  }

  void _setTrayHidden(bool hidden) {
    _hiddenInTray = hidden;
    _updateMonitoringVisibility();
    _tray?.setWindowHiddenInTray(hidden);
  }

  void _revealWindow() {
    _windowMinimized = false;
    _setTrayHidden(false);
  }

  Future<void> _showFromTray({bool forExit = false}) async {
    if (_destroying && !forExit) return;
    _revealWindow();
    await _window.show();
  }

  Future<void> _openWorkspace(
    FutureOr<void> Function() open, {
    bool fromTray = false,
    String? keepFullscreen,
  }) async {
    if (fromTray || _hiddenInTray) await _showFromTray();
    if (!mounted || _destroying) return;
    if (_fullscreenId != null && _fullscreenId != keepFullscreen) {
      await _changeFullscreen();
    }
    if (mounted && !_destroying) await open();
  }

  Future<void> _focusSessionFromTray(String sessionId) => _openWorkspace(
    () => _sessions.activate(sessionId),
    fromTray: true,
    keepFullscreen: sessionId,
  );

  Future<void> _openQuickConnectFromTray() async {
    await _showFromTray();
    if (!mounted || _destroying) return;
    _openQuickConnect();
  }

  Future<void> _openSettingsFromTray() =>
      _openWorkspace(_openSettings, fromTray: true);

  Future<void> _openX11FromTray({String? startHostId}) => _openWorkspace(
    () async {
      if (startHostId == null) {
        Get.find<X11ForwardingController>().openCenter();
      } else {
        await connectX11Terminal(context, startHostId, checkDisplayFirst: true);
      }
    },
    fromTray: true,
  );

  Future<void> _openGlobalProxyCenter({String? gatewayId}) =>
      _openWorkspace(() {
        _sessions.openGlobalDynamicProxy();
      });

  Future<void> _openGlobalForwardCenter({String? hostId}) => _openWorkspace(() {
    _sessions.openGlobalPortForward();
  });

  Future<PortForwardTarget?> _resolveGlobalForwardTarget(Host service) async {
    if (_hiddenInTray) await _showFromTray();
    if (!mounted || _destroying) return null;
    final hosts = findOptional<HostController>();
    if (hosts == null) return null;
    final fresh = await hosts.findSaved(service.id) ?? service;
    if (!mounted || _destroying) return null;
    return prepareHostConnection(context, fresh, hosts);
  }

  Future<SshGateway?> _resolveGlobalProxyGatewayCredentials(
    Host endpoint,
  ) async {
    if (_hiddenInTray) await _showFromTray();
    if (!mounted || _destroying) return null;
    final gateways = findOptional<GatewayController>();
    if (gateways == null) return null;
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
    _exitPhase = _ExitPhase.cleaning;
    try {
      if (!await _prepareExit()) {
        _exitPhase = _ExitPhase.idle;
        return false;
      }
      await _saveWindowPlacement();
      if (findOptional<DaemonSyncService>() case final daemon?) {
        await daemon.shutdownDaemonForExit();
      }
      await beforeDestroy?.call();
      _exitPhase = _ExitPhase.confirmed;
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
      _exitPhase = _ExitPhase.idle;
      rethrow;
    }
  }

  Future<void> _saveWindowPlacement() async {
    if (defaultTargetPlatform != TargetPlatform.windows) return;
    final repository = findOptional<SettingsRepository>();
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
        // 最后查看的对话 ID 与加密正文分开写入，退出时也等偏好队列落盘。
        final saved = await agent.prepareForExit();
        final settings = Get.find<SettingsController>();
        if (settings.isAiMode) await settings.workspacePreferencesSaved;
        if (!saved) {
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
      if (!await _stopForExit(
        _ExitCleanup.projects,
        projects.stopForExit,
        '断开远端项目',
        '正在执行的项目请求可能被中断。',
      )) {
        return false;
      }
    }

    if (findOptional<GlobalPortForwardController>() case final forward?
        when forward.hasActiveOrCleaningUp) {
      if (!await _stopForExit(
        _ExitCleanup.forward,
        forward.shutdownForExit,
        '停止端口转发',
        '通过端口转发的连接会中断。',
      )) {
        return false;
      }
    }

    if (findOptional<X11ForwardingController>() case final x11?
        when x11.hasActiveDaemonTunnels || x11.hasPending) {
      if (!await _stopForExit(
        _ExitCleanup.x11,
        x11.stopAll,
        '停止 X11 转发',
        '通过 X11 转发的图形窗口将会关闭。',
      )) {
        return false;
      }
    }

    if (findOptional<GlobalDynamicProxyController>() case final globalProxy?
        when globalProxy.isActiveOrCleaningUp) {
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
      return _stopForExit(
        _ExitCleanup.tray,
        tray.disposeTray,
        '清理系统托盘',
        '系统托盘可能暂时保留一个无效的 PagaShell 图标。',
      );
    }
    return true;
  }

  Future<bool> _stopForExit(
    _ExitCleanup step,
    Future<void> Function() stop,
    String label,
    String consequence,
  ) async {
    final failure = await _runExitCleanup(step, stop);
    return failure == null ||
        await _confirmExit([_cleanupIssue(label, consequence, failure)]);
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
    if (_hiddenInTray || _windowMinimized) await _showFromTray(forExit: true);
    if (!mounted) return false;
    return await AppNavigation.dialog<bool>(
          confirmationDialog(
            title: (agentSave ? 'Agent 数据尚未保存' : '退出前有步骤未完成').tr,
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
            action: '仍然退出'.tr,
            actionKey: ValueKey(
              agentSave
                  ? 'agent-exit-without-saving'
                  : 'exit-with-incomplete-cleanup',
            ),
            destructive: true,
          ),
        ) ==
        true;
  }

  void _completeTransition([bool? fullscreen]) {
    final transition = _nativeTransition;
    if (transition != null &&
        (fullscreen == null || transition.target == fullscreen) &&
        !transition.done.isCompleted) {
      transition.done.complete();
    }
  }

  @override
  void onWindowEnterFullScreen() => _completeTransition(true);

  @override
  void onWindowLeaveFullScreen() {
    _completeTransition(false);
    if (mounted && _fullscreenId != null) setState(() => _fullscreenId = null);
  }

  @override
  void dispose() {
    if (_projects?.onReview == _reviewProject) _projects?.onReview = null;
    if (_forward case final globalForward?) {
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
    if (_proxy case final globalProxy?) {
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
      if (tray.onNoticeError == AppNotice.error) tray.onNoticeError = null;
    }
    if (_updates?.exitForUpdate == _exitForUpdate) {
      _updates?.exitForUpdate = null;
    }
    _windowChannel.setMethodCallHandler(null);
    FocusManager.instance.removeEarlyKeyEventHandler(_handleShortcut);
    _lifecycle.dispose();
    _monitoringVisible.dispose();
    _sessionChanges.dispose();
    unawaited(_desktopConnections.cancel());
    _window.removeListener(this);
    _completeTransition();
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

  bool _closeActiveTab({bool fromShortcut = false}) {
    if (!_workspaceVisible || !_canRunWorkspaceCommand) return false;
    final sessions = _sessions;
    final active = sessions.activeSession;
    if (active == null ||
        (fromShortcut && active.kind == SessionKind.remoteDesktop)) {
      return false;
    }
    final tab = sessions.tabForSession(active.id);
    if (tab == null) return false;
    if (fromShortcut && tab.layout is SessionSplit) {
      // 整个标签的关闭请求会展开所有窗格。这里只关闭选中的连接。
      unawaited(sessions.close(active.id));
    } else {
      unawaited(requestSessionTabClose(sessions, [tab.id]));
    }
    return true;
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
    _windowMinimized = false;
    if (_hiddenInTray) {
      _hiddenInTray = false;
      _tray?.setWindowHiddenInTray(false);
    }
    _updateMonitoringVisibility();
  }

  void _updateMonitoringVisibility() {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    _monitoringVisible.value =
        !_hiddenInTray &&
        !_windowMinimized &&
        lifecycle != AppLifecycleState.hidden &&
        lifecycle != AppLifecycleState.paused;
  }

  List<SessionTab> get _shortcutTabs => _workspaceScope?.isAiMode == true
      ? _sessions.connectionTabs
      : _sessions.tabs;

  void _cycleTab(int step) {
    final tabs = _shortcutTabs;
    if (tabs.isEmpty) return;
    final current = tabs.indexWhere((tab) => tab.id == _sessions.activeTabId);
    final index = current < 0
        ? (step > 0 ? 0 : tabs.length - 1)
        : (current + step) % tabs.length;
    _sessions.activateTab(tabs[index].id);
  }

  void _selectTabAt(int index) {
    final tabs = _shortcutTabs;
    if (index < tabs.length) _sessions.activateTab(tabs[index].id);
  }

  Future<void> _showSidebar({String? locateId, bool gateway = false}) async {
    final sidebarContext = _sidebar.currentContext;
    if (sidebarContext == null || (locateId != null && _fullscreenId != null)) {
      return;
    }
    final scope = AgentSidebarScope.read(sidebarContext);
    try {
      if (scope != null && (scope.isAiMode || scope.sidebarHiddenForSpace)) {
        await scope.showSidebar();
      } else {
        await Get.find<SettingsController>().setSidebarVisible(true);
      }
      if (!mounted) return;
      if (locateId != null) {
        await _sidebar.currentState?.locateHost(locateId, gateway: gateway);
        return;
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_canRunWorkspaceCommand) _sidebar.currentState?.focusSearch();
      });
      WidgetsBinding.instance.ensureVisualUpdate();
    } on Object {
      if (mounted) {
        AppNotice.error(locateId == null ? '保存失败，请重试' : '无法在侧栏中定位该服务');
      }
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
    final command = shortcutBindingsOf(context)
        .match(event, ShortcutScope.terminal, includeWorkspace: true);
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
        case AppShortcut.closePaneOrTab:
          if (!_closeActiveTab(fromShortcut: true)) {
            return KeyEventResult.ignored;
          }
        case AppShortcut.sidebarSearch:
          unawaited(_showSidebar());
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
        if (!_workspaceVisible ||
            id == null ||
            !_isDesktopReady(id) ||
            !shortcutBindingsOf(context)
                .accepts(AppShortcut.desktopFullscreen, event)) {
          return KeyEventResult.ignored;
        }
        unawaited(
          _changeFullscreen(enterId: _fullscreenId == null ? id : null),
        );
        return KeyEventResult.handled;
      },
      child: RdpFullscreenScope(
        sessionId: _fullscreenId,
        busy: _fullscreenBusy,
        enter: (id) => _changeFullscreen(enterId: id),
        exit: _changeFullscreen,
        closeTab: (id) => _changeFullscreen(closeSessionId: id),
        child: shadcn.Scaffold(
          backgroundColor: AppTheme.shellBackground(context),
          child: ValueListenableBuilder<bool>(
            valueListenable: _monitoringVisible,
            builder: (context, visible, child) =>
                TickerMode(enabled: visible, child: child!),
            child: WorkspaceVisibility(
              notifier: _monitoringVisible,
              child: AgentWorkspace(
                sidebar: _SidebarPanel(sidebarKey: _sidebar),
                onShowStatus: (id) =>
                    _workspace.currentState?.showServerStatus(id),
                child: Workspace(
                  key: _workspace,
                  onLocateService: (id, gateway) =>
                      _showSidebar(locateId: id, gateway: gateway),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class const _SidebarPanel({
  required final GlobalKey<SidebarStateView> sidebarKey,
}) extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    if (AgentSidebarScope.maybeOf(context)?.isAiMode ?? false) {
      return Sidebar(key: sidebarKey);
    }
    final isMac = shadcn.Theme.of(context).platform == TargetPlatform.macOS;
    return ColoredBox(
      color: AppTheme.shellSidebar(context),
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
