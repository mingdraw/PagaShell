import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../../application/session/session.dart';
import '../../../application/settings/settings_controller.dart';
import '../../../domain/entities/host.dart';
import '../../../domain/entities/host_label_catalog.dart';
import '../../components/app_icon.dart';
import '../../components/app_icon_button.dart';
import '../../components/app_list_row.dart';
import '../../components/app_menu.dart';
import '../../dashboard/dashboard_icon_well.dart';
import '../../hosts/host_edit_dialog.dart';
import '../../hosts/host_tag_pill.dart';
import '../../theme/app_theme.dart';
import '../connect_flow.dart';

/// 最近连接和标签列表共用同一套行、悬停操作和右键菜单。
class WelcomeConnections extends StatelessWidget {
  const WelcomeConnections({
    required this.hosts,
    required this.rowHeight,
    required this.listKey,
    this.connected = const {},
    this.recent = false,
    super.key,
  });

  final List<Host> hosts;
  final double rowHeight;
  final Key listKey;
  final Set<String> connected;
  final bool recent;

  @override
  Widget build(BuildContext context) {
    final settings = Get.isRegistered<SettingsController>()
        ? Get.find<SettingsController>()
        : null;
    Widget list() {
      final catalog =
          settings?.hostLabelCatalog.value ?? const HostLabelCatalog.empty();
      return ListView.builder(
        key: listKey,
        primary: false,
        padding: EdgeInsets.zero,
        itemCount: hosts.length,
        itemExtent: rowHeight,
        itemBuilder: (context, index) {
          final host = hosts[index];
          return _HostRow(
            key: ValueKey(host.id),
            host: host,
            catalog: catalog,
            divider: index != 0,
            connected: connected.contains(host.id),
            recent: recent,
          );
        },
      );
    }

    return settings == null ? list() : Obx(list);
  }
}

class WelcomeProtocolFilter extends StatelessWidget {
  const WelcomeProtocolFilter({
    required this.compact,
    required this.types,
    required this.protocol,
    required this.onProtocol,
    super.key,
  });

  final bool compact;
  final Set<ServiceType> types;
  final ServiceType? protocol;
  final ValueChanged<ServiceType?> onProtocol;

