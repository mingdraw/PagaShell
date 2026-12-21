import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/forward/x11_forwarding_controller.dart';
import '../../application/gateways/gateway_controller.dart';
import '../../application/session/session.dart';
import '../../domain/entities/host.dart';
import '../../domain/gateways/gateway_chain.dart';
import '../../domain/ssh/x11_forwarding.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/connection_tree_select_popup.dart';
import '../navigation/app_notice.dart';
import '../shell/connect_flow.dart';
import '../shell/session_presentation.dart';
import '../shell/widgets/reorderable_host_card.dart';
import '../theme/app_theme.dart';
import 'x11_status.dart';

class X11ForwardCenterPanel extends StatefulWidget {
  const X11ForwardCenterPanel({super.key});

  @override
  State<X11ForwardCenterPanel> createState() => _X11ForwardCenterPanelState();
}

class _X11ForwardCenterPanelState extends State<X11ForwardCenterPanel> {
  final _center = Get.find<X11ForwardingController>();
  final _scroll = ScrollController();
  final _search = TextEditingController();
  final _popover = shadcn.OverlayController();
  final _keys = <String, GlobalKey>{};
  late final Worker _focus;
  String? _dragging;
  String _query = '';

  @override
  void initState() {
    super.initState();
    if (_center.displayStatus.value == null) unawaited(_center.checkDisplay());
    _search.addListener(() {
      final query = _search.text.trim().toLowerCase();
      if (_query != query) setState(() => _query = query);
    });
    _focus = ever(_center.focusedHostId, _reveal);
    _reveal(_center.focusedHostId.value);
  }

