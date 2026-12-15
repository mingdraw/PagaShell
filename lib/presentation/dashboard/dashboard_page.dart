import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/hosts/host_controller.dart';
import '../../application/session/recording_library.dart';
import '../../application/session/session.dart';
import '../../application/session/session_controller.dart';
import '../../application/settings/settings_controller.dart';
import '../../application/transfer/transfer_controller.dart';
import '../../domain/entities/host.dart';
import '../../domain/entities/host_label_catalog.dart';
import '../../domain/entities/settings_tab.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_list_row.dart';
import '../hosts/host_edit_dialog.dart';
import '../sftp/sftp_panel.dart' show formatTransferRate;
import '../shell/connection_search.dart';
import '../shell/session_presentation.dart';
import '../shell/widgets/welcome_connections.dart';
import '../shell/widgets/welcome_view.dart';
import '../theme/app_theme.dart';

part 'dashboard_activity.dart';
part 'dashboard_labels.dart';
part 'dashboard_overview.dart';
part 'dashboard_tools.dart';

/// 工作区首页固定在会话列表之外。返回首页时恢复列表、筛选和滚动位置。
class DashboardPage extends StatefulWidget {
  const DashboardPage({required this.active, super.key});

  final bool active;

  @override
  State<DashboardPage> createState() => _DashboardPageState();
}

enum _Section {
  recent('最近连接', AppIcons.history),
  sessions('会话', AppIcons.activity),
  labels('标签列表', AppIcons.tag),
  transfers('传输', AppIcons.arrowLeftRight),
  tools('常用工具', AppIcons.wrench);

  const _Section(this.label, this.icon);
  final String label;
  final AppIcons icon;
}

class _DashboardPageState extends State<DashboardPage> {
  final _search = TextEditingController();
  final _quickConnectFocus = FocusNode();
  final _storage = PageStorageBucket();
  final _hostIndex = HostSearchIndex(HostSearchEntry.new);
  _Section? _selected;
  _SessionGroup? _group;
  String? _labelId;
  ServiceType? _recentProtocol;

  @override
  void dispose() {
    _search.dispose();
    _quickConnectFocus.dispose();
    super.dispose();
  }

