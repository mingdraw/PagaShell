import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';

import '../../application/proxy/global_dynamic_proxy_controller.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../theme/app_theme.dart';

/// 主窗口顶栏右侧全局动态代理入口按钮：带实时状态圆点，点击直接打开「动态代理中心」页签。
class DynamicProxyHeaderButton extends StatelessWidget {
  const DynamicProxyHeaderButton({super.key});

  @override
  Widget build(BuildContext context) {
    if (!Get.isRegistered<GlobalDynamicProxyController>()) {
      return const SizedBox.shrink();
    }
    final controller = Get.find<GlobalDynamicProxyController>();
    return Obx(() {
      final phase = controller.phase.value;
      final running = phase == GlobalProxyPhase.running;
      final Color? dotColor;
      if (controller.needsRestoreCleanup) {
        dotColor = StatusColors.failed;
      } else if (phase == GlobalProxyPhase.starting ||
          phase == GlobalProxyPhase.stopping ||
          controller.systemProxyBusy ||
          controller.tunBusy) {
        dotColor = StatusColors.connecting;
      } else if (running) {
        dotColor = controller.failedGatewayCount > 0
            ? StatusColors.connecting
            : StatusColors.ready;
      } else {
        dotColor = null;
      }

      final tooltip = _tooltipFor(controller, phase);
      return AppIconButton(
        key: const ValueKey('global-proxy-header-button'),
        semanticLabel: tooltip,
        tooltip: tooltip,
        icon: SizedBox.square(
          dimension: 16,
          child: Stack(
            alignment: Alignment.center,
            clipBehavior: Clip.none,
            children: [
              const AppIcon(AppIcons.proxy, size: 16),
              if (dotColor != null)
                Positioned(
                  right: -2,
                  top: -2,
                  child: Container(
                    width: 7,
                    height: 7,
                    decoration: BoxDecoration(
                      color: dotColor,
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
            ],
          ),
        ),
        onPressed: () => unawaited(controller.openProxyCenter()),
      );
    });
  }

  String _tooltipFor(
    GlobalDynamicProxyController controller,
    GlobalProxyPhase phase,
  ) {
    if (controller.needsRestoreCleanup) return '动态代理：待恢复'.tr;
    if (phase == GlobalProxyPhase.stopped) return '动态代理：未运行'.tr;
    if (phase == GlobalProxyPhase.starting) return '动态代理：正在启动'.tr;
    if (phase == GlobalProxyPhase.stopping) return '动态代理：正在停止'.tr;
    final tags = <String>[
      '@count 网关'.trParams({'count': '${controller.connectedGatewayCount}'}),
      if (controller.systemProxyActive) '系统代理'.tr,
      if (controller.tunActive) '虚拟网卡'.tr,
    ];
    return '动态代理：运行中 · @tags'.trParams({'tags': tags.join(' · ')});
  }
}
