import 'dart:async';
import 'dart:math' as math;

import 'package:collection/collection.dart' show IterableEquality;
import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/ai/ai_settings_controller.dart';
import '../../application/hosts/host_controller.dart';
import '../../application/identities/public_key_deploy_controller.dart';
import '../../application/session/recording_library.dart';
import '../../application/session/session.dart';
import '../../application/session/session_controller.dart';
import '../../application/session/session_layout.dart';
import '../../application/settings/settings_controller.dart';
import '../../domain/entities/host.dart';
import '../../domain/ssh/ssh_endpoint.dart';
import '../ai/agent_workspace.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_indexed_selection.dart';
import '../components/app_list_row.dart';
import '../hosts/host_edit_dialog.dart';
import '../navigation/app_navigation.dart';
import '../navigation/app_notice.dart';
import '../settings/settings_page.dart';
import '../theme/app_theme.dart';
import 'agent_sidebar_scope.dart';
import 'connect_flow.dart';
import 'session_presentation.dart';

/// 命令面板（⌘K / Ctrl+Shift+K）：多词模糊搜服务、切换已打开标签、快捷执行工作区操作。
Future<void> showCommandPalette(BuildContext context) {
  final sidebar = AgentSidebarScope.maybeOf(context);
  return AppNavigation.dialog<void>(
    _CommandPalette(sidebar: sidebar),
    barrierColor: const Color(0x61000000),
  );
}

enum _PaletteSection { hosts, tabs, actions }

typedef _PaletteGroup = ({
  _PaletteSection section,
  int start,
  int end,
  double top,
  double headerHeight,
  double rowHeight,
});

// 分组从始至终连续，按组保留结果，避免每次按键都复制服务再扫描边界。
class _PaletteEntries {
  _PaletteEntries(this.hosts);

  final List<_HostPaletteEntry> hosts;
  final tabs = <_TabPaletteEntry>[];
  final actions = <_ActionPaletteEntry>[];

  int get length => hosts.length + tabs.length + actions.length;
  bool get isEmpty => length == 0;
  bool get isNotEmpty => length != 0;

  _PaletteEntry operator [](int index) {
    if (index < hosts.length) return hosts[index];
    index -= hosts.length;
    return index < tabs.length ? tabs[index] : actions[index - tabs.length];
  }
}

sealed class _PaletteEntry {
  const _PaletteEntry();
}

final class _HostPaletteEntry extends _PaletteEntry {
  _HostPaletteEntry(this.host);

  final Host host;
  late final searchText =
      '${host.searchText} ${host.port} ${host.note.toLowerCase()} ${host.serviceType.name}';
  late final actions = _HostActions(host);
}

final class _TabPaletteEntry extends _PaletteEntry {
  const _TabPaletteEntry({required this.tab, required this.session});

  final SessionTab tab;
  final Session session;
  bool get isSplit => tab.layout is SessionSplit;
  String get paneLabel => '窗格 @index/@total'.trParams({
    'index': '${tab.sessionIds.toList().indexOf(session.id) + 1}',
    'total': '${tab.sessionIds.length}',
  });
}

final class _ActionPaletteEntry extends _PaletteEntry {
  const _ActionPaletteEntry({
    required this.id,
    required this.icon,
    required this.title,
    required this.keywords,
    required this.onRun,
  });

  final String id;
  final AppIcons icon;
  final String title;
  final String keywords;
  final void Function(BuildContext workspaceContext) onRun;
}

class _CommandPalette extends StatefulWidget {
  const _CommandPalette({this.sidebar});

  final AgentSidebarScope? sidebar;

  @override
  State<_CommandPalette> createState() => _CommandPaletteState();
}

class _CommandPaletteState extends State<_CommandPalette> {
  static const _recentBadgeFontSize = 10.0;
  static const _recentBadgeStyle = shadcn.ButtonStyle.outline(
    size: shadcn.ButtonSize.small,
    density: shadcn.ButtonDensity.dense,
  );

  final _scroll = ScrollController();
  final _input = TextEditingController();
  String _query = '';
  final _selected = ValueNotifier(0);
  static final _space = RegExp(r'\s+');
  bool _confirming = false;
  ({PhysicalKeyboardKey key, bool transfer, bool newSession})? _pendingEnter;

