import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/call_statistics.dart';
import '../../application/gateways/gateway_controller.dart';
import '../../application/hosts/host_controller.dart';
import '../../application/identities/identity_controller.dart';
import '../../application/session/recording_library.dart';
import '../../application/session/session.dart';
import '../../application/session/session_controller.dart';
import '../../application/settings/settings_controller.dart';
import '../../application/transfer/transfer_controller.dart';
import '../../domain/entities/host.dart';
import '../../domain/entities/host_label_catalog.dart';
import '../../domain/entities/settings_tab.dart';
import '../components/app_brand_icon.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_list_row.dart';
import '../hosts/host_edit_dialog.dart';
import '../settings/shortcut_bindings.dart';
import '../sftp/sftp_panel.dart' show formatTransferRate;
import '../shell/connection_search.dart';
import '../shell/session_presentation.dart';
import '../shell/widgets/welcome_connections.dart';
import '../shell/widgets/welcome_quick_connect.dart';
import '../theme/app_theme.dart';
import 'workbench_icon_well.dart';

part 'workbench_activity.dart';
part 'workbench_calls.dart';
part 'workbench_labels.dart';
part 'workbench_overview.dart';
part 'workbench_tools.dart';

/// 工作区首页固定在会话列表之外。返回首页时恢复列表、筛选和滚动位置。
class WorkbenchPage extends StatefulWidget {
  const WorkbenchPage({required this.active, super.key});

  final bool active;

  @override
  State<WorkbenchPage> createState() => _WorkbenchPageState();
}

enum _Section {
  recent('最近连接', AppIcons.history),
  sessions('会话', AppIcons.activity),
  labels('标签列表', AppIcons.tag);

  const _Section(this.label, this.icon);
  final String label;
  final AppIcons icon;
}

class _WorkbenchPageState extends State<WorkbenchPage> {
  final _sessionSearch = TextEditingController();
  final _labelSearch = TextEditingController();
  final _quickConnectFocus = FocusNode();
  final _storage = PageStorageBucket();
  final _hostIndex = HostSearchIndex(HostSearchEntry.new);
  _Section? _selected;
  _SessionGroup? _group;
  String? _labelId;
  ServiceType? _recentProtocol;

