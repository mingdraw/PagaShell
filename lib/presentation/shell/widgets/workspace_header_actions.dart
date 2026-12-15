import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';

import '../../../application/session/recording_library.dart';
import '../../../application/session/session_controller.dart';
import '../../components/app_icon.dart';
import '../../components/app_icon_button.dart';
import '../../components/app_menu.dart';
import '../../theme/app_theme.dart';
import '../session_presentation.dart';
import 'window_controls.dart';

typedef _Action = ({
  String id,
  AppIcons icon,
  String title,
  VoidCallback open,
  WorkspaceCenter? center,
});

/// 同一份排布同时决定按钮数量和标签栏的避让宽度。
class WorkspaceHeaderActions extends StatelessWidget {
  WorkspaceHeaderActions({required double availableWidth, super.key}) {
    final sessions = Get.isRegistered<SessionController>()
        ? Get.find<SessionController>()
        : null;
    final actions = <_Action>[
      if (sessions != null && sessions.canOpenLocalTerminal())
        (
          id: 'open-local-terminal',
          icon: AppIcons.terminal,
          title: '打开本地终端',
          open: () => unawaited(sessions.openLocalTerminal()),
          center: null,
        ),
      for (final center in WorkspaceCenter.values)
        if (center.available)
          (
            id: 'global-${center.id}-header-button',
            icon: center.icon,
            title: center.title,
            open: center.open,
            center: center,
          ),
      if (sessions != null && Get.isRegistered<RecordingLibrary>())
        (
          id: 'open-playback',
          icon: AppIcons.playback,
          title: '会话回放',
          open: sessions.openRecordings,
          center: null,
        ),
    ];
    final slots = availableWidth ~/ AppTheme.windowToolbarButtonSize;
    final count = slots >= actions.length
        ? actions.length
        : (slots - 1).clamp(0, actions.length);
    _buttons = actions.sublist(0, count);
    _overflow = actions.sublist(count);
  }

  late final List<_Action> _buttons;
  late final List<_Action> _overflow;

  double get width =>
      AppTheme.windowToolbarButtonSize *
      (_buttons.length + (_overflow.isEmpty ? 0 : 1));

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      for (final action in _buttons)
        WindowHeaderButton(
          child: action.center != null
              ? Obx(() => _centerButton(action.center!))
              : AppIconButton(
                  key: ValueKey(action.id),
                  semanticLabel: action.title.tr,
                  tooltip: action.title.tr,
                  icon: AppIcon(action.icon, size: 16),
                  onPressed: action.open,
                ),
        ),
      if (_overflow.isNotEmpty)
        WindowHeaderButton(
          child: AppMenuButton<String>(
            key: const ValueKey('workspace-header-overflow'),
            tooltip: '更多工具'.tr,
            semanticLabel: '更多工具'.tr,
            items: [
              for (final action in _overflow) (action.id, action.title.tr),
            ],
            icons: {for (final action in _overflow) action.id: action.icon},
            icon: const AppIcon(AppIcons.chevronDown, size: 16),
            onSelected: (id) => _overflow.firstWhere((a) => a.id == id).open(),
          ),
        ),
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
