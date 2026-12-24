import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';

import '../../../application/projects/code_projects_controller.dart';
import '../../../application/session/recording_library.dart';
import '../../../application/session/session_controller.dart';
import '../../components/app_icon.dart';
import '../../components/app_icon_button.dart';
import '../../projects/project_center.dart';
import '../../theme/app_theme.dart';
import '../session_presentation.dart';
import 'window_controls.dart';

/// 顶栏左侧固定操作槽位，宽度由已注册的全局中心数量决定。
class WorkspaceHeaderActions extends StatelessWidget {
  WorkspaceHeaderActions({super.key})
    : _centers = [
        for (final center in WorkspaceCenter.values)
          if (center.available) center,
      ];

  final List<WorkspaceCenter> _centers;

  double get width => AppTheme.windowToolbarButtonSize * _centers.length;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      for (final center in _centers)
        WindowHeaderButton(child: Obx(() => _centerButton(center))),
    ],
  );

  Widget _centerButton(WorkspaceCenter center) {
    final (:dot, :tooltip, detail: _) = center.status(header: true);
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

/// 顶栏右侧工具槽位，位于 AI Agent 与设置按钮之间。
class WorkspaceHeaderTrailingActions extends StatelessWidget {
  WorkspaceHeaderTrailingActions({super.key}) {
    final sessions = Get.isRegistered<SessionController>()
        ? Get.find<SessionController>()
        : null;
    _sessions = sessions;
    _showLocalTerminal = sessions != null && sessions.canOpenLocalTerminal();
    _showPlayback = sessions != null && Get.isRegistered<RecordingLibrary>();
    _showProjects =
        Get.isRegistered<CodeProjectsController>() &&
        Get.find<CodeProjectsController>().enabled.value;
  }

  late final SessionController? _sessions;
  late final bool _showLocalTerminal;
  late final bool _showPlayback;
  late final bool _showProjects;

  double get width =>
      AppTheme.windowToolbarButtonSize *
      ((_sessions != null ? 1 : 0) +
          (_showLocalTerminal ? 1 : 0) +
          (_showPlayback ? 1 : 0) +
          (_showProjects ? 1 : 0));

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      if (_showProjects)
        WindowHeaderButton(
          child: AppIconButton(
            key: const ValueKey('open-code-projects'),
            semanticLabel: '远端代码开发'.tr,
            tooltip: '远端代码开发'.tr,
            icon: const AppIcon(AppIcons.code, size: 16),
            onPressed: openProjectCenter,
          ),
        ),
      if (_showLocalTerminal)
        WindowHeaderButton(
          child: AppIconButton(
            key: const ValueKey('open-local-terminal'),
            semanticLabel: '打开本地终端'.tr,
            tooltip: '打开本地终端'.tr,
            icon: const AppIcon(AppIcons.terminal, size: 16),
            onPressed: () => unawaited(_sessions!.openLocalTerminal()),
          ),
        ),
      if (_sessions != null)
        WindowHeaderButton(
          child: AppIconButton(
            key: const ValueKey('open-file-transfer'),
            semanticLabel: '新建文件传输'.tr,
            tooltip: '新建文件传输'.tr,
            icon: const AppIcon(AppIcons.folderOpen, size: 16),
            onPressed: _sessions.openFileTransferWorkspace,
          ),
        ),
      if (_showPlayback)
        WindowHeaderButton(
          child: AppIconButton(
            key: const ValueKey('open-playback'),
            semanticLabel: '会话回放'.tr,
            tooltip: '会话回放'.tr,
            icon: const AppIcon(AppIcons.playback, size: 16),
            onPressed: _sessions!.openRecordings,
          ),
        ),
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
