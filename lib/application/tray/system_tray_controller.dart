import 'dart:async';

import 'package:get/get.dart';

import '../../domain/entities/forward_port.dart';
import '../../domain/entities/host.dart';
import '../../domain/entities/proxy_config.dart';
import '../../domain/proxy/proxy_tun.dart';
import '../../domain/proxy/system_proxy.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../../domain/ssh/x11_forwarding.dart';
import '../../domain/tray/system_tray.dart';
import '../../src/serial_queue.dart';
import '../forward/global_port_forward_controller.dart';
import '../forward/x11_forwarding_controller.dart';
import '../proxy/global_dynamic_proxy_controller.dart';
import '../session/session.dart';
import '../session/session_controller.dart';
import '../settings/settings_controller.dart';

enum BackgroundService { dynamicProxy, portForward, x11 }

/// 桌面系统托盘状态与右键菜单控制器。
///
/// 汇总端口转发、X11 转发、动态代理与活动会话状态，驱动托盘提示和上下文菜单，
/// 并将菜单交互分派到对应业务控制器或主窗口壳层回调。
class SystemTrayController({
  required final SystemTray _tray,
  required final SettingsController _settings,
  required final SessionController _sessions,
  final GlobalDynamicProxyController? _globalProxy,
  final GlobalPortForwardController? _globalForward,
  final X11ForwardingController? _x11,
}) extends GetxController {
  static const actionShowWindow = 'window.show';
  static const actionHideWindow = 'window.hide';
  static const actionStopAllForwards = 'forward.stopAll';
  static const actionGlobalForwardOpenCenter = 'forward.global.openCenter';
  static const globalForwardServicePrefix = 'forward.global.service:';
  static const actionOpenX11Center = 'x11.openCenter';
  static const actionStopAllX11 = 'x11.stopAll';
  static const x11StartPrefix = 'x11.start:';
  static const x11StopPrefix = 'x11.stop:';
  static const actionStopAllProxies = 'proxy.stopAll';
  static const actionGlobalProxyToggle = 'proxy.global.toggle';
  static const actionGlobalProxyOpenCenter = 'proxy.global.openCenter';
  static const actionGlobalProxyToggleSystemProxy =
      'proxy.global.toggleSystemProxy';
  static const actionGlobalProxyToggleTun = 'proxy.global.toggleTun';
  static const globalProxyGatewayPrefix = 'proxy.global.gateway:';
  static const actionQuickConnect = 'action.quickConnect';
  static const actionSettings = 'action.settings';
  static const actionToggleMinimizeToTray = 'setting.minimizeToTray';
  static const actionQuit = 'app.quit';
  static const sessionFocusPrefix = 'session.focus:';

  static const _maxListedServiceSessions = 10;
  static const _maxListedInteractiveSessions = 12;

  final windowHiddenInTray = false.obs;

  Future<void> Function()? onShowWindow;
  Future<void> Function()? onHideWindow;
  Future<void> Function()? onOpenQuickConnect;
  Future<void> Function()? onOpenSettings;
  Future<void> Function({String? startHostId})? onOpenX11;
  Future<void> Function(String sessionId)? onFocusSession;
  Future<void> Function()? onQuitRequested;
  void Function(String message)? onNoticeError;

  final _workers = <Worker>[];
  Future<void>? _startup;
  final _syncQueue = SerialQueue();
  bool _syncScheduled = false;
  bool _disposed = false;
  bool _initialized = false;

  @override
  void onInit() {
    super.onInit();
    _tray.setEventHandler(
      onIconActivated: _handleIconActivated,
      onMenuItemSelected: _handleMenuItemSelected,
    );
    if (_tray is! ExternallyManagedTray) _watchMenu();
    _startup = _start();
    unawaited(_startup);
  }

  void _watchMenu() {
    final observables = <RxInterface<Object?>>[
      windowHiddenInTray,
      _settings.minimizeToTrayOnClose,
      _settings.savingMinimizeToTrayOnClose,
      _settings.languageCode,
      _settings.isLoaded,
      _sessions.sessions,
      if (_globalProxy case final globalProxy?) ...[
        globalProxy.phase,
        globalProxy.config,
        globalProxy.systemProxyPhase,
        globalProxy.tunPhase,
        globalProxy.tunInstallation,
        globalProxy.tunInstallationAction,
        globalProxy.gatewaysVersion,
      ],
      if (_globalForward case final globalForward?) ...[
        globalForward.config,
        globalForward.serviceRuntimes,
        globalForward.servicesVersion,
      ],
    ];
    _workers.add(everAll(observables, (_) => refreshMenu()));
    if (_x11 case final x11?) _workers.add(x11.watchServices(refreshMenu));
  }

  Future<void> _start() async {
    if (_disposed) return;
    await _tray.initialize();
    if (_disposed || _tray is ExternallyManagedTray) return;
    _initialized = true;
    await _syncNow();
  }

  /// 立即排队刷新托盘提示与菜单（如语言切换完成后调用）。
  void refreshMenu() {
    if (_disposed || _syncScheduled || _tray is ExternallyManagedTray) return;
    _syncScheduled = true;
    scheduleMicrotask(() {
      _syncScheduled = false;
      if (_disposed || !_initialized) return;
      unawaited(_syncNow());
    });
  }

  /// 同步主窗口是否隐藏于后台托盘的状态。
  void setWindowHiddenInTray(bool hidden) {
    if (_disposed) return;
    if (windowHiddenInTray.value != hidden) {
      windowHiddenInTray.value = hidden;
    }
    unawaited(_tray.setBackgroundMode(hidden));
    refreshMenu();
  }

  /// 应用退出前清理原生托盘图标，避免残留无效图标。
  Future<void> disposeTray() async {
    if (_disposed) return;
    _disposed = true;
    for (final worker in _workers) {
      worker.dispose();
    }
    _workers.clear();
    if (_startup case final startup?) {
      await startup;
    }
    await _syncQueue.done;
    await _tray.setBackgroundMode(false);
    await _tray.dispose();
  }

  @override
  void onClose() {
    unawaited(disposeTray());
    super.onClose();
  }

  Future<void> _syncNow() => _syncQueue.run(() async {
    if (!_disposed) await _tray.update(buildTrayState());
  });

  /// 关闭窗口提示和托盘绿点共用实时状态，打开工具页或正在连接不算运行中。
  Set<BackgroundService> get runningServices =>
      _runningServices(_globalForward?.summary);

  Set<BackgroundService> _runningServices(PortForwardSummary? forwards) {
    final services = <BackgroundService>{
      if (_globalProxy?.isRunning == true) BackgroundService.dynamicProxy,
      if ((forwards?.running ?? 0) > 0) BackgroundService.portForward,
      if (_x11?.daemonRuntimes.values.any((rt) => rt.isForwarding) == true)
        BackgroundService.x11,
    };
    for (final session in _sessions.sessions) {
      if (session.phase != SessionPhase.ready) continue;
      if (session.kind == SessionKind.dynamicProxy) {
        services.add(BackgroundService.dynamicProxy);
      } else if (session.kind == SessionKind.portForward) {
        services.add(BackgroundService.portForward);
      } else if (session.isX11Forwarding) {
        services.add(BackgroundService.x11);
      }
    }
    return services;
  }

  /// 根据当前语言、后台服务及会话状态构建不可变托盘快照。
  SystemTrayState buildTrayState() {
    final allSessions = _sessions.sessions;
    final activeProxies = [
      for (final session in allSessions)
        if (session.kind == SessionKind.dynamicProxy &&
            (session.phase.isAlive || _sessions.proxyNeedsCleanup(session.id)))
          session,
    ];
    final interactiveSessions = [
      for (final session in allSessions)
        if (session.kind != SessionKind.portForward &&
            session.kind != SessionKind.dynamicProxy &&
            session.kind != SessionKind.publicKeyDeploy &&
            !session.kind.isToolPage &&
            session.phase.isAlive)
          session,
    ];

    final globalProxy = _globalProxy;
    final useGlobalProxy = globalProxy != null && activeProxies.isEmpty;
    final globalProxyRunning = useGlobalProxy && globalProxy.isRunning;
    final proxyCounts = globalProxyRunning ? globalProxy.gatewayCounts : null;

    final globalForward = _globalForward;
    final forwards = globalForward?.summary;
    final globalForwardRunning = forwards != null && forwards.running > 0;
    final x11Count = allSessions.where((s) => s.isX11Forwarding).length;

    final tooltipParts = <String>[
      if (globalForwardRunning)
        '端口转发 · @count 服务'.trParams({'count': '${forwards.running}'}),
      if (x11Count > 0) 'X11 转发 · @count 服务'.trParams({'count': '$x11Count'}),
      if (proxyCounts != null)
        proxyCounts.connected > 0
            ? '动态代理 · @count 网关'.trParams({'count': '${proxyCounts.connected}'})
            : '动态代理'.tr
      else if (activeProxies.isNotEmpty)
        '动态代理 @count'.trParams({'count': '${activeProxies.length}'}),
      if (interactiveSessions.isNotEmpty)
        '会话 @count'.trParams({'count': '${interactiveSessions.length}'}),
    ];
    final tooltip = tooltipParts.isNotEmpty
        ? 'PagaShell · ${tooltipParts.join(' · ')}'
        : windowHiddenInTray.value
        ? 'PagaShell · @status'.trParams({'status': '后台运行中'.tr})
        : 'PagaShell';

    final items = <SystemTrayMenuItem>[
      if (windowHiddenInTray.value)
        SystemTrayMenuItem.action(
          id: actionShowWindow,
          label: '显示 PagaShell'.tr,
        )
      else
        SystemTrayMenuItem.action(id: actionHideWindow, label: '隐藏到托盘'.tr),
      const SystemTrayMenuItem.separator(),
      if (globalForward != null && forwards != null)
        _buildGlobalForwardMenuItem(globalForward, forwards)
      else
        SystemTrayMenuItem.info('端口转发：未运行'.tr),
      if (_x11 case final x11?) _buildX11MenuItem(x11, x11Count),
      if (useGlobalProxy)
        _buildGlobalProxyMenuItem(globalProxy, proxyCounts)
      else
        _buildProxyMenuItem(activeProxies),
      if (interactiveSessions.isNotEmpty)
        _buildInteractiveSessionsMenuItem(interactiveSessions),
      const SystemTrayMenuItem.separator(),
      SystemTrayMenuItem.action(id: actionQuickConnect, label: '快速连接…'.tr),
      SystemTrayMenuItem.action(id: actionSettings, label: '设置…'.tr),
      SystemTrayMenuItem.checkbox(
        id: actionToggleMinimizeToTray,
        label: '关闭时最小化到托盘'.tr,
        checked: _settings.minimizeToTrayOnClose.value,
        enabled: !_settings.savingMinimizeToTrayOnClose.value,
      ),
      const SystemTrayMenuItem.separator(),
      SystemTrayMenuItem.action(id: actionQuit, label: '退出 PagaShell'.tr),
    ];

    return SystemTrayState(
      tooltip: tooltip,
      items: List.unmodifiable(items),
      hasActiveServices: _runningServices(forwards).isNotEmpty,
    );
  }

  Iterable<SystemTrayMenuItem> _listedItems<T>(
    List<T> entries,
    SystemTrayMenuItem Function(T) item, {
    int limit = _maxListedServiceSessions,
  }) sync* {
    final overflow = entries.length - limit;
    for (final entry in entries.take(limit)) {
      yield item(entry);
    }
    if (overflow > 0) {
      yield SystemTrayMenuItem.info(
        '还有 @count 项…'.trParams({'count': '$overflow'}),
      );
    }
  }

  SystemTrayMenuItem _buildGlobalForwardMenuItem(
    GlobalPortForwardController global,
    PortForwardSummary summary,
  ) {
    final services = global.configuredServices;
    final runningCount = summary.running;
    final busyCount = summary.busy;
    final activeCount = runningCount + busyCount;
    final header = runningCount > 0
        ? '端口转发（运行中 · @count 服务）'.trParams({'count': '$runningCount'})
        : busyCount > 0
        ? '端口转发（连接中）'.tr
        : '端口转发（未运行）'.tr;
    return SystemTrayMenuItem.submenu(
      label: header,
      children: [
        ..._listedItems(services, (service) {
          final (:host, :entry) = service;
          final runtime = global.runtimeOf(host.id);
          final ports = _summarizeForwardPorts(entry.ports);
          final base = ports == null ? host.name : '${host.name} ($ports)';
          final suffix = switch (runtime.phase) {
            PortForwardServicePhase.connecting => '连接中'.tr,
            PortForwardServicePhase.stopping => '停止中'.tr,
            PortForwardServicePhase.failed => '失败'.tr,
            PortForwardServicePhase.ready when runtime.hasPortLevelError =>
              '异常'.tr,
            _ => null,
          };
          return SystemTrayMenuItem.checkbox(
            id: '$globalForwardServicePrefix${host.id}',
            label: suffix == null ? base : '$base · $suffix',
            checked: runtime.phase == PortForwardServicePhase.ready,
            enabled: runtime.phase != PortForwardServicePhase.stopping,
          );
        }),
        if (services.isNotEmpty) const SystemTrayMenuItem.separator(),
        if (activeCount > 0)
          SystemTrayMenuItem.action(
            id: actionStopAllForwards,
            label: (activeCount == 1 ? '停止此端口转发' : '停止全部端口转发').tr,
          ),
        SystemTrayMenuItem.action(
          id: actionGlobalForwardOpenCenter,
          label: '打开端口转发…'.tr,
        ),
      ],
    );
  }

  SystemTrayMenuItem _buildX11MenuItem(X11ForwardingController x11, int count) {
    final services = x11.orderedServices;
    final terminals = x11.terminals;
    final busy =
        x11.hasPending ||
        terminals.values.any((s) => s.x11Active && !s.isX11Forwarding);
    final interrupted = terminals.values.any(
      (s) => s.isX11Forwarding && s.x11Status == X11Status.interrupted,
    );
    final header = switch (count) {
      > 0 when !interrupted => 'X11 转发（运行中 · @count 服务）'.trParams({
        'count': '$count',
      }),
      0 when busy => 'X11 转发（连接中）'.tr,
      _ when terminals.isNotEmpty => 'X11 转发（连接异常）'.tr,
      _ => 'X11 转发（未运行）'.tr,
    };
    return SystemTrayMenuItem.submenu(
      label: header,
      children: [
        ..._listedItems(
          services,
          (host) => _x11ServiceItem(
            host,
            terminals[host.id],
            x11.isPreparing(host.id),
          ),
        ),
        if (services.isNotEmpty) const SystemTrayMenuItem.separator(),
        if (count > 0 || busy)
          SystemTrayMenuItem.action(
            id: actionStopAllX11,
            label: '停止全部 X11 转发'.tr,
          ),
        SystemTrayMenuItem.action(
          id: actionOpenX11Center,
          label: '打开 X11 转发…'.tr,
        ),
      ],
    );
  }

  SystemTrayMenuItem _x11ServiceItem(
    Host host,
    Session? session,
    bool preparing,
  ) {
    final suffix = switch (session?.x11Status) {
      _ when preparing => '连接中'.tr,
      _ when session?.phase == SessionPhase.failed => '失败'.tr,
      X11Status.requesting => '连接中'.tr,
      X11Status.interrupted => '本机连接中断'.tr,
      null || X11Status.ready => null,
      _ => '失败'.tr,
    };
    // 原生菜单展开时可能暂缓刷新。停止只针对原终端，过期的停止事件绝不能变成启动。
    return SystemTrayMenuItem.checkbox(
      id: session != null && session.x11Active
          ? '$x11StopPrefix${session.id}'
          : '$x11StartPrefix${host.id}',
      label: suffix == null ? host.name : '${host.name} · $suffix',
      checked: session?.isX11Forwarding == true,
      enabled: !preparing,
    );
  }

  SystemTrayMenuItem _buildGlobalProxyMenuItem(
    GlobalDynamicProxyController global,
    GatewayCounts? counts,
  ) {
    final cfg = global.config.value;
    final phase = global.phase.value;
    final needsRestore = global.needsRestoreCleanup;
    final installed =
        global.tunInstallation.value == ProxyTunInstallation.installed;
    final gateways = global.configuredGateways;
    final ports = [
      if (cfg.httpEnabled) 'HTTP :${cfg.httpPort}',
      if (cfg.socks5Enabled) 'SOCKS5 :${cfg.socks5Port}',
    ].join(' · ');
    final (header, statusLine, toggleLabel) = switch (phase) {
      _ when needsRestore => (
        '动态代理（待恢复）'.tr,
        '状态：系统代理或虚拟网卡待恢复'.tr,
        '重试停止动态代理'.tr,
      ),
      GlobalProxyPhase.starting => ('动态代理（启动中）'.tr, '状态：正在启动…'.tr, '取消启动'.tr),
      GlobalProxyPhase.stopping => ('动态代理（停止中）'.tr, '状态：正在停止…'.tr, '正在停止…'.tr),
      GlobalProxyPhase.stopped => ('动态代理（未运行）'.tr, '状态：未运行'.tr, '启动动态代理'.tr),
      GlobalProxyPhase.running => (
        counts!.failed > 0
            ? '动态代理（运行中 · @count 异常）'.trParams({'count': '${counts.failed}'})
            : counts.connected > 0
            ? '动态代理（运行中 · @count 网关）'.trParams({'count': '${counts.connected}'})
            : '动态代理（运行中）'.tr,
        ports.isEmpty ? '状态：运行中'.tr : '${'状态：运行中'.tr}（$ports）',
        '停止动态代理'.tr,
      ),
    };

    return SystemTrayMenuItem.submenu(
      label: header,
      children: [
        SystemTrayMenuItem.info(statusLine),
        const SystemTrayMenuItem.separator(),
        SystemTrayMenuItem.checkbox(
          id: actionGlobalProxyToggleSystemProxy,
          label: _globalSystemProxyTrayLabel(global),
          checked: cfg.autoSystemProxy,
          enabled:
              global.hasSystemProxySupport &&
              !global.systemProxyBusy &&
              !global.isBusy,
        ),
        SystemTrayMenuItem.checkbox(
          id: actionGlobalProxyToggleTun,
          label: _globalTunTrayLabel(global, installed: installed),
          checked: cfg.tunEnabled,
          enabled:
              global.hasTunSupport &&
              !global.tunBusy &&
              !global.isBusy &&
              (cfg.tunEnabled || (installed && cfg.httpEnabled)),
        ),
        if (gateways.isNotEmpty) ...[
          const SystemTrayMenuItem.separator(),
          ..._listedItems(
            gateways,
            (gateway) => _gatewayMenuItem(
              global,
              gateway.host,
              checked: cfg.mode == ProxyMode.global
                  ? cfg.globalGatewayId == gateway.host.id
                  : gateway.entry.enabled,
            ),
          ),
        ],
        const SystemTrayMenuItem.separator(),
        SystemTrayMenuItem.action(
          id: actionGlobalProxyOpenCenter,
          label: '打开动态代理…'.tr,
        ),
        SystemTrayMenuItem.action(
          id: actionGlobalProxyToggle,
          label: toggleLabel,
          enabled: phase != GlobalProxyPhase.stopping,
        ),
      ],
    );
  }

  String _globalSystemProxyTrayLabel(GlobalDynamicProxyController global) =>
      switch (global.systemProxyPhase.value) {
        GlobalTakeoverPhase.active => '系统代理：已启用'.tr,
        GlobalTakeoverPhase.enabling => '系统代理：启用中'.tr,
        GlobalTakeoverPhase.disabling => '系统代理：关闭中'.tr,
        GlobalTakeoverPhase.restoreFailed => '系统代理：恢复失败'.tr,
        GlobalTakeoverPhase.off => global.isRunning ? '系统代理：未启用'.tr : '系统代理'.tr,
      };

  String _globalTunTrayLabel(
    GlobalDynamicProxyController global, {
    required bool installed,
  }) => switch (global.tunPhase.value) {
    GlobalTakeoverPhase.active => '虚拟网卡模式：已启用'.tr,
    GlobalTakeoverPhase.enabling => '虚拟网卡模式：启用中'.tr,
    GlobalTakeoverPhase.disabling => '虚拟网卡模式：关闭中'.tr,
    GlobalTakeoverPhase.restoreFailed => '虚拟网卡模式：恢复失败'.tr,
    GlobalTakeoverPhase.off =>
      !installed
          ? '虚拟网卡模式：未安装'.tr
          : global.isRunning
          ? '虚拟网卡模式：未启用'.tr
          : '虚拟网卡模式'.tr,
  };

  SystemTrayMenuItem _gatewayMenuItem(
    GlobalDynamicProxyController global,
    Host host, {
    required bool checked,
  }) {
    final runtime = global.runtimeOf(host.id, includeTrafficUpdates: false);
    final status = !global.isRunning || !checked
        ? null
        : switch (runtime.phase) {
            ProxyGatewayPhase.connected => '已连接'.tr,
            ProxyGatewayPhase.failed => '已断开'.tr,
            ProxyGatewayPhase.connecting ||
            ProxyGatewayPhase.hostKeyPending ||
            ProxyGatewayPhase.authenticating => '连接中'.tr,
            ProxyGatewayPhase.idle => null,
          };
    return SystemTrayMenuItem.checkbox(
      id: '$globalProxyGatewayPrefix${host.id}',
      label: status == null ? host.name : '${host.name} · $status',
      checked: checked,
      enabled: !global.isBusy && !runtime.isBusy,
    );
  }

  SystemTrayMenuItem _buildProxyMenuItem(List<Session> activeProxies) {
    if (activeProxies.isEmpty) {
      return SystemTrayMenuItem.info('动态代理：未运行'.tr);
    }
    final canStop = activeProxies.any((s) => s.phase != SessionPhase.stopping);
    final systemProxyStatus = _proxyFeatureStatus(
      activeProxies,
      (config) => config.autoSystemProxy,
      enabledLabel: '系统代理：已启用',
      enablingLabel: '系统代理：启用中',
      disabledLabel: '系统代理：未启用',
    );
    final tunStatus = _proxyFeatureStatus(
      activeProxies,
      (config) => config.usesTun,
      enabledLabel: '虚拟网卡模式：已启用',
      enablingLabel: '虚拟网卡模式：启用中',
      disabledLabel: '虚拟网卡模式：未启用',
    );
    return SystemTrayMenuItem.submenu(
      label: '动态代理（@count 运行中）'.trParams({'count': '${activeProxies.length}'}),
      children: [
        ..._listedItems(
          activeProxies,
          (session) => SystemTrayMenuItem.action(
            id: '$sessionFocusPrefix${session.id}',
            label: _formatProxySessionLabel(session),
          ),
        ),
        const SystemTrayMenuItem.separator(),
        SystemTrayMenuItem.info(systemProxyStatus),
        SystemTrayMenuItem.info(tunStatus),
        const SystemTrayMenuItem.separator(),
        SystemTrayMenuItem.action(
          id: actionStopAllProxies,
          label: (activeProxies.length == 1 ? '停止此动态代理' : '停止全部动态代理').tr,
          enabled: canStop,
        ),
      ],
    );
  }

  String _proxyFeatureStatus(
    List<Session> activeProxies,
    bool Function(ProxyConfig config) enabledInConfig, {
    required String enabledLabel,
    required String enablingLabel,
    required String disabledLabel,
  }) {
    var enabled = false;
    for (final session in activeProxies) {
      if (!enabledInConfig(session.host.proxyConfig)) continue;
      if (session.phase == SessionPhase.ready ||
          session.phase == SessionPhase.stopping ||
          _sessions.proxyNeedsCleanup(session.id)) {
        return enabledLabel.tr;
      }
      enabled = true;
    }
    return (enabled ? enablingLabel : disabledLabel).tr;
  }

  SystemTrayMenuItem _buildInteractiveSessionsMenuItem(List<Session> sessions) {
    return SystemTrayMenuItem.submenu(
      label: '活动会话（@count）'.trParams({'count': '${sessions.length}'}),
      children: [
        ..._listedItems(
          sessions,
          (session) => SystemTrayMenuItem.action(
            id: '$sessionFocusPrefix${session.id}',
            label: _formatInteractiveSessionLabel(session),
          ),
          limit: _maxListedInteractiveSessions,
        ),
      ],
    );
  }

  String _formatProxySessionLabel(Session session) {
    final details = _summarizeProxyConfig(session.host.proxyConfig);
    final status = _sessions.proxyNeedsCleanup(session.id)
        ? '系统代理待恢复'.tr
        : _phaseTag(session.phase);
    final base = details == null
        ? session.title
        : '${session.title} ($details)';
    return status == null ? base : '$base · $status';
  }

  String _formatInteractiveSessionLabel(Session session) {
    final kind = switch (session.kind) {
      SessionKind.terminal when session.isX11Forwarding => 'X11',
      SessionKind.terminal when session.host.moshEnabled => 'Mosh',
      SessionKind.fileTransfer => 'SFTP',
      SessionKind.remoteDesktop => session.host.isVnc ? 'VNC' : 'RDP',
      SessionKind.containerTerminal => 'Docker',
      SessionKind.containerLogs => '容器日志'.tr,
      _ => null,
    };
    final status = _phaseTag(session.phase);
    final title = session.isLocalShell ? '本地终端'.tr : session.title;
    final base = kind == null ? title : '$title ($kind)';
    return status == null ? base : '$base · $status';
  }

  String? _phaseTag(SessionPhase phase) => switch (phase) {
    SessionPhase.ready => null,
    SessionPhase.stopping => '停止中'.tr,
    SessionPhase.reconnecting => '重连中'.tr,
    _ => '连接中'.tr,
  };

  String? _summarizeForwardPorts(List<ForwardPort> ports) {
    final active = [
      for (final port in ports)
        if (port.enabled) port,
    ];
    if (active.isEmpty) return null;
    final hasRemote = active.any((p) => p.isRemote);
    final shown = active
        .take(3)
        .map(
          (p) => hasRemote
              ? '${p.isRemote ? 'R' : 'L'}:${p.listenPort}'
              : ':${p.listenPort}',
        )
        .join(', ');
    final extra = active.length - 3;
    return extra > 0 ? '$shown +$extra' : shown;
  }

  String? _summarizeProxyConfig(ProxyConfig config) {
    final parts = [
      if (config.httpEnabled || config.httpsEnabled)
        'HTTP :${config.httpEnabled ? config.httpPort : config.httpsPort}',
      if (config.socks5Enabled) 'SOCKS5 :${config.socks5Port}',
      if (config.autoSystemProxy) '系统代理'.tr,
      if (config.usesTun) '虚拟网卡'.tr,
    ];
    return parts.isEmpty ? null : parts.join(' · ');
  }

  void _handleIconActivated() {
    if (_disposed) return;
    unawaited(_invokeAsync(() async => onShowWindow?.call()));
  }

  void _handleMenuItemSelected(String itemId) {
    if (_disposed) return;
    unawaited(handleMenuAction(itemId));
  }

  /// 执行菜单动作（公开以便测试直接驱动）。
  Future<void> handleMenuAction(String itemId) async {
    if (_disposed) return;
    if (itemId.startsWith(sessionFocusPrefix)) {
      final sessionId = itemId.substring(sessionFocusPrefix.length);
      if (sessionId.isNotEmpty) {
        await _invokeAsync(() async => onFocusSession?.call(sessionId));
      }
      return;
    }
    if (itemId.startsWith(globalForwardServicePrefix)) {
      final hostId = itemId.substring(globalForwardServicePrefix.length);
      if (hostId.isNotEmpty) {
        await _toggleGlobalForwardService(hostId);
      }
      return;
    }
    if (itemId.startsWith(x11StartPrefix)) {
      final id = itemId.substring(x11StartPrefix.length);
      if (id.isNotEmpty &&
          _x11?.orderedServices.any((h) => h.id == id) == true) {
        await _invokeAsync(() async => onOpenX11?.call(startHostId: id));
      }
      return;
    }
    if (itemId.startsWith(x11StopPrefix)) {
      final id = itemId.substring(x11StopPrefix.length);
      if (_sessions.sessionById(id)?.x11Active == true) await _stopX11(id);
      return;
    }
    if (itemId.startsWith(globalProxyGatewayPrefix)) {
      final gatewayId = itemId.substring(globalProxyGatewayPrefix.length);
      if (gatewayId.isNotEmpty) {
        await _toggleGlobalProxyGateway(gatewayId);
      }
      return;
    }
    switch (itemId) {
      case actionShowWindow:
        await _invokeAsync(() async => onShowWindow?.call());
      case actionHideWindow:
        await _invokeAsync(() async => onHideWindow?.call());
      case actionStopAllForwards:
        await _stopAllForwards();
      case actionGlobalForwardOpenCenter:
        await _invokeAsync(() async {
          await onShowWindow?.call();
          await _globalForward?.openForwardCenter();
        });
      case actionOpenX11Center:
        await _invokeAsync(() async => onOpenX11?.call());
      case actionStopAllX11:
        await _stopX11();
      case actionStopAllProxies:
        await _stopAllProxies();
      case actionGlobalProxyToggle:
        await _toggleGlobalProxy();
      case actionGlobalProxyOpenCenter:
        await _invokeAsync(() async {
          await onShowWindow?.call();
          await _globalProxy?.openProxyCenter();
        });
      case actionGlobalProxyToggleSystemProxy:
        await _toggleGlobalSystemProxy();
      case actionGlobalProxyToggleTun:
        await _toggleGlobalTun();
      case actionQuickConnect:
        await _invokeAsync(() async => onOpenQuickConnect?.call());
      case actionSettings:
        await _invokeAsync(() async => onOpenSettings?.call());
      case actionToggleMinimizeToTray:
        await _toggleMinimizeToTray();
      case actionQuit:
        await _invokeAsync(() async => onQuitRequested?.call());
    }
  }

  Future<void> _stopAllForwards() async {
    final global = _globalForward;
    if (global == null || !global.hasActiveOrCleaningUp) return;
    try {
      await global.stopAll();
    } on SshEngineException catch (error) {
      await _invokeAsync(() async => onShowWindow?.call());
      onNoticeError?.call(error.message);
    }
  }

  Future<void> _toggleGlobalForwardService(String hostId) async {
    final global = _globalForward;
    if (global == null) return;
    try {
      final runtime = global.runtimeOf(hostId);
      if (runtime.phase.isAlive) {
        await global.stopService(hostId);
      } else {
        await global.startService(hostId);
      }
    } on Object catch (error) {
      await _invokeAsync(() async => onShowWindow?.call());
      onNoticeError?.call(switch (error) {
        SshEngineException(:final message) ||
        StateError(:final message) => message,
        _ => '端口转发操作失败，请重试',
      });
    }
  }

  Future<void> _stopX11([String? sessionId]) async {
    try {
      if (sessionId == null) {
        await _x11?.stopAll();
      } else {
        await _sessions.stopX11(sessionId);
      }
    } on Object {
      await _invokeAsync(() async => onShowWindow?.call());
      onNoticeError?.call('无法停止 X11 转发，请关闭对应终端');
    }
  }

  Future<void> _stopAllProxies() async {
    final ids = [
      for (final session in _sessions.sessions)
        if (session.kind == SessionKind.dynamicProxy &&
            session.phase != SessionPhase.stopping &&
            (session.phase.isAlive || _sessions.proxyNeedsCleanup(session.id)))
          session.id,
    ];
    if (ids.isEmpty) return;
    await Future.wait(ids.map(_sessions.stopProxy));
    final failedId = ids.firstWhereOrNull(_sessions.proxyNeedsCleanup);
    if (failedId != null) {
      await _invokeAsync(() async => onFocusSession?.call(failedId));
      onNoticeError?.call('恢复系统代理失败，请重试停止代理');
    }
  }

  Future<void> _runGlobalProxyAction(
    Future<void> Function(GlobalDynamicProxyController global) action,
  ) async {
    final global = _globalProxy;
    if (global == null) return;
    try {
      await action(global);
    } on Object catch (error) {
      await _invokeAsync(() async => onShowWindow?.call());
      onNoticeError?.call(switch (error) {
        SystemProxyException(:final message) ||
        SshEngineException(:final message) ||
        StateError(:final message) => message,
        _ => '动态代理操作失败，请重试',
      });
    }
  }

  Future<void> _toggleGlobalProxy() => _runGlobalProxyAction((global) async {
    if (global.phase.value == GlobalProxyPhase.starting) {
      global.cancelStart();
      return;
    }
    if (global.isRunning || global.needsRestoreCleanup) {
      await global.stop();
    } else {
      await global.start();
    }
  });

  Future<void> _toggleGlobalSystemProxy() => _runGlobalProxyAction(
    (global) =>
        global.setSystemProxyEnabled(!global.config.value.autoSystemProxy),
  );

  Future<void> _toggleGlobalTun() => _runGlobalProxyAction(
    (global) => global.setTunEnabled(!global.config.value.tunEnabled),
  );

  Future<void> _toggleGlobalProxyGateway(String gatewayId) =>
      _runGlobalProxyAction((global) async {
        final cfg = global.config.value;
        if (cfg.mode == ProxyMode.global) {
          await global.setRoutingMode(
            ProxyMode.global,
            globalGatewayId: gatewayId,
          );
        } else {
          await global.setGatewayEnabled(
            gatewayId,
            !cfg.enabledGatewayIds.contains(gatewayId),
          );
        }
      });

  Future<void> _toggleMinimizeToTray() async {
    try {
      await _settings.setMinimizeToTrayOnClose(
        !_settings.minimizeToTrayOnClose.value,
      );
    } on Object {
      if (!windowHiddenInTray.value) {
        onNoticeError?.call('保存失败，请重试');
      }
    }
  }

  Future<void> _invokeAsync(Future<void> Function() action) async {
    try {
      await action();
    } on Object {
      // 防止未捕获的托盘事件异常中断主事件循环。
    }
  }
}
