import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';

import '../../application/forward/global_port_forward_controller.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../theme/app_theme.dart';

/// 主窗口顶栏右侧全局端口转发入口按钮：带实时状态圆点，点击直接打开「端口转发中心」页签。
class PortForwardHeaderButton extends StatelessWidget {
  const PortForwardHeaderButton({super.key});

  @override
  Widget build(BuildContext context) {
    if (!Get.isRegistered<GlobalPortForwardController>()) {
      return const SizedBox.shrink();
    }
    final controller = Get.find<GlobalPortForwardController>();
    return Obx(() {
      controller.config.value;
      controller.serviceRuntimes.length;
      for (final runtime in controller.serviceRuntimes.values) {
        runtime.phase;
        runtime.hasPortLevelError;
      }
      controller.servicesVersion.value;

      final runningServices = controller.runningServiceCount;
      final busyServices = controller.busyServiceCount;
      final failedServices = controller.failedServiceCount;
      final errorPortServices = controller.errorPortServiceCount;

      final Color? dotColor;
      if (failedServices > 0 && runningServices == 0) {
        dotColor = StatusColors.failed;
      } else if (busyServices > 0 || errorPortServices > 0) {
        dotColor = StatusColors.connecting;
      } else if (runningServices > 0) {
        dotColor = StatusColors.ready;
      } else {
        dotColor = null;
      }

      final tooltip = _tooltipFor(
        runningServices: runningServices,
        runningMappings: controller.runningMappingCount,
        busyServices: busyServices,
        failedServices: failedServices,
      );
      return AppIconButton(
        key: const ValueKey('global-forward-header-button'),
        semanticLabel: tooltip,
        tooltip: tooltip,
        icon: SizedBox.square(
          dimension: 16,
          child: Stack(
            alignment: Alignment.center,
            clipBehavior: Clip.none,
            children: [
              const AppIcon(AppIcons.arrowLeftRight, size: 16),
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
        onPressed: () => unawaited(controller.openForwardCenter()),
      );
    });
  }

  String _tooltipFor({
    required int runningServices,
    required int runningMappings,
    required int busyServices,
    required int failedServices,
  }) {
    if (runningServices > 0) {
      return '端口转发：运行中 · @services 服务 · @mappings 映射'.trParams({
        'services': '$runningServices',
        'mappings': '$runningMappings',
      });
    }
    if (busyServices > 0) return '端口转发：连接中'.tr;
    if (failedServices > 0) return '端口转发：连接异常'.tr;
    return '端口转发：未运行'.tr;
  }
}
