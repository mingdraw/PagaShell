import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/session/network_ports_controller.dart';
import '../../domain/ssh/network_ports.dart';
import '../../domain/ssh/process_manager.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../components/app_copy_button.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_menu.dart';
import '../components/app_panel_drill_down.dart';
import '../localization/app_translations.dart';
import '../navigation/app_navigation.dart';
import '../navigation/app_notice.dart';
import '../theme/app_theme.dart';
import 'network_port_termination_dialog.dart';
import 'operations_details_scaffold.dart';
import 'operations_panel.dart';
import 'process_details_view.dart';
import 'process_termination_dialog.dart';

class NetworkPortsPanel extends OperationsPanel<NetworkPortsSource> {
  const NetworkPortsPanel({
    required super.source,
    required super.active,
    super.selectedHost,
    this.hostname,
    this.onShowDetails,
    super.key,
  });
  final String? hostname;
  final ShowOperationsDetails? onShowDetails;
  @override
  State<NetworkPortsPanel> createState() => _NetworkPortsPanelState();
}

class _NetworkPortsPanelState
    extends
        OperationsListPanelState<
          NetworkPortsSource,
          NetworkPortsPanel,
          NetworkPortsController
        > {
  bool _showingTermination = false;
  String? _lookingUpPort;
  RemoteProcess? _detailProcess;

  @override
  void clearDetails() => _detailProcess = null;

  @override
  NetworkPortsController createController(NetworkPortsSource source) =>
      NetworkPortsController(source: source);

  @override
  Widget build(BuildContext context) => ColoredBox(
    key: const ValueKey('network-ports-panel'),
    color: AppTheme.terminalBackground,
    child: widget.onShowDetails != null
        ? _list()
        : AppPanelDrillDown(
            panel: _list(),
            details: switch ((panelController, _detailProcess)) {
              (final controller?, final process?) => ProcessDetailsView(
                key: const ValueKey('process-details-view'),
                process: process,
                readDetails: controller.readProcessDetails,
                onBack: () => setState(() => _detailProcess = null),
              ),
              _ => null,
            },
          ),
  );

  Widget _list() => panelBody(
    id: 'network-ports',
    icon: AppIcons.networkPorts,
    title: '网络端口'.tr,
    refreshLabel: '刷新网络端口'.tr,
    body: _body(),
  );

  Widget _body() {
    final controller = panelController;
    if (controller == null) return panelMessage('连接未就绪，暂无网络端口信息'.tr);
    return Column(
      children: [
        panelSearch('network-ports', '搜索网络端口'.tr, '搜索端口号或进程名'.tr),
        panelFilters(
          id: 'network-ports',
          countText: () => '@shown / @total 个端口'.trParams({
            'shown': '${controller.visiblePorts.length}',
            'total': '${controller.ports.length}',
          }),
          controls: () => SizedBox(
            width: 156,
            child: shadcn.RadioGroup<NetworkPortsFilter>(
              value: controller.filter.value,
              onChanged: (value) => controller.filter.value = value,
              child: Row(
                children: [
                  for (final filter in NetworkPortsFilter.values) ...[
                    if (filter != NetworkPortsFilter.all)
                      const SizedBox(width: 4),
                    Expanded(
                      child: shadcn.RadioCard<NetworkPortsFilter>(
                        key: ValueKey('network-ports-filter-${filter.name}'),
                        value: filter,
                        theme: const shadcn.RadioCardTheme(
                          padding: EdgeInsets.symmetric(
                            horizontal: 3,
                            vertical: 2,
                          ),
                        ),
                        child: Center(
                          child: Text(
                            filter == NetworkPortsFilter.all
                                ? '全部'.tr
                                : filter.name.toUpperCase(),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 11),
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
        Expanded(
          child: Obx(() {
            final entries = controller.visiblePorts;
            final actionError = controller.actionError.value;
            final error = controller.error.value;
            final notice = controller.notice.value;
            final failures = controller.actionFailures.toList();
            final loading = controller.loading.value;
            final hasData = controller.updatedAt.value != null;
            final limited = controller.limited.value;
            final missing = controller.missingOwners.value;
            return LayoutBuilder(
              builder: (_, constraints) => Column(
                children: [
                  if (error != null ||
                      limited ||
                      missing ||
                      actionError != null ||
                      notice != null)
                    ConstrainedBox(
                      constraints: BoxConstraints(
                        maxHeight: constraints.maxHeight * .4,
                      ),
                      child: SingleChildScrollView(
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              if (limited || missing)
                                Text(
                                  (limited
                                          ? '当前权限可能无法显示全部端口及进程信息'
                                          : '部分端口的进程信息不可见')
                                      .tr,
                                  key: const ValueKey(
                                    'network-ports-permissions',
                                  ),
                                  style: panelSecondary,
                                ),
                              if (error != null)
                                Text(
                                  '${hasData ? '${'更新失败，显示上次数据'.tr}\n' : ''}${AppTranslations.error(error)}',
                                  key: const ValueKey('network-ports-message'),
                                  style: panelSecondary.copyWith(
                                    color: StatusColors.failed,
                                  ),
                                ),
                              if (actionError != null || notice != null)
                                panelFeedback(
                                  controller,
                                  details: [
                                    for (final failure in failures)
                                      'PID ${failure.pid} · ${AppTranslations.error(failure.message)}',
                                  ],
                                ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  Expanded(
                    child: entries.isEmpty
                        ? panelMessage(
                            (controller.search.pending || (loading && !hasData)
                                    ? '正在获取网络端口…'
                                    : error != null && !hasData
                                    ? '可点击刷新重试'
                                    : controller.query.value
                                              .trim()
                                              .isNotEmpty ||
                                          controller.filter.value !=
                                              NetworkPortsFilter.all
                                    ? '没有匹配的网络端口'
                                    : '暂无监听端口')
                                .tr,
                          )
                        : ListView.builder(
                            key: const ValueKey('network-ports-list'),
                            controller: listScroll,
                            padding: const EdgeInsets.fromLTRB(10, 0, 10, 12),
                            itemCount: entries.length,
                            itemBuilder: (_, index) =>
                                _card(controller, entries[index]),
                          ),
                  ),
                ],
              ),
            );
          }),
        ),
      ],
    );
  }

  Widget _card(NetworkPortsController controller, ListeningNetworkPort port) {
    final owners = port.processes.where((item) => item.pid > 0).toList();
    return Padding(
      key: ValueKey('network-port-${port.identity}'),
      padding: const EdgeInsets.only(bottom: 6),
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: AppTheme.terminalBackground,
          border: Border.all(color: AppTheme.terminalBorder),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  _portNumber(port),
                  const SizedBox(width: 8),
                  Text(
                    port.protocol.name.toUpperCase(),
                    style: panelSecondary.copyWith(
                      color: port.protocol == NetworkPortProtocol.tcp
                          ? AppTheme.serverStatusCpuColor
                          : AppTheme.serverStatusMemoryColor,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(child: _processLink(controller, port, owners)),
                  const SizedBox(width: 4),
                  if (owners.isNotEmpty)
                    SizedBox.square(
                      dimension: 22,
                      child: AppCopyButton(
                        key: ValueKey('network-port-copy-pid-${port.identity}'),
                        text: owners
                            .map((owner) => owner.pid)
                            .toSet()
                            .join(','),
                        semanticLabel: '复制进程 ID'.tr,
                      ),
                    ),
                  SizedBox.square(
                    dimension: 22,
                    child: port.processes.isEmpty
                        ? _stopButton(controller, port)
                        : Obx(() => _stopButton(controller, port)),
                  ),
                ],
              ),
              for (final address in port.addresses)
                Padding(
                  padding: const EdgeInsets.only(top: 5),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        address.ipv6 ? 'IPv6' : 'IPv4',
                        style: panelSecondary,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: shadcn.SelectableText(
                          address.endpoint(port.port),
                          style: panelSecondary.copyWith(
                            color: AppTheme.terminalForeground,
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
    );
  }

  Widget _portNumber(ListeningNetworkPort port) {
    final number = Text(
      '${port.port}',
      style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
    );
    final hostname = widget.hostname;
    if (hostname == null || hostname.isEmpty) return number;
    final address = hostname.contains(':') && !hostname.startsWith('[')
        ? '[$hostname]'
        : hostname;
    return AppIconButton.text(
      key: ValueKey('network-port-copy-host-${port.identity}'),
      semanticLabel: '复制主机端口'.tr,
      tooltip: '复制主机端口'.tr,
      density: shadcn.ButtonDensity.compact,
      icon: number,
      onPressed: () async {
        if (await copyAppText('$address:${port.port}') && mounted) {
          AppNotice.success('已复制');
        }
      },
    );
  }

  String _processLabel(NetworkPortProcess process) =>
      '${process.name.isEmpty ? '进程'.tr : process.name} (${process.pid})';

  Widget _processLink(
    NetworkPortsController controller,
    ListeningNetworkPort port,
    List<NetworkPortProcess> owners,
  ) {
    final showDetails =
        widget.active && controller.canTerminate && owners.isNotEmpty;
    final text = Text(
      owners.isEmpty ? '进程信息不可见'.tr : owners.map(_processLabel).join(' · '),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: showDetails
          ? panelSecondary.copyWith(decoration: TextDecoration.underline)
          : panelSecondary,
    );
    return Align(
      alignment: Alignment.centerRight,
      child: showDetails
          ? Builder(
              builder: (anchor) => shadcn.TextButton(
                key: ValueKey('network-port-process-${port.identity}'),
                size: shadcn.ButtonSize.small,
                density: shadcn.ButtonDensity.compact,
                onPressed: _lookingUpPort != null
                    ? null
                    : () {
                        if (owners.length == 1) {
                          unawaited(
                            _openProcess(controller, port, owners.single),
                          );
                        } else {
                          shadcn.showDropdown<void>(
                            context: anchor,
                            builder: (_) => shadcn.DropdownMenu(
                              children: appMenuItems(
                                [
                                  for (final owner in owners)
                                    (owner, _processLabel(owner)),
                                ],
                                (owner) => unawaited(
                                  _openProcess(controller, port, owner),
                                ),
                              ),
                            ),
                          );
                        }
                      },
                child: _lookingUpPort == port.identity
                    ? const SizedBox.square(
                        key: ValueKey('network-port-process-loading'),
                        dimension: 12,
                        child: shadcn.CircularProgressIndicator(),
                      )
                    : text,
              ),
            )
          : text,
    );
  }

  Future<void> _openProcess(
    NetworkPortsController controller,
    ListeningNetworkPort port,
    NetworkPortProcess owner,
  ) async {
    if (_lookingUpPort != null) return;
    setState(() => _lookingUpPort = port.identity);
    final RemoteProcess process;
    try {
      process = await controller.locateProcess(port, owner);
    } on Object catch (error) {
      if (mounted && widget.active && panelController == controller) {
        AppNotice.error(
          error is SshEngineException ? error.message : '无法读取进程详情，请重试',
        );
      }
      return;
    } finally {
      if (mounted) setState(() => _lookingUpPort = null);
    }
    if (!mounted || !widget.active || panelController != controller) return;
    if (widget.onShowDetails case final show?) {
      show(
        controller.source,
        (onBack) => ProcessDetailsView(
          key: const ValueKey('process-details-view'),
          process: process,
          readDetails: (target) =>
              controller.readProcessDetails(target, fromInspector: true),
          onBack: onBack,
        ),
      );
      return;
    }
    setState(() => _detailProcess = process);
  }

  Widget _stopButton(
    NetworkPortsController controller,
    ListeningNetworkPort port,
  ) {
    final busy = port.processes.any(
      (p) =>
          controller.preparing.contains(p.pid) ||
          controller.terminating.contains(p.pid),
    );
    final canStop = controller.canTerminatePort(port);
    final available = widget.active && !_showingTermination && !busy && canStop;
    final icon = AppIcon(
      busy ? AppIcons.hourglass : AppIcons.square,
      size: 13,
      color: available ? StatusColors.failed : AppTheme.terminalMutedForeground,
    );
    return SizedBox.square(
      dimension: 22,
      child: AppIconButton(
        key: ValueKey('network-port-stop-${port.identity}'),
        semanticLabel: '结束全部进程'.tr,
        tooltip: (canStop ? '结束此端口的全部进程' : '无法核对此端口的全部进程').tr,
        density: shadcn.ButtonDensity.compact,
        icon: icon,
        onPressed: available
            ? () => unawaited(_requestTermination(controller, port))
            : null,
      ),
    );
  }

  Future<void> _requestTermination(
    NetworkPortsController controller,
    ListeningNetworkPort port,
  ) async {
    if (_showingTermination || !widget.active) return;
    setState(() => _showingTermination = true);
    try {
      final processes = await controller.prepareTermination(port);
      if (processes == null ||
          processes.isEmpty ||
          !mounted ||
          !widget.active ||
          !identical(controller, panelController)) {
        return;
      }
      final confirmed = await AppNavigation.dialog<bool>(
        processes.length == 1
            ? ProcessTerminationDialog(
                key: const ValueKey('network-port-terminate-confirmation'),
                process: processes.single,
                name: processes.single.name.split('/').last.isEmpty
                    ? processes.single.name
                    : processes.single.name.split('/').last,
              )
            : NetworkPortTerminationDialog(
                key: const ValueKey('network-port-terminate-confirmation'),
                port: port,
                processes: processes,
              ),
      );
      if (confirmed == true &&
          mounted &&
          widget.active &&
          identical(controller, panelController)) {
        await controller.terminate(port, processes);
      }
    } finally {
      if (mounted) setState(() => _showingTermination = false);
    }
  }
}