  @override
  void dispose() {
    _scroll.dispose();
    _input.dispose();
    _selected.dispose();
    super.dispose();
  }

  List<Host>? _indexedHosts;
  List<_HostPaletteEntry> _byName = const [];
  List<_HostPaletteEntry> _all = const [];
  List<_HostPaletteEntry> _matches = const [];
  String _lastQuery = '';
  Set<String> _recent = const {};
  Set<String> _connected = const {};

  void _updateHosts(
    List<Host> sorted,
    Set<String> recentIds,
    Set<String> connectedIds,
  ) {
    if (!identical(_indexedHosts, sorted)) {
      _indexedHosts = sorted;
      // 编辑单条服务后可沿用其余对象的搜索文本。Host 的相等比较只判断 ID。
      _byName = List.generate(sorted.length, (i) {
        final host = sorted[i];
        return i < _byName.length && identical(_byName[i].host, host)
            ? _byName[i]
            : _HostPaletteEntry(host);
      }, growable: false);
    } else if (const IterableEquality<String>().equals(_recent, recentIds) &&
        setEquals(_connected, connectedIds)) {
      return;
    }
    _recent = recentIds;
    _connected = connectedIds;
    _lastQuery = '';
    _matches = const [];
    _all = _byName;
    if (recentIds.isEmpty && connectedIds.isEmpty) return;
    final recent = <String, _HostPaletteEntry>{};
    final connected = <_HostPaletteEntry>[];
    final others = <_HostPaletteEntry>[];
    for (final entry in _byName) {
      final id = entry.host.id;
      if (recentIds.contains(id)) {
        recent[id] = entry;
      } else if (connectedIds.contains(id)) {
        connected.add(entry);
      } else {
        others.add(entry);
      }
    }
    others.insertAll(0, [
      for (final id in recentIds) ?recent[id],
      ...connected,
    ]);
    _all = others;
  }

  List<_HostPaletteEntry> _filterHosts(List<String> terms) {
    if (terms.isEmpty) return _all;
    final query = terms.join(' ');
    if (query == _lastQuery) return _matches;
    // 末尾追加时只核对上轮命中的服务，从被续写的词或第一个新词开始。
    var source = _all;
    if (_lastQuery.isNotEmpty && query.startsWith(_lastQuery)) {
      source = _matches;
      final start = query.lastIndexOf(' ', _lastQuery.length) + 1;
      terms = query.substring(start).split(' ');
    }
    _lastQuery = query;
    final matches = <_HostPaletteEntry>[];
    outer:
    for (final entry in source) {
      for (final term in terms) {
        if (!entry.searchText.contains(term)) continue outer;
      }
      matches.add(entry);
    }
    return _matches = matches;
  }

