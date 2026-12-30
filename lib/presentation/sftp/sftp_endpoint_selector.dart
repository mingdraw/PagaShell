import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/hosts/host_controller.dart';
import '../../application/session/session.dart';
import '../../application/session/session_controller.dart';
import '../../application/settings/settings_controller.dart';
import '../../domain/entities/host.dart';
import '../../domain/ssh/pagalink.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../components/app_icon.dart';
import '../components/app_list_row.dart';
import '../components/app_menu.dart';
import '../components/app_tree_select_popup.dart';
import '../components/connection_tree_select_popup.dart';
import '../shell/connection_search.dart';
import '../theme/app_theme.dart';

bool canSelectFilePeer(Host host, String? oppositeId) =>
    host.supportsSshChannels &&
    host.gatewayType == GatewayType.ssh &&
    host.id != oppositeId;

/// 空栏中的选择按钮与已连接栏的标题共用同一服务树。
class const SftpEndpointSelector({
  super.key,
  required final bool Function(Host) canSelect,
  final bool right = false,
  final bool empty = false,
  required final Host? selected,
  required final Set<String> connectedIds,
  required final bool connecting,
  required final ValueChanged<Host?> onSelected,
  final SftpRouteMenu? routeMenu,
}) extends StatefulWidget {
  @override
  State<SftpEndpointSelector> createState() => _SftpEndpointSelectorState();
}

class _SftpEndpointSelectorState extends State<SftpEndpointSelector> {
  final _popover = shadcn.OverlayController();
  String get _prefix => widget.right ? 'sftp-right-service' : 'sftp-service';

  @override
  void dispose() {
    _popover.dispose();
    super.dispose();
  }

  Future<void> _open() async {
    if (_popover.hasOpenOverlay) {
      _popover.close();
      return;
    }
    final hosts = Get.find<HostController>();
    final sessions = Get.find<SessionController>();
    final settings = Get.isRegistered<SettingsController>()
        ? Get.find<SettingsController>()
        : null;
    final search = HostSearchIndex(HostSearchEntry.new);
    final query = ''.obs;
    bool eligible(Host host) => widget.canSelect(host);
    final tree = ConnectionTreeSelectPopup.sshServices(
      keyPrefix: _prefix,
      candidates: () => hosts.sorted.where(eligible),
      selectedId: widget.selected?.id,
    );
    final id = await _popover.show<String>(
      context,
      const shadcn.PopoverConfiguration(
        widthConstraint: shadcn.PopoverConstraint.flexible,
        anchorAlignment: Alignment.bottomLeft,
        alignment: Alignment.topLeft,
        offset: Offset(0, 4),
      ),
      adaptive: false,
      builder: (context) {
        void select(String id) =>
            unawaited(shadcn.closeOverlay<String>(context, id));
        Set<String> connected() => {
          ...widget.connectedIds,
          for (final session in sessions.sessions) ...[
            ...session.connectedFilePeers,
            if (!session.isFileWorkspace &&
                session.phase == SessionPhase.ready &&
                (session.kind == SessionKind.terminal ||
                    session.kind == SessionKind.fileTransfer))
              session.host.id,
          ],
        };
        Set<String> recent() => {
          ...sessions.recentHostIds,
          ...?settings?.sidebarRecentHostIds,
        };
        Iterable<Host> matches() => search
            .search(
              hosts.sorted,
              HostSearchIndex.tokens(query.value),
              recentIds: recent(),
              connectedIds: connected(),
            )
            .map((entry) => entry.host)
            .where(eligible);
        Widget label(Host? host, {String? hint}) => Row(
          spacing: 6,
          children: [
            AppIcon(
              host == null ? AppIcons.monitor : AppIcons.server,
              size: 13,
            ),
            Expanded(
              child: Text(
                host?.name ?? '本机'.tr,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (hint != null)
              Flexible(
                child: Text(
                  hint,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11,
                    color: shadcn.Theme.of(context).colorScheme.mutedForeground,
                  ),
                ),
              ),
            if (!widget.empty && widget.selected?.id == host?.id)
              const AppIcon(AppIcons.check, size: 13),
          ],
        );
        Widget shortcut(Host? host, {String? hint}) => shadcn.GhostButton(
          key: ValueKey('$_prefix-quick-${host?.id ?? 'local'}'),
          alignment: AlignmentDirectional.centerStart,
          size: shadcn.ButtonSize.small,
          onPressed: () => select(host?.id ?? ''),
          child: label(host, hint: hint),
        );
        return AppTreeSelectPopup(
          keyPrefix: tree.keyPrefix,
          initialExpanded: tree.initialExpanded,
          selectedId: tree.selectedId,
          rootsBuilder: () => query.value.isEmpty
              ? tree.rootsBuilder()
              : [
                  for (final host in matches())
                    AppTreeSelectNode(
                      id: host.id,
                      child: label(host, hint: host.hostname),
                    ),
                ],
          leadingBuilder: () {
            if (query.value.isNotEmpty) {
              return matches().isEmpty
                  ? [
                      Padding(
                        padding: const EdgeInsets.all(8),
                        child: Text('没有匹配的服务'.tr),
                      ),
                    ]
                  : [];
            }
            final online = connected();
            final quick = <Host>[
              for (final id in {...online, ...recent()})
                if (hosts.byId(id) case final host? when eligible(host)) host,
            ].take(5);
            return [
              if (!widget.right) shortcut(null),
              for (final host in quick)
                shortcut(
                  host,
                  hint: (online.contains(host.id) ? '已连接' : '最近使用').tr,
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 6, 8, 2),
                child: Text(
                  'SSH 服务'.tr,
                  style: TextStyle(
                    fontSize: 11,
                    color: shadcn.Theme.of(context).colorScheme.mutedForeground,
                  ),
                ),
              ),
            ];
          },
        ).buildMenu(
          context,
          key: ValueKey('$_prefix-menu'),
          header: Padding(
            padding: const EdgeInsets.only(bottom: 4),
            child: shadcn.TextField(
              key: ValueKey('$_prefix-search'),
              autofocus: true,
              placeholder: Text('搜索服务或地址'.tr),
              padding: AppTheme.inputCompactPadding,
              onChanged: (value) => query.value = value.trim(),
              onSubmitted: (_) {
                if (query.value.isEmpty) return;
                if (matches().firstOrNull case final host?) {
                  select(host.id);
                }
              },
            ),
          ),
        );
      },
    );
    if (!mounted || id == null) return;
    if (id.isEmpty && !widget.right) {
      widget.onSelected(null);
    } else if (hosts.byId(id) case final host? when eligible(host)) {
      widget.onSelected(host);
    }
  }

