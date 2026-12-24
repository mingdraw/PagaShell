part of 'workbench_page.dart';

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({
    required this.section,
    required this.counts,
    required this.search,
    required this.onSelect,
    required this.recentTypes,
    required this.recentProtocol,
    required this.onRecentFilter,
  });

  final _Section section;
  final Map<_Section, int> counts;
  final TextEditingController search;
  final ValueChanged<_Section> onSelect;
  final Set<ServiceType> recentTypes;
  final ServiceType? recentProtocol;
  final ValueChanged<ServiceType?> onRecentFilter;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, size) {
      final scale = math.max(
        1.0,
        MediaQuery.textScalerOf(context).scale(13) / 13,
      );
      final width = size.maxWidth / scale;
      final english = Get.locale?.languageCode == 'en';
      final showSearch =
          section == _Section.sessions ||
          (section == _Section.labels && counts[section] != 0);
      final separateSearch = width < 320;
      final filterWidth = (english ? 600 : 540) + (recentTypes.length - 2) * 54;
      final headerHeight = AppTheme.workbenchSectionHeight * scale;
      return Container(
        decoration: _panelHeaderDecoration(context),
        padding: EdgeInsets.fromLTRB(
          12,
          0,
          12,
          showSearch && separateSearch ? 8 : 0,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              height: headerHeight,
              child: Row(
                spacing: 8,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(
                    child: FittedBox(
                      alignment: Alignment.centerLeft,
                      fit: BoxFit.scaleDown,
                      child: SizedBox(
                        height: headerHeight,
                        child: Row(
                          spacing: AppTheme.workbenchOptionGap,
                          mainAxisSize: MainAxisSize.min,
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            for (final tab in _Section.values)
                              _sectionButton(context, tab, width, english),
                          ],
                        ),
                      ),
                    ),
                  ),
                  if (section == _Section.recent && recentTypes.length > 1)
                    Center(
                      child: WelcomeProtocolFilter(
                        compact: width < filterWidth,
                        types: recentTypes,
                        protocol: recentProtocol,
                        onProtocol: onRecentFilter,
                      ),
                    )
                  else if (showSearch && !separateSearch)
                    Center(
                      child: SizedBox(
                        width: (size.maxWidth * 0.30).clamp(138, 200),
                        child: _SearchField(section: section, search: search),
                      ),
                    ),
                ],
              ),
            ),
            if (showSearch && separateSearch)
              _SearchField(section: section, search: search),
          ],
        ),
      );
    },
  );

  Widget _sectionButton(
    BuildContext context,
    _Section tab,
    double width,
    bool english,
  ) {
    final active = section == tab;
    final iconOnly = width < 400;
    final color = active
        ? AppTheme.workbenchAccent(context)
        : AppTheme.workbenchSecondary(context);
    final label = tab == _Section.recent && english ? '最近'.tr : tab.label.tr;
    final count = counts[tab]!;
    final key = switch (tab) {
      _Section.sessions => 'workbench-session-count',
      _Section.labels => 'workbench-label-count',
      _Section.recent => 'workbench-count-recent',
    };
    final child = Semantics(
      selected: active,
      button: true,
      label: iconOnly ? '$label $count' : null,
      child: AppSurfaceAction(
        key: ValueKey('workbench-tab-${tab.name}'),
        onTap: () => onSelect(tab),
        selected: active,
        selectedColor: shadcn.Colors.transparent,
        borderRadius: BorderRadius.circular(6),
        hoverColor: AppTheme.workbenchTint(context),
        child: Stack(
          alignment: Alignment.center,
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              child: Row(
                key: tab == _Section.recent
                    ? const ValueKey('welcome-recent-heading')
                    : null,
                mainAxisSize: MainAxisSize.min,
                spacing: 6,
                children: [
                  if (iconOnly || width >= 530)
                    AppIcon(tab.icon, size: 15, color: color),
                  if (!iconOnly) ...[
                    Text(
                      label,
                      style: TextStyle(
                        fontSize: 13,
                        height: 1.3,
                        fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                        color: color,
                      ),
                    ),
                    _Count(count, highlight: active, textKey: ValueKey(key)),
                  ],
                ],
              ),
            ),
            if (active)
              Positioned(
                left: 8,
                right: 8,
                bottom: 0,
                height: 2,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: color,
                    borderRadius: const BorderRadius.vertical(
                      top: Radius.circular(2),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
    return iconOnly
        ? shadcn.Tooltip(
            tooltip: (context) =>
                AppTheme.tooltip(context, child: Text('$label $count')),
            child: child,
          )
        : child;
  }
}

class _SearchField extends StatelessWidget {
  const _SearchField({required this.section, required this.search});

  final _Section section;
  final TextEditingController search;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: search,
    builder: (context, value, _) => shadcn.TextField(
      key: const ValueKey('workbench-search'),
      controller: search,
      decoration: BoxDecoration(
        color: AppTheme.workbenchSurface(context),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: AppTheme.workbenchBorder(context)),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
      style: const TextStyle(fontSize: 12),
      placeholder: Text(
        (section == _Section.labels ? '搜索服务' : '搜索会话').tr,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontSize: 12),
      ),
      features: [
        shadcn.InputFeature.leading(
          AppIcon(
            AppIcons.search,
            size: 15,
            color: shadcn.Theme.of(context).colorScheme.mutedForeground,
          ),
        ),
        if (value.text.isNotEmpty)
          shadcn.InputFeature.trailing(
            SizedBox.square(
              dimension: 16,
              child: AppIconButton.text(
                semanticLabel: '清空搜索'.tr,
                density: shadcn.ButtonDensity.compact,
                onPressed: search.clear,
                icon: const AppIcon(AppIcons.x, size: 13),
              ),
            ),
          ),
      ],
    ),
  );
}

class _RecentConnections extends StatelessWidget {
  const _RecentConnections({
    required this.hosts,
    required this.hasServices,
    required this.protocol,
    required this.connected,
    required this.rowHeight,
    required this.onQuickConnect,
  });

  final List<Host> hosts;
  final bool hasServices;
  final ServiceType? protocol;
  final Set<String> connected;
  final double rowHeight;
  final VoidCallback onQuickConnect;

  @override
  Widget build(BuildContext context) {
    if (hosts.isEmpty) {
      return ConstrainedBox(
        constraints: BoxConstraints(minHeight: rowHeight * 3.5),
        child: hasServices
            ? _EmptyActivity(
                AppIcons.history,
                '暂无最近连接'.tr,
                action: ('快速连接'.tr, onQuickConnect),
              )
            : _EmptyActivity(
                AppIcons.server,
                '尚未添加服务'.tr,
                subtitle: '新建连接、从客户端导入，或在上方输入 user@host 临时连接'.tr,
                action: (
                  '新建服务'.tr,
                  () => unawaited(showHostEditDialog(context)),
                ),
                secondary: shadcn.OutlineButton(
                  key: const ValueKey('workbench-import-services'),
                  size: shadcn.ButtonSize.small,
                  onPressed: () => Get.find<SessionController>().openSettings(
                    tab: SettingsTab.dataMigration,
                  ),
                  child: Text('从客户端导入'.tr),
                ),
              ),
      );
    }
    return SizedBox(
      key: const ValueKey('welcome-recent-hosts'),
      height: math.min(AppTheme.workbenchVisibleRows, hosts.length) * rowHeight,
      child: WelcomeConnections(
        recent: true,
        listKey: PageStorageKey((_Section.recent, protocol)),
        hosts: hosts,
        connected: connected,
        rowHeight: rowHeight,
      ),
    );
  }
}

class _Activity extends StatelessWidget {
  const _Activity({
    required this.sessions,
    required this.rowHeight,
    required this.group,
    required this.search,
    required this.onClear,
    required this.onQuickConnect,
  });

  final List<Session> sessions;
  final double rowHeight;
  final _SessionGroup? group;
  final TextEditingController search;
  final VoidCallback onClear;
  final VoidCallback onQuickConnect;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: search,
    builder: (context, value, _) {
      final terms = HostSearchIndex.tokens(value.text);
      final rows = [
        for (final s in sessions)
          if ((group == null || group == _SessionGroup.of(s)) &&
              s.matches(terms))
            s,
      ];
      if (rows.isEmpty) {
        return ConstrainedBox(
          constraints: BoxConstraints(minHeight: rowHeight * 3),
          child: terms.isNotEmpty || group != null
              ? _EmptyActivity(
                  AppIcons.search,
                  '没有匹配的结果'.tr,
                  action: ('清除筛选'.tr, onClear),
                )
              : _EmptyActivity(
                  AppIcons.terminal,
                  '暂无打开的会话'.tr,
                  action: ('快速连接'.tr, onQuickConnect),
                ),
        );
      }
      return SizedBox(
        height:
            rowHeight * math.min(rows.length, AppTheme.workbenchVisibleRows),
        child: ListView.builder(
          key: PageStorageKey((_Section.sessions, group, terms.isEmpty)),
          primary: false,
          padding: EdgeInsets.zero,
          itemCount: rows.length,
          itemExtent: rowHeight,
          itemBuilder: (_, i) => _SessionRow(session: rows[i], divider: i != 0),
        ),
      );
    },
  );
}