  _PaletteEntries _buildEntries(HostController controller) {
    final sessionController = Get.isRegistered<SessionController>()
        ? Get.find<SessionController>()
        : null;
    final settingsController = Get.isRegistered<SettingsController>()
        ? Get.find<SettingsController>()
        : null;
    final recentIds = <String>{
      if (sessionController != null) ...sessionController.recentHostIds,
      if (settingsController != null)
        ...settingsController.sidebarRecentHostIds,
    };
    final sessions = sessionController?.sessions.toList() ?? const [];
    final tabs = sessionController?.tabs ?? const [];
    final sessionsById = {for (final s in sessions) s.id: s};
    final connectedHostIds = {
      for (final s in sessions)
        if (s.phase == SessionPhase.ready &&
            s.kind != SessionKind.containerTerminal)
          s.host.id,
    };
    final tokens = _query
        .trim()
        .toLowerCase()
        .split(_space)
        .where((token) => token.isNotEmpty)
        .toList();
    bool matches(String haystack) =>
        tokens.isEmpty || tokens.every(haystack.contains);

    final sorted = controller.sorted;
    _updateHosts(sorted, recentIds, connectedHostIds);
    final entries = _PaletteEntries(_filterHosts(tokens));

    for (final tab in tabs) {
      for (final id in [
        tab.selectedSessionId,
        ...tab.sessionIds.where((id) => id != tab.selectedSessionId),
      ]) {
        final session = sessionsById[id];
        if (session == null || session.kind.isToolPage) continue;
        final tabEntry = _TabPaletteEntry(tab: tab, session: session);
        final searchTarget =
            '${session.title} ${session.address} '
            '${session.kindLabel} ${session.host.serviceType.label}';
        if (matches(searchTarget.toLowerCase())) {
          entries.tabs.add(tabEntry);
          if (tokens.isEmpty) break;
        }
      }
    }

    final includeActions =
        tokens.isNotEmpty || sorted.isNotEmpty || tabs.isNotEmpty;
    if (includeActions) {
      final actions = <_ActionPaletteEntry>[
        if (settingsController != null)
          _ActionPaletteEntry(
            id: 'toggle-sidebar',
            icon: AppIcons.panelLeftOpen,
            title: '切换侧边栏'.tr,
            keywords: 'sidebar panel left 侧边栏 收起 展开',
            onRun: (_) => unawaited(_toggleSidebar(settingsController)),
          ),
        if (Get.isRegistered<AiSettingsController>())
          _ActionPaletteEntry(
            id: 'toggle-agent',
            icon: AppIcons.bot,
            title: '切换 AI Agent'.tr,
            keywords: 'ai agent assistant 助手 面板',
            onRun: (_) => toggleAgentPanel(),
          ),
        _ActionPaletteEntry(
          id: 'new-service',
          icon: AppIcons.plus,
          title: '新建服务'.tr,
          keywords: 'new service host server 新建 添加 服务 主机',
          onRun: (ctx) => unawaited(showHostEditDialog(ctx)),
        ),
        if (Get.isRegistered<PublicKeyDeployController>())
          _ActionPaletteEntry(
            id: 'open-public-key-deploy',
            icon: AppIcons.shieldKey,
            title: '公钥部署'.tr,
            keywords:
                'public key ssh deploy trust authorized_keys 公钥 部署 免密 互信 密钥',
            onRun: (_) =>
                Get.find<PublicKeyDeployController>().openDeployCenter(),
          ),
        _ActionPaletteEntry(
          id: 'open-settings',
          icon: AppIcons.settings,
          title: '打开设置'.tr,
          keywords: 'settings preferences config 设置 偏好',
          onRun: (_) => openSettingsPage(),
        ),
        if (sessionController?.canOpenLocalTerminal() == true)
          _ActionPaletteEntry(
            id: 'open-local-terminal',
            icon: AppIcons.terminal,
            title: '打开本地终端'.tr,
            keywords: 'local shell terminal powershell zsh bash cmd 本地终端',
            onRun: (_) => unawaited(sessionController!.openLocalTerminal()),
          ),
        if (sessionController != null && Get.isRegistered<RecordingLibrary>())
          _ActionPaletteEntry(
            id: 'open-playback',
            icon: AppIcons.playback,
            title: '会话回放'.tr,
            keywords: 'asciinema cast replay playback recording 录制 回放',
            onRun: (_) => sessionController.openRecordings(),
          ),
      ];
      for (final action in actions) {
        final target = '${action.title} ${action.keywords}'.toLowerCase();
        if (matches(target)) {
          entries.actions.add(action);
        }
      }
    }

    final endpoint = parseSshEndpoint(_query);
    if (sessionController != null && endpoint != null) {
      final username = endpoint.username ?? ServiceType.ssh.defaultUsername;
      final port = endpoint.port ?? ServiceType.ssh.defaultPort;
      final hostname = endpoint.hostname;
      final address = hostname.contains(':') ? '[$hostname]' : hostname;
      entries.actions.add(
        _ActionPaletteEntry(
          id: 'temporary-ssh',
          icon: AppIcons.terminal,
          title: '临时连接 @address'.trParams({
            'address': '$username@$address:$port',
          }),
          keywords: '',
          onRun: (context) => unawaited(
            connectToHost(
              context,
              Host(
                id: 'temporary-${DateTime.now().microsecondsSinceEpoch}',
                name: hostname,
                hostname: hostname,
                username: username,
                port: port,
              ),
              temporary: true,
              forceNew: true,
            ),
          ),
        ),
      );
    }
    return entries;
  }

