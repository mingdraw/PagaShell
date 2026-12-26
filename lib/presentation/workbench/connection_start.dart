part of 'workbench_page.dart';

/// AI 工作区只展示连接入口，复用工作台的搜索、服务行和操作菜单。
class ConnectionStart extends StatefulWidget {
  const ConnectionStart({super.key});

  @override
  State<ConnectionStart> createState() => _ConnectionStartState();
}

class _ConnectionStartState extends State<ConnectionStart> {
  final _focus = FocusNode();
  ServiceType? _filter;

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => CustomPaint(
    key: const ValueKey('ai-connection-start'),
    painter: WorkbenchBackground(context),
    child: LayoutBuilder(
      builder: (context, size) {
        final compact = size.maxHeight < 700 || size.maxWidth < 560;
        final rowHeight = _connectionRowHeight(context, compact);
        final padding = AppTheme.workbenchHorizontalPadding(size.maxWidth);
        return SingleChildScrollView(
          primary: false,
          padding: EdgeInsets.fromLTRB(
            padding,
            AppTheme.workbenchTopPadding(size.maxWidth),
            padding,
            24,
          ),
          child: Align(
            alignment: Alignment.topCenter,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 760),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 12,
                    runSpacing: 10,
                    children: [
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        spacing: 9,
                        children: [
                          WorkbenchIconWell(
                            icon: AppIcons.terminal,
                            color: AppTheme.workbenchAccent(context),
                            tinted: true,
                            size: 34,
                            iconSize: 18,
                          ),
                          Text(
                            '新建会话'.tr,
                            style: AppTheme.workbenchPageTitleStyle,
                          ),
                        ],
                      ),
                      const _ConnectionActions(ai: true),
                    ],
                  ),
                  SizedBox(height: compact ? 12 : 16),
                  WelcomeQuickConnect(focusNode: _focus, inSidebar: true),
                  SizedBox(height: compact ? 14 : 20),
                  _Panel(child: Obx(() => _connections(context, rowHeight))),
                ],
              ),
            ),
          ),
        );
      },
    ),
  );

  Widget _connections(BuildContext context, double rowHeight) {
    final controller = Get.find<SessionController>();
    final hosts = Get.find<HostController>();
    final ids = _recentHostIds(controller, Get.find<SettingsController>());
    final recent = [for (final id in ids) ?hosts.byId(id)];
    // 仅有已保存服务的新环境也能直接连接，不把这些服务写入历史。
    final services = recent.isEmpty ? hosts.sorted : recent;
    if (services.isEmpty) {
      return _EmptyActivity(
        AppIcons.server,
        '尚未添加服务'.tr,
        subtitle: '新建连接、从客户端导入，或在上方输入 user@host 临时连接'.tr,
        action: (
          '从客户端导入'.tr,
          () => controller.openSettings(tab: SettingsTab.dataMigration),
        ),
      );
    }
    final types = {for (final host in services) host.serviceType};
    final protocol = types.contains(_filter) ? _filter : null;
    final matches = protocol == null
        ? services
        : services.where((host) => host.serviceType == protocol).toList();
    final accent = AppTheme.workbenchAccent(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          constraints: const BoxConstraints(
            minHeight: AppTheme.workbenchSectionHeight,
          ),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
          decoration: _panelHeaderDecoration(context),
          child: LayoutBuilder(
            builder: (context, size) {
              final scale = math.max(
                1.0,
                MediaQuery.textScalerOf(context).scale(13) / 13,
              );
              final english = Get.locale?.languageCode == 'en';
              final filterWidth =
                  (english ? 440 : 350) + 54 * (types.length - 2);
              return Row(
                spacing: 7,
                children: [
                  AppIcon(
                    recent.isEmpty ? AppIcons.server : AppIcons.history,
                    size: 15,
                    color: accent,
                  ),
                  Expanded(
                    child: Row(
                      spacing: 7,
                      children: [
                        Flexible(
                          child: Text(
                            (recent.isEmpty ? '已保存的服务' : '最近连接').tr,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ),
                        _Count(
                          matches.length,
                          highlight: true,
                          textKey: const ValueKey('ai-connection-count'),
                        ),
                      ],
                    ),
                  ),
                  if (types.length > 1)
                    WelcomeProtocolFilter(
                      compact: size.maxWidth / scale < filterWidth,
                      types: types,
                      protocol: protocol,
                      onProtocol: (value) => setState(() => _filter = value),
                    ),
                ],
              );
            },
          ),
        ),
        SizedBox(
          key: ValueKey(
            recent.isEmpty ? 'ai-saved-hosts' : 'welcome-recent-hosts',
          ),
          height:
              math.min(AppTheme.workbenchVisibleRows, matches.length) *
              rowHeight,
          child: WelcomeConnections(
            recent: recent.isNotEmpty,
            listKey: ValueKey((recent.isNotEmpty, protocol)),
            hosts: matches,
            connected: _connectedHostIds(
              controller,
              controller.sessions.where((s) => !s.isManagementPage),
            ),
            rowHeight: rowHeight,
          ),
        ),
      ],
    );
  }
}