class _EmptyActivity extends StatelessWidget {
  const _EmptyActivity(
    this.icon,
    this.message, {
    required this.action,
    this.subtitle,
    this.secondary,
  });

  final AppIcons icon;
  final String message;
  final String? subtitle;
  final (String, VoidCallback) action;
  final Widget? secondary;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: SingleChildScrollView(
        primary: false,
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 28),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            WorkbenchIconWell(
              icon: icon,
              color: AppTheme.workbenchAccent(context),
              tinted: true,
              size: 40,
              iconSize: 18,
              radius: 10,
            ),
            const SizedBox(height: 12),
            Text(
              message,
              textAlign: TextAlign.center,
              style: const TextStyle(
                fontSize: 13.5,
                fontWeight: FontWeight.w600,
              ),
            ),
            if (subtitle != null) ...[
              const SizedBox(height: 5),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 380),
                child: Text(
                  subtitle!,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12,
                    height: 1.4,
                    color: AppTheme.workbenchSecondary(context),
                  ),
                ),
              ),
            ],
            const SizedBox(height: 14),
            Wrap(
              alignment: WrapAlignment.center,
              spacing: 8,
              runSpacing: 6,
              children: [
                shadcn.OutlineButton(
                  key: const ValueKey('workbench-empty-action'),
                  onPressed: action.$2,
                  size: shadcn.ButtonSize.small,
                  child: Text(action.$1),
                ),
                ?secondary,
              ],
            ),
          ],
        ),
      ),
    );
  }
}