  @override
  Widget build(BuildContext context) {
    final theme = shadcn.Theme.of(context);
    final colors = theme.colorScheme;
    final accent = AppTheme.dashboardAccent(context);
    final options = <(ServiceType?, String)>[
      (null, '全部协议'.tr),
      for (final type in ServiceType.values)
        if (types.contains(type)) (type, type.label),
    ];
    if (compact) {
      return AppMenuButton<ServiceType?>(
        key: const ValueKey('welcome-filter-menu'),
        semanticLabel: '筛选协议'.tr,
        tooltip: '筛选协议'.tr,
        items: options,
        selectedValue: protocol,
        onSelected: onProtocol,
        icon: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            AppIcon(
              AppIcons.filter,
              size: 14,
              color: protocol == null ? colors.mutedForeground : accent,
            ),
            if (protocol != null) ...[
              const SizedBox(width: 5),
              Text(
                protocol!.label,
                style: TextStyle(fontSize: 12, color: accent),
              ),
            ],
          ],
        ),
      );
    }
    return Container(
      padding: const EdgeInsets.all(2.5),
      decoration: BoxDecoration(
        color: AppTheme.dashboardTrack(context),
        borderRadius: BorderRadius.circular(7),
        border: Border.all(color: AppTheme.dashboardSubtleBorder(context)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: AppTheme.dashboardOptionGap,
        children: [
          for (final (type, label) in options)
            Semantics(
              selected: type == protocol,
              button: true,
              child: AppSurfaceAction(
                key: ValueKey('welcome-filter-${type?.name ?? 'all'}'),
                selected: type == protocol,
                selectedColor: AppTheme.dashboardSurface(context),
                hoverColor: AppTheme.dashboardTint(context),
                borderRadius: BorderRadius.circular(5),
                onTap: () => onProtocol(type),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 4,
                  ),
                  child: Text(
                    label,
                    style: TextStyle(
                      fontSize: 11.5,
                      height: 4 / 3,
                      color: type == protocol
                          ? accent
                          : AppTheme.dashboardSecondary(context),
                      fontWeight: type == protocol
                          ? FontWeight.w600
                          : FontWeight.w500,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _HostRow extends StatefulWidget {
  const _HostRow({
    required this.host,
    required this.catalog,
    required this.divider,
    required this.connected,
    required this.recent,
    super.key,
  });

  final Host host;
  final HostLabelCatalog catalog;
  final bool divider;
  final bool connected;
  final bool recent;

  @override
  State<_HostRow> createState() => _HostRowState();
}

class _HostRowState extends State<_HostRow> {
  bool _hovered = false;
  bool _focused = false;
  bool _menuOpen = false;

  List<(String, String)> get _actions => [
    ('connect', '连接'.tr),
    if (!widget.host.isDesktop) ('new-session', '新建会话'.tr),
    if (widget.host.isSsh) ('open-transfer', '文件传输'.tr),
    ('edit', '编辑'.tr),
  ];

  void _run(String action) {
    final host = widget.host;
    switch (action) {
      case 'connect':
        unawaited(connectToHost(context, host));
      case 'new-session':
        unawaited(connectToHost(context, host, forceNew: true));
      case 'open-transfer':
        unawaited(connectToHost(context, host, kind: SessionKind.fileTransfer));
      case 'edit':
        unawaited(showHostEditDialog(context, host: host));
    }
  }

  @override
  Widget build(BuildContext context) {
    final host = widget.host;
    final icon = AppIcons.forServiceType(host.serviceType);
    final active = _hovered || _focused || _menuOpen;
    final hover = AppTheme.dashboardTint(context);
    final pressed = AppTheme.dashboardTint(context, selected: true);

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Focus(
        canRequestFocus: false,
        onFocusChange: (focused) => setState(() => _focused = focused),
        child: shadcn.ContextMenu(
          items: appMenuItems(_actions, _run, icons: {'connect': icon}),
          child: shadcn.Clickable(
            key: ValueKey(
              widget.recent
                  ? 'welcome-host-${host.id}'
                  : 'dashboard-host-${host.id}',
            ),
            onPressed: () => _run('connect'),
            mouseCursor: const WidgetStatePropertyAll(SystemMouseCursors.click),
            decoration: WidgetStateProperty.resolveWith(
              (states) => BoxDecoration(
                color: states.contains(WidgetState.pressed)
                    ? pressed
                    : active
                    ? hover
                    : shadcn.Colors.transparent,
              ),
            ),
            child: LayoutBuilder(
              builder: (context, size) =>
                  _buildContents(context, size.maxWidth, active),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildContents(BuildContext context, double width, bool active) {
    final theme = shadcn.Theme.of(context);
    final host = widget.host;
    final icon = AppIcons.forServiceType(host.serviceType);
    final tiny = width < 310;
    final inset = width < 400 ? 12.0 : 16.0;
    final protocol = Text(
      host.serviceType.label,
      textAlign: TextAlign.end,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: theme.typography.mono.copyWith(
        color: AppTheme.dashboardSecondary(context),
        fontSize: 11,
        letterSpacing: 0.35,
        fontWeight: FontWeight.w500,
      ),
    );
    return Stack(
      fit: StackFit.expand,
      children: [
        if (widget.divider)
          Positioned(
            left: inset + 44,
            right: inset,
            top: 0,
            height: 1,
            child: ColoredBox(color: AppTheme.dashboardRowDivider(context)),
          ),
        Padding(
          padding: EdgeInsets.symmetric(horizontal: inset),
          child: Row(
            children: [
              DashboardIconWell.service(
                context,
                icon: icon,
                host: host,
                active: active,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: _HostDetails(host: host, connected: widget.connected),
              ),
              const SizedBox(width: 8),
              if (width >= 460 && host.tags.isNotEmpty)
                _HostTags(
                  host: host,
                  catalog: widget.catalog,
                  wide: width >= 620,
                ),
              if (!widget.recent) ...[protocol, const SizedBox(width: 10)],
              // 最近连接的操作与协议共用一列，悬停时不挤动服务名和标签。
              SizedBox(
                width: tiny && !widget.recent
                    ? AppTheme.dashboardRowActionSize
                    : 2 * AppTheme.dashboardRowActionSize +
                          AppTheme.dashboardRowActionGap,
                child: active || !widget.recent
                    ? _rowActions(tiny: tiny)
                    : protocol,
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _rowActions({required bool tiny}) {
    final host = widget.host;
    return Row(
      mainAxisAlignment: MainAxisAlignment.end,
      spacing: AppTheme.dashboardRowActionGap,
      children: [
        if (host.isSsh && !tiny)
          SizedBox.square(
            dimension: AppTheme.dashboardRowActionSize,
            child: AppIconButton(
              key: ValueKey(
                widget.recent
                    ? 'welcome-host-sftp-${host.id}'
                    : 'dashboard-sftp-${host.id}',
              ),
              semanticLabel: '文件传输'.tr,
              tooltip: '文件传输'.tr,
              density: shadcn.ButtonDensity.compact,
              icon: AppIcon(
                AppIcons.folderOpen,
                size: 15,
                color: AppTheme.dashboardAccent(context),
              ),
              onPressed: () => _run('open-transfer'),
            ),
          ),
        SizedBox.square(
          dimension: AppTheme.dashboardRowActionSize,
          child: AppMenuButton<String>(
            key: ValueKey('welcome-host-menu-${host.id}'),
            semanticLabel: '更多操作'.tr,
            tooltip: '更多操作'.tr,
            density: shadcn.ButtonDensity.compact,
            items: _actions,
            icons: {'connect': AppIcons.forServiceType(host.serviceType)},
            onSelected: _run,
            onMenuVisibilityChanged: (open) {
              if (mounted) setState(() => _menuOpen = open);
            },
          ),
        ),
      ],
    );
  }
}

class _HostDetails extends StatelessWidget {
  const _HostDetails({required this.host, required this.connected});
  final Host host;
  final bool connected;

  @override
  Widget build(BuildContext context) {
    final theme = shadcn.Theme.of(context);
    final colors = theme.colorScheme;
    return shadcn.Tooltip(
      tooltip: (_) =>
          shadcn.TooltipContainer(child: Text('${host.name}\n${host.address}')),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Flexible(
                child: Text(
                  host.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: colors.foreground,
                    fontSize: 13,
                    height: 1.3,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (connected) ...[
                const SizedBox(width: 4),
                shadcn.Tooltip(
                  tooltip: (_) =>
                      shadcn.TooltipContainer(child: Text('已连接'.tr)),
                  child: Container(
                    width: 10,
                    height: 10,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: StatusColors.ready.withValues(alpha: 0.2),
                    ),
                    alignment: Alignment.center,
                    child: Semantics(
                      label: '已连接'.tr,
                      child: Container(
                        width: 6,
                        height: 6,
                        decoration: const BoxDecoration(
                          shape: BoxShape.circle,
                          color: StatusColors.ready,
                        ),
                      ),
                    ),
                  ),
                ),
              ],
              if (host.gatewayId != null) ...[
                const SizedBox(width: 5),
                AppIcon(
                  AppIcons.network,
                  size: 12,
                  color: colors.mutedForeground,
                ),
              ],
            ],
          ),
          const SizedBox(height: 2),
          Text(
            host.address,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.typography.mono.copyWith(
              fontSize: 11.5,
              height: 1.35,
              color: AppTheme.dashboardSecondary(context),
            ),
          ),
        ],
      ),
    );
  }
}

class _HostTags extends StatelessWidget {
  const _HostTags({
    required this.host,
    required this.catalog,
    required this.wide,
  });

  final Host host;
  final HostLabelCatalog catalog;
  final bool wide;

  @override
  Widget build(BuildContext context) {
    final tags = host.tags;
    final visible = math.min(wide ? 2 : 1, tags.length);
    return Padding(
      padding: const EdgeInsets.only(right: 12),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 4,
        children: [
          for (final tag in tags.take(visible))
            HostTagPill(
              label: tag,
              compact: true,
              maxWidth: wide ? 82 : 64,
              tooltip: tag,
              colorValue: catalog.tagColorOf(tag),
            ),
          if (tags.length > visible)
            HostTagOverflowPill(
              overflowCount: tags.length - visible,
              allTags: tags,
            ),
        ],
      ),
    );
  }
}
