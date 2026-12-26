import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';

import '../../application/forward/global_port_forward_controller.dart';
import '../../application/forward/x11_forwarding_controller.dart';
import '../../application/identities/public_key_deploy_controller.dart';
import '../../application/proxy/global_dynamic_proxy_controller.dart';
import '../../application/session/session.dart';
import '../../application/session/session_controller.dart';
import '../../application/session/session_layout.dart';
import '../../domain/ssh/x11_forwarding.dart';
import '../components/app_icon.dart';
import '../components/app_text_badge.dart';
import '../theme/app_theme.dart';

extension SessionPresentation on Session {
  /// 全局中心用独立页面展示，单个网关的代理仍属于连接标签。
  bool get isManagementPage => kind.isToolPage || center != null;

  String get fileTransferTitle {
    final ends = fileEndpoints;
    if (ends == null) return title;
    final left = ends.local ? '本机'.tr : ends.left?.name;
    final right = ends.right?.name;
    if (left != null && right != null) return '$left ↔ $right';
    return left ?? right ?? kindLabel;
  }

  WorkspaceCenter? get center => switch (id) {
    SessionController.globalPortForwardSessionId => WorkspaceCenter.forward,
    SessionController.globalX11SessionId => WorkspaceCenter.x11,
    SessionController.globalDynamicProxySessionId => WorkspaceCenter.proxy,
    SessionController.globalPublicKeyDeploySessionId => WorkspaceCenter.deploy,
    _ => kind == SessionKind.publicKeyDeploy ? WorkspaceCenter.deploy : null,
  };

  String get kindLabel => switch (kind) {
    SessionKind.terminal when host.moshEnabled => 'Mosh',
    SessionKind.terminal => host.isSsh ? '终端'.tr : host.serviceType.label,
    SessionKind.localTerminal => '本地终端'.tr,
    SessionKind.containerTerminal => '容器终端'.tr,
    SessionKind.containerLogs => '容器日志'.tr,
    SessionKind.fileTransfer => '文件传输'.tr,
    SessionKind.portForward => '端口转发'.tr,
    SessionKind.x11Forward => 'X11 转发'.tr,
    SessionKind.dynamicProxy => '动态代理'.tr,
    SessionKind.publicKeyDeploy => '免密部署'.tr,
    SessionKind.remoteDesktop => '远程桌面'.tr,
    SessionKind.settings => '设置'.tr,
    SessionKind.remoteCode => '远端代码开发'.tr,
    SessionKind.recordings => '会话回放'.tr,
  };

  AppIcons get sessionIcon => switch (kind) {
    SessionKind.fileTransfer => AppIcons.folderOpen,
    SessionKind.portForward => AppIcons.arrowLeftRight,
    SessionKind.x11Forward => AppIcons.monitor,
    SessionKind.dynamicProxy => AppIcons.proxy,
    SessionKind.publicKeyDeploy => AppIcons.shieldKey,
    SessionKind.terminal when host.moshEnabled => AppIcons.mosh,
    SessionKind.terminal =>
      host.isSsh
          ? AppIcons.terminal
          : AppIcons.forServiceType(host.serviceType),
    SessionKind.localTerminal => AppIcons.terminal,
    SessionKind.recordings => AppIcons.playback,
    SessionKind.containerTerminal => AppIcons.container,
    SessionKind.containerLogs => AppIcons.fileText,
    SessionKind.settings => AppIcons.settings,
    SessionKind.remoteCode => AppIcons.code,
    SessionKind.remoteDesktop => AppIcons.forServiceType(host.serviceType),
  };
}

extension SessionTabPresentation on SessionController {
  /// AI 模式下标签栏、键盘切换和批量关闭都只面向同一组可见的连接。
  List<SessionTab> get connectionTabs => [
    for (final tab in tabs)
      if (sessionById(tab.selectedSessionId)?.isManagementPage == false) tab,
  ];

  List<SessionTab> get managementTabs => [
    for (final tab in tabs)
      if (sessionById(tab.selectedSessionId)?.isManagementPage == true) tab,
  ];
}

extension SessionPhaseColor on SessionPhase {
  String labelFor(SessionKind kind) => switch (this) {
    SessionPhase.ready => '已连接'.tr,
    SessionPhase.failed => '失败'.tr,
    SessionPhase.closed => (kind.usesGatewayEndpoint ? '未启用' : '已断开').tr,
    SessionPhase.stopping => '正在停止'.tr,
    SessionPhase.hostKeyPending => '等待确认主机指纹'.tr,
    SessionPhase.authenticating => '正在认证'.tr,
    SessionPhase.credentialsPending => '等待输入密码'.tr,
    SessionPhase.reconnecting => '正在重新连接'.tr,
    SessionPhase.connecting => '正在连接'.tr,
  };

