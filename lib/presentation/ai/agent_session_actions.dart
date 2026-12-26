import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';

import '../../application/ai/agent_controller.dart';
import '../../application/session/session.dart';
import '../../application/session/session_controller.dart';
import '../components/app_icon.dart';
import '../theme/app_theme.dart';
import '../workbench/workbench_controls.dart';

/// 只提供用户在这条请求里明确引用的连接，不跟随当前活动标签。
class AgentSessionActions extends StatelessWidget {
  const AgentSessionActions({
    required this.links,
    required this.onShowStatus,
    required this.onMention,
    super.key,
  });

  final List<AgentSessionLink> links;
  final ValueChanged<Session>? onShowStatus;
  final VoidCallback onMention;

  @override
  Widget build(BuildContext context) {
    final sessions = Get.find<SessionController>();
    if (links.isEmpty) return _mention();
    return Obx(() {
      final children = <Widget>[];
      for (final link in links) {
        final session = link.resolve(sessions);
        if (session == null) continue;
        final desktop = session.kind == SessionKind.remoteDesktop;
        Widget action(
          String label,
          AppIcons icon,
          ValueChanged<Session> show,
        ) => WorkbenchActionButton(
          title: label.tr,
          icon: icon,
          onPressed: () {
            final live = link.resolve(sessions);
            if (live != null) show(live);
          },
        );
        children.add(
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              runSpacing: 6,
              children: [
                Text(
                  link.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: AppTheme.workbenchSecondary(context),
                  ),
                ),
                action(
                  desktop ? '远程桌面' : '查看终端',
                  desktop ? AppIcons.monitor : AppIcons.terminal,
                  (target) => sessions.activate(target.id),
                ),
                if (sessions.canOpenFileTransfer(session.id))
                  action(
                    '查看文件',
                    AppIcons.folderOpen,
                    (target) => unawaited(sessions.openFileTransfer(target.id)),
                  ),
                if (onShowStatus != null &&
                    sessions.canShowServerStatus(session.id))
                  action('查看监控', AppIcons.statusOverview, onShowStatus!),
              ],
            ),
          ),
        );
      }
      if (children.length < links.length) children.add(_mention());
      return Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: children,
      );
    });
  }

  Widget _mention() => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: Align(
      alignment: Alignment.centerLeft,
      child: WorkbenchActionButton(
        icon: AppIcons.link,
        title: '重新引用会话'.tr,
        onPressed: onMention,
      ),
    ),
  );
}