  Future<void> _toggleSidebar(SettingsController settings) async {
    try {
      if (widget.sidebar?.sidebarHiddenForSpace ?? false) {
        await widget.sidebar!.showSidebar();
      } else {
        await settings.setSidebarVisible(!settings.sidebarVisible.value);
      }
    } on Object {
      AppNotice.error('保存失败，请重试');
    }
  }

  void _confirm(
    _PaletteEntries entries,
    List<Host> allHosts, {
    bool openTransfer = false,
    bool forceNew = false,
  }) {
    if (_confirming) return;
    if (entries.isEmpty) {
      if (allHosts.isEmpty && _query.trim().isEmpty) {
        _confirming = true;
        AppNavigation.closeDialog<void>();
        unawaited(showHostEditDialog(Get.context!));
      }
      return;
    }
    final workspaceContext = Get.context!;
    _confirming = true;
    AppNavigation.closeDialog<void>();
    final entry = entries[_selected.value.clamp(0, entries.length - 1)];
    switch (entry) {
      case _HostPaletteEntry(:final host):
        if (openTransfer && host.isSsh) {
          unawaited(
            connectToHost(
              workspaceContext,
              host,
              kind: SessionKind.fileTransfer,
            ),
          );
        } else {
          unawaited(connectToHost(workspaceContext, host, forceNew: forceNew));
        }
      case _TabPaletteEntry(:final session):
        if (Get.isRegistered<SessionController>()) {
          Get.find<SessionController>().activate(session.id);
        }
      case _ActionPaletteEntry(:final onRun):
        onRun(workspaceContext);
    }
  }