  @override
  void dispose() {
    _sessionSearch.dispose();
    _labelSearch.dispose();
    _quickConnectFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // 离开首页时释放快速连接弹层、输入焦点和数据订阅，保留本页状态。
    if (!widget.active) return const SizedBox.shrink();
    return CustomPaint(
      painter: _WorkbenchBackground(
        top: AppTheme.workbenchHeader(context),
        base: AppTheme.workbenchCanvas(context),
        accent: AppTheme.workbenchAccent(context),
      ),
      child: PageStorage(
        bucket: _storage,
        child: LayoutBuilder(
          builder: (context, size) {
            final wide = size.maxWidth >= AppTheme.workbenchTwoPaneBreakpoint;
            final compact = size.maxHeight < 700 || size.maxWidth < 560;
            final scale = MediaQuery.textScalerOf(context);
            final rowHeight = math.max(
              compact
                  ? AppTheme.workbenchCompactRowHeight
                  : AppTheme.workbenchRowHeight,
              (scale.scale(13) * 1.3 + scale.scale(11.5) * 1.35 + 10)
                  .ceilToDouble(),
            );
            return SingleChildScrollView(
              key: const PageStorageKey('welcome-scroll'),
              primary: false,
              padding: EdgeInsets.fromLTRB(
                AppTheme.workbenchHorizontalPadding(size.maxWidth),
                AppTheme.workbenchTopPadding(size.maxWidth),
                AppTheme.workbenchHorizontalPadding(size.maxWidth),
                size.maxWidth < 480 ? 16 : 24,
              ),
              child: Align(
                alignment: Alignment.topCenter,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(
                    maxWidth: AppTheme.workbenchMaxWidth,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const _WorkbenchHeader(),
                      SizedBox(height: compact ? 10 : 14),
                      WelcomeQuickConnect(focusNode: _quickConnectFocus),
                      SizedBox(height: compact ? 14 : 20),
                      // 只改变排列方向，缩放窗口时保留输入焦点和列表状态。
                      Flex(
                        direction: wide ? Axis.horizontal : Axis.vertical,
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        spacing: wide ? 20 : 16,
                        children: [
                          Flexible(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              spacing: 16,
                              children: [
                                _Panel(
                                  key: const ValueKey('workbench-main'),
                                  child: Obx(() => _mainColumn(rowHeight)),
                                ),
                                if (Get.isRegistered<CallStatistics>())
                                  const _CallsPanel(),
                              ],
                            ),
                          ),
                          SizedBox(
                            width: wide
                                ? AppTheme.workbenchRailWidth
                                : double.infinity,
                            child: const _StatusRail(),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _mainColumn(double rowHeight) {
    final controller = Get.find<SessionController>();
    final hosts = Get.find<HostController>();
    final settings = Get.find<SettingsController>();
    final sessions = [
      for (final session in controller.sessions)
        if (!session.kind.isToolPage && session.center == null) session,
    ];
    final section =
        _selected ?? (sessions.isEmpty ? _Section.recent : _Section.sessions);
    final recentIds = {
      ...controller.recentHostIds,
      ...settings.sidebarRecentHostIds,
    };
    final recent = [for (final id in recentIds) ?hosts.byId(id)];
    final types = {for (final host in recent) host.serviceType};
    final protocol = types.contains(_recentProtocol) ? _recentProtocol : null;
    final labels = _LabelDirectory(hosts, settings.hostLabelCatalog.value);
    // 与侧栏共用在线状态，容器终端等附属窗格不会被当成主机连接。
    final connected = {
      for (final s in sessions) ...[
        ...s.connectedFilePeers,
        if (!s.isFileWorkspace &&
            controller.hostActivity(s.host.id, gateway: false).ready)
          s.host.id,
      ],
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _SectionHeader(
          section: section,
          counts: {
            _Section.recent: recent.length,
            _Section.sessions: sessions.length,
            _Section.labels: labels.count,
          },
          search: section == _Section.labels ? _labelSearch : _sessionSearch,
          onSelect: (value) => setState(() => _selected = value),
          recentTypes: types,
          recentProtocol: protocol,
          onRecentFilter: (type) => setState(() {
            _selected = _Section.recent;
            _recentProtocol = type;
          }),
        ),
        switch (section) {
          _Section.recent => _RecentConnections(
            hosts: protocol == null
                ? recent
                : recent.where((host) => host.serviceType == protocol).toList(),
            hasServices: hosts.hosts.isNotEmpty,
            protocol: protocol,
            connected: connected,
            rowHeight: rowHeight,
            onQuickConnect: _quickConnectFocus.requestFocus,
          ),
          _Section.labels => _LabelBrowser(
            directory: labels,
            selectedId: _labelId,
            onSelect: (id) => setState(() => _labelId = id),
            search: _labelSearch,
            index: _hostIndex,
            recentIds: recentIds,
            connected: connected,
            rowHeight: rowHeight,
          ),
          _Section.sessions => Column(
            key: const ValueKey('workbench-sessions'),
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (sessions.isNotEmpty)
                _SessionOverview(
                  sessions: sessions,
                  selected: _group,
                  onSelect: (group) => setState(() {
                    _selected = section;
                    _group = _group == group ? null : group;
                  }),
                ),
              _Activity(
                search: _sessionSearch,
                sessions: sessions,
                rowHeight: rowHeight,
                group: _group,
                onQuickConnect: _quickConnectFocus.requestFocus,
                onClear: () {
                  _sessionSearch.clear();
                  setState(() => _group = null);
                },
              ),
            ],
          ),
        },
      ],
    );
  }
}

/// 背景固定在视口上，滚动列表不会改变页头与固定标签的接缝。
class _WorkbenchBackground extends CustomPainter {
  const _WorkbenchBackground({
    required this.top,
    required this.base,
    required this.accent,
  });

  final Color top;
  final Color base;
  final Color accent;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final wash = LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      colors: [top, base],
    );
    canvas.drawRect(
      Offset.zero & size,
      Paint()
        ..shader = wash.createShader(Rect.fromLTWH(0, 10, size.width, 220)),
    );

    // 宽屏页头右侧的连接线呼应应用图标，避开左侧摘要和下方搜索栏。
    if (size.width < 740 || size.height < 72) return;
    final width = size.width * 0.54;
    final left = size.width - width;
    final ink = accent.withValues(alpha: 0.14);
    final pen = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1
      ..shader = LinearGradient(
        colors: [ink.withValues(alpha: 0), ink, ink.withValues(alpha: 0.04)],
        stops: const [0, 0.38, 1],
      ).createShader(Rect.fromLTWH(left, 0, width, 80));
    for (var i = 0; i < 3; i++) {
      final x = left + width * 0.24 + i * 3.5;
      final y = 11.5 + i * 8;
      final end = left + width * 0.65 - i * 3.5;
      final line = Path()
        ..moveTo(left, y + 40)
        ..lineTo(x - 6, y + 40)
        ..quadraticBezierTo(x, y + 40, x + 4, y + 36)
        ..lineTo(x + 36, y + 4)
        ..quadraticBezierTo(x + 40, y, x + 46, y)
        ..lineTo(end - 6, y)
        ..quadraticBezierTo(end, y, end + 4, y + 4)
        ..lineTo(end + 36, y + 36)
        ..quadraticBezierTo(end + 40, y + 40, end + 46, y + 40)
        ..lineTo(size.width, y + 40);
      canvas.drawPath(line, pen);
    }
  }

  @override
  bool shouldRepaint(_WorkbenchBackground oldDelegate) =>
      top != oldDelegate.top ||
      base != oldDelegate.base ||
      accent != oldDelegate.accent;
}

class _WorkbenchHeader extends StatelessWidget {
  const _WorkbenchHeader();

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final scale = math.max(
        1.0,
        MediaQuery.textScalerOf(context).scale(12) / 12,
      );
      final width = constraints.maxWidth / scale;
      final narrow = width < (Get.locale?.languageCode == 'en' ? 450 : 370);
      final compact = width < (Get.locale?.languageCode == 'en' ? 650 : 570);
      final title = Text(
        '工作区'.tr,
        style: const TextStyle(
          fontSize: 20,
          fontWeight: FontWeight.w600,
          letterSpacing: -0.4,
          height: 1.2,
        ),
      );
      final actions = ShortcutBindingBuilder(
        builder: (bindings) {
          final controller = Get.find<SessionController>();
          return Wrap(
            spacing: 8,
            runSpacing: 6,
            children: [
              _action(
                context,
                key: 'welcome-action-new-service',
                icon: AppIcons.plus,
                title: '新建服务'.tr,
                shortcut: bindings.label(AppShortcut.newService),
                onPressed: () => unawaited(showHostEditDialog(context)),
              ),
              if (controller.canOpenLocalTerminal())
                _action(
                  context,
                  key: 'welcome-action-local-terminal',
                  icon: AppIcons.terminal,
                  title: '本地终端'.tr,
                  shortcut: bindings.label(AppShortcut.localTerminal),
                  onPressed: () => unawaited(controller.openLocalTerminal()),
                ),
            ],
          );
        },
      );
      // 中等宽度时把操作移至标题同一行，让工作区摘要使用整行宽度。
      final heading = Row(
        spacing: 10,
        children: [
          AppBrandIcon(size: narrow ? 38 : 46),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 4,
              children: [
                if (compact && !narrow)
                  Row(
                    children: [
                      Expanded(child: title),
                      actions,
                    ],
                  )
                else
                  title,
                const _WorkspaceSummary(),
              ],
            ),
          ),
          if (!compact) actions,
        ],
      );
      if (!narrow) return heading;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10,
        children: [heading, actions],
      );
    },
  );

  Widget _action(
    BuildContext context, {
    required String key,
    required AppIcons icon,
    required String title,
    required String shortcut,
    required VoidCallback onPressed,
  }) {
    final border = AppTheme.workbenchBorder(context);
    final surface = AppTheme.workbenchSurface(context);
    final accent = AppTheme.workbenchAccent(context);
    return shadcn.Tooltip(
      tooltip: (context) => AppTheme.tooltip(
        context,
        child: Text(shortcut.isEmpty ? title : '$title  ·  $shortcut'),
      ),
      child: shadcn.ButtonStyleOverride(
        decoration: (_, states, _) => BoxDecoration(
          color: Color.lerp(
            surface,
            accent,
            states.contains(WidgetState.pressed)
                ? 0.12
                : states.contains(WidgetState.hovered)
                ? 0.06
                : 0,
          ),
          borderRadius: BorderRadius.circular(7),
          border: Border.all(
            color: states.contains(WidgetState.hovered)
                ? Color.lerp(border, accent, 0.42)!
                : border,
          ),
          boxShadow: AppTheme.workbenchCardShadow(context),
        ),
        child: shadcn.OutlineButton(
          key: ValueKey(key),
          size: shadcn.ButtonSize.small,
          leading: AppIcon(icon, size: 15, color: accent),
          onPressed: onPressed,
          child: Text(title),
        ),
      ),
    );
  }
}

class _WorkspaceSummary extends StatelessWidget {
  const _WorkspaceSummary();

