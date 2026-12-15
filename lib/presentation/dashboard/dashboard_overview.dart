part of 'dashboard_page.dart';

enum _SessionGroup {
  ready('已连接'),
  busy('处理中'),
  failed('失败'),
  closed('已断开');

  const _SessionGroup(this.label);
  final String label;

  static _SessionGroup of(Session s) => switch (s.phase) {
    SessionPhase.ready => ready,
    SessionPhase.closed => closed,
    SessionPhase.failed => failed,
    _ => busy,
  };

  Color foreground(BuildContext context) => switch (this) {
    ready => AppTheme.welcomeAccent(context),
    busy => AppTheme.dashboardPending(context),
    failed => AppTheme.menuDanger(context),
    closed => shadcn.Theme.of(context).colorScheme.mutedForeground,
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
    return _SummaryBar(
      children: [
        for (final group in _SessionGroup.values)
          _Metric(
            key: ValueKey('dashboard-state-${group.name}'),
            label: group.label.tr,
            color: group.foreground(context),
            count: counts[group] ?? 0,
            selected: selected == group,
            onTap: () => onSelect(group),
          ),
      ],
    );
  }
}

class _SummaryBar extends StatelessWidget {
  const _SummaryBar({required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => Container(
    constraints: const BoxConstraints(minHeight: 62),
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
    decoration: BoxDecoration(
      border: Border(
        bottom: BorderSide(color: AppTheme.welcomeBorder(context)),
      ),
    ),
    child: LayoutBuilder(
      builder: (context, size) {
        final scale = MediaQuery.textScalerOf(context).scale(12) / 12;
        final columns = size.maxWidth < 480 * scale ? 2 : 4;
        const gap = AppTheme.dashboardOptionGap;
        final itemWidth =
            math.max(0.0, size.maxWidth - gap * (columns - 1)) / columns;
        return Wrap(
          spacing: gap,
          runSpacing: gap,
          crossAxisAlignment: WrapCrossAlignment.center,
          runAlignment: WrapAlignment.center,
          children: [
            for (final child in children)
              SizedBox(width: itemWidth, child: child),
          ],
        );
      },
    ),
  );
}

class _Metric extends StatelessWidget {
  const _Metric({
    required this.label,
    required this.color,
    required this.count,
    required this.selected,
    required this.onTap,
    super.key,
  });

  final String label;
  final Color color;
  final int count;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
    selected: selected,
    button: true,
    onTapHint: selected ? '清除筛选'.tr : null,
    child: AppSurfaceAction(
      onTap: onTap,
      selected: selected,
      hoverColor: color.withValues(alpha: 0.07),
      selectedColor: color.withValues(alpha: 0.14),
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            _Dot(color),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 12),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              '$count',
              style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
            ),
          ],
        ),
      ),
    ),
  );
}