  KeyEventResult _onKey(
    KeyEvent event,
    _PaletteEntries entries,
    HostController controller,
    List<_PaletteGroup> groups,
  ) {
    final enter =
        event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter;
    if (enter && event is KeyUpEvent) {
      final pending = _pendingEnter;
      if (pending == null || event.physicalKey != pending.key) {
        return KeyEventResult.ignored;
      }
      _pendingEnter = null;
      if (!event.synthesized && _input.value.composing.isCollapsed) {
        _confirm(
          // Text input can change before the next frame rebuilds the rows.
          _buildEntries(controller),
          controller.hosts,
          openTransfer: pending.transfer,
          forceNew: pending.newSession,
        );
      }
      return KeyEventResult.handled;
    }
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (enter && event is KeyDownEvent) _pendingEnter = null;
    if (!_input.value.composing.isCollapsed) {
      return KeyEventResult.skipRemainingHandlers;
    }
    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowDown:
      case LogicalKeyboardKey.arrowUp:
        if (entries.isEmpty) return KeyEventResult.handled;
        final current = _selected.value.clamp(0, entries.length - 1);
        final step = event.logicalKey == LogicalKeyboardKey.arrowUp ? -1 : 1;
        _selected.value = (current + step) % entries.length;
        _reveal(groups, _selected.value);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.enter:
      case LogicalKeyboardKey.numpadEnter:
        if (event is KeyRepeatEvent) return KeyEventResult.handled;
        final keyboard = HardwareKeyboard.instance;
        // Wait for release so repeats cannot reach the newly focused terminal.
        _pendingEnter = (
          key: event.physicalKey,
          transfer: keyboard.isMetaPressed || keyboard.isControlPressed,
          newSession: keyboard.isShiftPressed,
        );
        return KeyEventResult.handled;
      default:
        return KeyEventResult.ignored;
    }
  }

  String _sectionTitle(_PaletteSection section) => switch (section) {
    _PaletteSection.hosts => '最近与服务'.tr,
    _PaletteSection.tabs => '已打开标签'.tr,
    _PaletteSection.actions => '工作区操作'.tr,
  };

  String _shortcutHint(_PaletteEntry entry, bool isMac) => switch (entry) {
    _HostPaletteEntry(:final host) when !host.isSsh => '回车连接 · ⇧↵ 新建会话',
    _HostPaletteEntry() =>
      isMac ? '回车连接 · ⌘↵ 文件传输 · ⇧↵ 新建会话' : '回车连接 · Ctrl+↵ 文件传输 · ⇧↵ 新建会话',
    _TabPaletteEntry(:final isSplit) => isSplit ? '回车聚焦窗格' : '回车切换标签',
    _ActionPaletteEntry(id: 'temporary-ssh') => '回车连接',
    _ActionPaletteEntry() => '回车执行',
  };

  List<_PaletteGroup> _groups(BuildContext context, _PaletteEntries entries) {
    final textScaler = MediaQuery.textScalerOf(context);
    final labelHeight = textScaler.scale(11) * 1.4 + 6;
    final titleHeight = textScaler.scale(13) * 1.4;
    final detailHeight = textScaler.scale(11) * 1.4 + 4;
    // 徽标与标题并排，行高也要计入徽标的内边距和描边。
    final recentBadgeHeight =
        (textScaler.scale(_recentBadgeFontSize) * 1.4).ceilToDouble() +
        _recentBadgeStyle.padding(context, const {}).vertical +
        1;
    final hostTitleHeight = math.max(titleHeight, recentBadgeHeight);
    var top = AppTheme.commandPaletteSectionGap;
    final groups = <_PaletteGroup>[];
    var start = 0;
    for (final section in _PaletteSection.values) {
      final end =
          start +
          switch (section) {
            _PaletteSection.hosts => entries.hosts.length,
            _PaletteSection.tabs => entries.tabs.length,
            _PaletteSection.actions => entries.actions.length,
          };
      if (end == start) continue;
      final headerHeight = labelHeight + (start == 0 ? 0.0 : 8.0);
      final contentHeight = switch (section) {
        _PaletteSection.hosts => math.max(26.0, hostTitleHeight + detailHeight),
        _PaletteSection.tabs => math.max(26.0, titleHeight + detailHeight),
        _PaletteSection.actions => math.max(18.0, titleHeight),
      };
      final rowHeight =
          AppTheme.commandPaletteItemPadding.vertical +
          AppTheme.commandPaletteItemGap +
          contentHeight;
      groups.add((
        section: section,
        start: start,
        end: end,
        top: top,
        headerHeight: headerHeight,
        rowHeight: rowHeight,
      ));
      top += headerHeight + (end - start) * rowHeight;
      start = end;
    }
    return groups;
  }

  void _reveal(List<_PaletteGroup> groups, int index) {
    if (!_scroll.hasClients || !_scroll.position.hasContentDimensions) return;
    final group = groups.firstWhere((group) => index < group.end);
    final position = _scroll.position;
    final top =
        group.top +
        group.headerHeight +
        (index - group.start) * group.rowHeight;
    final bottom = top + group.rowHeight;
    final target = index == 0 || top < position.pixels
        ? (index == 0 ? 0.0 : top)
        : math.max(position.pixels, bottom - position.viewportDimension);
    final offset = target.clamp(0.0, position.maxScrollExtent);
    if (offset != position.pixels) position.jumpTo(offset);
  }

  @override
  Widget build(BuildContext context) {
    final controller = Get.find<HostController>();
    final theme = shadcn.Theme.of(context);
    final colors = theme.colorScheme;
    final isMac = theme.platform == TargetPlatform.macOS;
    final listMaxHeight = math.min(
      360.0,
      math.max(180.0, MediaQuery.sizeOf(context).height - 240),
    );

    return Padding(
      padding: const EdgeInsets.all(24),
      child: Align(
        alignment: const Alignment(0, -0.6),
        child: shadcn.SurfaceCard(
          // 面板不受侧边栏搜索词影响，读取全量列表自行过滤。
          child: Obx(() {
            final allHosts = controller.hosts;
            final entries = _buildEntries(controller);
            final groups = _groups(context, entries);

            return SizedBox(
              width: 520,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Focus(
                    onKeyEvent: (node, event) =>
                        _onKey(event, entries, controller, groups),
                    child: shadcn.TextField(
                      key: const ValueKey('command-palette-input'),
                      controller: _input,
                      autofocus: true,
                      onChanged: (v) {
                        if (_scroll.hasClients) _scroll.jumpTo(0);
                        setState(() {
                          _query = v;
                          _selected.value = 0;
                        });
                      },
                      hintText: '输入服务名称 / 地址，回车连接…'.tr,
                      placeholder: Text('输入服务名称 / 地址，回车连接…'.tr),
                      border: Border.all(color: shadcn.Colors.transparent),
                      padding: const EdgeInsets.all(16),
                      features: const [
                        shadcn.InputFeature.leading(
                          AppIcon(AppIcons.search, size: 16),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: AppTheme.commandPaletteSectionGap),
                  const shadcn.Divider(),
                  if (entries.isEmpty)
                    Padding(
                      padding: const EdgeInsets.all(20),
                      child: Text(
                        allHosts.isEmpty && _query.trim().isEmpty
                            ? '还没有服务，回车直接新建'.tr
                            : '没有匹配的服务'.tr,
                        style: TextStyle(
                          fontSize: 13,
                          color: colors.mutedForeground,
                        ),
                      ),
                    )
                  else
                    ConstrainedBox(
                      constraints: BoxConstraints(maxHeight: listMaxHeight),
                      child: CustomScrollView(
                        key: const ValueKey('command-palette-list'),
                        controller: _scroll,
                        shrinkWrap: true,
                        slivers: [
                          const SliverToBoxAdapter(
                            child: SizedBox(
                              height: AppTheme.commandPaletteSectionGap,
                            ),
                          ),
                          for (final group in groups) ...[
                            SliverToBoxAdapter(
                              child: SizedBox(
                                height: group.headerHeight,
                                child: Padding(
                                  padding: const EdgeInsets.fromLTRB(
                                    6,
                                    0,
                                    6,
                                    4,
                                  ),
                                  child: Align(
                                    alignment: Alignment.bottomLeft,
                                    child: Text(
                                      _sectionTitle(group.section),
                                      key: ValueKey(
                                        'palette-section-${group.section.name}',
                                      ),
                                      style: TextStyle(
                                        fontSize: 11,
                                        height: 1.4,
                                        fontWeight: FontWeight.w600,
                                        color: colors.mutedForeground,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                            SliverFixedExtentList.builder(
                              itemExtent: group.rowHeight,
                              itemCount: group.end - group.start,
                              itemBuilder: (context, localIndex) {
                                final index = group.start + localIndex;
                                return Padding(
                                  padding: const EdgeInsets.only(
                                    bottom: AppTheme.commandPaletteItemGap,
                                  ),
                                  child: MouseRegion(
                                    // A stationary pointer does not steal keyboard selection.
                                    onHover: (_) => _selected.value = index,
                                    child: AppIndexedSelection(
                                      selection: _selected,
                                      index: index,
                                      itemCount: entries.length,
                                      builder: (context, selected) => _buildRow(
                                        context,
                                        entries[index],
                                        selected: selected,
                                        onTap: () {
                                          _selected.value = index;
                                          _confirm(entries, allHosts);
                                        },
                                      ),
                                    ),
                                  ),
                                );
                              },
                            ),
                          ],
                          const SliverToBoxAdapter(
                            child: SizedBox(
                              height:
                                  AppTheme.commandPaletteSectionGap -
                                  AppTheme.commandPaletteItemGap,
                            ),
                          ),
                        ],
                      ),
                    ),
                  if (entries.isNotEmpty) ...[
                    const shadcn.Divider(),
                    Padding(
                      padding: const EdgeInsets.only(top: 10, bottom: 2),
                      child: Align(
                        alignment: Alignment.centerLeft,
                        child: ValueListenableBuilder<int>(
                          valueListenable: _selected,
                          builder: (context, index, _) => Text(
                            _shortcutHint(
                              entries[index.clamp(0, entries.length - 1)],
                              isMac,
                            ).tr,
                            key: const ValueKey('command-palette-shortcuts'),
                            style: TextStyle(
                              fontSize: 11,
                              color: colors.mutedForeground,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            );
          }),
        ),
      ),
    );
  }

  Widget _buildRow(
    BuildContext context,
    _PaletteEntry entry, {
    required bool selected,
    required VoidCallback onTap,
  }) {
    final colors = shadcn.Theme.of(context).colorScheme;
    Widget titleText(String text) => Text(
      text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
    );
    Widget row(
      String key,
      AppIcons icon,
      Widget title, {
      Color? color,
      String? subtitle,
      Widget? trailing,
    }) => AppListRow(
      key: ValueKey(key),
      selected: selected,
      contentPadding: AppTheme.commandPaletteItemPadding,
      borderRadius: BorderRadius.circular(AppTheme.commandPaletteItemRadius),
      leading: AppIcon(icon, size: 18, color: color ?? colors.primary),
      title: title,
      subtitle: subtitle == null
          ? null
          : Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 11, color: colors.mutedForeground),
              ),
            ),
      trailing: trailing,
      onTap: onTap,
    );

    switch (entry) {
      case _HostPaletteEntry(:final host):
        return row(
          'palette-host-${host.id}',
          AppIcons.forServiceType(host.serviceType),
          Row(
            children: [
              Flexible(child: titleText(host.name)),
              if (_connected.contains(host.id)) ...[
                const SizedBox(width: 6),
                Container(
                  width: 6,
                  height: 6,
                  decoration: const BoxDecoration(
                    shape: BoxShape.circle,
                    color: StatusColors.ready,
                  ),
                ),
                const SizedBox(width: 4),
                Text(
                  '已连接'.tr,
                  style: TextStyle(fontSize: 10, color: colors.mutedForeground),
                ),
              ] else if (_recent.contains(host.id)) ...[
                const SizedBox(width: 6),
                shadcn.OutlineBadge(
                  style: _recentBadgeStyle,
                  child: Text(
                    '最近'.tr,
                    style: const TextStyle(fontSize: _recentBadgeFontSize),
                  ),
                ),
              ],
            ],
          ),
          color: host.colorValue == null ? null : Color(host.colorValue!),
          subtitle: host.address,
          trailing: entry.actions,
        );
      case _TabPaletteEntry(:final tab, :final session):
        final center = session.center;
        final statusColor =
            center == WorkspaceCenter.deploy && WorkspaceCenter.deploy.available
            ? WorkspaceCenter.deploy.status().dot ?? StatusColors.closed
            : session.phase.statusColor;
        final title =
            center?.title.tr ??
            (session.isLocalShell ? '本地终端'.tr : session.title);
        return row(
          session.id == tab.selectedSessionId
              ? 'palette-tab-${tab.id}'
              : 'palette-pane-${session.id}',
          session.sessionIcon,
          titleText(entry.isSplit ? '$title · ${entry.paneLabel}' : title),
          color: statusColor,
          subtitle: session.kindLabel,
          trailing: shadcn.OutlineBadge(
            child: Text(
              (entry.isSplit ? '聚焦窗格' : '切换标签').tr,
              style: const TextStyle(fontSize: 10),
            ),
          ),
        );
      case _ActionPaletteEntry(:final id, :final icon, :final title):
        return row('palette-action-$id', icon, titleText(title));
    }
  }
}

// 按钮只依赖服务和语言，搜索词或键盘选中行改变时复用。
class _HostActions extends StatelessWidget {
  const _HostActions(this.host);

  final Host host;

  @override
  Widget build(BuildContext context) {
    Localizations.localeOf(context);
    Widget button(
      String id,
      String label,
      AppIcons icon,
      Future<void> Function(BuildContext) run,
    ) => SizedBox.square(
      dimension: 26,
      child: AppIconButton.text(
        key: ValueKey('palette-$id-${host.id}'),
        semanticLabel: label,
        tooltip: label,
        density: shadcn.ButtonDensity.compact,
        onPressed: () {
          final workspace = Get.context!;
          AppNavigation.closeDialog<void>();
          unawaited(run(workspace));
        },
        icon: AppIcon(icon, size: 14),
      ),
    );
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (host.isSsh)
          button(
            'sftp',
            '文件传输'.tr,
            AppIcons.folderOpen,
            (ctx) => connectToHost(ctx, host, kind: SessionKind.fileTransfer),
          ),
        button(
          'new-session',
          '新建会话'.tr,
          AppIcons.plus,
          (ctx) => connectToHost(ctx, host, forceNew: true),
        ),
        button(
          'edit',
          '编辑'.tr,
          AppIcons.pencil,
          (ctx) => showHostEditDialog(ctx, host: host),
        ),
      ],
    );
  }
}