  @override
  Widget build(BuildContext context) {
    final secondary = AppTheme.workbenchSecondary(context);
    return Obx(() {
      final hosts = Get.find<HostController>().hosts.length;
      final identities = Get.isRegistered<IdentityController>()
          ? Get.find<IdentityController>().identities.length
          : 0;
      final gateways = Get.isRegistered<GatewayController>()
          ? Get.find<GatewayController>().hosts.length
          : 0;
      final metrics = [
        if (hosts > 0)
          (AppIcons.statusServer, '@count 台服务'.trParams({'count': '$hosts'})),
        if (identities > 0)
          (AppIcons.shieldKey, '@count 项凭证'.trParams({'count': '$identities'})),
        if (gateways > 0)
          (AppIcons.network, '@count 个网关'.trParams({'count': '$gateways'})),
      ];
      return DefaultTextStyle.merge(
        style: TextStyle(
          fontSize: 12,
          color: secondary,
          height: 1.35,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
        child: Wrap(
          spacing: 12,
          runSpacing: 3,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text('本地工作区'.tr),
            for (final (icon, text) in metrics)
              Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 4,
                children: [
                  AppIcon(icon, size: 13, color: secondary),
                  Text(text),
                ],
              ),
          ],
        ),
      );
    });
  }
}

BoxDecoration _panelHeaderDecoration(BuildContext context) => BoxDecoration(
  color: AppTheme.workbenchSurfaceMuted(context),
  border: Border(
    bottom: BorderSide(color: AppTheme.workbenchSubtleBorder(context)),
  ),
);

