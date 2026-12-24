part of 'workbench_page.dart';

sealed class _LabelEntry {
  const _LabelEntry();
}

class _LabelHeading extends _LabelEntry {
  const _LabelHeading(this.title);
  final String title;
}

/// 标签用名称匹配，服务色标用不透明 ARGB 匹配。标签自身的淡色仅用于绘制。
class _LabelGroup extends _LabelEntry {
  const _LabelGroup.tag(String name, this.count) : tag = name, marker = null;
  const _LabelGroup.color(int value, this.count) : marker = value, tag = null;

  final String? tag;
  final int? marker;
  final int count;

  String get id =>
      tag != null ? 'tag-$tag' : 'color-${marker!.toRadixString(16)}';

  String get title {
    if (tag != null) return tag!;
    return AppTheme.hostColorPresets[marker]?.tr ?? formatHexColor(marker!);
  }

  bool contains(Host host) {
    if (tag != null) {
      return host.tags.any((raw) => normalizeHostTagName(raw) == tag);
    }
    final color = host.colorValue;
    return color != null && normalizeOpaqueArgb(color) == marker;
  }
}

class _LabelDirectory {
  _LabelDirectory(this.hosts, this.catalog)
    : _tagCounts = hosts.tagUsageCounts(),
      _usedColors = hosts.usedColorValues();

  final HostController hosts;
  final HostLabelCatalog catalog;
  final Map<String, int> _tagCounts;
  final Set<int> _usedColors;
  int get count => _tagCounts.length + _usedColors.length;

  // 导航栏只需分组总数。打开列表时再按配置顺序排列有服务的分组。
  late final rows = _buildRows();

  List<_LabelEntry> _buildRows() {
    final remaining = _usedColors.toSet();
    return [
      if (_tagCounts.isNotEmpty) ...[
        const _LabelHeading('标签'),
        for (final tag in hosts.knownTags(catalog))
          if (_tagCounts[tag] case final count?) _LabelGroup.tag(tag, count),
      ],
      if (_usedColors.isNotEmpty) ...[
        const _LabelHeading('色标'),
        for (final color in catalog.allColors)
          if (remaining.remove(color))
            _LabelGroup.color(color, hosts.colorUsageCount(color)),
        // 导入的服务也可能带有色板之外的颜色。
        for (final color in remaining.toList()..sort())
          _LabelGroup.color(color, hosts.colorUsageCount(color)),
      ],
    ];
  }

  _LabelGroup? resolve(String? id) {
    final groups = rows.whereType<_LabelGroup>();
    if (id != null) {
      for (final group in groups) {
        if (group.id == id) return group;
      }
    }
    return groups.firstOrNull;
  }
}

class _LabelBrowser extends StatelessWidget {
  const _LabelBrowser({
    required this.directory,
    required this.selectedId,
    required this.onSelect,
    required this.search,
    required this.index,
    required this.recentIds,
    required this.connected,
    required this.rowHeight,
  });

  final _LabelDirectory directory;
  final String? selectedId;
  final ValueChanged<String> onSelect;
  final TextEditingController search;
  final HostSearchIndex<HostSearchEntry> index;
  final Set<String> recentIds;
  final Set<String> connected;
  final double rowHeight;

