part of 'sidebar.dart';

Future<void> _moveTreeItem<I extends TreeItem>(
  TreeMover<I> tree,
  I item,
  TreePlacement<I> placement,
) async {
  try {
    await tree.move(item, placement);
  } on ArgumentError {
    // 拖拽期间目标被删除或移动时放弃操作。
  } on Object {
    AppNotice.error('移动失败，请重试');
  }
}

Widget _treeDropTarget<I extends TreeItem>({
  required I item,
  required String? parentId,
  required int depth,
  required TreeMover<I> tree,
  required TreeDragAnchor dragAnchor,
  required Widget child,
  VoidCallback? onHoverInside,
}) {
  TreePlacement<I> placement(TreeDropPosition position) =>
      position == TreeDropPosition.inside
      ? TreePlacement<I>(parentId: item.id)
      : TreePlacement<I>(
          parentId: parentId,
          anchor: item,
          after: position == TreeDropPosition.after,
        );
  return AppTreeDropTarget<I>(
    isFolder: item.isFolder,
    depth: depth,
    dragAnchor: dragAnchor,
    canDrop: (source, position) => tree.canMove(source, placement(position)),
    onDrop: (source, position) =>
        _moveTreeItem(tree, source, placement(position)),
    onHoverInside: onHoverInside,
    child: child,
  );
}

class _TreeRow {
  const _TreeRow(this.key, this.build, {this.from = 1, this.visible = true});
  final Key key;
  final Widget Function() build;
  final double from;
  final bool visible;

  double sizeAt(double progress) =>
      visible ? from + (1 - from) * progress : from * (1 - progress);
}

extension _SidebarTree on SidebarStateView {
  Widget _tree() {
    final hosts = Get.find<HostTreeController>();
    final identities = Get.find<IdentityTreeController>();
    final gateways = Get.isRegistered<GatewayTreeController>()
        ? Get.find<GatewayTreeController>()
        : null;
    return CustomScrollView(
      key: _treeViewport,
      controller: _treeScroll,
      scrollCacheExtent: const ScrollCacheExtent.pixels(
        AppTheme.sidebarItemHeight * 2,
      ),
      slivers: [
        const SliverToBoxAdapter(child: SizedBox(height: 4)),
        _hostHeader(hosts, SidebarSection.services, _dragAnchor),
        _hostRows(hosts, SidebarSection.services, _dragAnchor),
        const SliverToBoxAdapter(child: SizedBox(height: 4)),
        _identityHeader(identities),
        _identityRows(identities),
        if (gateways != null) ...[
          const SliverToBoxAdapter(child: SizedBox(height: 4)),
          _hostHeader(gateways, SidebarSection.gateways, _gatewayDragAnchor),
          _hostRows(gateways, SidebarSection.gateways, _gatewayDragAnchor),
        ],
        const SliverToBoxAdapter(child: SizedBox(height: 4)),
      ],
    );
  }

  Widget _hostHeader(
    HostTreeController tree,
    SidebarSection section,
    TreeDragAnchor dragAnchor,
  ) => SliverToBoxAdapter(
    child: Obx(() {
      final expanded = _settings.isSidebarSectionExpanded(section);
      final count = tree.hosts.hosts.length;
      final gateway = section == SidebarSection.gateways;
      const placement = HostTreePlacement(parentId: null);
      return _RootDropTarget<HostTreeItem>(
        canDrop: (item) => tree.canMove(item, placement),
        onDrop: (item) {
          if (dragAnchor.scrolledSinceMove) return;
          _setGroupExpanded(section, true);
          unawaited(_moveTreeItem(tree, item, placement));
        },
        child: _SectionHeader(
          icon: gateway ? AppIcons.network : AppIcons.server,
          title: (gateway ? '网关' : '服务').tr,
          count: count,
          expanded: expanded,
          onToggle: () => _setGroupExpanded(section, !expanded),
          menuSemanticLabel: (gateway ? '网关组操作' : '服务组操作').tr,
          actions: [
            if (gateway)
              ('new-gateway', '新建网关'.tr)
            else
              ('new-host', '新建服务'.tr),
            ('new-folder', '新建文件夹'.tr),
          ],
          onAction: gateway
              ? (action) {
                  if (action == 'new-gateway') {
                    unawaited(showHostEditDialog(context, gateway: true));
                  } else if (action == 'new-folder') {
                    unawaited(
                      showFolderDialog(context, folderController: tree.folders),
                    );
                  }
                }
              : _onHostsGroupAction,
        ),
      );
    }),
  );

