import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/session/crontab_controller.dart';
import '../../domain/ssh/crontab.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/cron_description.dart';
import '../localization/app_translations.dart';
import '../navigation/app_navigation.dart';
import '../theme/app_theme.dart';
import 'crontab_dialog.dart';
import 'operations_panel.dart';

class CrontabPanel extends OperationsPanel<CrontabSource> {
  const CrontabPanel({
    required super.source,
    required super.active,
    required this.hostname,
    required this.isCurrent,
    super.key,
  });

  final String hostname;
  final bool Function() isCurrent;

  @override
  State<CrontabPanel> createState() => _CrontabPanelState();
}

class _CrontabPanelState
    extends
        OperationsListPanelState<
          CrontabSource,
          CrontabPanel,
          CrontabController
        > {
  bool _dialogOpen = false;

  @override
  CrontabController createController(CrontabSource source) =>
      CrontabController(source, endpoint: widget.hostname);

  Future<void> _open(
    CrontabController controller, {
    CronJob? job,
    bool deleting = false,
  }) async {
    final base = controller.snapshot.value;
    if (base == null || !controller.canEdit || _dialogOpen || !widget.active) {
      return;
    }
    _dialogOpen = true;
    try {
      await AppNavigation.dialog<bool>(
        CrontabDialog(
          table: base,
          hostname: widget.hostname,
          serverTime: controller.serverNow,
          job: job,
          deleting: deleting,
          onSave: (content) {
            if (!mounted ||
                !widget.active ||
                !widget.isCurrent() ||
                !identical(controller, panelController)) {
              throw const SshEngineException('定时任务列表已失效，请刷新后重试');
            }
            return controller.save(base, content);
          },
        ),
        barrierDismissible: false,
      );
    } finally {
      _dialogOpen = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final controller = panelController;
    return ColoredBox(
      key: const ValueKey('crontab-panel'),
      color: AppTheme.terminalBackground,
      child: panelBody(
        id: 'crontab',
        icon: AppIcons.calendarClock,
        title: '定时任务'.tr,
        refreshLabel: '刷新定时任务'.tr,
        action: controller == null
            ? null
            : Obx(
                () => AppIconButton(
                  key: const ValueKey('crontab-create'),
                  semanticLabel: '新增定时任务'.tr,
                  tooltip: '新增定时任务'.tr,
                  icon: const AppIcon(AppIcons.plus, size: 15),
                  onPressed: controller.canEdit && widget.active
                      ? () => _open(controller)
                      : null,
                ),
              ),
        body: controller == null
            ? panelMessage('连接未就绪，暂无定时任务'.tr)
            : Obx(() => _body(controller)),
      ),
    );
  }

  Widget _body(CrontabController controller) {
    final table = controller.snapshot.value;
    final error = controller.error.value;
    if (table == null) {
      return panelMessage(
        error == null ? '正在读取定时任务…'.tr : AppTranslations.error(error),
      );
    }
    final jobs = controller.visibleJobs;
    final writable = controller.canEdit && widget.active;
    return Column(
      children: [
        panelSearch('crontab', '搜索定时任务'.tr, '搜索命令或 cron 表达式'.tr),
        Expanded(
          child: ListView.builder(
            key: const ValueKey('crontab-list'),
            controller: listScroll,
            padding: const EdgeInsets.fromLTRB(10, 0, 10, 12),
            itemCount: 1 + (jobs.isEmpty ? 1 : jobs.length),
            itemBuilder: (context, index) {
              if (index == 0) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 10),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              '${table.login}@${widget.hostname}',
                              key: const ValueKey('crontab-target'),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: panelSecondary,
                            ),
                          ),
                          const SizedBox(width: 6),
                          Text(
                            '共 @count 项'.trParams({'count': '${jobs.length}'}),
                            key: const ValueKey('crontab-count'),
                            style: panelSecondary,
                          ),
                        ],
                      ),
                    ),
                    if (table.unparsedLines > 0)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Text(
                          '另有 @count 行无法识别，保存时将原样保留'.trParams({
                            'count': '${table.unparsedLines}',
                          }),
                          style: panelSecondary,
                        ),
                      ),
                    if (error != null)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Text(
                          AppTranslations.error(error),
                          key: const ValueKey('crontab-error'),
                          style: panelSecondary.copyWith(
                            color: StatusColors.failed,
                          ),
                        ),
                      ),
                    Obx(
                      () => panelFeedback(
                        controller,
                        messageKey: const ValueKey('crontab-feedback'),
                      ),
                    ),
                  ],
                );
              }
              if (jobs.isEmpty) {
                return panelMessage(
                  table.jobs.isEmpty ? '暂无定时任务，点击右上角「+」新增'.tr : '没有匹配的定时任务'.tr,
                );
              }
              final job = jobs[index - 1];
              return _row(controller, job, writable);
            },
          ),
        ),
      ],
    );
  }

  Widget _row(CrontabController controller, CronJob job, bool writable) {
    final description = job.schedule?.description ?? '自定义周期'.tr;
    return Padding(
      key: ValueKey('crontab-job-${job.lineNumber}'),
      padding: const EdgeInsets.only(bottom: 8),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: AppTheme.terminalControlBackground,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: AppTheme.terminalBorder),
        ),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(11, 6, 7, 10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      description,
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  AppIconButton(
                    key: ValueKey('crontab-edit-${job.lineNumber}'),
                    semanticLabel: '编辑定时任务'.tr,
                    tooltip: '编辑定时任务'.tr,
                    icon: const AppIcon(AppIcons.pencil, size: 14),
                    onPressed: writable
                        ? () => _open(controller, job: job)
                        : null,
                  ),
                  AppIconButton(
                    key: ValueKey('crontab-delete-${job.lineNumber}'),
                    semanticLabel: '删除定时任务'.tr,
                    tooltip: '删除定时任务'.tr,
                    icon: const AppIcon(AppIcons.trash2, size: 14),
                    onPressed: writable
                        ? () => _open(controller, job: job, deleting: true)
                        : null,
                  ),
                ],
              ),
              Text(
                [job.expression, ?job.timeZone].join('  ·  '),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  color: AppTheme.serverStatusCpuColor,
                  fontFamily: 'JetBrains Mono',
                  fontSize: 11,
                ),
              ),
              const SizedBox(height: 6),
              shadcn.Tooltip(
                tooltip: (_) => shadcn.TooltipContainer(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 460),
                    child: Text(
                      job.command,
                      maxLines: 8,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
                child: Text(
                  job.command,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: AppTheme.terminalForeground,
                    fontFamily: 'JetBrains Mono',
                    fontSize: 12,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
