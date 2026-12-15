part of 'dashboard_page.dart';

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
  final Map<_Section, int?> counts;
  final TextEditingController search;
  final ValueChanged<_Section> onSelect;
  final Set<ServiceType> recentTypes;
  final ServiceType? recentProtocol;
  final ValueChanged<ServiceType?> onRecentFilter;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, size) {
      final scale = MediaQuery.textScalerOf(context).scale(13) / 13;
      final width = size.maxWidth / math.max(1, scale);
      final english = Get.locale?.languageCode == 'en';
      final compact = width < (english ? 760 : 670);
      final tiny = width < 380;
      final showSearch = switch (section) {
        _Section.labels => counts[section] != 0,
        _Section.sessions || _Section.transfers => true,
        _ => false,
      };
      final actions = Row(
        mainAxisSize: MainAxisSize.min,
        spacing: AppTheme.dashboardOptionGap,
        children: [
          for (final entry in counts.entries)
            _sectionButton(
              context,
              entry.key,
              entry.value,
              iconOnly: compact,
              hideCount: width < 440,
              shortLabel: english,
            ),
          if (compact)
            Padding(
              padding: const EdgeInsets.only(left: 6),
              child: Text(
                section.label.tr,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
        ],
      );
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            spacing: 8,
            children: [
              Expanded(
                child: SizedBox(
                  height: 32 * math.max(1, scale),
                  child: FittedBox(
                    alignment: Alignment.centerLeft,
                    fit: BoxFit.scaleDown,
                    child: actions,
                  ),
                ),
              ),
              if (section == _Section.recent && recentTypes.length > 1)
                WelcomeProtocolFilter(
                  compact: compact || (english && recentTypes.length > 3),
                  types: recentTypes,
                  protocol: recentProtocol,
                  onProtocol: onRecentFilter,
                )
              else if (showSearch && !tiny)
                SizedBox(
                  width: (size.maxWidth * 0.27).clamp(120, 202),
                  child: _SearchField(section: section, search: search),
                ),
            ],
          ),
          if (showSearch && tiny) ...[
            const SizedBox(height: 6),
            _SearchField(section: section, search: search),
          ],
        ],
      );
    },
  );

  Widget _sectionButton(
    BuildContext context,
    _Section tab,
    int? count, {
    required bool iconOnly,
    required bool hideCount,
    required bool shortLabel,
  }) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final active = section == tab;
    final accent = AppTheme.welcomeAccent(context);
    final label = tab.label.tr;
    final key = switch (tab) {
      _Section.sessions => 'dashboard-session-count',
      _Section.labels => 'dashboard-label-count',
      _ => 'dashboard-count-${tab.name}',
    };
    final child = Semantics(
      selected: active,
      button: true,
      label: iconOnly ? label : null,
      child: AppSurfaceAction(
        key: ValueKey('dashboard-tab-${tab.name}'),
        onTap: () => onSelect(tab),
        selected: active,
        selectedColor: accent.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(8),
        hoverColor: colors.foreground.withValues(alpha: 0.05),
        child: Padding(
          padding: EdgeInsets.symmetric(
            horizontal: iconOnly ? 6 : 8,
            vertical: 6,
          ),
          child: Row(
            key: tab == _Section.recent
                ? const ValueKey('welcome-recent-heading')
                : null,
            mainAxisSize: MainAxisSize.min,
            children: [
              AppIcon(
                tab.icon,
                size: 16,
                color: active ? accent : colors.mutedForeground,
              ),
              if (!iconOnly) ...[
                const SizedBox(width: 6),
                Text(
                  tab == _Section.recent && shortLabel ? '最近'.tr : label,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w500,
                    color: active ? accent : colors.mutedForeground,
                  ),
                ),
              ],
              if (count != null && !hideCount) ...[
                const SizedBox(width: 5),
                Text(
                  '$count',
                  key: ValueKey(key),
                  style: TextStyle(
                    color: active ? accent : colors.mutedForeground,
                    fontSize: 11,
                    height: 1.4,
                    fontWeight: FontWeight.w600,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
    return iconOnly
        ? shadcn.Tooltip(
            tooltip: (_) => shadcn.TooltipContainer(child: Text(label)),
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
      key: const ValueKey('dashboard-search'),
      controller: search,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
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

class _Activity extends StatelessWidget {
  const _Activity({
    required this.section,
    required this.sessions,
    required this.pending,
    required this.rowHeight,
    required this.group,
    required this.search,
    required this.onClear,
    required this.onQuickConnect,
  });

  final _Section section;
  final List<Session> sessions;
  final Map<Session, TransferSummary> pending;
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
      final key = PageStorageKey((section, group, terms.isEmpty));
      final isTransfer = section == _Section.transfers;
      double heightFor(int count) =>
          rowHeight *
          (count == 0 ? 3 : math.min(count, AppTheme.welcomeVisibleRows - 1));
      Widget empty() {
        if (terms.isNotEmpty || group != null) {
          return _EmptyActivity(
            AppIcons.search,
            '没有匹配的结果'.tr,
            action: ('清除筛选'.tr, onClear),
          );
        }
        if (isTransfer) {
          return _EmptyActivity(AppIcons.folderOpen, '暂无待处理的传输任务'.tr);
        }
        return _EmptyActivity(
          AppIcons.terminal,
          '暂无打开的会话'.tr,
          action: ('快速连接'.tr, onQuickConnect),
        );
      }

      final rows = [
        for (final s in isTransfer ? pending.keys : sessions)
          if ((group == null || group == _SessionGroup.of(s)) &&
              s.matches(terms))
            s,
      ];
      return SizedBox(
        height: heightFor(rows.length),
        child: rows.isEmpty
            ? empty()
            : ListView.builder(
                key: key,
                primary: false,
                padding: EdgeInsets.zero,
                itemCount: rows.length,
                itemBuilder: (_, i) => _SessionRow(
                  session: rows[i],
                  summary: isTransfer ? pending[rows[i]] : null,
                  rowHeight: rowHeight,
                  divider: i != 0,
                ),
              ),
      );
    },
  );
}

class _EmptyActivity extends StatelessWidget {
  const _EmptyActivity(this.icon, this.message, {this.action});

  final AppIcons icon;
  final String message;
  final (String, VoidCallback)? action;

  @override
  Widget build(BuildContext context) => Center(
    child: SingleChildScrollView(
      primary: false,
      padding: const EdgeInsets.all(12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          AppIcon(
            icon,
            size: 26,
            color: shadcn.Theme.of(context).colorScheme.mutedForeground,
          ),
          const SizedBox(height: 9),
          Text(
            message,
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
          ),
          if (action case (final label, final onTap)) ...[
            const SizedBox(height: 12),
            shadcn.OutlineButton(
              key: const ValueKey('dashboard-empty-action'),
              onPressed: onTap,
              size: shadcn.ButtonSize.small,
              trailing: const AppIcon(AppIcons.arrowRight, size: 14),
              child: Text(label),
            ),
          ],
        ],
      ),
    ),
  );
}

extension on Session {
  String get activityType => switch (kind) {
    SessionKind.fileTransfer => 'SFTP',
    SessionKind.localTerminal => '本地工作区'.tr,
    SessionKind.terminal || SessionKind.remoteDesktop => host.serviceType.label,
    _ => kindLabel,
  };

  String get activityStatus => isLocalShell && phase == SessionPhase.ready
      ? '运行中'.tr
      : phase.labelFor(kind);

  bool matches(List<String> terms) {
    if (terms.isEmpty) return true;
    final text = [
      title,
      kindLabel,
      activityType,
      activityStatus,
      if (!isLocalShell) '${host.searchText} ${host.port}',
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
  const _SessionRow({
    required this.session,
    required this.summary,
    required this.rowHeight,
    required this.divider,
  });

  final Session session;
  final TransferSummary? summary;
  final double rowHeight;
  final bool divider;

  @override
  Widget build(BuildContext context) {
    final controller = Get.find<SessionController>();
    final transfer = summary;
    final theme = shadcn.Theme.of(context);
    final panes =
        controller.tabForSession(session.id)?.sessionIds.toList() ?? [];
    final accent = AppTheme.welcomeAccent(context);
    final details = transfer == null
        ? [
            session.activityType,
            if (!session.isLocalShell) session.endpoint,
            if (panes.length > 1)
              '窗格 @index/@total'.trParams({
                'index': '${panes.indexOf(session.id) + 1}',
                'total': '${panes.length}',
              }),
          ]
        : [
            if (transfer.running.isNotEmpty)
              '传输中 @count'.trParams({'count': '${transfer.running.length}'}),
            if (transfer.queued > 0)
              '排队 @count'.trParams({'count': '${transfer.queued}'}),
            if (transfer.failed.isNotEmpty)
              '失败 @count'.trParams({'count': '${transfer.failed.length}'}),
          ];
    final color = _SessionGroup.of(session).foreground(context);
    return AppSurfaceAction(
      key: ValueKey('dashboard-session-${session.id}'),
      hoverColor: accent.withValues(alpha: 0.075),
      onTap: () => controller.activate(session.id),
      child: Container(
        constraints: BoxConstraints(minHeight: rowHeight),
        margin: const EdgeInsets.symmetric(horizontal: 14),
        padding: const EdgeInsets.symmetric(vertical: 6),
        decoration: divider
            ? BoxDecoration(
                border: Border(
                  top: BorderSide(
                    color: AppTheme.welcomeBorder(context)
                        .withValues(alpha: 0.72),
                  ),
                ),
              )
            : null,
        child: LayoutBuilder(
          builder: (context, size) {
            final narrow =
                size.maxWidth <
                300 * MediaQuery.textScalerOf(context).scale(12) / 12;
            return Row(
              children: [
                if (size.maxWidth >= 245) ...[
                  _TileIcon(
                    session.sessionIcon,
                    session.isLocalShell ||
                            session.kind == SessionKind.fileTransfer
                        ? AppTheme.welcomeLocalTerminalAccent(context)
                        : AppTheme.welcomeHostAccent(context, session.host),
                  ),
                  const SizedBox(width: 12),
                ],
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        session.isLocalShell ? '本地终端'.tr : session.title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        details.join('  ·  '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.typography.mono.copyWith(
                          fontSize: 11.5,
                          color: theme.colorScheme.mutedForeground,
                        ),
                      ),
                      if (narrow && transfer == null)
                        Text(
                          session.activityStatus,
                          style: TextStyle(color: color, fontSize: 12),
                        ),
                    ],
                  ),
                ),
                if (!narrow && transfer == null) ...[
                  _Dot(color),
                  const SizedBox(width: 6),
                  ConstrainedBox(
                    constraints: BoxConstraints(maxWidth: size.maxWidth * 0.38),
                    child: Text(
                      session.activityStatus,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: color, fontSize: 12),
                    ),
                  ),
                ],
                if (transfer != null && transfer.running.isNotEmpty)
                  Obx(() {
                    final fraction = transfer.fraction;
                    return Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.end,
                      children: [
                        Text(
                          formatTransferRate(transfer.bytesPerSecond),
                          style: TextStyle(
                            fontSize: 12,
                            color: accent,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (fraction != null) ...[
                          const SizedBox(height: 5),
                          SizedBox(
                            width: 80,
                            child: shadcn.LinearProgressIndicator(
                              value: fraction,
                            ),
                          ),
                        ],
                      ],
                    );
                  }),
                const SizedBox(width: 14),
                AppIcon(
                  AppIcons.chevronRight,
                  size: 16,
                  color: theme.colorScheme.mutedForeground,
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _TileIcon extends StatelessWidget {
  const _TileIcon(this.icon, this.color);

  final AppIcons icon;
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
    width: 34,
    height: 34,
    decoration: BoxDecoration(
      borderRadius: BorderRadius.circular(10),
      color: color.withValues(alpha: 0.1),
    ),
    alignment: Alignment.center,
    child: AppIcon(icon, size: 18, color: color),
  );
}