  Widget _identityHeader(IdentityTreeController tree) => SliverToBoxAdapter(
    child: Obx(() {
      const section = SidebarSection.identities;
      final expanded = _settings.isSidebarSectionExpanded(section);
      final count = tree.identities.identities.length;
      const placement = IdentityTreePlacement(parentId: null);
      return _RootDropTarget<IdentityTreeItem>(
        canDrop: (item) => tree.canMove(item, placement),
        onDrop: (item) {
          if (_identityDragAnchor.scrolledSinceMove) return;
          _setGroupExpanded(section, true);
          unawaited(_moveTreeItem(tree, item, placement));
        },
        child: _SectionHeader(
          icon: AppIcons.bookKey,
          title: '凭证'.tr,
          count: count,
          expanded: expanded,
          onToggle: () => _setGroupExpanded(section, !expanded),
          menuSemanticLabel: '凭证组操作'.tr,
          actions: [('new-identity', '新建凭证'.tr), ('new-folder', '新建文件夹'.tr)],
          onAction: _onIdentitiesGroupAction,
        ),
      );
    }),
  );

  Widget _hostRows(
    HostTreeController tree,
    SidebarSection section,
    TreeDragAnchor dragAnchor,
  ) => Obx(() {
    final gateway = section == SidebarSection.gateways;
    final filtering = !gateway && _hasActiveFilters;
    return _treeRows<HostTreeNode>(
      key: gateway ? _gatewayRows : _serviceRows,
      tree: tree,
      section: section,
      dragAnchor: dragAnchor,
      isExpanded: tree.folders.isExpanded,
      filter: filtering ? (node) => _hostMatchesFilters(node.host!) : null,
      leaf: (node, depth) => _hostRow(node.host!, depth, gateway, dragAnchor),
      hint: gateway
          ? '还没有网关，可通过组菜单新建'
          : filtering && tree.hosts.hosts.isNotEmpty
          ? '没有符合筛选条件的服务'
          : '还没有服务',
      emptyGatewayGroup: gateway && tree.hosts.hosts.isEmpty,
    );
  });

