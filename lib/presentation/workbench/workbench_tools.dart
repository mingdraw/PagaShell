part of 'workbench_page.dart';

class _StatusRail extends StatelessWidget {
  const _StatusRail();

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    key: const ValueKey('workbench-status-rail'),
    builder: (context, constraints) {
      if (constraints.maxWidth >= 580) {
        return const Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 16,
          children: [
            Expanded(child: _ToolsCard()),
            Expanded(child: _TransfersCard()),
          ],
        );
      }
      return const Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 16,
        children: [_ToolsCard(), _TransfersCard()],
      );
    },
  );
}

class _RailSection extends StatelessWidget {
  const _RailSection({
    required this.title,
    required this.child,
    this.count,
    super.key,
  });

  final String title;
  final int? count;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final scale = math.max(
      1.0,
      MediaQuery.textScalerOf(context).scale(13) / 13,
    );
    return _Panel(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            constraints: BoxConstraints(
              minHeight: AppTheme.workbenchSectionHeight * scale + 1,
            ),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            decoration: _panelHeaderDecoration(context),
            child: Row(
              spacing: 8,
              children: [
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
                if (count != null)
                  _Count(
                    count!,
                    highlight: count! > 0,
                    textKey: const ValueKey('workbench-count-transfers'),
                  ),
              ],
            ),
          ),
          child,
        ],
      ),
    );
  }
}

class _ToolsCard extends StatelessWidget {
  const _ToolsCard();

  @override
  Widget build(BuildContext context) {
    final sessions = Get.find<SessionController>();
    final centers = WorkspaceCenter.values.where((center) => center.available);
    return _RailSection(
      key: const ValueKey('workbench-tools'),
      title: '后台服务与工具'.tr,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final center in centers)
              Obx(() {
                final status = center.status();
                return shadcn.Tooltip(
                  tooltip: (context) =>
                      AppTheme.tooltip(context, child: Text(status.tooltip)),
                  child: _Tool(
                    key: ValueKey('workbench-${center.id}'),
                    title: switch (center) {
                      WorkspaceCenter.forward => '端口转发中心'.tr,
                      WorkspaceCenter.x11 => 'X11 转发中心'.tr,
                      WorkspaceCenter.proxy => '动态代理中心'.tr,
                      WorkspaceCenter.deploy => '免密部署中心'.tr,
                    },
                    icon: center.icon,
                    iconColor: switch (center) {
                      WorkspaceCenter.forward || WorkspaceCenter.x11 =>
                        AppTheme.workbenchToolBlue(context),
                      WorkspaceCenter.proxy => AppTheme.workbenchAccent(
                        context,
                      ),
                      WorkspaceCenter.deploy => AppTheme.workbenchToolIndigo(
                        context,
                      ),
                    },
                    detail: status.detail.isEmpty ? '未运行'.tr : status.detail,
                    status: status.dot,
                    onTap: center.open,
                  ),
                );
              }),
            if (centers.isNotEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 4,
                ),
                child: ColoredBox(
                  color: AppTheme.workbenchRowDivider(context),
                  child: const SizedBox(height: 1),
                ),
              ),
            _Tool(
              key: const ValueKey('workbench-quick-commands'),
              title: SettingsTab.quickCommands.label.tr,
              icon: AppIcons.quickCommands,
              onTap: () =>
                  sessions.openSettings(tab: SettingsTab.quickCommands),
            ),
            if (Get.isRegistered<RecordingLibrary>())
              _Tool(
                key: const ValueKey('workbench-playback'),
                title: '录制与回放'.tr,
                icon: AppIcons.playback,
                onTap: sessions.openRecordings,
              ),
          ],
        ),
      ),
    );
  }
}

class _Tool extends StatelessWidget {
  const _Tool({
    required this.title,
    required this.icon,
    required this.onTap,
    this.iconColor,
    this.detail,
    this.status,
    super.key,
  });

  final String title;
  final AppIcons icon;
  final Color? iconColor;
  final VoidCallback onTap;
  final String? detail;
  final Color? status;

