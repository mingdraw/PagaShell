import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../../application/hosts/host_controller.dart';
import '../../../application/session/session.dart';
import '../../../application/session/session_controller.dart';
import '../../../application/settings/settings_controller.dart';
import '../../../domain/entities/host.dart';
import '../../../domain/entities/host_label_catalog.dart';
import '../../components/app_icon.dart';
import '../../components/app_icon_button.dart';
import '../../components/app_list_row.dart';
import '../../components/app_menu.dart';
import '../../hosts/host_edit_dialog.dart';
import '../../hosts/host_tag_pill.dart';
import '../../theme/app_theme.dart';
import '../connect_flow.dart';

/// 合并本次会话和持久化的历史记录，只展示仍然存在的服务。
class WelcomeConnections extends StatefulWidget {
  const WelcomeConnections({required this.compact, super.key});
  final bool compact;

  @override
  State<WelcomeConnections> createState() => _WelcomeConnectionsState();
}

class _WelcomeConnectionsState extends State<WelcomeConnections> {
  ServiceType? _protocol;

  @override
  Widget build(BuildContext context) {
    final hosts = Get.find<HostController>();
    final sessions = Get.isRegistered<SessionController>()
        ? Get.find<SessionController>()
        : null;
    final settings = Get.isRegistered<SettingsController>()
        ? Get.find<SettingsController>()
        : null;
    final scale = MediaQuery.textScalerOf(context);
    final rowHeight = math.max(
      widget.compact
          ? AppTheme.welcomeCompactRowHeight
          : AppTheme.welcomeRowHeight,
      (scale.scale(14) * 1.3 + scale.scale(12) * 1.35 + 12).ceilToDouble(),
    );
    return Obx(() {
      if (hosts.hosts.isEmpty) return const SizedBox.shrink();
      final ids = <String>{
        ...?sessions?.recentHostIds,
        ...?settings?.sidebarRecentHostIds,
      };
      final recent = [for (final id in ids) ?hosts.byId(id)];
      if (recent.isEmpty) return const SizedBox.shrink();
      final types = {for (final host in recent) host.serviceType};
      final protocol = types.contains(_protocol) ? _protocol : null;
      final filtered = protocol == null
          ? recent
          : recent.where((host) => host.serviceType == protocol).toList();
      final catalog =
          settings?.hostLabelCatalog.value ?? const HostLabelCatalog.empty();
      return Padding(
        key: const ValueKey('welcome-recent-hosts'),
        padding: EdgeInsets.only(top: widget.compact ? 6 : 20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _RecentHeader(
              recent: recent.length,
              types: types,
              protocol: protocol,
              onProtocol: (value) => setState(() => _protocol = value),
            ),
            SizedBox(height: widget.compact ? 6 : 10),
            // 按历史条数预留高度，筛选时工具栏保持原位。
            SizedBox(
              height:
                  math.min(recent.length, AppTheme.welcomeVisibleRows) *
                      rowHeight +
                  2,
              child: Align(
                alignment: Alignment.topCenter,
                child: Container(
                  height:
                      math.min(filtered.length, AppTheme.welcomeVisibleRows) *
                          rowHeight +
                      2,
                  decoration: BoxDecoration(
                    color: AppTheme.welcomePanel(context),
                    borderRadius: BorderRadius.circular(
                      AppTheme.welcomePanelRadius,
                    ),
                    border: Border.all(color: AppTheme.welcomeBorder(context)),
                    boxShadow: AppTheme.welcomePanelShadow(context),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: ListView.builder(
                    key: ValueKey(protocol),
                    primary: false,
                    padding: EdgeInsets.zero,
                    itemCount: filtered.length,
                    itemExtent: rowHeight,
                    itemBuilder: (context, index) {
                      final host = filtered[index];
                      return _HostRow(
                        key: ValueKey(host.id),
                        host: host,
                        catalog: catalog,
                        divider: index != 0,
                      );
                    },
                  ),
                ),
              ),
            ),
          ],
        ),
      );
    });
  }
}

class _RecentHeader extends StatelessWidget {
  const _RecentHeader({
    required this.recent,
    required this.types,
    required this.protocol,
    required this.onProtocol,
  });

  final int recent;
  final Set<ServiceType> types;
  final ServiceType? protocol;
  final ValueChanged<ServiceType?> onProtocol;

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final accent = AppTheme.welcomeAccent(context);