  Widget _hostRow(
    Host host,
    int depth,
    bool gateway,
    TreeDragAnchor dragAnchor,
  ) => ValueListenableBuilder(
    valueListenable: _locatedHost,
    builder: (context, target, child) {
      final highlight = target?.id == host.id && target?.gateway == gateway;
      final color = shadcn.Theme.of(context).colorScheme.primary;
      return Stack(
        children: [
          child!,
          if (highlight)
            Positioned.fill(
              child: IgnorePointer(
                child: TweenAnimationBuilder<double>(
                  key: ValueKey(
                    'sidebar-locate-highlight-${host.id}-${target!.request}',
                  ),
                  tween: Tween(begin: .26, end: 0),
                  duration: MediaQuery.disableAnimationsOf(context)
                      ? Duration.zero
                      : const Duration(milliseconds: 1200),
                  curve: Curves.easeInCubic,
                  builder: (context, opacity, _) => DecoratedBox(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(8),
                      color: color.withValues(
                        alpha: MediaQuery.disableAnimationsOf(context)
                            ? .26
                            : opacity,
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ],
      );
    },
    child: _HostTile(
      host: host,
      depth: depth,
      gateway: gateway,
      dragAnchor: dragAnchor,
      activeFilterTags: _selectedFilterTags,
    ),
  );

  Widget _identityRows(IdentityTreeController tree) => Obx(
    () => _treeRows<IdentityTreeNode>(
      tree: tree,
      section: SidebarSection.identities,
      dragAnchor: _identityDragAnchor,
      isExpanded: tree.folders.isExpanded,
      leaf: (node, depth) => _IdentityTile(
        identity: node.identity!,
        depth: depth,
        dragAnchor: _identityDragAnchor,
      ),
      hint: '还没有凭证，连接服务时可保存',
    ),
  );

  Widget _treeRows<N extends TreeNode<TreeItem, Object>>({
    Key? key,
    required TreeSnapshotController<TreeSnapshot<TreeItem, Object, N>> tree,
    required SidebarSection section,
    required TreeDragAnchor dragAnchor,
    required bool Function(String) isExpanded,
    required Widget Function(N, int) leaf,
    required String hint,
    bool Function(N)? filter,
    bool emptyGatewayGroup = false,
  }) {
    if (!_settings.isSidebarSectionExpanded(section) && filter == null) {
      return _SidebarTreeSliver(key: key, source: null, rows: const []);
    }
    final snapshot = tree.snapshot;
    final rows = <_TreeRow>[];
    void visit(String? parent, int depth) {
      for (final node in snapshot.orderedChildren(parent)) {
        final folder = node.folder;
        if (folder == null) {
          if (filter == null || filter(node)) {
            rows.add(_TreeRow(ValueKey(node.item), () => leaf(node, depth)));
          }
          continue;
        }
        final open = filter != null || isExpanded(folder.id);
        final index = rows.length;
        rows.add(
          _TreeRow(
            ValueKey(node.item),
            () => _FolderTile(
              folder: folder,
              containsGateways: section == SidebarSection.gateways,
              containsIdentities: section == SidebarSection.identities,
              depth: depth,
              expanded: open,
              childCount: snapshot.childCount(folder.id),
              dragAnchor: dragAnchor,
            ),
          ),
        );
        if (open) visit(folder.id, depth + 1);
        // 子树中没有命中项时去掉刚插入的目录，无需预扫或重复匹配。
        if (filter != null && rows.length == index + 1) rows.removeLast();
      }
    }

    visit(null, 1);
    if (emptyGatewayGroup || rows.isEmpty) {
      rows.add(
        _TreeRow(
          const ValueKey('empty-tree'),
          () => _EmptyTreeHint(label: hint),
        ),
      );
    }
    return _SidebarTreeSliver(key: key, source: snapshot, rows: rows);
  }
}

class _RootDropTarget<T extends Object> extends StatelessWidget {
  const _RootDropTarget({
    required this.canDrop,
    required this.onDrop,
    required this.child,
  });

  final bool Function(T) canDrop;
  final ValueChanged<T> onDrop;
  final Widget child;

  @override
  Widget build(BuildContext context) => DragTarget<T>(
    onWillAcceptWithDetails: (details) => canDrop(details.data),
    onAcceptWithDetails: (details) => onDrop(details.data),
    builder: (context, candidates, _) => ColoredBox(
      color: candidates.isEmpty
          ? shadcn.Colors.transparent
          : shadcn.Theme.of(context).colorScheme.primary
                .withValues(alpha: 0.12),
      child: child,
    ),
  );
}

class _EmptyTreeHint extends StatelessWidget {
  const _EmptyTreeHint({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(28, 8, 12, 8),
    child: Text(
      label.tr,
      style: TextStyle(
        fontSize: 12,
        color: shadcn.Theme.of(context).colorScheme.mutedForeground,
      ),
    ),
  );
}

class _SidebarTreeSliver extends StatefulWidget {
  const _SidebarTreeSliver({
    required this.source,
    required this.rows,
    super.key,
  });

  final Object? source;
  final List<_TreeRow> rows;

  @override
  State<_SidebarTreeSliver> createState() => _SidebarTreeSliverState();
}

class _SidebarTreeSliverState extends State<_SidebarTreeSliver>
    with SingleTickerProviderStateMixin {
  // Bound the number of zero-height rows the sliver can lay out in one frame.
  // Changes beyond these leading rows take effect without a size transition.
  static const _animatedRowsLimit = 24;
  late final AnimationController _animation;
  late List<_TreeRow> _rows = widget.rows;
  bool _disableAnimations = false;

  Future<bool> reveal(
    Key key,
    ScrollPosition position, {
    required bool Function() current,
  }) async {
    // A virtual row has no RenderBox until it is near the viewport. Use the
    // section's scroll extent to reach it, then center the actual row.
    while (mounted && current() && _animation.isAnimating) {
      await WidgetsBinding.instance.endOfFrame;
    }
    for (var attempt = 0; attempt < 6; attempt++) {
      if (!mounted || !current()) return false;
      final index = _indices[key];
      final render = context.findRenderObject();
      if (index == null ||
          !_rows[index].visible ||
          render is! RenderSliverMultiBoxAdaptor ||
          render.geometry == null) {
        return false;
      }
      for (
        var child = render.firstChild;
        child != null;
        child = render.childAfter(child)
      ) {
        if (render.indexOf(child) == index) {
          await position.ensureVisible(
            child,
            alignment: .5,
            duration: _disableAnimations
                ? Duration.zero
                : const Duration(milliseconds: 160),
            curve: Curves.easeOutCubic,
          );
          return current();
        }
      }
      final viewport = RenderAbstractViewport.maybeOf(render);
      if (viewport == null) return false;
      final start = viewport.getOffsetToReveal(render, 0).offset;
      final average = render.geometry!.scrollExtent / _rows.length;
      final first = render.firstChild;
      final rowOffset = first == null
          ? average * index
          : (render.childScrollOffset(first) ?? 0) +
                average * (index - render.indexOf(first));
      final next =
          (start + rowOffset + (average - position.viewportDimension) / 2)
              .clamp(position.minScrollExtent, position.maxScrollExtent);
      if ((next - position.pixels).abs() < 1) break;
      position.jumpTo(next);
      // 等高时偏移已精确，目标行首次挂载即可显示高亮。变高行仍需实测后居中。
      if (render is _RenderTreeExtentList && render.itemExtent != null) {
        return current();
      }
      await WidgetsBinding.instance.endOfFrame;
    }
    return false;
  }

  @override
  void initState() {
    super.initState();
    _animation =
        AnimationController(
          vsync: this,
          duration: AppTheme.sidebarTransitionDuration,
          value: 1,
        )..addStatusListener((status) {
          // 只有收起时才多出待移除的行。展开在动画末帧恢复等高布局，
          // 无需再销毁、重建刚挂载的子项。
          if (status == AnimationStatus.completed &&
              _rows.length != widget.rows.length) {
            setState(_settle);
          }
        });
  }

  void _settle() => _rows = widget.rows;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _disableAnimations = MediaQuery.disableAnimationsOf(context);
    if (_disableAnimations) {
      _animation.stop();
      _settle();
    }
  }

  @override
  void didUpdateWidget(covariant _SidebarTreeSliver oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_disableAnimations ||
        (widget.source != null &&
            oldWidget.source != null &&
            !identical(widget.source, oldWidget.source))) {
      _animation.stop();
      _settle();
      return;
    }
    final previous = _indices;
    final incoming = {
      if (_rows.isNotEmpty)
        for (final row in widget.rows) row.key,
    };
    final progress = Curves.easeInOutCubic.transform(_animation.value);
    final next = <_TreeRow>[];
    var remaining = _animatedRowsLimit;
    var offset = 0;

    void append(_TreeRow row, _TreeRow? old, {required bool visible}) {
      final from = old?.sizeAt(progress) ?? 0.0;
      if (visible ? from < 1 : from > 0) {
        if (remaining > 0) {
          remaining--;
          next.add(_TreeRow(row.key, row.build, from: from, visible: visible));
          return;
        }
      }
      if (visible) next.add(row);
    }

    void removeUntil(Key? key) {
      while (offset < _rows.length && _rows[offset].key != key) {
        final old = _rows[offset++];
        if (!incoming.contains(old.key)) {
          append(old, old, visible: false);
        }
      }
    }

    // The order of shared rows is stable when only expansion flags change.
    for (final row in widget.rows) {
      final index = previous[row.key];
      if (index != null) {
        removeUntil(row.key);
        offset++;
      }
      append(row, index == null ? null : _rows[index], visible: true);
    }
    removeUntil(null);
    if (remaining < _animatedRowsLimit) {
      _rows = next;
      _animation.forward(from: 0);
    } else {
      _animation.stop();
      _settle();
    }
  }

  Map<Key, int> _indices = const {};

  @override
  Widget build(BuildContext context) {
    final rows = _rows;
    final indices = _indices = {
      for (var i = 0; i < rows.length; i++) rows[i].key: i,
    };
    final variable =
        MediaQuery.textScalerOf(context).scale(13) > 13 ||
        (rows.isNotEmpty && rows.last.key is ValueKey<String>);
    final delegate = SliverChildBuilderDelegate(
      (context, index) {
        final row = rows[index];
        Widget child = row.build();
        if (!row.visible) {
          child = ExcludeFocus(
            child: ExcludeSemantics(child: IgnorePointer(child: child)),
          );
        }
        if (!row.visible || row.from < 1) {
          child = ClipRect(
            child: variable
                ? AnimatedBuilder(
                    animation: _animation,
                    builder: (_, content) => Align(
                      alignment: Alignment.topCenter,
                      heightFactor: row.sizeAt(
                        Curves.easeInOutCubic.transform(_animation.value),
                      ),
                      child: content,
                    ),
                    child: child,
                  )
                : OverflowBox(
                    alignment: Alignment.topCenter,
                    minHeight: AppTheme.sidebarItemHeight,
                    maxHeight: AppTheme.sidebarItemHeight,
                    child: child,
                  ),
          );
        }
        return KeyedSubtree(key: row.key, child: child);
      },
      childCount: rows.length,
      findChildIndexCallback: (key) => indices[key],
    );
    if (variable) return SliverList(delegate: delegate);
    // 保持同一棵元素树，悬停展开时不销毁正在接收拖放的目录。
    return AnimatedBuilder(
      animation: _animation,
      builder: (_, _) {
        final progress = Curves.easeInOutCubic.transform(_animation.value);
        return _TreeExtentList(
          delegate: delegate,
          extent: _animation.isCompleted || identical(rows, widget.rows)
              ? null
              : (index, _) => index < rows.length
                    ? AppTheme.sidebarItemHeight * rows[index].sizeAt(progress)
                    : null,
        );
      },
    );
  }

  @override
  void dispose() {
    _animation.dispose();
    super.dispose();
  }
}

// 收放动画期间才逐项计算行高。静止时 Flutter 可直接按索引定位，
// 同一个 RenderObject 也让悬停展开前后的拖放目标保持挂载。
class _TreeExtentList extends SliverMultiBoxAdaptorWidget {
  const _TreeExtentList({required super.delegate, required this.extent});
  final ItemExtentBuilder? extent;

  @override
  _RenderTreeExtentList createRenderObject(BuildContext context) =>
      _RenderTreeExtentList(context as SliverMultiBoxAdaptorElement, extent);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderTreeExtentList renderObject,
  ) {
    renderObject.extent = extent;
  }
}

class _RenderTreeExtentList extends RenderSliverFixedExtentBoxAdaptor {
  _RenderTreeExtentList(SliverMultiBoxAdaptorElement manager, this._extent)
    : super(childManager: manager);

  ItemExtentBuilder? _extent;
  set extent(ItemExtentBuilder? value) {
    if (_extent == value) return;
    _extent = value;
    markNeedsLayout();
  }

  @override
  double? get itemExtent => _extent == null ? AppTheme.sidebarItemHeight : null;

  @override
  ItemExtentBuilder? get itemExtentBuilder => _extent;
}
