import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/tray/system_tray_controller.dart';
import '../components/app_dialog.dart';
import '../navigation/app_navigation.dart';

enum WindowCloseAction { enableTray, quit }

Future<WindowCloseAction?> confirmBackgroundServicesOnClose(
  Set<BackgroundService> services,
) {
  final names = [
    if (services.contains(BackgroundService.dynamicProxy)) '动态代理'.tr,
    if (services.contains(BackgroundService.portForward)) '端口转发'.tr,
    if (services.contains(BackgroundService.x11)) 'X11 转发'.tr,
    if (services.contains(BackgroundService.mcp)) '本地 MCP 服务'.tr,
    if (services.contains(BackgroundService.projectMcp)) '项目 MCP 服务'.tr,
  ].join(Get.locale?.languageCode == 'en' ? ', ' : '、');
  return AppNavigation.dialog<WindowCloseAction>(
    AppDialog(
      key: const ValueKey('window-close-confirmation'),
      title: Text('关闭时最小化到托盘？'.tr),
      scrollable: true,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: 8,
        children: [
          Text('直接退出会停止正在运行的@services。'.trParams({'services': names})),
          Text('开启后，每次关闭窗口都会最小化到托盘，服务将继续运行。'.tr),
        ],
      ),
      actions: [
        shadcn.GhostButton(
          onPressed: () => AppNavigation.closeDialog<WindowCloseAction>(),
          child: Text('取消'.tr),
        ),
        shadcn.OutlineButton(
          key: const ValueKey('window-close-quit'),
          onPressed: () =>
              AppNavigation.closeDialog(result: WindowCloseAction.quit),
          child: Text('直接退出'.tr),
        ),
        shadcn.PrimaryButton(
          key: const ValueKey('window-close-enable-tray'),
          onPressed: () =>
              AppNavigation.closeDialog(result: WindowCloseAction.enableTray),
          child: Text('开启并最小化'.tr),
        ),
      ],
    ),
  );
}