extension on Session {
  String get activityType => switch (kind) {
    SessionKind.fileTransfer => isFileWorkspace ? kindLabel : 'SFTP',
    SessionKind.localTerminal => '本地工作区'.tr,
    SessionKind.terminal || SessionKind.remoteDesktop => host.serviceType.label,
    _ => kindLabel,
  };

  String get activityStatus =>
      (isLocalShell || isFileWorkspace) && phase == SessionPhase.ready
      ? '运行中'.tr
      : phase.labelFor(kind);

  bool matches(List<String> terms) {
    if (terms.isEmpty) return true;
    final text = [
      isFileWorkspace ? fileTransferTitle : title,
      kindLabel,
      activityType,
      activityStatus,
      if (!isLocalShell && !isFileWorkspace) '${host.searchText} ${host.port}',
    ].join(' ').toLowerCase();
    return terms.every(text.contains);
  }

  String get endpoint {
    if (host.port == host.serviceType.defaultPort) return host.hostname;
    final address = host.hostname.contains(':')
        ? '[${host.hostname}]'
        : host.hostname;
    return '$address:${host.port}';
  }
}

class _SessionRow extends StatelessWidget {
  const _SessionRow({required this.session, required this.divider});

  final Session session;
  final bool divider;

  @override
  Widget build(BuildContext context) {
    final controller = Get.find<SessionController>();
    final theme = shadcn.Theme.of(context);
    final panes =
        controller.tabForSession(session.id)?.sessionIds.toList() ?? [];
    final details = [
      session.activityType,
      if (!session.isLocalShell && !session.isFileWorkspace) session.endpoint,
      if (panes.length > 1)
        '窗格 @index/@total'.trParams({
          'index': '${panes.indexOf(session.id) + 1}',
          'total': '${panes.length}',
        }),
    ];
    final group = _SessionGroup.of(session);
    final statusColor = switch (group) {
      _SessionGroup.failed => AppTheme.menuDanger(context),
      _SessionGroup.busy => AppTheme.workbenchPending(context),
      _ => AppTheme.workbenchSecondary(context),
    };
    return AppSurfaceAction(
      key: ValueKey('workbench-session-${session.id}'),
      hoverColor: AppTheme.workbenchTint(context),
      onTap: () => controller.activate(session.id),
      child: LayoutBuilder(
        builder: (context, size) {
          final inset = size.maxWidth < 400 ? 12.0 : 16.0;
          return Stack(
            fit: StackFit.expand,
            children: [
              if (divider)
                Positioned(
                  left: inset + 44,
                  right: inset,
                  top: 0,
                  height: 1,
                  child: ColoredBox(
                    color: AppTheme.workbenchRowDivider(context),
                  ),
                ),
              Padding(
                padding: EdgeInsets.symmetric(horizontal: inset),
                child: Row(
                  children: [
                    WorkbenchIconWell.service(
                      context,
                      icon: session.sessionIcon,
                      host: session.host,
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        spacing: 2,
                        children: [
                          Text(
                            session.isLocalShell
                                ? '本地终端'.tr
                                : session.isFileWorkspace
                                ? session.fileTransferTitle
                                : session.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 13,
                              height: 1.3,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          Text(
                            details.join('  ·  '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.typography.mono.copyWith(
                              fontSize: 11.5,
                              height: 1.35,
                              color: AppTheme.workbenchSecondary(context),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 10),
                    ConstrainedBox(
                      constraints: BoxConstraints(
                        maxWidth: size.maxWidth * 0.4,
                      ),
                      child: group == _SessionGroup.failed
                          ? Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 2.5,
                              ),
                              decoration: BoxDecoration(
                                borderRadius: BorderRadius.circular(99),
                                color: statusColor.withValues(alpha: 0.1),
                                border: Border.all(
                                  color: statusColor.withValues(alpha: 0.22),
                                ),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                spacing: 5,
                                children: [
                                  _Dot(group.color),
                                  Flexible(
                                    child: Text(
                                      session.activityStatus,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: statusColor,
                                        fontSize: 11.5,
                                        fontWeight: FontWeight.w500,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            )
                          : Row(
                              mainAxisSize: MainAxisSize.min,
                              spacing: 6,
                              children: [
                                _Dot(group.color),
                                Flexible(
                                  child: Text(
                                    session.activityStatus,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: statusColor,
                                      fontSize: 12,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                    ),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}
