import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/session/docker_manager_controller.dart';
import '../../domain/ssh/docker_manager.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../components/app_icon.dart';
import '../components/app_menu.dart';
import '../components/app_panel_drill_down.dart';
import '../localization/app_translations.dart';
import '../navigation/app_navigation.dart';
import '../navigation/app_notice.dart';
import '../theme/app_theme.dart';
import 'docker_compose_dialog.dart';
import 'docker_container_dialog.dart';
import 'docker_details_view.dart';
import 'docker_image_dialog.dart';
import 'docker_resource_labels.dart';
import 'operation_card.dart';
import 'operations_details_scaffold.dart';
import 'operations_panel.dart';
import 'terminal_search_field.dart';

class const DockerManagerPanel({
  required super.source,
  required super.active,
  super.selectedHost,
  final Future<void> Function(DockerResource)? onOpenTerminal,
  final Future<void> Function(DockerResource)? onOpenLogs,
  final ShowOperationsDetails? onShowDetails,
  super.key,
}) extends OperationsPanel<DockerManagerSource> {
  @override
  State<DockerManagerPanel> createState() => _DockerManagerPanelState();
}

class _DockerManagerPanelState
    extends
        OperationsPanelState<
          DockerManagerSource,
          DockerManagerPanel,
          DockerManagerController
        > {
  late final _lists = {
    for (final kind in DockerResourceKind.values) kind: _listControls(kind),
  };
  DockerResource? _detailResource;
  bool _showingAction = false;
  final _opening = <String>{};

  ({TextEditingController search, ScrollController scroll}) _listControls(
    DockerResourceKind kind,
  ) {
    final search = TextEditingController();
    final scroll = ScrollController();
    search.addListener(() {
      final state = panelController?.states[kind];
      if (state == null || state.query.value == search.text) return;
      state.query.value = search.text;
      if (scroll.hasClients) scroll.jumpTo(0);
    });
    return (search: search, scroll: scroll);
  }

  @override
  void clearDetails() => _detailResource = null;

  @override
  DockerManagerController createController(DockerManagerSource source) {
    final controller = DockerManagerController(source: source);
    for (final entry in _lists.entries) {
      controller.states[entry.key]!.query.value = entry.value.search.text;
    }
    return controller;
  }

  @override
  void dispose() {
    for (final controls in _lists.values) {
      controls.search.dispose();
      controls.scroll.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ColoredBox(
    key: const ValueKey('docker-manager-panel'),
    color: AppTheme.terminalBackground,
    child: widget.onShowDetails != null
        ? _list()
        : AppPanelDrillDown(
            panel: _list(),
            details: switch ((panelController, _detailResource)) {
              (final controller?, final resource?) => _detailsView(
                controller,
                resource,
                () => setState(() => _detailResource = null),
              ),
              _ => null,
            },
          ),
  );

  Widget _detailsView(
    DockerManagerController controller,
    DockerResource resource,
    VoidCallback onBack, {
    bool fromInspector = false,
  }) => DockerDetailsView(
    key: const ValueKey('docker-details-view'),
    resource: resource,
    readDetails: (target) =>
        controller.readDetails(target, fromInspector: fromInspector),
    onBack: onBack,
    onOpenTerminal:
        resource.kind == DockerResourceKind.container &&
            widget.onOpenTerminal != null
        ? (target) =>
              unawaited(_requestTerminal(target, fromInspector: fromInspector))
        : null,
    onOpenLogs:
        resource.kind == DockerResourceKind.container &&
            widget.onOpenLogs != null
        ? (target) => unawaited(_showLogs(target, fromInspector: fromInspector))
        : null,
  );

  Widget _list() => panelBody(
    id: 'docker-manager',
    icon: AppIcons.container,
    title: 'Docker 管理'.tr,
    refreshLabel: '刷新 Docker 列表'.tr,
    body: _body(),
  );

  Widget _body() {
    final controller = panelController;
    if (controller == null) {
      return _message('连接未就绪，暂无 Docker 信息'.tr);
    }
    return Obx(() {
      final kind = controller.selected.value;
      final state = controller.current;
      final resources = state.visibleResources;
      final error = state.error.value;
      final hasData = state.updatedAt.value != null;
      final loading = state.loading.value;
      return Column(
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: _tabs(controller),
          ),
          const SizedBox(height: 10),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: TerminalSearchField(
              fieldKey: ValueKey('docker-search-${kind.name}'),
              clearKey: ValueKey('docker-search-${kind.name}-clear'),
              controller: _lists[kind]!.search,
              semanticLabel: '搜索 Docker 资源'.tr,
              hintText: '搜索名称、ID 或属性'.tr,
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '${kind.label} · ${'@shown / @total 项资源'.trParams({'shown': '${resources.length}', 'total': '${state.resources.length}'})}',
                    key: const ValueKey('docker-manager-count'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: panelSecondary,
                  ),
                ),
                if (kind == DockerResourceKind.image) ...[
                  const SizedBox(width: 6),
                  shadcn.TextButton(
                    key: const ValueKey('docker-image-cleanup'),
                    density: shadcn.ButtonDensity.compact,
                    leading: const AppIcon(AppIcons.brush, size: 13),
                    onPressed:
                        widget.active &&
                            !controller.busy &&
                            controller.canMutateImages
                        ? () => unawaited(
                            _requestImageAction(
                              controller,
                              DockerImageAction.pruneUntagged,
                            ),
                          )
                        : null,
                    child: Text(
                      '一键清理'.tr,
                      style: const TextStyle(fontSize: 11),
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (error != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  '${hasData ? '${'更新失败，显示上次数据'.tr}\n' : ''}${AppTranslations.error(error)}',
                  key: const ValueKey('docker-manager-error'),
                  style: panelSecondary.copyWith(color: StatusColors.failed),
                ),
              ),
            ),
          Expanded(
            child: resources.isEmpty
                ? _message(
                    (loading && !hasData
                            ? '正在获取 Docker 列表…'
                            : error != null && !hasData
                            ? '可点击刷新重试'
                            : !hasData && controller.autoRefreshPaused.value
                            ? '此分类尚未加载，可手动刷新'
                            : state.query.value.trim().isNotEmpty
                            ? '没有匹配的 Docker 资源'
                            : '暂无 Docker 资源')
                        .tr,
                  )
                : ListView.builder(
                    key: ValueKey('docker-list-${kind.name}'),
                    controller: _lists[kind]!.scroll,
                    padding: const EdgeInsets.fromLTRB(10, 0, 10, 12),
                    itemCount: resources.length,
                    itemBuilder: (_, index) =>
                        _resourceCard(controller, resources[index]),
                  ),
          ),
        ],
      );
    });
  }

  Widget _tabs(DockerManagerController controller) => LayoutBuilder(
    builder: (_, constraints) {
      final compact =
          Get.locale?.languageCode == 'en' && constraints.maxWidth < 400;
      String tabLabel(DockerResourceKind kind) => !compact
          ? kind.label
          : switch (kind) {
              DockerResourceKind.container => 'Ctrs',
              DockerResourceKind.image => 'Imgs',
              DockerResourceKind.volume => 'Vols',
              DockerResourceKind.network => 'Nets',
              DockerResourceKind.compose => 'Stacks',
            };
      return shadcn.TabList(
        key: const ValueKey('docker-manager-tabs'),
        index: controller.selected.value.index,
        onChanged: (index) =>
            controller.select(DockerResourceKind.values[index]),
        theme: const shadcn.TabListTheme(
          borderColor: AppTheme.terminalBorder,
          indicatorColor: AppTheme.serverStatusCpuColor,
        ),
        children: [
          for (final kind in DockerResourceKind.values)
            shadcn.TabChildWidget(
              indexed: true,
              child: Expanded(
                child: shadcn.TabItem(
                  key: ValueKey('docker-tab-${kind.name}'),
                  child: shadcn.Tooltip(
                    tooltip: (context) =>
                        AppTheme.tooltip(context, child: Text(kind.label)),
                    child: Semantics(
                      label: kind.label,
                      selected: controller.selected.value == kind,
                      excludeSemantics: true,
                      child: constraints.maxWidth >= 200
                          ? FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                tabLabel(kind),
                                style: const TextStyle(fontSize: 11),
                              ),
                            )
                          : AppIcon(kind.icon, size: 15),
                    ),
                  ),
                ),
              ),
            ),
        ],
      );
    },
  );

  Widget _resourceCard(
    DockerManagerController controller,
    DockerResource resource,
  ) => Obx(() => _resourceCardBody(controller, resource));

  Widget _resourceCardBody(
    DockerManagerController controller,
    DockerResource resource,
  ) {
    final pending = controller.pendingAction.value;
    final available = widget.active && !controller.busy;
    final running = resource.fields[DockerField.state] == 'running';
    final stoppable = const {
      'running',
      'restarting',
      'paused',
    }.contains(resource.fields[DockerField.state]);
    final powerAction = stoppable
        ? DockerContainerAction.stop
        : DockerContainerAction.start;
    final fields = switch (resource.kind) {
      DockerResourceKind.compose => [
        DockerField.status,
        DockerField.serviceCount,
        DockerField.containerCount,
      ],
      DockerResourceKind.container => [DockerField.image, DockerField.status],
      DockerResourceKind.image => [
        DockerField.tags,
        DockerField.size,
        DockerField.createdAt,
      ],
      DockerResourceKind.network ||
      DockerResourceKind.volume => [DockerField.driver, DockerField.scope],
    };
    final compose = resource.kind == DockerResourceKind.compose;
    final container = resource.kind == DockerResourceKind.container;
    final canToggle =
        available &&
        (compose
            ? controller.canMutateCompose
            : container &&
                  controller.canMutate &&
                  !const {
                    'dead',
                    'removing',
                  }.contains(resource.fields[DockerField.state]));
    Future<void> toggle() => compose
        ? _requestComposeAction(
            controller,
            resource,
            stoppable ? DockerComposeAction.stop : DockerComposeAction.start,
          )
        : _requestAction(controller, resource, powerAction);

    return operationCard('docker-card-${resource.identity}', [
      Row(
        children: [
          if (container || compose) ...[
            Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: running
                    ? AppTheme.serverStatusCpuColor
                    : AppTheme.terminalMutedForeground,
              ),
            ),
            const SizedBox(width: 6),
          ],
          operationCardTitle(resource.name),
          const SizedBox(width: 4),
          if (container || compose) ...[
            operationCardButton(
              'docker-${powerAction.name}-${resource.identity}',
              (compose
                      ? (stoppable ? '停止编排' : '启动编排')
                      : (stoppable ? '停止容器' : '启动容器'))
                  .tr,
              stoppable ? AppIcons.square : AppIcons.play,
              canToggle ? () => unawaited(toggle()) : null,
              color: stoppable ? StatusColors.failed : StatusColors.ready,
            ),
            const SizedBox(width: 2),
          ],
          operationCardButton(
            'docker-details-${resource.identity}',
            '查看 Docker 详情'.tr,
            AppIcons.info,
            available
                ? () => unawaited(_requestDetails(controller, resource))
                : null,
          ),
          if (resource.kind == DockerResourceKind.image &&
              resource.imageInUse == false) ...[
            const SizedBox(width: 2),
            operationCardButton(
              'docker-delete-image-${resource.identity}',
              '删除镜像'.tr,
              AppIcons.trash2,
              available && controller.canMutateImages
                  ? () => unawaited(
                      _requestImageAction(
                        controller,
                        DockerImageAction.delete,
                        image: resource,
                      ),
                    )
                  : null,
            ),
          ],
          if (container) ...[
            const SizedBox(width: 2),
            SizedBox.square(
              dimension: 22,
              child: AppMenuButton<String>(
                key: ValueKey('docker-more-${resource.identity}'),
                semanticLabel: '更多容器操作'.tr,
                tooltip: '更多容器操作'.tr,
                density: shadcn.ButtonDensity.compact,
                icon: const AppIcon(AppIcons.ellipsis, size: 14),
                enabled: available && !_opening.contains(resource.identity),
                items: [
                  ('container-terminal', '终端'.tr),
                  if (widget.onOpenLogs != null)
                    ('container-logs', '查看实时日志'.tr),
                  ('container-upgrade', '升级'.tr),
                  ('delete', '删除'.tr),
                ],
                icons: const {'container-logs': AppIcons.fileText},
                disabledValues: {
                  if (!running || widget.onOpenTerminal == null)
                    'container-terminal',
                  if (!controller.canMutate) ...['container-upgrade', 'delete'],
                },
                onSelected: (action) {
                  if (action == 'container-terminal') {
                    unawaited(_requestTerminal(resource));
                  } else if (action == 'container-logs') {
                    unawaited(_showLogs(resource));
                  } else {
                    unawaited(
                      _requestAction(
                        controller,
                        resource,
                        action == 'delete'
                            ? DockerContainerAction.delete
                            : DockerContainerAction.upgrade,
                      ),
                    );
                  }
                },
              ),
            ),
          ],
          if (compose) ...[
            const SizedBox(width: 2),
            SizedBox.square(
              dimension: 22,
              child: AppMenuButton<DockerComposeAction>(
                key: ValueKey('docker-more-${resource.identity}'),
                semanticLabel: '更多编排操作'.tr,
                tooltip: '更多编排操作'.tr,
                density: shadcn.ButtonDensity.compact,
                icon: const AppIcon(AppIcons.ellipsis, size: 14),
                enabled: available && controller.canMutateCompose,
                items: [
                  (DockerComposeAction.rebuild, '重建'.tr),
                  (DockerComposeAction.delete, '删除'.tr),
                ],
                destructiveValues: const {DockerComposeAction.delete},
                icons: const {DockerComposeAction.rebuild: AppIcons.rotateCw},
                onSelected: (action) => unawaited(
                  _requestComposeAction(controller, resource, action),
                ),
              ),
            ),
          ],
        ],
      ),
      if (resource.kind == DockerResourceKind.image)
        Row(
          children: [
            Expanded(child: Text(resource.shortId, style: panelSecondary)),
            Text(
              DockerField.usage.display(
                resource.fields[DockerField.usage] ?? 'unknown',
              ),
              key: ValueKey('docker-image-usage-${resource.identity}'),
              style: panelSecondary.copyWith(
                color: resource.imageInUse == true
                    ? AppTheme.serverStatusCpuColor
                    : AppTheme.terminalMutedForeground,
              ),
            ),
          ],
        )
      else if (resource.kind != DockerResourceKind.volume && !compose)
        Text(resource.shortId, style: panelSecondary),
      if (pending?.resourceId == resource.identity)
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Text(
            (pending?.composeAction != null
                    ? '正在执行编排操作…'
                    : pending?.imageAction != null
                    ? '正在处理 Docker 镜像…'
                    : '正在执行容器操作…')
                .tr,
            style: panelSecondary,
          ),
        ),
      for (final field in fields)
        if (resource.fields[field] case final value?
            when value.isNotEmpty || field == DockerField.tags)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              '${field.label} · ${field.display(value)}',
              maxLines: field == DockerField.tags ? 2 : 1,
              overflow: TextOverflow.ellipsis,
              style: panelSecondary,
            ),
          ),
    ]);
  }

  Future<void> _showLogs(
    DockerResource resource, {
    bool fromInspector = false,
  }) async {
    if (widget.active || fromInspector) await widget.onOpenLogs?.call(resource);
  }

  Future<void> _perform(
    Future<DockerActionResult> Function() run,
    String success,
    String failure, {
    bool direct = false,
    bool showWarning = true,
  }) async {
    try {
      final warning = (await run()).warning;
      if (showWarning && warning != null) {
        AppNotice.error(warning);
      } else {
        AppNotice.success(success.tr);
      }
    } on Object catch (error) {
      AppNotice.error(error is SshEngineException ? error.message : failure);
      // 启动不经对话框。其余操作失败时由对话框保留输入以便重试。
      if (!direct) rethrow;
    }
  }

  Future<void> _showAction(
    DockerManagerController controller,
    Widget dialog,
  ) async {
    if (_showingAction || controller.busy || !widget.active) return;
    _showingAction = true;
    try {
      await AppNavigation.dialog<bool>(dialog, barrierDismissible: false);
    } finally {
      _showingAction = false;
    }
  }

  Future<void> _requestAction(
    DockerManagerController controller,
    DockerResource resource,
    DockerContainerAction action,
  ) {
    final direct = action == DockerContainerAction.start;
    Future<void> run(String? image, bool force) => _perform(
      () => controller.runContainerAction(
        resource,
        action,
        targetImage: image,
        forcePull: force,
      ),
      switch (action) {
        DockerContainerAction.start => '容器已启动',
        DockerContainerAction.stop => '容器已停止',
        DockerContainerAction.upgrade => '容器已升级',
        DockerContainerAction.delete => '容器已删除',
      },
      'Docker 容器操作失败，请刷新列表检查',
      direct: direct,
    );
    if (direct) return run(null, false);
    return _showAction(
      controller,
      DockerContainerDialog(
        key: ValueKey('docker-${action.name}-dialog'),
        container: resource,
        action: action,
        onConfirm: run,
      ),
    );
  }

  Future<void> _requestComposeAction(
    DockerManagerController controller,
    DockerResource resource,
    DockerComposeAction action,
  ) {
    final direct = action == DockerComposeAction.start;
    Future<void> run() => _perform(
      () => controller.runComposeAction(resource, action),
      switch (action) {
        DockerComposeAction.start => '编排已启动',
        DockerComposeAction.stop => '编排已停止',
        DockerComposeAction.rebuild => '编排已重建',
        DockerComposeAction.delete => '编排已删除',
      },
      'Docker 编排操作失败，请刷新列表检查',
      direct: direct,
    );
    if (direct) return run();
    return _showAction(
      controller,
      DockerComposeDialog(project: resource, action: action, onConfirm: run),
    );
  }

  Future<void> _requestImageAction(
    DockerManagerController controller,
    DockerImageAction action, {
    DockerResource? image,
  }) => _showAction(
    controller,
    DockerImageDialog(
      key: ValueKey('docker-image-${action.name}-dialog'),
      action: action,
      image: image,
      onConfirm: (selectedAction) => _perform(
        () => controller.runImageAction(selectedAction, image: image),
        switch (selectedAction) {
          DockerImageAction.delete => '镜像已删除',
          DockerImageAction.pruneUntagged => '无标签镜像清理完成',
          DockerImageAction.pruneUnused => '未使用镜像清理完成',
        },
        'Docker 镜像操作失败，请刷新列表检查',
        showWarning: false,
      ),
    ),
  );

  Widget _message(String message) => Center(
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Text(message, style: panelSecondary, textAlign: TextAlign.center),
    ),
  );

  Future<void> _requestDetails(
    DockerManagerController controller,
    DockerResource resource,
  ) async {
    if (!widget.active || controller != panelController) return;
    if (widget.onShowDetails case final show?) {
      show(
        controller.source,
        (onBack) =>
            _detailsView(controller, resource, onBack, fromInspector: true),
      );
      return;
    }
    setState(() => _detailResource = resource);
  }

  Future<void> _requestTerminal(
    DockerResource resource, {
    bool fromInspector = false,
  }) async {
    final open = widget.onOpenTerminal;
    if (open == null ||
        (!widget.active && !fromInspector) ||
        !_opening.add(resource.identity)) {
      return;
    }
    setState(() {});
    try {
      await open(resource);
    } on Object {
      // 容器终端的失败原因及重试入口由会话页签展示，菜单不重复弹出提示。
    } finally {
      if (mounted) setState(() => _opening.remove(resource.identity));
    }
  }
}
