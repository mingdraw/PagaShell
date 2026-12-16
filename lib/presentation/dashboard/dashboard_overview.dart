part of 'dashboard_page.dart';

enum _SessionGroup {
  ready('已连接', StatusColors.ready),
  busy('处理中', StatusColors.connecting),
  failed('失败', StatusColors.failed),
  closed('已断开', StatusColors.closed);

  const _SessionGroup(this.label, this.color);
  final String label;
  final Color color;

  static _SessionGroup of(Session s) => switch (s.phase) {
    SessionPhase.ready => ready,
    SessionPhase.closed => closed,
    SessionPhase.failed => failed,
    _ => busy,
  };
}

class _SessionOverview extends StatelessWidget {
  const _SessionOverview({
    required this.sessions,
    required this.selected,
    required this.onSelect,
  });

  final List<Session> sessions;
  final _SessionGroup? selected;
  final ValueChanged<_SessionGroup> onSelect;

  @override
  Widget build(BuildContext context) {
    final counts = <_SessionGroup, int>{};
    for (final session in sessions) {
      counts.update(_SessionGroup.of(session), (n) => n + 1, ifAbsent: () => 1);
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: AppTheme.dashboardRowDivider(context)),
        ),
      ),
      child: Wrap(
        spacing: AppTheme.dashboardOptionGap,
        runSpacing: AppTheme.dashboardOptionGap,
        children: [
          for (final group in _SessionGroup.values)
            _filter(context, group, counts[group] ?? 0),
        ],
      ),
    );
  }

  Widget _filter(BuildContext context, _SessionGroup group, int count) {
    final active = selected == group;
    final accent = AppTheme.dashboardAccent(context);
    final foreground = active ? accent : AppTheme.dashboardSecondary(context);
    final radius = BorderRadius.circular(6);
    return Semantics(
      key: ValueKey('dashboard-state-${group.name}'),
      selected: active,
      button: true,
      onTapHint: active ? '清除筛选'.tr : null,
      child: AppSurfaceAction(
        onTap: () => onSelect(group),
        selected: active,
        selectedColor: AppTheme.dashboardTint(context, selected: true),
        hoverColor: AppTheme.dashboardTint(context),
        borderRadius: radius,
        child: Container(
          decoration: BoxDecoration(
            borderRadius: radius,
            border: Border.all(
              color: active
                  ? accent.withValues(alpha: 0.22)
                  : shadcn.Colors.transparent,
            ),
          ),
          padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4.5),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 6,
            children: [
              _Dot(group.color),
              Text(
                group.label.tr,
                style: TextStyle(
                  color: foreground,
                  fontSize: 12,
                  height: 4 / 3,
                  fontWeight: active ? FontWeight.w500 : FontWeight.w400,
                ),
              ),
              Text(
                '$count',
                style: TextStyle(
                  color: foreground,
                  fontSize: 12,
                  height: 4 / 3,
                  fontWeight: FontWeight.w600,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
