import 'package:flutter/widgets.dart';
import 'package:get/get.dart';

import '../../application/identities/public_key_deploy_controller.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../theme/app_theme.dart';

/// 主窗口顶栏全局公钥部署入口按钮：带实时部署状态圆点，点击直接打开「公钥部署」页签。
class PublicKeyDeployHeaderButton extends StatelessWidget {
  const PublicKeyDeployHeaderButton({super.key});

  @override
  Widget build(BuildContext context) {
    if (!Get.isRegistered<PublicKeyDeployController>()) {
      return const SizedBox.shrink();
    }
    final controller = Get.find<PublicKeyDeployController>();
    return Obx(() {
      final deploying = controller.isDeploying.value;
      final total = controller.totalRunTargetCount;
      final done = controller.completedRunTargetCount;
      final failed = controller.failedRunTargetCount;
      final succeeded = controller.succeededRunTargetCount;
      final cancelled = controller.cancelledRunTargetCount;
      final hasResults = controller.hasActiveRunResults;

      final Color? dotColor;
      if (deploying) {
        dotColor = StatusColors.connecting;
      } else if (hasResults) {
        if (failed > 0) {
          dotColor = StatusColors.failed;
        } else if (succeeded > 0 && cancelled == 0) {
          dotColor = StatusColors.ready;
        } else {
          dotColor = StatusColors.closed;
        }
      } else {
        dotColor = null;
      }

      final tooltip = _tooltipFor(
        deploying: deploying,
        hasResults: hasResults,
        done: done,
        total: total,
        succeeded: succeeded,
        failed: failed,
        cancelled: cancelled,
      );

      return AppIconButton(
        key: const ValueKey('global-public-key-deploy-header-button'),
        semanticLabel: tooltip,
        tooltip: tooltip,
        icon: SizedBox.square(
          dimension: 16,
          child: Stack(
            alignment: Alignment.center,
            clipBehavior: Clip.none,
            children: [
              const AppIcon(AppIcons.shieldKey, size: 16),
              if (dotColor != null)
                Positioned(
                  right: -2,
                  top: -2,
                  child: Container(
                    key: const ValueKey('global-public-key-deploy-status-dot'),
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
        onPressed: () => controller.openDeployCenter(),
      );
    });
  }

  String _tooltipFor({
    required bool deploying,
    required bool hasResults,
    required int done,
    required int total,
    required int succeeded,
    required int failed,
    required int cancelled,
  }) {
    if (deploying) {
      if (total > 0) {
        return '公钥部署：部署中 · @done/@total'.trParams({
          'done': '$done',
          'total': '$total',
        });
      }
      return '公钥部署：部署中'.tr;
    }
    if (hasResults) {
      if (failed > 0) {
        return '公钥部署：部分失败 · @failed 失败'.trParams({'failed': '$failed'});
      }
      if (cancelled > 0) {
        return '公钥部署：已取消 · @ok/@total 成功'.trParams({
          'ok': '$succeeded',
          'total': '$total',
        });
      }
      return '公钥部署：已完成 · @ok 成功'.trParams({'ok': '$succeeded'});
    }
    return '公钥部署'.tr;
  }
}
