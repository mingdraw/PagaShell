import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';

import '../../application/session/operations_controller.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../localization/app_translations.dart';
import '../shell/workspace_visibility.dart';
import '../theme/app_theme.dart';
import 'panel_refresh_pause_button.dart';
import 'terminal_search_field.dart';
import 'terminal_tool_header.dart';

abstract class OperationsPanel<S extends Object> extends StatefulWidget {
  const OperationsPanel({
    required this.source,
    required this.active,
    this.selectedHost = true,
    super.key,
  });

  final S? source;
  final bool active;
  final bool selectedHost;
}

abstract class OperationsListPanelState<
  S extends Object,
  W extends OperationsPanel<S>,
  C extends OperationsListController
>
    extends OperationsPanelState<S, W, C> {
  final _search = TextEditingController();
  final listScroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _search.addListener(_searchChanged);
  }

  @override
  void _attach() {
    super._attach();
    _searchChanged();
  }

  void _searchChanged() {
    final controller = panelController;
    if (controller == null || controller.query.value == _search.text) return;
    controller.query.value = _search.text;
    if (listScroll.hasClients) listScroll.jumpTo(0);
  }

  @override
  void dispose() {
    _search.dispose();
    listScroll.dispose();
    super.dispose();
  }

  Widget panelSearch(String id, String label, String hint) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 10),
    child: TerminalSearchField(
      fieldKey: ValueKey('$id-search'),
      clearKey: ValueKey('$id-search-clear'),
      controller: _search,
      semanticLabel: label,
      hintText: hint,
    ),
  );

  Widget panelFilters({
    required String id,
    required String Function() countText,
    required Widget Function() controls,
    double gap = 6,
  }) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
    child: LayoutBuilder(
      builder: (_, constraints) => Obx(() {
        final count = Text(
          countText(),
          key: ValueKey('$id-count'),
          style: panelSecondary,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        );
        if (constraints.maxWidth < 256) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [count, const SizedBox(height: 5), controls()],
          );
        }
        return Row(
          children: [
            Expanded(child: count),
            SizedBox(width: gap),
            controls(),
          ],
        );
      }),
    ),
  );

  Widget panelFeedback(
    C controller, {
    Key? messageKey,
    int? maxLines,
    Iterable<String> details = const [],
  }) {
    final error = controller.actionError.value;
    final notice = controller.notice.value;
    if (error == null && notice == null) return const SizedBox.shrink();
    return Row(
      children: [
        Expanded(
          child: Text(
            error == null
                ? notice!.tr
                : [AppTranslations.error(error), ...details].join('\n'),
            key: messageKey,
            style: panelSecondary.copyWith(
              color: error == null
                  ? AppTheme.serverStatusCpuColor
                  : StatusColors.failed,
            ),
            maxLines: maxLines,
            overflow: maxLines == null ? null : TextOverflow.ellipsis,
          ),
        ),
        AppIconButton(
          semanticLabel: '关闭提示'.tr,
          tooltip: '关闭提示'.tr,
          onPressed: controller.clearActionFeedback,
          icon: const AppIcon(AppIcons.x, size: 12),
        ),
      ],
    );
  }

  Widget panelMessage(String value) => Center(
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Text(value, textAlign: TextAlign.center, style: panelSecondary),
    ),
  );
}

const panelSecondary = TextStyle(
  fontSize: 11,
  color: AppTheme.terminalMutedForeground,
);

/// 仅当面板与窗口都可见时启用采样。切换连接时先关闭旧控制器。
abstract class OperationsPanelState<
  S extends Object,
  W extends OperationsPanel<S>,
  C extends OperationsController
>
    extends State<W>
    with WorkspaceVisibilityObserver<W> {
  C? panelController;
  C createController(S source);
  void clearDetails() {}

  @override
  void initState() {
    super.initState();
    _attach();
  }

  void _attach() {
    final source = widget.source;
    panelController = source == null ? null : createController(source);
    onWorkspaceVisibilityChanged();
  }

  @override
  void onWorkspaceVisibilityChanged() =>
      panelController?.setEnabled(widget.active && workspaceVisible);

  @override
  void didUpdateWidget(W oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.source, widget.source)) {
      clearDetails();
      panelController?.onClose();
      _attach();
    } else {
      if (!widget.selectedHost) clearDetails();
      onWorkspaceVisibilityChanged();
    }
  }

  @override
  void dispose() {
    panelController?.onClose();
    super.dispose();
  }

  Widget panelBody({
    required String id,
    required AppIcons icon,
    required String title,
    required String refreshLabel,
    required Widget body,
    AppIcons refreshIcon = AppIcons.refreshCw,
    Widget? action,
  }) {
    final controller = panelController;
    return Column(
      children: [
        TerminalToolHeader(
          key: ValueKey('$id-heading'),
          id: id,
          icon: icon,
          heading: _heading(id, title, controller),
          actions: [
            if (controller is AutoRefreshController)
              PanelRefreshPauseButton(
                key: ValueKey('$id-pause'),
                paused: controller.autoRefreshPaused,
                onChanged: controller.setAutoRefreshPaused,
              ),
            ?action,
            if (controller != null)
              Obx(() {
                final loading = controller.loading.value;
                return AppIconButton(
                  key: ValueKey('$id-refresh'),
                  semanticLabel: refreshLabel,
                  tooltip: refreshLabel,
                  icon: AppIcon.refresh(
                    loading: loading,
                    idleIcon: refreshIcon,
                    size: 15,
                  ),
                  onPressed: loading || controller.busy || !widget.active
                      ? null
                      : () => unawaited(controller.refreshPanel()),
                );
              }),
          ],
        ),
        Expanded(child: body),
      ],
    );
  }

  Widget _heading(String id, String text, C? controller) {
    final title = Text(
      text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
    );
    if (controller == null) return title;
    return LayoutBuilder(
      builder: (_, constraints) => Obx(() {
        final updated = controller.updatedAt.value;
        if (updated == null) return title;
        final time = [
          updated.hour,
          updated.minute,
          updated.second,
        ].map((n) => n.toString().padLeft(2, '0')).join(':');
        final label = '更新于 @time'.trParams({'time': time});
        return Row(
          children: [
            Flexible(child: title),
            SizedBox(width: constraints.maxWidth < 130 ? 4 : 8),
            ConstrainedBox(
              constraints: BoxConstraints(maxWidth: constraints.maxWidth * .55),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  constraints.maxWidth >= 200 ? label : time,
                  semanticsLabel: label,
                  key: ValueKey('$id-updated'),
                  maxLines: 1,
                  style: const TextStyle(
                    fontSize: 10,
                    color: AppTheme.terminalMutedForeground,
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            ),
          ],
        );
      }),
    );
  }
}
