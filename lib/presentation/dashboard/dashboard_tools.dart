part of 'dashboard_page.dart';

class _Tools extends StatelessWidget {
  const _Tools();

  @override
  Widget build(BuildContext context) {
    final sessions = Get.find<SessionController>();
    final tools = [
      for (final center in WorkspaceCenter.values)
        if (center.available)
          Obx(() {
            final status = center.status();
            return shadcn.Tooltip(
              tooltip: (_) =>
                  shadcn.TooltipContainer(child: Text(status.tooltip)),
              child: _Tool(
                key: ValueKey('dashboard-${center.id}'),
                title: switch (center) {
                  WorkspaceCenter.forward => '端口转发中心'.tr,
                  WorkspaceCenter.proxy => '动态代理中心'.tr,
                  WorkspaceCenter.deploy => '免密部署中心'.tr,
                },
                icon: center.icon,
                color: switch (center) {
                  WorkspaceCenter.forward =>
                    AppTheme.welcomeLocalTerminalAccent(context),
                  WorkspaceCenter.proxy => AppTheme.welcomeSettingsAccent(
                    context,
                  ),
                  WorkspaceCenter.deploy => AppTheme.welcomeAccent(context),
                },
                detail: status.detail,
                status: status.dot,
                onTap: center.open,
              ),
            );
          }),
      _Tool(
        key: const ValueKey('dashboard-quick-commands'),
        title: SettingsTab.quickCommands.label.tr,
        icon: AppIcons.quickCommands,
        color: AppTheme.welcomeLocalTerminalAccent(context),
        onTap: () => sessions.openSettings(tab: SettingsTab.quickCommands),
      ),
      if (Get.isRegistered<RecordingLibrary>())
        _Tool(
          key: const ValueKey('dashboard-playback'),
          title: '录制与回放'.tr,
          icon: AppIcons.playback,
          color: AppTheme.welcomeSettingsAccent(context),
          onTap: sessions.openRecordings,
        ),
    ];
    return _Panel(
      child: Padding(
        padding: const EdgeInsets.all(8),
        child: LayoutBuilder(
          builder: (context, size) {
            final scale = MediaQuery.textScalerOf(context).scale(13) / 13;
            final columns = (size.maxWidth / (124 * scale)).floor().clamp(
              1,
              tools.length,
            );
            return Wrap(
              alignment: WrapAlignment.center,
              children: [
                for (final tool in tools)
                  SizedBox(width: size.maxWidth / columns, child: tool),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _Tool extends StatelessWidget {
  const _Tool({
    required this.title,
    required this.icon,
    required this.color,
    required this.onTap,
    this.detail = '',
    this.status,
    super.key,
  });

  final String title;
  final AppIcons icon;
  final Color color;
  final VoidCallback onTap;
  final String detail;
  final Color? status;

  @override
  Widget build(BuildContext context) => AppSurfaceAction(
    borderRadius: BorderRadius.circular(10),
    onTap: onTap,
    hoverColor: color.withValues(alpha: 0.07),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 12),
      child: Column(
        children: [
          _TileIcon(icon, color),
          const SizedBox(height: 10),
          Text(
            title,
            textAlign: TextAlign.center,
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
          ),
          if (detail.isNotEmpty) ...[
            const SizedBox(height: 4),
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (status != null) ...[
                  _Dot(status!),
                  const SizedBox(width: 5),
                ],
                Flexible(
                  child: Text(
                    detail,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: shadcn.Theme.of(context)
                          .colorScheme
                          .mutedForeground,
                    ),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    ),
  );
}