  @override
  Widget build(BuildContext context) {
    final selected = widget.selected;
    if (widget.empty) {
      return shadcn.OutlineButton(
        key: ValueKey('$_prefix-selector'),
        onPressed: widget.connecting ? null : _open,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 6,
          children: [
            const AppIcon(AppIcons.server, size: 15),
            Flexible(
              child: Text(
                widget.connecting
                    ? '正在连接'.tr
                    : (widget.right ? '选择服务' : '选择服务或本机').tr,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const AppIcon(AppIcons.chevronDown, size: 12),
          ],
        ),
      );
    }
    final title = widget.connecting ? '正在连接'.tr : selected?.name ?? '本机'.tr;
    final colors = shadcn.Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, constraints) {
        final menu = widget.connecting ? null : widget.routeMenu;
        final width = constraints.maxWidth;
        final compact = width < (menu == null ? 62 : 124);
        return Row(
          children: [
            Flexible(
              child: shadcn.Tooltip(
                tooltip: (context) => AppTheme.tooltip(
                  context,
                  child: Text(selected?.address ?? '切换本机或 SSH 服务'.tr),
                ),
                child: AppSurfaceAction(
                  key: ValueKey('$_prefix-selector'),
                  onTap: widget.connecting ? null : _open,
                  hoverColor: AppTheme.fileToolbarHover(context),
                  borderRadius: BorderRadius.circular(AppTheme.menuItemRadius),
                  child: Container(
                    height: AppTheme.fileEndpointHeight,
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppTheme.fileEndpointInset,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      spacing: 5,
                      children: [
                        if (!compact)
                          AppIcon(
                            selected == null
                                ? AppIcons.monitor
                                : AppIcons.server,
                            size: 15,
                            color: colors.mutedForeground,
                          ),
                        Flexible(
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        if (width >= 45)
                          AppIcon(
                            AppIcons.chevronDown,
                            size: 12,
                            color: colors.mutedForeground,
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            if (menu != null) ...[
              if (!compact)
                Container(
                  height: 12,
                  width: 1,
                  margin: const EdgeInsets.symmetric(horizontal: 4),
                  color: AppTheme.border(context),
                ),
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: (width * .52).clamp(0, 96),
                ),
                child: menu,
              ),
            ],
          ],
        );
      },
    );
  }
}

enum _RouteChoice { auto, relay, refresh }

extension PagaLinkRouteHint on PagaLinkPath {
  String? get hint => switch (this) {
    PagaLinkPath.fast => '两端均通过 PagaLink 连接，文件经本机内存中转，无需端口映射'.tr,
    PagaLinkPath.partial => '仅一端通过 PagaLink 连接，文件由 PagaShell 中转'.tr,
    PagaLinkPath.ordinary => null,
  };
}

/// 显示当前两栏的路径。实际传输路径仍由每条任务单独报告。
class const SftpRouteMenu({
  super.key,
  required final SftpCopyRoute? route,
  required final String leftName,
  required final String rightName,
  required final bool connected,
  final PagaLinkPath pagaLink = PagaLinkPath.ordinary,
  required final ValueChanged<bool> onRelayChanged,
  required final VoidCallback onRefresh,
}) extends StatelessWidget {
  void _open(BuildContext context) {
    final manual = route == SftpCopyRoute.relayManual;
    shadcn.showDropdown<void>(
      context: context,
      builder: (context) => shadcn.DropdownMenu(
        theme: shadcn.DropdownMenuTheme(
          surfaceOpacity: AppTheme.overlayOpacity(context),
        ),
        children: [
          ...appMenuItems<_RouteChoice>(
            [
              (_RouteChoice.auto, '自动（优先直连）'.tr),
              (_RouteChoice.relay, '仅通过 PagaShell 中转'.tr),
            ],
            (choice) => onRelayChanged(choice == _RouteChoice.relay),
            selectedValue: manual ? _RouteChoice.relay : _RouteChoice.auto,
          ),
          if (!manual && route?.direct == false) ...[
            const shadcn.MenuDivider(),
            ...appMenuItems<_RouteChoice>(
              [(_RouteChoice.refresh, '重新检测直连'.tr)],
              (_) => onRefresh(),
              icons: const {_RouteChoice.refresh: AppIcons.refreshCw},
            ),
          ],
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final direct = route?.direct == true;
    final viaPagaLink = pagaLink != PagaLinkPath.ordinary;
    final fast = pagaLink == PagaLinkPath.fast;
    final push = route == SftpCopyRoute.directPush;
    final label = !connected
        ? '已断开'.tr
        : fast
        ? 'PagaLink 快速'.tr
        : route == null
        ? '检测中…'.tr
        : (direct ? '直连' : '中转').tr;
    final hint = !connected
        ? '连接已断开，请刷新后重试'.tr
        : switch (route) {
            null => '正在建立服务间 SFTP 连接'.tr,
            SftpCopyRoute.directPush ||
            SftpCopyRoute.directPull => '「@from」已连接「@to」，可双向直传'.trParams({
              'from': push ? leftName : rightName,
              'to': push ? rightName : leftName,
            }),
            SftpCopyRoute.relayManual =>
              pagaLink.hint ?? '已手动选择 PagaShell 中转'.tr,
            SftpCopyRoute.relayInterrupted => '直连已断开，后续传输将通过 PagaShell 中转'.tr,
            SftpCopyRoute.relayUnsupported => '当前环境不支持直连，将通过 PagaShell 中转'.tr,
            SftpCopyRoute.relayUnreachable =>
              '服务间 SSH 连接或认证失败，将通过 PagaShell 中转'.tr,
          };
    final color = connected && (direct || fast)
        ? AppTheme.workbenchAccent(context)
        : colors.mutedForeground;
    return shadcn.Tooltip(
      tooltip: (context) => AppTheme.tooltip(context, child: Text(hint)),
      child: AppSurfaceAction(
        key: const ValueKey('sftp-route-selector'),
        onTap: connected && !viaPagaLink ? () => _open(context) : null,
        hoverColor: AppTheme.fileToolbarHover(context),
        borderRadius: BorderRadius.circular(AppTheme.menuItemRadius),
        child: SizedBox(
          height: AppTheme.fileEndpointHeight,
          child: FittedBox(
            fit: BoxFit.scaleDown,
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: AppTheme.fileEndpointInset,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 4,
                children: [
                  Container(
                    width: 6,
                    height: 6,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: !connected
                          ? StatusColors.closed
                          : route == null
                          ? StatusColors.connecting
                          : color,
                    ),
                  ),
                  Text(
                    label,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w500,
                      color: color,
                    ),
                  ),
                  if (connected && !viaPagaLink)
                    AppIcon(AppIcons.chevronDown, size: 11, color: color),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