class _Count extends StatelessWidget {
  const _Count(this.value, {required this.highlight, required this.textKey});

  final int value;
  final bool highlight;
  final Key textKey;

  @override
  Widget build(BuildContext context) {
    final secondary = AppTheme.workbenchSecondary(context);
    return Container(
      constraints: const BoxConstraints(minWidth: 19),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(6),
        color: highlight
            ? AppTheme.workbenchTint(context, selected: true)
            : secondary.withValues(alpha: 0.09),
      ),
      child: Text(
        '$value',
        key: textKey,
        textAlign: TextAlign.center,
        style: TextStyle(
          color: highlight ? AppTheme.workbenchAccent(context) : secondary,
          fontSize: 11,
          height: 1.35,
          fontWeight: FontWeight.w600,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    );
  }
}

class _Panel extends StatelessWidget {
  const _Panel({required this.child, super.key});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(
      AppTheme.isGlass(context)
          ? AppTheme.glassRadius
          : AppTheme.workbenchPanelRadius,
    );
    return Container(
      padding: const EdgeInsets.all(1),
      decoration: BoxDecoration(
        color: AppTheme.isGlass(context)
            ? null
            : AppTheme.workbenchSurface(context),
        gradient: AppTheme.glassHighlight(context, panel: true),
        borderRadius: radius,
        boxShadow: AppTheme.workbenchCardShadow(context),
      ),
      // 标题底色和列表悬停色都贴边绘制，让细边框最后绘制以保留完整圆角。
      foregroundDecoration: BoxDecoration(
        borderRadius: radius,
        border: Border.all(color: AppTheme.workbenchBorder(context)),
      ),
      clipBehavior: Clip.antiAlias,
      child: child,
    );
  }
}

class _Dot extends StatelessWidget {
  const _Dot(this.color);
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
    width: 6,
    height: 6,
    decoration: BoxDecoration(color: color, shape: BoxShape.circle),
  );
}