  @override
  Widget build(BuildContext context) {
    final selected = directory.resolve(selectedId);
    if (selected == null) {
      return SizedBox(
        height: rowHeight * 3,
        child: directory.hosts.hosts.isEmpty
            ? _EmptyActivity(
                AppIcons.server,
                '尚未添加服务'.tr,
                action: (
                  '新建服务'.tr,
                  () => unawaited(showHostEditDialog(context)),
                ),
              )
            : _EmptyActivity(
                AppIcons.tag,
                '暂无设置标签或色标的服务'.tr,
                action: ('管理标签与色标'.tr, _manage),
              ),
      );
    }
    final hosts = directory.hosts.sorted;
    final scale = math.max(
      1.0,
      MediaQuery.textScalerOf(context).scale(13) / 13,
    );
    final slots = selected.count.clamp(3, AppTheme.workbenchVisibleRows - 1);
    return LayoutBuilder(
      builder: (context, size) {
        final split =
            size.maxWidth >= AppTheme.workbenchLabelBreakpoint * scale;
        final details = ValueListenableBuilder(
          valueListenable: search,
          builder: (context, value, _) {
            final terms = HostSearchIndex.tokens(value.text);
            final rows = [
              for (final entry in index.search(
                hosts,
                terms,
                recentIds: recentIds,
                connectedIds: connected,
              ))
                if (selected.contains(entry.host)) entry.host,
            ];
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _header(context, selected, rows.length, split, scale),
                Expanded(
                  child: rows.isEmpty
                      ? _EmptyActivity(
                          AppIcons.search,
                          '没有匹配的结果'.tr,
                          action: ('清除筛选'.tr, search.clear),
                        )
                      : WelcomeConnections(
                          listKey: PageStorageKey((
                            _Section.labels,
                            selected.id,
                            terms.isEmpty,
                          )),
                          hosts: rows,
                          rowHeight: rowHeight,
                          connected: connected,
                        ),
                ),
              ],
            );
          },
        );
        final header = AppTheme.workbenchLabelHeaderHeight * scale;
        final listHeight = split
            ? directory.rows.length * _LabelList.rowExtent(context) +
                  _LabelList.inset.vertical
            : 0.0;
        return SizedBox(
          height: math.max(
            rowHeight * slots + header,
            math.min(
              listHeight,
              rowHeight * (AppTheme.workbenchVisibleRows - 1) + header,
            ),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (split)
                Container(
                  width: AppTheme.workbenchLabelWidth * scale,
                  decoration: BoxDecoration(
                    color: AppTheme.workbenchSurfaceMuted(context),
                    border: Border(
                      right: BorderSide(
                        color: AppTheme.workbenchSubtleBorder(context),
                      ),
                    ),
                  ),
                  child: _LabelList(directory, selected, onSelect),
                ),
              Expanded(child: details),
            ],
          ),
        );
      },
    );
  }

  Widget _header(
    BuildContext context,
    _LabelGroup selected,
    int matches,
    bool split,
    double scale,
  ) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final picker = !split;
    final title = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _LabelIcon(selected, directory.catalog),
          const SizedBox(width: 7),
          Flexible(
            child: Text(
              selected.title,
              style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          const SizedBox(width: 7),
          Text(
            '$matches',
            key: const ValueKey('workbench-service-count'),
            style: TextStyle(color: colors.mutedForeground, fontSize: 12),
          ),
          if (picker) ...[
            const SizedBox(width: 6),
            const AppIcon(AppIcons.chevronDown, size: 14),
          ],
        ],
      ),
    );
    return Container(
      height: AppTheme.workbenchLabelHeaderHeight * scale,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(color: AppTheme.workbenchRowDivider(context)),
        ),
      ),
      child: Row(
        children: [
          Expanded(
            child: Align(
              alignment: Alignment.centerLeft,
              child: picker
                  ? Builder(
                      builder: (anchor) => AppSurfaceAction(
                        key: const ValueKey('workbench-label-picker'),
                        onTap: () => _showPicker(anchor, selected),
                        borderRadius: BorderRadius.circular(7),
                        child: title,
                      ),
                    )
                  : title,
            ),
          ),
          const SizedBox(width: 6),
          AppIconButton(
            key: const ValueKey('workbench-manage-labels'),
            tooltip: '管理标签与色标'.tr,
            semanticLabel: '管理标签与色标'.tr,
            icon: AppIcon(
              AppIcons.settings2,
              size: 16,
              color: colors.mutedForeground,
            ),
            onPressed: _manage,
          ),
        ],
      ),
    );
  }

  void _manage() =>
      Get.find<SessionController>().openSettings(tab: SettingsTab.general);

  void _showPicker(BuildContext anchor, _LabelGroup selected) {
    // 各分组与小标题各占一行。打开长列表时让选中项处在可见区域。
    final extent = _LabelList.rowExtent(anchor);
    final total = directory.rows.length;
    final available = AppTheme.treeMenuMaxHeight - _LabelList.inset.vertical;
    final visible = (available / extent).floor().clamp(1, total);
    final viewport = visible * extent + _LabelList.inset.vertical;
    final first = directory.rows.indexOf(selected) - visible ~/ 2;
    final scroll = ScrollController(
      keepScrollOffset: false,
      initialScrollOffset: first.clamp(0, total - visible) * extent,
    );
    final overlay = shadcn.showDropdown<void>(
      context: anchor,
      alignment: Alignment.topLeft,
      anchorAlignment: Alignment.bottomLeft,
      builder: (popup) => shadcn.SurfaceCard(
        padding: EdgeInsets.zero,
        child: SizedBox(
          width: 236,
          height: viewport,
          child: CallbackShortcuts(
            bindings: {
              const SingleActivator(LogicalKeyboardKey.escape): () =>
                  unawaited(shadcn.closeOverlay<void>(popup)),
            },
            child: Focus(
              autofocus: true,
              child: _LabelList(directory, selected, (id) {
                unawaited(shadcn.closeOverlay<void>(popup));
                if (anchor.mounted) onSelect(id);
              }, controller: scroll),
            ),
          ),
        ),
      ),
    );
    unawaited(overlay.future.whenComplete(scroll.dispose));
  }
}