    return LayoutBuilder(
      builder: (context, size) {
        final options = <(ServiceType?, String)>[
          (null, '全部协议'.tr),
          for (final type in ServiceType.values)
            if (types.contains(type)) (type, type.label),
        ];
        return Row(
          children: [
            Expanded(
              child: Row(
                key: const ValueKey('welcome-recent-heading'),
                children: [
                  const SizedBox(width: 4),
                  AppIcon(AppIcons.history, size: 15, color: accent),
                  const SizedBox(width: 7),
                  Flexible(
                    child: Text(
                      size.maxWidth < 300 ? '最近'.tr : '最近连接'.tr,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: colors.foreground,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 1,
                    ),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(6),
                      color: accent.withValues(alpha: 0.12),
                    ),
                    child: Text(
                      '$recent',
                      style: TextStyle(
                        fontSize: 11,
                        height: 1.4,
                        color: accent,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            if (types.length > 1)
              if (size.maxWidth < 620 ||
                  MediaQuery.textScalerOf(context).scale(12) > 13)
                AppMenuButton<ServiceType?>(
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
                        color: protocol == null
                            ? colors.mutedForeground
                            : accent,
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
                )
              else
                for (final (type, label) in options)
                  Semantics(
                    selected: type == protocol,
                    button: true,
                    child: AppSurfaceAction(
                      key: ValueKey('welcome-filter-${type?.name ?? 'all'}'),
                      selected: type == protocol,
                      selectedColor: colors.foreground.withValues(alpha: 0.08),
                      hoverColor: colors.foreground.withValues(alpha: 0.04),
                      borderRadius: BorderRadius.circular(7),
                      onTap: () => onProtocol(type),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                        child: Text(
                          label,
                          style: TextStyle(
                            fontSize: 12,
                            color: type == protocol
                                ? colors.foreground
                                : colors.mutedForeground,
                            fontWeight: type == protocol
                                ? FontWeight.w600
                                : FontWeight.w500,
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
}

class _HostRow extends StatefulWidget {
  const _HostRow({
    required this.host,
    required this.catalog,
    required this.divider,
    super.key,
  });

  final Host host;
  final HostLabelCatalog catalog;
  final bool divider;

  @override
  State<_HostRow> createState() => _HostRowState();
}

class _HostRowState extends State<_HostRow> {
  bool _hovered = false;
  bool _focused = false;
  bool _menuOpen = false;

  List<(String, String)> get _actions => [
    ('connect', '连接'.tr),
    ('new-session', '新建会话'.tr),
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
    final accent = AppTheme.welcomeHostAccent(context, host);
    final icon = AppIcons.forServiceType(host.serviceType);
    final active = _hovered || _focused || _menuOpen;

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Focus(
        canRequestFocus: false,
        onFocusChange: (focused) => setState(() => _focused = focused),
        child: shadcn.ContextMenu(
          items: appMenuItems(_actions, _run, icons: {'connect': icon}),
          child: shadcn.Clickable(
            key: ValueKey('welcome-host-${host.id}'),
            onPressed: () => _run('connect'),
            mouseCursor: const WidgetStatePropertyAll(SystemMouseCursors.click),
            decoration: WidgetStateProperty.resolveWith(
              (states) => BoxDecoration(
                color: accent.withValues(
                  alpha: states.contains(WidgetState.pressed)
                      ? 0.13
                      : active
                      ? 0.075
                      : 0,
                ),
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
    final colors = theme.colorScheme;
    final host = widget.host;
    final accent = AppTheme.welcomeHostAccent(context, host);
    final icon = AppIcons.forServiceType(host.serviceType);
    final narrow = width < 400;
    final tiny = width < 310;
    final showTags = width >= 460;
    final inset = narrow ? 10.0 : 16.0;
    return Stack(
      fit: StackFit.expand,
      children: [
        if (widget.divider)
          Positioned(
            left: inset,
            right: inset,
            top: 0,
            height: 1,
            child: ColoredBox(
              color: AppTheme.welcomeBorder(context).withValues(alpha: 0.72),
            ),
          ),
        Padding(
          padding: EdgeInsets.symmetric(horizontal: inset),
          child: Row(
            children: [
              if (!tiny) ...[
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    borderRadius: BorderRadius.circular(10),
                    color: accent.withValues(alpha: active ? 0.18 : 0.1),
                  ),
                  child: Center(child: AppIcon(icon, color: accent, size: 17)),
                ),
                const SizedBox(width: 12),
              ],
              Expanded(child: _HostDetails(host: host)),
              const SizedBox(width: 8),
              if (showTags && host.tags.isNotEmpty)
                _HostTags(
                  host: host,
                  catalog: widget.catalog,
                  wide: width >= 620,
                ),
              SizedBox(
                width: narrow ? 42 : 62,
                child: Text(
                  host.serviceType.label,
                  textAlign: TextAlign.center,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.typography.mono.copyWith(
                    color: colors.mutedForeground,
                    fontSize: 11,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
              SizedBox(
                width: tiny
                    ? AppTheme.welcomeRowActionSize
                    : 2 * AppTheme.welcomeRowActionSize +
                          AppTheme.welcomeRowActionGap,
                child: active ? _rowActions(tiny: tiny) : null,
              ),
              if (!tiny) ...[
                const SizedBox(width: 6),
                AppIcon(
                  AppIcons.arrowRight,
                  size: 15,
                  color: active ? accent : colors.mutedForeground,
                ),
              ],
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
      spacing: AppTheme.welcomeRowActionGap,
      children: [
        if (host.isSsh && !tiny)
          SizedBox.square(
            dimension: AppTheme.welcomeRowActionSize,
            child: AppIconButton(
              key: ValueKey('welcome-host-sftp-${host.id}'),
              semanticLabel: '文件传输'.tr,
              tooltip: '文件传输'.tr,
              density: shadcn.ButtonDensity.compact,
              icon: const AppIcon(AppIcons.folderOpen, size: 15),
              onPressed: () => _run('open-transfer'),
            ),
          ),
        SizedBox.square(
          dimension: AppTheme.welcomeRowActionSize,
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
  const _HostDetails({required this.host});
  final Host host;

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
                    fontSize: 13.5,
                    height: 1.3,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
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
          const SizedBox(height: 3),
          Text(
            host.address,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.typography.mono.copyWith(
              fontSize: 11.5,
              height: 1.35,
              color: colors.mutedForeground,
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
