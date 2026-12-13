import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';

import '../../../application/session/session_controller.dart';
import '../../components/app_icon.dart';
import '../../components/app_icon_button.dart';
import '../../theme/app_theme.dart';
import '../session_presentation.dart';
import 'window_controls.dart';

/// 位于侧栏开关旁的工作区入口。
class WorkspaceHeaderActions extends StatelessWidget {
  const WorkspaceHeaderActions({super.key});

  static bool get _hasLocalTerminal =>
      Get.isRegistered<SessionController>() &&
      Get.find<SessionController>().canOpenLocalTerminal();

  static double get width =>
      AppTheme.windowToolbarButtonSize *
      ((_hasLocalTerminal ? 1 : 0) +
          WorkspaceCenter.values.where((c) => c.available).length);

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
      for (final center in WorkspaceCenter.values)
        if (center.available)
          WindowHeaderButton(child: Obx(() => _centerButton(center))),
    ],
  );

  Widget _centerButton(WorkspaceCenter center) {
    final (:dot, :tooltip) = center.status(header: true);
    return AppIconButton(
      key: ValueKey('global-${center.id}-header-button'),
      semanticLabel: tooltip,
      tooltip: tooltip,
      icon: SizedBox.square(
        dimension: 16,
        child: Stack(
          alignment: Alignment.center,
          clipBehavior: Clip.none,
          children: [
            AppIcon(center.icon, size: 16),
            if (dot != null)
              Positioned(
                right: -2,
                top: -2,
                child: Container(
                  key: center == WorkspaceCenter.deploy
                      ? const ValueKey('global-public-key-deploy-status-dot')
                      : ValueKey('global-${center.id}-header-dot'),
                  width: 7,
                  height: 7,
                  decoration: BoxDecoration(color: dot, shape: BoxShape.circle),
                ),
              ),
          ],
        ),
      ),
      onPressed: center.open,
    );
  }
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