  Color get statusColor => switch (this) {
    SessionPhase.failed => StatusColors.failed,
    SessionPhase.ready => StatusColors.ready,
    SessionPhase.closed => StatusColors.closed,
    _ => StatusColors.connecting,
  };
}

typedef WorkspaceCenterStatus = ({Color? dot, String tooltip, String detail});

/// 顶栏与页签使用同一组状态和提示；空闲时顶栏不画圆点，页签仍显示灰色图标。
enum WorkspaceCenter {
  forward('forward', AppIcons.arrowLeftRight, '端口转发'),
  x11('x11', AppIcons.monitor, 'X11 转发'),
  proxy('proxy', AppIcons.proxy, '动态代理'),
  deploy('public-key-deploy', AppIcons.shieldKey, '免密部署');

  const WorkspaceCenter(this.id, this.icon, this.title);
  final String id;
  final AppIcons icon;
  final String title;

  Widget panelHeading(
    String label,
    Color color, {
    required Key dotKey,
    Color? iconColor,
    Widget? trailing,
  }) {
    final size = this == deploy ? 7.0 : 6.0;
    return Wrap(
      spacing: 8,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        AppIcon(icon, size: 18, color: iconColor),
        Text(title.tr, style: AppTheme.workbenchPanelTitleStyle),
        AppTextBadge(
          label,
          key: this == deploy
              ? const ValueKey('deploy-center-status-badge')
              : null,
          leading: Container(
            key: dotKey,
            width: size,
            height: size,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
        ),
        ?trailing,
      ],
    );
  }

  bool get available => switch (this) {
    forward => Get.isRegistered<GlobalPortForwardController>(),
    x11 => Get.isRegistered<X11ForwardingController>(),
    proxy => Get.isRegistered<GlobalDynamicProxyController>(),
    deploy => Get.isRegistered<PublicKeyDeployController>(),
  };

  void open() {
    switch (this) {
      case forward:
        unawaited(Get.find<GlobalPortForwardController>().openForwardCenter());
      case x11:
        Get.find<X11ForwardingController>().openCenter();
      case proxy:
        unawaited(Get.find<GlobalDynamicProxyController>().openProxyCenter());
      case deploy:
        Get.find<PublicKeyDeployController>().openDeployCenter();
    }
  }

  WorkspaceCenterStatus status({bool header = false}) => switch (this) {
    forward => _forwardStatus(Get.find<GlobalPortForwardController>()),
    x11 => _x11Status(Get.find<X11ForwardingController>()),
    proxy => _proxyStatus(Get.find<GlobalDynamicProxyController>(), header),
    deploy => _deployStatus(Get.find<PublicKeyDeployController>()),
  };

  static WorkspaceCenterStatus _forwardStatus(
    GlobalPortForwardController controller,
  ) {
    final s = controller.summary;
    final color = switch (s.running) {
      0 when s.failed > 0 => StatusColors.failed,
      _ when s.busy > 0 || s.withErrors > 0 => StatusColors.connecting,
      > 0 => StatusColors.ready,
      _ => null,
    };
    final label = switch (s.running) {
      > 0 => '端口转发：运行中 · @services 服务 · @mappings 映射'.trParams({
        'services': '${s.running}',
        'mappings': '${s.mappings}',
      }),
      _ when s.busy > 0 => '端口转发：连接中'.tr,
      _ when s.failed > 0 => '端口转发：连接异常'.tr,
      _ => '端口转发：未运行'.tr,
    };
    final detail = switch (s.running) {
      _ when s.failed > 0 || s.withErrors > 0 => '连接异常'.tr,
      _ when s.busy > 0 => '连接中'.tr,
      > 0 => '@count 条映射'.trParams({'count': '${s.mappings}'}),
      _ => '未运行'.tr,
    };
    return (dot: color, tooltip: label, detail: detail);
  }

