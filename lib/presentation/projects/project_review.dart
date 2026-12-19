import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/projects/project_client.dart';
import '../../application/projects/project_tools.dart';
import '../ai/agent_action_cards.dart';
import '../components/app_dialog.dart';
import '../navigation/app_navigation.dart';

Future<bool> showProjectReview(ProjectReview request) async {
  final title = switch (request.tool) {
    ProjectTool.apply => '应用远端补丁',
    ProjectTool.rollback => '回滚远端补丁',
    ProjectTool.taskStart => '运行远端预设任务',
    ProjectTool.taskCancel => '取消远端任务',
    ProjectTool.lsp => '查询远端语言服务器',
    _ => throw StateError('Unexpected review'),
  };
  final caller = switch (request.caller) {
    ProjectCaller.desktop => '项目中心'.tr,
    ProjectCaller.agent => '内置 Agent'.tr,
    ProjectCaller.mcp => '外部 MCP 客户端'.tr,
  };
  return await AppNavigation.dialog<bool>(
        Obx(
          () => request.expired
              ? AppDialog(
                  title: Text('本次审批已失效'.tr),
                  content: Text('连接、授权或请求已结束，请重新发起操作。'.tr),
                  actions: [
                    shadcn.PrimaryButton(
                      key: const ValueKey('project-expired-close'),
                      onPressed: () => AppNavigation.closeDialog(result: false),
                      child: Text('关闭'.tr),
                    ),
                  ],
                )
              : AppDialog(
                  key: const ValueKey('project-review'),
                  title: Text(title.tr),
                  maxWidth: 760,
                  scrollable: true,
                  content: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    mainAxisSize: MainAxisSize.min,
                    spacing: 12,
                    children: [
                      Text(
                        '$caller  ·  ${request.target.name}  ·  ${request.target.address}',
                      ),
                      Text(request.target.selector),
                      Text(
                        request.summary,
                        style: const TextStyle(
                          fontFamily: 'Cascadia Mono',
                          fontSize: 13,
                        ),
                      ),
                      if (request.tool == ProjectTool.rollback)
                        Text('以下为原始修改，批准后将反向恢复。'.tr),
                      if (request.diff case final diff?)
                        UnifiedDiffView(diffText: diff, code: true),
                      if (request.tool == ProjectTool.taskStart ||
                          request.tool == ProjectTool.lsp)
                        Text('远端程序将以 SSH 用户身份运行，可能执行项目中的代码。仅批准可信项目和预设。'.tr),
                    ],
                  ),
                  actions: [
                    shadcn.OutlineButton(
                      key: const ValueKey('project-deny'),
                      onPressed: () => AppNavigation.closeDialog(result: false),
                      child: Text('拒绝'.tr),
                    ),
                    shadcn.PrimaryButton(
                      key: const ValueKey('project-approve'),
                      onPressed: () => AppNavigation.closeDialog(result: true),
                      child: Text('仅批准本次'.tr),
                    ),
                  ],
                ),
        ),
        barrierDismissible: false,
      ) ??
      false;
}