  void _reveal(String? id) {
    if (id == null || !mounted) return;
    _search.clear();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final target = _keys[id]?.currentContext;
      if (target != null) {
        unawaited(
          Scrollable.ensureVisible(
            target,
            alignment: 0.1,
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOut,
          ),
        );
      }
    });
  }

  @override
  void dispose() {
    _focus.dispose();
    _popover.close();
    _scroll.dispose();
    _search.dispose();
    super.dispose();
  }

  Future<void> _save(Future<void> Function() action) async {
    try {
      await action();
    } on StateError catch (error) {
      AppNotice.error(error.message.tr);
    } on Object {
      AppNotice.error('无法保存 X11 服务列表，请重试'.tr);
    }
  }

  Future<void> _stop([String? id]) async {
    try {
      if (id == null) {
        await _center.stopAll();
      } else {
        await _center.stop(id);
      }
    } on Object {
      AppNotice.error('无法停止 X11 转发，请关闭对应终端'.tr);
    }
  }

  void _add(String id, {int? insertAt}) =>
      unawaited(_save(() => _center.addService(id, insertAt: insertAt)));

  Future<void> _pick(BuildContext anchor) async {
    final id = await toggleConnectionTreeMenu(
      anchor,
      controller: _popover,
      popupKey: const ValueKey('global-x11-add-service-popover'),
      popup: ConnectionTreeSelectPopup.sshServices(
        keyPrefix: 'global-x11-add-service',
        optionKeyPrefix: 'global-x11-pick-svc',
        candidates: () => _center.availableServicesToAdd,
      ),
    );
    if (mounted && id != null) _add(id);
  }

  Future<void> _remove(Host host) async {
    if (!await confirmHostCardRemoval(host, HostCardGroup.x11) || !mounted) {
      return;
    }
    await _save(() => _center.removeService(host.id));
  }

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    return Obx(() {
      final services = _center.orderedServices;
      final byHost = _center.terminals;
      final byDaemon = _center.daemonRuntimes;
      final summary = WorkspaceCenter.x11.status();
      final active =
          _center.hasPending ||
          byHost.values.any((s) => s.x11Active) ||
          _center.hasActiveDaemonTunnels;
      final display = _center.displayStatus.value ?? X11Status.requesting;
      final ids = {for (final h in services) h.id};
      _keys.removeWhere((k, _) => !ids.contains(k));
      final cards = <Widget>[
        for (final (index, host) in services.indexed)
          if (_query.isEmpty ||
              '${host.name} ${host.address}'.toLowerCase().contains(_query))
            _card(
              host,
              byHost[host.id],
              byDaemon[host.id],
              index,
              services,
              colors,
              display == X11Status.ready,
            ),
      ];
      final muted = TextStyle(fontSize: 12, color: colors.mutedForeground);
      return Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Wrap(
              spacing: 12,
              runSpacing: 6,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                WorkspaceCenter.x11.panelHeading(
                  summary.detail,
                  summary.dot ?? StatusColors.closed,
                  dotKey: const ValueKey('global-x11-status-dot'),
                ),
                if (active)
                  shadcn.DestructiveButton(
                    key: const ValueKey('global-x11-stop-all'),
                    size: shadcn.ButtonSize.small,
                    leading: const AppIcon(AppIcons.square, size: 14),
                    onPressed: () => unawaited(_stop()),
                    child: Text('全部停止'.tr),
                  ),
              ],
            ),
            const SizedBox(height: 4),
            Text('启动后，在专用 SSH 终端运行图形程序。关闭终端会结束转发，停止转发会保留终端。'.tr, style: muted),
            const SizedBox(height: 10),
            _displayCheck(display, colors, muted),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (services.isNotEmpty) _searchField(),
                if (_center.availableServicesToAdd.isNotEmpty)
                  Builder(
                    builder: (anchor) => shadcn.OutlineButton(
                      key: const ValueKey('global-x11-add-service'),
                      size: shadcn.ButtonSize.small,
                      leading: const AppIcon(AppIcons.plus, size: 13),
                      onPressed: () => unawaited(_pick(anchor)),
                      child: Text('添加服务'.tr),
                    ),
                  ),
                if (services.isNotEmpty)
                  Text(
                    '已加入 @count 个服务'.trParams({'count': '${services.length}'}),
                    style: muted,
                  ),
                if (_center.loadFailed.value)
                  Text(
                    '无法读取 X11 服务列表'.tr,
                    style: muted.copyWith(color: StatusColors.failed),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            Expanded(
              child: HostCardList(
                group: HostCardGroup.x11,
                controller: _scroll,
                canAcceptService: _center.canAddService,
                onDrop: _add,
                filteredEmpty: services.isNotEmpty && cards.isEmpty,
                cards: cards,
              ),
            ),
          ],
        ),
      );
    });
  }

  Widget _displayCheck(
    X11Status display,
    shadcn.ColorScheme colors,
    TextStyle muted,
  ) {
    final checking = display == X11Status.requesting;
    final ready = display == X11Status.ready;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(8),
        color: AppTheme.surface(context),
        border: Border.all(color: colors.border),
      ),
      child: Row(
        children: [
          AppIcon(
            ready
                ? AppIcons.circleCheck
                : checking
                ? AppIcons.hourglass
                : AppIcons.circleAlert,
            size: 16,
            color: display.color,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 3,
              children: [
                Text(
                  key: const ValueKey('global-x11-display-status'),
                  checking
                      ? '正在检测本机 X Server'.tr
                      : ready
                      ? '本机 X Server 已就绪'.tr
                      : display.hint,
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w500,
                  ),
                ),
                Text('远端程序可以访问本机 X11 窗口和输入，请仅为可信服务启动转发。'.tr, style: muted),
              ],
            ),
          ),
          const SizedBox(width: 6),
          AppIconButton(
            key: const ValueKey('global-x11-probe'),
            icon: const AppIcon(AppIcons.refreshCw, size: 15),
            semanticLabel: '重新检测本机 X Server'.tr,
            tooltip: '重新检测本机 X Server'.tr,
            onPressed: checking
                ? null
                : () => unawaited(_center.checkDisplay()),
          ),
        ],
      ),
    );
  }

  Widget _searchField() => SizedBox(
    width: 224,
    height: AppTheme.inputCompactMinHeight,
    child: shadcn.TextField(
      key: const ValueKey('global-x11-search'),
      controller: _search,
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
      placeholder: Text(
        '搜索服务名称或地址'.tr,
        style: const TextStyle(fontSize: AppTheme.inputCompactFontSize),
      ),
      style: const TextStyle(fontSize: AppTheme.inputCompactFontSize),
      features: [
        const shadcn.InputFeature.leading(AppIcon(AppIcons.search, size: 13)),
        if (_query.isNotEmpty)
          shadcn.InputFeature.trailing(
            AppIconButton(
              icon: const AppIcon(AppIcons.x, size: 12),
              semanticLabel: '清空搜索'.tr,
              density: shadcn.ButtonDensity.compact,
              onPressed: _search.clear,
            ),
          ),
      ],
    ),
  );

  Widget _card(
    Host host,
    Session? session,
    DaemonX11Runtime? daemon,
    int index,
    List<Host> services,
    shadcn.ColorScheme colors,
    bool displayReady,
  ) {
    final id = host.id;
    final preparing = _center.isPreparing(id);
    final active =
        preparing || session?.x11Active == true || daemon?.active == true;
    final status = preparing
        ? X11Status.requesting
        : (session?.x11Status ?? daemon?.status);
    final failed =
        session?.phase == SessionPhase.failed ||
        (daemon != null && !daemon.active && daemon.error != null);
    final canReorder = services.length > 1 && _query.isEmpty;
    String? gateway;
    if (host.gatewayId case final gatewayId?
        when Get.isRegistered<GatewayController>()) {
      final chain = describeGatewayChainById(
        gatewayId,
        Get.find<GatewayController>().entriesById,
      );
      gateway =
          chain.error?.tr ?? '经 @gateway'.trParams({'gateway': chain.label});
    }
    final actions = Wrap(
      spacing: 4,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        if (session != null)
          shadcn.OutlineButton(
            key: ValueKey('global-x11-locate-$id'),
            size: shadcn.ButtonSize.small,
            leading: const AppIcon(AppIcons.terminal, size: 13),
            onPressed: () => _center.locate(id),
            child: Text('定位终端'.tr),
          ),
        if (active)
          shadcn.OutlineButton(
            key: ValueKey('global-x11-stop-$id'),
            size: shadcn.ButtonSize.small,
            leading: const AppIcon(AppIcons.square, size: 12),
            onPressed: () => unawaited(_stop(id)),
            child: Text('停止转发'.tr),
          )
        else ...[
          shadcn.PrimaryButton(
            key: ValueKey('global-x11-start-$id'),
            size: shadcn.ButtonSize.small,
            leading: const AppIcon(AppIcons.play, size: 12),
            onPressed: displayReady
                ? () => unawaited(connectX11Terminal(context, id))
                : null,
            child: Text('启动转发'.tr),
          ),
          AppIconButton(
            key: ValueKey('global-x11-remove-$id'),
            icon: const AppIcon(AppIcons.x, size: 14),
            tooltip: '移出 X11 转发'.tr,
            onPressed: () => unawaited(_remove(host)),
          ),
        ],
      ],
    );

    return ReorderableHostCard(
      key: ValueKey('x11-card-$id'),
      group: HostCardGroup.x11,
      cardKey: _keys.putIfAbsent(id, GlobalKey.new),
      hostId: id,
      dragging: _dragging == id,
      canAcceptService: _center.canAddService,
      onSidebarDrop: (dragged, {required after}) =>
          _add(dragged, insertAt: after ? index + 1 : index),
      onReorder: !canReorder
          ? null
          : (dragged, {required after}) {
              final next = reorderedHostIds(
                services,
                dragged,
                id,
                after: after,
              );
              if (next != null) {
                unawaited(_save(() => _center.reorderServices(next)));
              }
            },
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final compact = constraints.maxWidth < 520;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 6,
              children: [
                Row(
                  children: [
                    if (canReorder)
                      hostCardDragHandle(
                        group: HostCardGroup.x11,
                        colors: colors,
                        host: host,
                        onDragStarted: () => setState(() => _dragging = id),
                        onDragEnded: () {
                          if (mounted && _dragging == id) {
                            setState(() => _dragging = null);
                          }
                        },
                      ),
                    hostCardSummary(
                      colors: colors,
                      host: host,
                      upstream: gateway,
                      statusLabel: failed
                          ? '连接失败'.tr
                          : status?.label ?? '未运行'.tr,
                      statusColor: failed
                          ? StatusColors.failed
                          : status?.color ?? StatusColors.closed,
                      counts: const [],
                      conflicts: 0,
                      onToggle: session == null
                          ? null
                          : () => _center.locate(id),
                    ),
                    if (!compact) ...[const SizedBox(width: 8), actions],
                  ],
                ),
                if (daemon?.active == true && daemon?.display != null)
                  Text(
                    'DISPLAY=${daemon!.display}',
                    style: TextStyle(
                      fontSize: 12,
                      color: colors.mutedForeground,
                    ),
                  ),
                if (failed ||
                    (status != null &&
                        status != X11Status.ready &&
                        status != X11Status.requesting))
                  Text(
                    failed
                        ? (daemon?.error ?? '请在对应终端查看 SSH 连接错误。'.tr)
                        : status!.hint,
                    style: const TextStyle(
                      color: StatusColors.failed,
                      fontSize: 12,
                    ),
                  ),
                if (compact) actions,
              ],
            );
          },
        ),
      ),
    );
  }
}