  static WorkspaceCenterStatus _x11Status(X11ForwardingController controller) {
    var running = 0;
    var failed = 0;
    var pending = controller.hasPending;
    final seen = <String>{};
    for (final s in controller.terminals.values) {
      seen.add(s.host.id);
      if (!s.x11Active || s.x11Status == X11Status.interrupted) {
        failed++;
      } else if (s.x11Status == X11Status.ready) {
        running++;
      } else {
        pending = true;
      }
    }
    for (final entry in controller.daemonRuntimes.entries) {
      if (seen.contains(entry.key)) continue;
      final rt = entry.value;
      if (rt.active && rt.status == X11Status.ready) {
        running++;
      } else if (rt.active && rt.status == X11Status.requesting) {
        pending = true;
      } else {
        failed++;
      }
    }
    final dot = switch (running) {
      0 when failed > 0 => StatusColors.failed,
      _ when pending || failed > 0 => StatusColors.connecting,
      > 0 => StatusColors.ready,
      _ => null,
    };
    final details = [
      if (running > 0) '运行中 @count'.trParams({'count': '$running'}),
      if (pending) '连接中'.tr,
      if (failed > 0) '失败 @count'.trParams({'count': '$failed'}),
    ];
    final detail = details.isEmpty ? '未运行'.tr : details.join(' · ');
    return (dot: dot, tooltip: '${'X11 转发'.tr} · $detail', detail: detail);
  }

  static WorkspaceCenterStatus _proxyStatus(
    GlobalDynamicProxyController c,
    bool header,
  ) {
    if (c.needsRestoreCleanup) {
      return (
        dot: StatusColors.failed,
        tooltip: '动态代理：待恢复'.tr,
        detail: '待恢复'.tr,
      );
    }
    // 接管操作只改变顶栏圆点，页签持续表示代理本身的状态。
    final busy = header && (c.systemProxyBusy || c.tunBusy);
    switch (c.phase.value) {
      case GlobalProxyPhase.stopped:
        return (
          dot: busy ? StatusColors.connecting : null,
          tooltip: '动态代理：未运行'.tr,
          detail: '未运行'.tr,
        );
      case GlobalProxyPhase.starting:
        return (
          dot: StatusColors.connecting,
          tooltip: '动态代理：正在启动'.tr,
          detail: '正在启动'.tr,
        );
      case GlobalProxyPhase.stopping:
        return (
          dot: StatusColors.connecting,
          tooltip: '动态代理：正在停止'.tr,
          detail: '正在停止'.tr,
        );
      case GlobalProxyPhase.running:
        final counts = c.gatewayCounts;
        final tags = [
          '@count 网关'.trParams({'count': '${counts.connected}'}),
          if (c.systemProxyActive) '系统代理'.tr,
          if (c.tunActive) '虚拟网卡'.tr,
        ];
        return (
          dot: busy || counts.failed > 0
              ? StatusColors.connecting
              : StatusColors.ready,
          tooltip: '动态代理：运行中 · @tags'.trParams({'tags': tags.join(' · ')}),
          detail: counts.failed > 0 ? '连接异常'.tr : tags.first,
        );
    }
  }

  static WorkspaceCenterStatus _deployStatus(PublicKeyDeployController c) {
    final total = c.totalRunTargetCount;
    if (c.isDeploying.value) {
      return (
        dot: StatusColors.connecting,
        detail: total == 0 ? '正在启动'.tr : '${c.completedRunTargetCount}/$total',
        tooltip: total == 0
            ? '免密部署：部署中'.tr
            : '免密部署：部署中 · @done/@total'.trParams({
                'done': '${c.completedRunTargetCount}',
                'total': '$total',
              }),
      );
    }
    if (total == 0) return (dot: null, tooltip: '免密部署'.tr, detail: '');
    final failed = c.failedRunTargetCount;
    if (failed > 0) {
      return (
        dot: StatusColors.failed,
        detail: '失败 @count'.trParams({'count': '$failed'}),
        tooltip: '免密部署：部分失败 · @failed 失败'.trParams({'failed': '$failed'}),
      );
    }
    final ok = c.succeededRunTargetCount;
    if (c.cancelledRunTargetCount > 0) {
      return (
        dot: StatusColors.closed,
        detail: '已取消'.tr,
        tooltip: '免密部署：已取消 · @ok/@total 成功'.trParams({
          'ok': '$ok',
          'total': '$total',
        }),
      );
    }
    return (
      dot: ok > 0 ? StatusColors.ready : StatusColors.closed,
      detail: '已完成'.tr,
      tooltip: '免密部署：已完成 · @ok 成功'.trParams({'ok': '$ok'}),
    );
  }
}
