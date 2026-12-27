import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/session/process_manager_controller.dart';
import '../../domain/ssh/operation_format.dart';
import '../../domain/ssh/process_manager.dart';
import '../components/app_copy_button.dart';
import '../components/app_icon.dart';
import '../components/app_panel_drill_down.dart';
import '../localization/app_translations.dart';
import '../navigation/app_navigation.dart';
import '../theme/app_theme.dart';
import 'operation_card.dart';
import 'operations_details_scaffold.dart';
import 'operations_panel.dart';
import 'process_details_view.dart';
import 'process_termination_dialog.dart';

class const ProcessManagerPanel({
  required super.source,
  required super.active,
  super.selectedHost,
  final ShowOperationsDetails? onShowDetails,
  super.key,
}) extends OperationsPanel<ProcessManagerSource> {
  @override
  State<ProcessManagerPanel> createState() => _ProcessManagerPanelState();
}

class _ProcessManagerPanelState
    extends
        OperationsListPanelState<
          ProcessManagerSource,
          ProcessManagerPanel,
          ProcessManagerController
        > {
  final _confirming = <String>{};
  RemoteProcess? _detailProcess;

  @override
  void clearDetails() => _detailProcess = null;

  @override
  ProcessManagerController createController(ProcessManagerSource source) =>
      ProcessManagerController(source: source);

  @override
  Widget build(BuildContext context) => ColoredBox(
    key: const ValueKey('process-manager-details'),
    color: AppTheme.terminalBackground,
    child: widget.onShowDetails != null
        ? _list()
        : AppPanelDrillDown(
            panel: _list(),
            details: switch ((panelController, _detailProcess)) {
              (final controller?, final process?) => ProcessDetailsView(
                key: const ValueKey('process-details-view'),
                process: process,
                readDetails: controller.readDetails,
                onBack: () => setState(() => _detailProcess = null),
              ),
              _ => null,
            },
          ),
  );

  Widget _list() => panelBody(
    id: 'process-manager',
    icon: AppIcons.processes,
    title: '进程管理'.tr,
    refreshLabel: '刷新进程列表'.tr,
    body: _body(),
  );

  Widget _body() {
    final controller = panelController;
    if (controller == null) return panelMessage('连接未就绪，暂无进程信息'.tr);
    return Column(
      children: [
        panelSearch('process-manager', '搜索进程'.tr, '搜索名称、PID 或用户'.tr),
        panelFilters(
          id: 'process-manager',
          countText: () => '@shown / @total 个进程'.trParams({
            'shown': '${controller.visibleProcesses.length}',
            'total': '${controller.processes.length}',
          }),
          gap: 8,
          controls: () => SizedBox(
            width: Get.locale?.languageCode == 'en' ? 152 : 136,
            child: _sortSelector(controller),
          ),
        ),
        Expanded(
          child: Obx(() {
            final entries = controller.visibleProcesses;
            final error = controller.error.value;
            final actionError = controller.actionError.value;
            final notice = controller.notice.value;
            final terminating = controller.terminating.toSet();
            final loading = controller.loading.value;
            final updated = controller.updatedAt.value;
            return Column(
              children: [
                if (error != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: Text(
                        AppTranslations.error(error),
                        key: const ValueKey('process-manager-message'),
                        style: panelSecondary.copyWith(
                          color: StatusColors.failed,
                        ),
                      ),
                    ),
                  ),
                if (actionError != null || notice != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(10, 0, 4, 8),
                    child: panelFeedback(controller, maxLines: 3),
                  ),
                Expanded(
                  child: entries.isEmpty
                      ? Center(
                          child: Padding(
                            padding: const EdgeInsets.all(16),
                            child: Text(
                              (controller.search.pending ||
                                          (updated == null && loading)
                                      ? '正在获取进程列表…'
                                      : controller.query.value.trim().isNotEmpty
                                      ? '没有匹配的进程'
                                      : '暂无进程数据')
                                  .tr,
                              style: panelSecondary,
                            ),
                          ),
                        )
                      : ListView.builder(
                          key: const ValueKey('process-manager-list'),
                          controller: listScroll,
                          padding: const EdgeInsets.fromLTRB(10, 0, 10, 12),
                          itemCount: entries.length,
                          itemBuilder: (_, index) => _processCard(
                            controller,
                            entries[index],
                            index + 1,
                            terminating.contains(
                              entries[index].process.identity,
                            ),
                          ),
                        ),
                ),
              ],
            );
          }),
        ),
      ],
    );
  }

  Widget _sortSelector(ProcessManagerController controller) => Semantics(
    label: '进程排序'.tr,
    child: shadcn.RadioGroup<ProcessSort>(
      key: const ValueKey('process-manager-sort'),
      value: controller.sort.value,
      onChanged: (value) => controller.sort.value = value,
      child: Row(
        children: [
          for (final value in ProcessSort.values) ...[
            if (value != ProcessSort.values.first) const SizedBox(width: 4),
            Expanded(
              child: Semantics(
                label: (value == ProcessSort.cpu ? 'CPU 降序' : '内存降序').tr,
                checked: controller.sort.value == value,
                inMutuallyExclusiveGroup: true,
                child: shadcn.RadioCard<ProcessSort>(
                  key: ValueKey('process-sort-${value.name}'),
                  value: value,
                  theme: const shadcn.RadioCardTheme(
                    padding: EdgeInsets.symmetric(horizontal: 4, vertical: 2),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Flexible(
                        child: Text(
                          value == ProcessSort.cpu ? 'CPU' : '内存'.tr,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 11),
                        ),
                      ),
                      const SizedBox(width: 3),
                      const AppIcon(AppIcons.arrowDown, size: 12),
                    ],
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    ),
  );

  Widget _processCard(
    ProcessManagerController controller,
    ProcessUsage usage,
    int rank,
    bool busy,
  ) {
    final process = usage.process;
    final canTerminate =
        process.canTerminate &&
        !busy &&
        !_confirming.contains(process.identity);
    return operationCard('process-card-${process.pid}', [
      Row(
        children: [
          Text(
            '#$rank',
            style: panelSecondary.copyWith(
              color: AppTheme.serverStatusCpuColor,
            ),
          ),
          const SizedBox(width: 8),
          operationCardTitle(
            processDisplayName(process.name),
            tooltip: process.name,
          ),
          const SizedBox(width: 4),
          operationCardButton(
            'process-details-${process.pid}',
            '进程详情'.tr,
            AppIcons.info,
            () => unawaited(_requestDetails(controller, process)),
          ),
          const SizedBox(width: 2),
          operationCardButton(
            'process-terminate-${process.pid}',
            (busy ? '结束中…' : '结束进程').tr,
            busy ? AppIcons.hourglass : AppIcons.square,
            canTerminate
                ? () => unawaited(_requestTermination(controller, process))
                : null,
            size: 13,
            color: StatusColors.failed,
          ),
        ],
      ),
      const SizedBox(height: 2),
      Row(
        children: [
          Flexible(
            child: Text(
              'PID ${process.pid} · ${process.user}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: panelSecondary,
            ),
          ),
          const SizedBox(width: 3),
          SizedBox.square(
            dimension: 22,
            child: AppCopyButton(
              key: ValueKey('process-copy-pid-${process.pid}'),
              text: '${process.pid}',
              size: 12,
              semanticLabel: '复制进程 ID'.tr,
            ),
          ),
        ],
      ),
      const SizedBox(height: 6),
      Row(
        key: ValueKey('process-metrics-${process.pid}'),
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Flexible(
            child: _metric(
              'CPU',
              usage.cpuPercent,
              AppIcons.cpu,
              AppTheme.serverStatusCpuColor,
            ),
          ),
          const SizedBox(width: 8),
          Flexible(
            flex: 2,
            child: _metric(
              '内存'.tr,
              usage.memoryPercent,
              AppIcons.memoryStick,
              AppTheme.serverStatusMemoryColor,
              detail: formatBinaryBytes(process.memoryBytes),
            ),
          ),
        ],
      ),
    ]);
  }

  Widget _metric(
    String label,
    double percent,
    AppIcons icon,
    Color color, {
    String? detail,
  }) {
    final percentage = '${percent.toStringAsFixed(1)}%';
    final description =
        '$label $percentage${detail == null ? '' : ' / $detail'}';
    return shadcn.Tooltip(
      tooltip: (context) => AppTheme.tooltip(context, child: Text(description)),
      child: Semantics(
        label: description,
        excludeSemantics: true,
        child: FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              AppIcon(icon, size: 12, color: color),
              const SizedBox(width: 4),
              Text(
                percentage,
                style: panelSecondary.copyWith(
                  color: color,
                  fontWeight: FontWeight.w600,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
              if (detail != null) Text(' / $detail', style: panelSecondary),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _requestDetails(
    ProcessManagerController controller,
    RemoteProcess process,
  ) async {
    if (!widget.active || controller != panelController) return;
    if (widget.onShowDetails case final show?) {
      show(
        controller.source,
        (onBack) => ProcessDetailsView(
          key: const ValueKey('process-details-view'),
          process: process,
          readDetails: (target) =>
              controller.readDetails(target, fromInspector: true),
          onBack: onBack,
        ),
      );
      return;
    }
    setState(() => _detailProcess = process);
  }

  Future<void> _requestTermination(
    ProcessManagerController controller,
    RemoteProcess process,
  ) async {
    if (!_confirming.add(process.identity)) return;
    setState(() {});
    try {
      final confirmed = await AppNavigation.dialog<bool>(
        ProcessTerminationDialog(
          key: const ValueKey('process-terminate-confirmation'),
          process: process,
          name: processDisplayName(process.name),
        ),
      );
      if (confirmed == true &&
          mounted &&
          widget.active &&
          identical(controller, panelController)) {
        await controller.terminate(process);
      }
    } finally {
      if (mounted) setState(() => _confirming.remove(process.identity));
    }
  }
}
