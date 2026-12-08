import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';

import '../../../application/forward/global_port_forward_controller.dart';
import '../../../application/identities/public_key_deploy_controller.dart';
import '../../../application/proxy/global_dynamic_proxy_controller.dart';
import '../../../application/session/session_controller.dart';
import '../../components/app_icon.dart';
import '../../components/app_icon_button.dart';
import '../../forward/port_forward_header_button.dart';
import '../../identities/public_key_deploy_header_button.dart';
import '../../proxy/dynamic_proxy_header_button.dart';
import '../../theme/app_theme.dart';
import 'window_controls.dart';

/// 位于侧栏开关旁的工作区入口。
class WorkspaceHeaderActions extends StatelessWidget {
  const WorkspaceHeaderActions({super.key});

  static bool get _hasLocalTerminal =>
      Get.isRegistered<SessionController>() &&
      Get.find<SessionController>().canOpenLocalTerminal();

  static bool get _hasForward =>
      Get.isRegistered<GlobalPortForwardController>();

  static bool get _hasProxy => Get.isRegistered<GlobalDynamicProxyController>();

  static bool get _hasPublicKeyDeploy =>
      Get.isRegistered<PublicKeyDeployController>();

  static double get width =>
      AppTheme.windowToolbarButtonSize *
      ((_hasLocalTerminal ? 1 : 0) +
          (_hasForward ? 1 : 0) +
          (_hasProxy ? 1 : 0) +
          (_hasPublicKeyDeploy ? 1 : 0));

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      if (_hasLocalTerminal)
        WindowHeaderButton(
          child: AppIconButton(
            key: const ValueKey('open-local-terminal'),
            semanticLabel: '打开本地终端'.tr,
            tooltip: '打开本地终端'.tr,
            icon: const AppIcon(AppIcons.terminal, size: 16),
            onPressed: () =>
                unawaited(Get.find<SessionController>().openLocalTerminal()),
          ),
        ),
      if (_hasForward)
        const WindowHeaderButton(child: PortForwardHeaderButton()),
      if (_hasProxy)
        const WindowHeaderButton(child: DynamicProxyHeaderButton()),
      if (_hasPublicKeyDeploy)
        const WindowHeaderButton(child: PublicKeyDeployHeaderButton()),
    ],
  );
}

/// 窗口顶部按钮与主工作区重叠的宽度，随两侧栏实际占用的空间变化。
class WorkspaceHeaderInsets extends InheritedWidget {
  const WorkspaceHeaderInsets({
    required this.insets,
    required super.child,
    super.key,
  });

  final EdgeInsets insets;

  static EdgeInsets? maybeOf(BuildContext context) => context
      .dependOnInheritedWidgetOfExactType<WorkspaceHeaderInsets>()
      ?.insets;

  @override
  bool updateShouldNotify(WorkspaceHeaderInsets oldWidget) =>
      oldWidget.insets != insets;
}
