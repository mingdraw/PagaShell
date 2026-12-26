import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../components/app_brand_icon.dart';
import '../components/app_icon.dart';
import '../components/app_list_row.dart';
import '../theme/app_theme.dart';
import '../workbench/workbench_controls.dart';
import '../workbench/workbench_icon_well.dart';

/// AI 模式欢迎页沿用工作台的横向标题，与下方输入框对齐。
class AgentWelcomeHeader extends StatelessWidget {
  const AgentWelcomeHeader({required this.onConfigure, super.key});

  final VoidCallback? onConfigure;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final scale = MediaQuery.textScalerOf(context).scale(13) / 13;
      final narrow = constraints.maxWidth < 480 * scale;
      final setup = onConfigure == null
          ? null
          : WorkbenchPrimaryButton(
              buttonKey: const ValueKey('agent-configure-model'),
              label: '配置 AI 模型'.tr,
              onPressed: onConfigure,
            );
      final stacked = setup != null && constraints.maxWidth < 620 * scale;
      return SingleChildScrollView(
        key: const ValueKey('ai-welcome'),
        primary: false,
        padding: const EdgeInsets.only(top: 8, bottom: 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 12,
          children: [
            Row(
              spacing: 10,
              children: [
                AppBrandIcon(size: narrow ? 38 : 46),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    spacing: 4,
                    children: [
                      Text(
                        '今天想排查什么？'.tr,
                        style: narrow
                            ? AppTheme.workbenchPageTitleStyle
                            : AppTheme.workbenchTitleStyle,
                      ),
                      Text(
                        (setup == null
                                ? '直接提问，或用 @ 引用已连接的会话。'
                                : '先配置 AI 模型，即可开始对话。')
                            .tr,
                        style: TextStyle(
                          fontSize: 13,
                          color: AppTheme.workbenchSecondary(context),
                        ),
                      ),
                    ],
                  ),
                ),
                if (!stacked) ?setup,
              ],
            ),
            if (stacked) setup,
          ],
        ),
      );
    },
  );
}

/// 快捷提问只写入草稿，不触发发送。
class AgentPromptActions extends StatelessWidget {
  const AgentPromptActions({required this.onInsert, super.key});

  final ValueChanged<String> onInsert;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final scale = MediaQuery.textScalerOf(context).scale(13) / 13;
      final width = constraints.maxWidth / scale;
      final compact = width < 520;
      final detailed = width >= 680;
      final prompts = [
        (
          AppIcons.statusOverview,
          AppTheme.workbenchAccent(context),
          '服务器巡检',
          '检查服务与资源用量',
          '全面巡检服务器状态与资源瓶颈',
        ),
        (
          AppIcons.fileText,
          AppTheme.workbenchToolBlue(context),
          '日志分析',
          '定位近期报错原因',
          '分析最近的错误日志，归纳异常原因和排查建议',
        ),
        (
          AppIcons.activity,
          AppTheme.workbenchToolIndigo(context),
          '性能排查',
          '分析 CPU、内存与磁盘负载',
          '检查 CPU、内存和磁盘负载，分析性能瓶颈',
        ),
      ];
      final radius = BorderRadius.circular(AppTheme.workbenchPanelRadius);
      return Row(
        key: const ValueKey('ai-prompt-actions'),
        spacing: compact ? 6 : 12,
        children: [
          for (final (icon, color, label, description, prompt) in prompts)
            Expanded(
              child: shadcn.Tooltip(
                tooltip: (context) =>
                    AppTheme.tooltip(context, child: Text(prompt.tr)),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: AppTheme.workbenchSurface(context),
                    gradient: AppTheme.glassHighlight(context, panel: true),
                    borderRadius: radius,
                    boxShadow: AppTheme.workbenchCardShadow(context),
                    border: Border.all(
                      color: AppTheme.workbenchBorder(context),
                    ),
                  ),
                  child: AppSurfaceAction(
                    key: ValueKey('ai-prompt-${icon.name}'),
                    onTap: () => onInsert(prompt.tr),
                    hoverColor: AppTheme.workbenchTint(context, selected: true),
                    borderRadius: radius,
                    child: Padding(
                      padding: EdgeInsets.symmetric(
                        horizontal: compact ? 4 : 12,
                        vertical: 11,
                      ),
                      child: compact
                          ? Column(
                              mainAxisSize: MainAxisSize.min,
                              spacing: 6,
                              children: [
                                AppIcon(icon, size: 17, color: color),
                                SizedBox(
                                  height: width < 300 ? 12 * 2.4 * scale : null,
                                  child: Center(
                                    child: Text(
                                      label.tr,
                                      maxLines: width < 300 ? 2 : 1,
                                      textAlign: TextAlign.center,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 12,
                                        height: 1.2,
                                        fontWeight: FontWeight.w500,
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            )
                          : Row(
                              spacing: 10,
                              children: [
                                WorkbenchIconWell(
                                  icon: icon,
                                  color: color,
                                  tinted: true,
                                ),
                                Expanded(
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    spacing: 3,
                                    children: [
                                      Text(
                                        label.tr,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          fontSize: 13,
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                      if (detailed)
                                        Text(
                                          description.tr,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 12,
                                            color: AppTheme.workbenchSecondary(
                                              context,
                                            ),
                                          ),
                                        ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      );
    },
  );
}