  @override
  Widget build(BuildContext context) {
    final secondary = AppTheme.workbenchSecondary(context);
    return AppSurfaceAction(
      onTap: onTap,
      hoverColor: AppTheme.workbenchTint(context),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        child: Row(
          children: [
            WorkbenchIconWell(
              icon: icon,
              color: iconColor ?? secondary,
              tinted: iconColor != null,
              size: 28,
              radius: 7,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Wrap(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 8,
                runSpacing: 3,
                children: [
                  Text(
                    title,
                    style: const TextStyle(
                      fontSize: 13,
                      height: 1.35,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  if (detail != null) _statusBadge(context, detail!, status),
                ],
              ),
            ),
            if (detail == null) ...[
              const SizedBox(width: 8),
              AppIcon(
                AppIcons.chevronRight,
                size: 13,
                color: secondary.withValues(alpha: 0.55),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _statusBadge(BuildContext context, String label, Color? dot) {
    final theme = shadcn.Theme.of(context);
    final colors = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    if (dot == null || dot == StatusColors.closed) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 5,
        children: [
          Container(
            width: 5,
            height: 5,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: AppTheme.workbenchSecondary(context)
                  .withValues(alpha: 0.5),
            ),
          ),
          Text(
            label,
            style: TextStyle(
              color: AppTheme.workbenchSecondary(context),
              fontSize: 11.5,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      );
    }
    if (dot == StatusColors.connecting) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 6,
        children: [
          _Dot(dot),
          Text(
            label,
            style: TextStyle(
              color: AppTheme.workbenchPending(context),
              fontSize: 11.5,
              fontWeight: FontWeight.w500,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      );
    }
    final danger = dot == StatusColors.failed;
    final foreground = danger
        ? AppTheme.menuDanger(context)
        : colors.foreground;
    final tint = danger ? foreground : StatusColors.ready;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(99),
        color: tint.withValues(alpha: danger ? 0.10 : (dark ? 0.14 : 0.12)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 5,
        children: [
          _Dot(dot),
          Text(
            label,
            style: TextStyle(
              color: foreground,
              fontSize: 11.5,
              fontWeight: FontWeight.w500,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
        ],
      ),
    );
  }
}

class _TransfersCard extends StatelessWidget {
  const _TransfersCard();

  @override
  Widget build(BuildContext context) {
    final sessions = Get.find<SessionController>();
    final transfers = Get.find<TransferController>();
    return Obx(() {
      final pending = <Session, TransferSummary>{};
      var count = 0;
      for (final session in sessions.sessions) {
        if (session.kind != SessionKind.fileTransfer) continue;
        final summary = transfers.summaryOf(session.id);
        final tasks =
            summary.running.length + summary.queued + summary.failed.length;
        if (tasks > 0) {
          pending[session] = summary;
          count += tasks;
        }
      }
      return _RailSection(
        key: const ValueKey('workbench-transfers'),
        title: '传输'.tr,
        count: count,
        child: pending.isEmpty
            ? const _EmptyTransfers()
            : Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final entry in pending.entries) ...[
                    if (entry.key != pending.keys.first)
                      ColoredBox(
                        color: AppTheme.workbenchRowDivider(context),
                        child: const SizedBox(height: 1),
                      ),
                    _TransferRow(session: entry.key, summary: entry.value),
                  ],
                ],
              ),
      );
    });
  }
}

class _EmptyTransfers extends StatelessWidget {
  const _EmptyTransfers();

  @override
  Widget build(BuildContext context) {
    final secondary = AppTheme.workbenchSecondary(context);
    final link = Container(
      width: 16,
      height: 1,
      color: AppTheme.workbenchBorder(context),
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 18),
      child: Column(
        spacing: 8,
        children: [
          ExcludeSemantics(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 5,
              children: [
                AppIcon(AppIcons.folderOpen, size: 20, color: secondary),
                link,
                AppIcon(
                  AppIcons.arrowLeftRight,
                  size: 16,
                  color: AppTheme.workbenchAccent(context),
                ),
                link,
                AppIcon(AppIcons.statusServer, size: 20, color: secondary),
              ],
            ),
          ),
          Text(
            '暂无待处理的传输任务'.tr,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12, color: secondary),
          ),
        ],
      ),
    );
  }
}

class _TransferRow extends StatelessWidget {
  const _TransferRow({required this.session, required this.summary});

  final Session session;
  final TransferSummary summary;

  @override
  Widget build(BuildContext context) {
    final theme = shadcn.Theme.of(context);
    final accent = AppTheme.workbenchAccent(context);
    final running = summary.running.isNotEmpty;
    final details = [
      if (running)
        '传输中 @count'.trParams({'count': '${summary.running.length}'}),
      if (summary.queued > 0)
        '排队 @count'.trParams({'count': '${summary.queued}'}),
      if (summary.failed.isNotEmpty)
        '失败 @count'.trParams({'count': '${summary.failed.length}'}),
    ];
    final detailStyle = TextStyle(
      fontSize: 11.5,
      color: AppTheme.workbenchSecondary(context),
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    return AppSurfaceAction(
      key: ValueKey('workbench-session-${session.id}'),
      onTap: () => Get.find<SessionController>().activate(session.id),
      hoverColor: AppTheme.workbenchTint(context),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              spacing: 8,
              children: [
                Expanded(
                  child: Text(
                    session.fileTransferTitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (running)
                  Obx(
                    () => Text(
                      formatTransferRate(summary.bytesPerSecond),
                      style: theme.typography.mono.copyWith(
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                        color: accent,
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 4),
            Text(details.join('  ·  '), style: detailStyle),
            if (running)
              Obx(() {
                final fraction = summary.fraction;
                if (fraction == null) return const SizedBox.shrink();
                final percent = fraction >= 1
                    ? 100
                    : math.min(99, (fraction * 100).round());
                return Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Row(
                    spacing: 10,
                    children: [
                      Expanded(
                        child: shadcn.ComponentTheme(
                          data: shadcn.LinearProgressIndicatorTheme(
                            minHeight: 5,
                            color: accent,
                            backgroundColor: AppTheme.workbenchTrack(context),
                          ),
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(3),
                            child: shadcn.LinearProgressIndicator(
                              value: fraction,
                            ),
                          ),
                        ),
                      ),
                      SizedBox(
                        width: MediaQuery.textScalerOf(context).scale(34),
                        child: Text(
                          '$percent%',
                          style: detailStyle,
                          textAlign: TextAlign.end,
                        ),
                      ),
                    ],
                  ),
                );
              }),
          ],
        ),
      ),
    );
  }
}