class _LabelList extends StatelessWidget {
  const _LabelList(
    this.directory,
    this.selected,
    this.onSelect, {
    this.controller,
  });

  final _LabelDirectory directory;
  final _LabelGroup selected;
  final ValueChanged<String> onSelect;
  final ScrollController? controller;

  static const _halfGap = AppTheme.workbenchOptionGap / 2;
  static const inset = EdgeInsets.symmetric(
    horizontal: 7,
    vertical: 7 - _halfGap,
  );
  // 行距算在滚动步长里，保留选项原有点击高度和弹层的整行定位。
  static double rowExtent(BuildContext context) =>
      math.max(32, MediaQuery.textScalerOf(context).scale(13) * 1.35 + 14) +
      AppTheme.workbenchOptionGap;

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    return Padding(
      padding: inset,
      child: ListView.builder(
        key: const PageStorageKey('workbench-label-list'),
        controller: controller,
        primary: false,
        padding: EdgeInsets.zero,
        itemCount: directory.rows.length,
        itemExtent: rowExtent(context),
        itemBuilder: (context, index) => switch (directory.rows[index]) {
          _LabelGroup group => Padding(
            padding: const EdgeInsets.symmetric(vertical: _halfGap),
            child: _item(context, group),
          ),
          _LabelHeading(:final title) => Padding(
            padding: const EdgeInsets.fromLTRB(9, 4, 9, 0),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                title.tr,
                style: TextStyle(
                  fontSize: 11,
                  color: colors.mutedForeground,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          ),
        },
      ),
    );
  }

  Widget _item(BuildContext context, _LabelGroup group) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final accent = AppTheme.workbenchAccent(context);
    final active = selected.id == group.id;
    return Semantics(
      button: true,
      selected: active,
      child: shadcn.Tooltip(
        tooltip: (context) =>
            AppTheme.tooltip(context, child: Text(group.title)),
        child: AppSurfaceAction(
          key: ValueKey('workbench-${group.id}'),
          selected: active,
          selectedColor: AppTheme.workbenchTint(context, selected: true),
          hoverColor: AppTheme.workbenchTint(context),
          borderRadius: BorderRadius.circular(6),
          onTap: () => onSelect(group.id),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 9),
            child: Row(
              children: [
                _LabelIcon(group, directory.catalog),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    group.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: active ? accent : colors.foreground,
                      fontSize: 12.5,
                      fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                    ),
                  ),
                ),
                const SizedBox(width: 6),
                Text(
                  '${group.count}',
                  style: TextStyle(
                    color: active
                        ? accent
                        : AppTheme.workbenchSecondary(context),
                    fontSize: 11.5,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _LabelIcon extends StatelessWidget {
  const _LabelIcon(this.group, this.catalog);

  final _LabelGroup group;
  final HostLabelCatalog catalog;

  @override
  Widget build(BuildContext context) {
    if (group.marker case final color?) {
      return SizedBox.square(
        dimension: 15,
        child: Center(
          child: Container(
            width: 11,
            height: 11,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: Color(color),
              border: Border.all(
                color: shadcn.Theme.of(context).colorScheme.foreground
                    .withValues(alpha: 0.18),
              ),
            ),
          ),
        ),
      );
    }
    final tint = AppTheme.hostTagStyle(context, catalog.tagColorOf(group.tag!));
    return AppIcon(AppIcons.tag, size: 15, color: tint.foreground);
  }
}