  void _select(_Section section) {
    _search.clear();
    setState(() {
      _selected = section;
      _group = null;
      if (section == _Section.recent) _recentProtocol = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    // 离开首页时释放快速连接弹层、输入焦点和数据订阅，保留本页状态。
    if (!widget.active) return const SizedBox.shrink();
    final controller = Get.find<SessionController>();
    final hosts = Get.find<HostController>();
    return PageStorage(
      bucket: _storage,
      child: Obx(() {
        final sessions = [
          for (final session in controller.sessions)
            if (!session.kind.isToolPage && session.center == null) session,
        ];
        return WelcomeView(
          quickConnectFocus: _quickConnectFocus,
          listCapacity: math.max(hosts.hosts.length, sessions.length),
          contentBuilder: (compact) => _content(compact, sessions),
        );
      }),
    );
  }

  Widget _content(bool compact, List<Session> sessions) {
    final controller = Get.find<SessionController>();
    final hosts = Get.find<HostController>();
    final settings = Get.find<SettingsController>();
    final transfers = Get.find<TransferController>();
    final scale = MediaQuery.textScalerOf(context);
    final rowHeight = math.max(
      compact ? AppTheme.welcomeCompactRowHeight : AppTheme.welcomeRowHeight,
      (scale.scale(14) * 1.3 + scale.scale(12) * 1.35 + 12).ceilToDouble(),
    );
    return Obx(() {
      final recentIds = {
        ...controller.recentHostIds,
        ...settings.sidebarRecentHostIds,
      };
      final recent = [for (final id in recentIds) ?hosts.byId(id)];
      final types = {for (final host in recent) host.serviceType};
      final recentProtocol = types.contains(_recentProtocol)
          ? _recentProtocol
          : null;
      // 与侧栏共用在线状态，容器终端等附属窗格不会被当成主机连接。
      final connected = {
        for (final s in sessions)
          if (controller.hostActivity(s.host.id, gateway: false).ready)
            s.host.id,
      };
      final pending = <Session, TransferSummary>{};
      var taskCount = 0;
      for (final session in sessions) {
        if (session.kind != SessionKind.fileTransfer) continue;
        final summary = transfers.summaryOf(session.id);
        final count =
            summary.running.length + summary.queued + summary.failed.length;
        if (count > 0) {
          pending[session] = summary;
          taskCount += count;
        }
      }
      // 用户未选择列表时，优先展示打开的会话，其次是最近连接。
      final section = switch (_selected) {
        _Section.recent when recent.isEmpty => _Section.tools,
        final selected? => selected,
        null when sessions.isNotEmpty => _Section.sessions,
        null when recent.isNotEmpty => _Section.recent,
        null => _Section.tools,
      };
      final labels = _LabelDirectory(hosts, settings.hostLabelCatalog.value);
      final counts = {
        if (recent.isNotEmpty) _Section.recent: recent.length,
        _Section.sessions: sessions.length,
        _Section.labels: labels.count,
        _Section.transfers: taskCount,
        _Section.tools: null,
      };
      final filteredRecent = recentProtocol == null
          ? recent
          : recent.where((host) => host.serviceType == recentProtocol).toList();
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _SectionHeader(
            section: section,
            counts: counts,
            search: _search,
            onSelect: _select,
            recentTypes: types,
            recentProtocol: recentProtocol,
            onRecentFilter: (type) => setState(() {
              _selected = _Section.recent;
              _recentProtocol = type;
            }),
          ),
          SizedBox(height: compact ? 6 : 10),
          if (section == _Section.recent)
            _Panel(
              key: const ValueKey('welcome-recent-hosts'),
              child: SizedBox(
                height:
                    math.min(
                      AppTheme.welcomeVisibleRows,
                      filteredRecent.length,
                    ) *
                    rowHeight,
                child: WelcomeConnections(
                  recent: true,
                  listKey: PageStorageKey((section, recentProtocol)),
                  hosts: filteredRecent,
                  connected: connected,
                  rowHeight: rowHeight,
                ),
              ),
            )
          else if (section == _Section.tools)
            const _Tools()
          else if (section == _Section.labels)
            _Panel(
              child: _LabelBrowser(
                directory: labels,
                selectedId: _labelId,
                onSelect: (id) => setState(() => _labelId = id),
                search: _search,
                index: _hostIndex,
                recentIds: recentIds,
                connected: connected,
                rowHeight: rowHeight,
              ),
            )
          else
            _Panel(
              child: Column(
                children: [
                  if (section == _Section.sessions && sessions.isNotEmpty)
                    _SessionOverview(
                      sessions: sessions,
                      selected: _group,
                      onSelect: (group) => setState(() {
                        _selected = section;
                        _group = _group == group ? null : group;
                      }),
                    ),
                  _Activity(
                    search: _search,
                    section: section,
                    sessions: sessions,
                    pending: pending,
                    rowHeight: rowHeight,
                    group: _group,
                    onQuickConnect: _quickConnectFocus.requestFocus,
                    onClear: () => _select(section),
                  ),
                ],
              ),
            ),
        ],
      );
    });
  }
}

class _Panel extends StatelessWidget {
  const _Panel({required this.child, super.key});
  final Widget child;

  @override
  Widget build(BuildContext context) => Container(
    decoration: BoxDecoration(
      color: AppTheme.welcomePanel(context),
      borderRadius: BorderRadius.circular(AppTheme.welcomePanelRadius),
      border: Border.all(color: AppTheme.welcomeBorder(context)),
      boxShadow: AppTheme.welcomePanelShadow(context),
    ),
    clipBehavior: Clip.antiAlias,
    child: child,
  );
}

class _Dot extends StatelessWidget {
  const _Dot(this.color);
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
    width: 7,
    height: 7,
    decoration: BoxDecoration(color: color, shape: BoxShape.circle),
  );
}
