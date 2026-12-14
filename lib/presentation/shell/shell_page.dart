import 'dart:async';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:pagashell/terminal/paga_terminal.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/ai/agent_controller.dart';
import '../../application/forward/global_port_forward_controller.dart';
import '../../application/gateways/gateway_controller.dart';
import '../../application/hosts/host_controller.dart';
import '../../application/mcp/mcp_server_controller.dart';
import '../../application/proxy/global_dynamic_proxy_controller.dart';
import '../../application/session/session.dart';
import '../../application/session/session_controller.dart';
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
import '../components/app_dialog.dart';
import '../hosts/host_edit_dialog.dart';
import '../navigation/app_navigation.dart';
import '../navigation/app_notice.dart';
import '../rdp/rdp_fullscreen_scope.dart';
import '../settings/app_update_section.dart';
import '../settings/settings_page.dart';
import '../settings/shortcut_bindings.dart';
import '../theme/app_theme.dart';
import 'agent_sidebar_scope.dart';
import 'command_palette.dart';
import 'connect_flow.dart';
import 'session_close_confirmation.dart';
import 'widgets/sidebar.dart';
import 'widgets/window_controls.dart';
import 'widgets/workspace.dart';
import 'workspace_visibility.dart';

enum _ExitCleanup { agent, mcp, forward, tray }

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
  final _sidebarAnimating = ValueNotifier(false);
  bool _windowMinimized = false;
  bool _hiddenInTray = false;
  bool _hidingToTray = false;
  AppLifecycleState? _lifecycleState;
  final _exitCleanups = <_ExitCleanup, Future<void>>{};
  bool _allowExit = false;
  bool _destroying = false;
  bool _trayDisposing = false;
  SystemTrayController? _tray;
  GlobalDynamicProxyController? _globalProxy;
  GlobalPortForwardController? _globalForward;
  AppUpdateController? _updates;
  late final Future<bool> Function(Future<void> Function()) _updateExit;
  final _shortcutKeys = <PhysicalKeyboardKey>{};
  final _sidebar = GlobalKey<SidebarStateView>();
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
    if (Get.isRegistered<SystemTrayController>()) {
      final tray = _tray = Get.find<SystemTrayController>();
      tray.onShowWindow = _showFromTray;
      tray.onHideWindow = _hideToTray;
      tray.onOpenQuickConnect = _openQuickConnectFromTray;
      tray.onOpenSettings = _openSettingsFromTray;
      tray.onFocusSession = _focusSessionFromTray;
      tray.onQuitRequested = _exitApplication;
      tray.onNoticeSuccess = AppNotice.success;
      tray.onNoticeError = AppNotice.error;
      tray.setWindowHiddenInTray(false);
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
    if (_destroying) return;
    if (_shouldMinimizeToTrayOnClose()) {
      unawaited(_hideToTray());
    } else {
      unawaited(_exitApplication());
    }
  }

  bool _shouldMinimizeToTrayOnClose() =>
      !_trayDisposing &&
      Get.isRegistered<SettingsController>() &&
      Get.find<SettingsController>().minimizeToTrayOnClose.value;

  Future<void> _hideToTray() async {
    if (_destroying || _trayDisposing || _hiddenInTray || _hidingToTray) return;
    _hidingToTray = true;
    try {
      if (_fullscreenId != null) {
        await _exitFullscreen();
      } else if (await _window.isFullScreen()) {
        await _setNativeFullscreen(false);
      }
      if (!mounted || _destroying) return;
      _shortcutKeys.clear();
      _hiddenInTray = true;
      _updateMonitoringVisibility();
      _tray?.setWindowHiddenInTray(true);
      await _window.hide();
    } on Object {
      if (mounted && !_destroying) {
        _hiddenInTray = false;
        _updateMonitoringVisibility();
        _tray?.setWindowHiddenInTray(false);
      }
    } finally {
      _hidingToTray = false;
    }
  }

  Future<void> _showFromTray() async {
    if (_destroying) return;
    _hiddenInTray = false;
    _windowMinimized = false;
    _updateMonitoringVisibility();
    _tray?.setWindowHiddenInTray(false);
    await _window.show();
  }

  void _onWindowReopenedFromNative() {
    if (_destroying) return;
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
    _destroying = true;
    try {
      if (!await _prepareExit()) return false;
      await _saveWindowPlacement();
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
    _sidebarAnimating.dispose();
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
    final bindings = shortcutBindingsOf(context);
    for (final command in AppShortcut.values) {
      if (command.scope != ShortcutScope.workspace &&
          !(command == AppShortcut.closeSettings &&
              _sessions.activeSessionId.value ==
                  SessionController.settingsSessionId)) {
        continue;
      }
      if (!bindings.accepts(command, event)) continue;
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
          if (!_sessions.canOpenLocalTerminal()) continue;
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
          continue;
      }
      _shortcutKeys.add(event.physicalKey);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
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
            sidebar: _AnimatedSidebar(
              sidebarKey: _sidebar,
              animating: _sidebarAnimating,
            ),
            child: WorkspaceVisibility(
              notifier: _monitoringVisible,
              child: ValueListenableBuilder<bool>(
                valueListenable: _sidebarAnimating,
                builder: (_, animating, child) => TerminalResizeSuspension(
                  suspended: animating,
                  child: child!,
                ),
                child: Workspace(onLocateService: _locateService),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 保持树的挂载和原宽度，只动画可见区域，避免文本在收起过程中反复换行。
class _AnimatedSidebar extends StatefulWidget {
  const _AnimatedSidebar({required this.sidebarKey, required this.animating});
  final GlobalKey<SidebarStateView> sidebarKey;
  final ValueNotifier<bool> animating;

  @override
  State<_AnimatedSidebar> createState() => _AnimatedSidebarState();
}

class _AnimatedSidebarState extends State<_AnimatedSidebar>
    with SingleTickerProviderStateMixin {
  late final AnimationController _expansion;
  Worker? _sidebarWorker;
  bool _initialized = false;
  bool _target = true;
  bool _hiddenForSpace = false;
  bool _disableAnimations = false;
  bool _scheduledPublish = false;
  bool _syncingLifecycle = false;

  SettingsController get _settings => Get.find<SettingsController>();

  @override
  void initState() {
    super.initState();
    _expansion = AnimationController(
      vsync: this,
      duration: AppTheme.sidebarTransitionDuration,
    )..addStatusListener(_onStatusChanged);
    _sidebarWorker = ever(_settings.sidebarVisible, (_) => _syncAnimation());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _hiddenForSpace =
        AgentSidebarScope.maybeOf(context)?.sidebarHiddenForSpace ?? false;
    _disableAnimations = MediaQuery.disableAnimationsOf(context);
    _syncAnimation(fromLifecycle: true);
  }

  @override
  void dispose() {
    _sidebarWorker?.dispose();
    _expansion.dispose();
    super.dispose();
  }

  void _onStatusChanged(AnimationStatus _) {
    _publishAnimating(fromLifecycle: _syncingLifecycle);
  }

  void _syncAnimation({bool fromLifecycle = false}) {
    final visible = _settings.sidebarVisible.value && !_hiddenForSpace;
    final duration = _disableAnimations
        ? Duration.zero
        : AppTheme.sidebarTransitionDuration;
    _expansion.duration = duration;
    _syncingLifecycle = fromLifecycle;
    try {
      if (!_initialized || duration == Duration.zero) {
        _initialized = true;
        _target = visible;
        _expansion.value = visible ? 1 : 0;
      } else if (_target != visible) {
        _target = visible;
        _expansion.animateTo(visible ? 1 : 0);
      }
    } finally {
      _syncingLifecycle = false;
    }
    _publishAnimating(fromLifecycle: fromLifecycle);
  }

  void _publishAnimating({bool fromLifecycle = false}) {
    final animating = _expansion.isAnimating;
    if (widget.animating.value == animating) return;
    if (fromLifecycle) {
      if (_scheduledPublish) return;
      _scheduledPublish = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _scheduledPublish = false;
        if (mounted) widget.animating.value = _expansion.isAnimating;
      });
    } else {
      widget.animating.value = animating;
    }
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _expansion,
    builder: (context, child) {
      final value = Curves.easeInOutCubic.transform(_expansion.value);
      final visible = _target;
      return IgnorePointer(
        ignoring: !visible,
        child: ExcludeSemantics(
          excluding: !visible,
          child: ExcludeFocus(
            excluding: !visible,
            child: ClipRect(
              key: const ValueKey('sidebar-viewport'),
              child: Align(
                alignment: Alignment.centerLeft,
                widthFactor: value,
                child: child,
              ),
            ),
          ),
        ),
      );
    },
    child: _SidebarPanel(sidebarKey: widget.sidebarKey),
  );
}

class _SidebarPanel extends StatefulWidget {
  const _SidebarPanel({required this.sidebarKey});
  final GlobalKey<SidebarStateView> sidebarKey;

  @override
  State<_SidebarPanel> createState() => _SidebarPanelState();
}

class _SidebarPanelState extends State<_SidebarPanel> {
  double? _dragWidth;

  @override
  Widget build(BuildContext context) {
    final isMac = shadcn.Theme.of(context).platform == TargetPlatform.macOS;
    final settings = Get.find<SettingsController>();
    return Obx(() {
      final width = (_dragWidth ?? settings.sidebarWidth.value).clamp(
        AppTheme.sidebarMinWidth,
        AppTheme.sidebarMaxWidth,
      );
      return SizedBox(
        width: width,
        child: Stack(
          fit: StackFit.expand,
          children: [
            ColoredBox(
              color: AppTheme.sidebar(context),
              child: Column(
                children: [
                  SizedBox(
                    height: AppTheme.windowHeaderHeight,
                    child: Row(
                      children: [
                        if (isMac)
                          const SizedBox(
                            width: AppTheme.macWindowControlsWidth,
                          ),
                        const Expanded(child: WindowDragArea()),
                      ],
                    ),
                  ),
                  Expanded(child: Sidebar(key: widget.sidebarKey)),
                ],
              ),
            ),
            Positioned(
              top: AppTheme.windowHeaderHeight,
              right: 0,
              bottom: 0,
              width: AppTheme.sidebarResizeWidth,
              child: MouseRegion(
                cursor: SystemMouseCursors.resizeColumn,
                child: GestureDetector(
                  key: const ValueKey('sidebar-resize-handle'),
                  behavior: HitTestBehavior.opaque,
                  onHorizontalDragUpdate: (details) {
                    final next = (width + details.delta.dx).clamp(
                      AppTheme.sidebarMinWidth,
                      AppTheme.sidebarMaxWidth,
                    );
                    setState(() => _dragWidth = next);
                    settings.sidebarWidth.value = next;
                  },
                  onHorizontalDragEnd: (_) {
                    final saved = _dragWidth;
                    setState(() => _dragWidth = null);
                    if (saved != null) {
                      unawaited(
                        settings.setSidebarWidth(saved).catchError((Object _) {
                          if (context.mounted) {
                            AppNotice.error('保存失败，请重试'.tr);
                          }
                        }),
                      );
                    }
                  },
                  onHorizontalDragCancel: () => setState(() {
                    _dragWidth = null;
                    settings.sidebarWidth.value =
                        settings.sidebarState.value.width;
                  }),
                ),
              ),
            ),
          ],
        ),
      );
    });
  }
}
