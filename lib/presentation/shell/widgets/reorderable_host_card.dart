import 'package:flutter/rendering.dart' show RenderSliver;
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../../domain/entities/host.dart';
import '../../../domain/entities/host_tree_item.dart';
import '../../components/app_dialog.dart';
import '../../components/app_icon.dart';
import '../../navigation/app_navigation.dart';
import '../../theme/app_theme.dart';
import 'host_tree_drag.dart';

typedef HostCardDrop = void Function(String id, {required bool after});
typedef HostCardDropArea = Widget Function(Widget child);

enum HostCardGroup { forward, proxy, x11 }

Future<bool> confirmHostCardRemoval(Host host, HostCardGroup group) async {
  final confirmed = await AppNavigation.dialog<bool>(
    AppDialog(
      title: Text(
        (switch (group) {
          HostCardGroup.forward => '从端口转发移出服务「@name」？',
          HostCardGroup.proxy => '从动态代理移出网关「@name」？',
          HostCardGroup.x11 => '从 X11 转发移出服务「@name」？',
        }).trParams({'name': host.name}),
      ),
      content: Text(
        (switch (group) {
          HostCardGroup.forward => '将移除此服务的端口映射，侧栏中的服务会保留。',
          HostCardGroup.proxy => '将移除此网关的代理规则，侧栏中的网关会保留。',
          HostCardGroup.x11 => '侧栏中的服务和已打开的终端会保留。',
        }).tr,
      ),
      actions: [
        shadcn.OutlineButton(
          key: const ValueKey('host-card-remove-cancel'),
          onPressed: () => AppNavigation.closeDialog(result: false),
          child: Text('取消'.tr),
        ),
        shadcn.DestructiveButton(
          key: const ValueKey('host-card-remove-confirm'),
          onPressed: () => AppNavigation.closeDialog(result: true),
          child: Text('移出'.tr),
        ),
      ],
    ),
  );
  return confirmed == true;
}

List<String>? reorderedHostIds(
  Iterable<Host> hosts,
  String dragged,
  String target, {
  required bool after,
}) {
  if (dragged == target) return null;
  final ids = [for (final host in hosts) host.id];
  final from = ids.indexOf(dragged);
  final anchor = ids.indexOf(target);
  if (from < 0 || anchor < 0) return null;
  final to = anchor + (after ? 1 : 0) - (from < anchor ? 1 : 0);
  if (from == to) return null;
  ids.insert(to, ids.removeAt(from));
  return ids;
}

String? _sidebarId(
  HostTreeItem item,
  bool gateway,
  bool Function(String)? canAcceptService,
) {
  if (gateway) return item is GatewayProxyDrag ? item.id : null;
  return item is ServiceTerminalDrag &&
          (canAcceptService?.call(item.id) ?? false)
      ? item.id
      : null;
}

/// 在拖放预览之外构建卡片，进出投放区只刷新提示。
class HostCardList extends StatelessWidget {
  const HostCardList({
    required this.controller,
    required this.onDrop,
    required this.cards,
    this.group = HostCardGroup.forward,
    this.canAcceptService,
    this.filteredEmpty = false,
    super.key,
  }) : assert((group == HostCardGroup.proxy) != (canAcceptService != null));

  final ScrollController controller;
  final ValueChanged<String> onDrop;
  final List<Widget> cards;
  final HostCardGroup group;
  bool get gateway => group == HostCardGroup.proxy;
  final bool Function(String)? canAcceptService;
  final bool filteredEmpty;

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    String? accept(DragTargetDetails<HostTreeItem> details) =>
        _sidebarId(details.data, gateway, canAcceptService);
    return DragTarget<HostTreeItem>(
      key: ValueKey('global-${group.name}-sidebar-drop-zone'),
      onWillAcceptWithDetails: (details) => accept(details) != null,
      onAcceptWithDetails: (details) {
        if (accept(details) case final id?) onDrop(id);
      },
      builder: (context, candidates, _) {
        final dropping = candidates.isNotEmpty;
        final dropLabel = switch (group) {
          HostCardGroup.forward => '松开以加入端口转发',
          HostCardGroup.proxy => '松开以加入动态代理',
          HostCardGroup.x11 => '松开以加入 X11 转发',
        };
        if (cards.isEmpty) {
          if (filteredEmpty) {
            return Center(
              child: Text(
                group == HostCardGroup.x11 ? '没有匹配的服务'.tr : '没有匹配的端口转发映射'.tr,
                style: TextStyle(fontSize: 13, color: colors.mutedForeground),
              ),
            );
          }
          final hint = gateway ? '从左侧「网关」栏拖拽网关到此处' : '从左侧「服务」栏拖拽 SSH 服务到此处';
          final detail = switch (group) {
            HostCardGroup.proxy => '也可点击上方「添加网关」选择已保存网关；代理规则统一保存在此页',
            HostCardGroup.forward =>
              '也可点击上方「添加服务」或在侧栏 SSH 服务点击「端口转发」；映射配置统一保存在此页',
            HostCardGroup.x11 => '也可在侧栏右键选择「X11 转发」。添加服务后，点击「启动转发」打开专用终端。',
          };
          // 窄窗口中代理设置会换行，给剩余高度较小的投放区保留完整提示。
          return LayoutBuilder(
            builder: (context, constraints) {
              final compact = constraints.maxHeight < 176;
              return Center(
                child: SingleChildScrollView(
                  primary: false,
                  child: Container(
                    constraints: const BoxConstraints(maxWidth: 460),
                    padding: EdgeInsets.symmetric(
                      horizontal: 24,
                      vertical: compact ? 8 : 28,
                    ),
                    decoration: BoxDecoration(
                      color: dropping
                          ? colors.primary.withValues(alpha: 0.06)
                          : AppTheme.surface(context),
                      border: Border.all(
                        color: dropping ? colors.primary : colors.border,
                        width: dropping ? 1.5 : 1,
                      ),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      spacing: 8,
                      children: [
                        if (!compact)
                          AppIcon(
                            switch (group) {
                              HostCardGroup.proxy => AppIcons.network,
                              HostCardGroup.forward => AppIcons.arrowLeftRight,
                              HostCardGroup.x11 => AppIcons.monitor,
                            },
                            size: 24,
                            color: dropping
                                ? colors.primary
                                : colors.mutedForeground,
                          ),
                        Text(
                          (dropping ? dropLabel : hint).tr,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: dropping
                                ? colors.primary
                                : colors.foreground,
                          ),
                        ),
                        Text(
                          detail.tr,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 12,
                            color: colors.mutedForeground,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              );
            },
          );
        }
        return DecoratedBox(
          position: DecorationPosition.foreground,
          decoration: BoxDecoration(
            border: dropping
                ? Border.all(color: colors.primary, width: 1.5)
                : null,
            borderRadius: BorderRadius.circular(8),
          ),
          child: CustomScrollView(
            controller: controller,
            slivers: [
              for (final (index, card) in cards.indexed) ...[
                if (index != 0)
                  const SliverToBoxAdapter(child: SizedBox(height: 8)),
                card,
              ],
              if (dropping)
                SliverToBoxAdapter(
                  child: Container(
                    margin: const EdgeInsets.only(top: 8),
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: colors.primary.withValues(alpha: 0.06),
                      border: Border.all(color: colors.primary),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: Text(
                      dropLabel.tr,
                      style: TextStyle(
                        fontSize: 12,
                        color: colors.primary,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

Widget hostCardDragHandle({
  required HostCardGroup group,
  required shadcn.ColorScheme colors,
  required Host host,
  required VoidCallback onDragStarted,
  required VoidCallback onDragEnded,
}) {
  final handle = MouseRegion(
    cursor: SystemMouseCursors.grab,
    child: Padding(
      padding: const EdgeInsets.only(right: 6),
      child: AppIcon(
        AppIcons.dragVertical,
        size: 14,
        color: colors.mutedForeground,
      ),
    ),
  );
  return Draggable<String>(
    key: ValueKey('global-${group.name}-svc-drag-${host.id}'),
    data: host.id,
    dragAnchorStrategy: (_, _, _) => ReorderableHostCard.dragAnchor,
    onDragStarted: onDragStarted,
    onDragEnd: (_) => onDragEnded(),
    onDraggableCanceled: (_, _) => onDragEnded(),
    feedback: shadcn.SurfaceCard(
      surfaceBlur: 0,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 6,
        children: [
          const AppIcon(AppIcons.dragVertical, size: 13),
          Text(
            host.name,
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
          ),
        ],
      ),
    ),
    child: shadcn.Tooltip(
      tooltip: (context) => AppTheme.tooltip(context, child: Text('拖拽调整顺序'.tr)),
      child: handle,
    ),
  );
}

Widget hostCardSummary({
  required shadcn.ColorScheme colors,
  required Host host,
  required String? upstream,
  required String statusLabel,
  required Color statusColor,
  required List<Widget> counts,
  required int conflicts,
  required VoidCallback? onToggle,
  bool gateway = false,
}) {
  Widget badge(String label, {Key? key, bool warning = false}) => Container(
    key: key,
    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
    decoration: BoxDecoration(
      color: warning
          ? StatusColors.connecting.withValues(alpha: 0.16)
          : colors.muted,
      borderRadius: BorderRadius.circular(4),
    ),
    child: Text(
      label,
      style: TextStyle(
        fontSize: 11,
        color: warning ? StatusColors.connecting : colors.mutedForeground,
      ),
    ),
  );

  return Expanded(
    child: GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: onToggle,
      child: Wrap(
        spacing: 8,
        runSpacing: 4,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(
            host.name,
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
          ),
          badge(gateway ? host.gatewayType.label : host.serviceType.label),
          if (upstream != null)
            badge(
              upstream,
              key: gateway
                  ? ValueKey('global-proxy-gw-upstream-${host.id}')
                  : null,
            ),
          Text(
            gateway ? host.hostname : host.address,
            style: TextStyle(fontSize: 12, color: colors.mutedForeground),
          ),
          Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 4,
            children: [
              Container(
                width: 6.5,
                height: 6.5,
                decoration: BoxDecoration(
                  color: statusColor,
                  shape: BoxShape.circle,
                ),
              ),
              Text(
                statusLabel,
                style: TextStyle(fontSize: 12, color: statusColor),
              ),
            ],
          ),
          ...counts,
          if (conflicts > 0)
            badge('@count 冲突'.trParams({'count': '$conflicts'}), warning: true),
        ],
      ),
    ),
  );
}

/// 拖放指示线单独刷新，移动指针时复用卡片中的端口或规则编辑器。
class ReorderableHostCard extends StatefulWidget {
  const ReorderableHostCard({
    required this.cardKey,
    required this.hostId,
    required this.dragging,
    required this.onReorder,
    required this.onSidebarDrop,
    required this.child,
    this.bodyBuilder,
    this.canAcceptService,
    this.group = HostCardGroup.forward,
    super.key,
  });

  static const dragAnchor = Offset(16, 16);
  final GlobalKey cardKey;
  final String hostId;
  final bool dragging;
  final HostCardGroup group;
  bool get gateway => group == HostCardGroup.proxy;
  final bool Function(String)? canAcceptService;
  final HostCardDrop? onReorder;
  final HostCardDrop onSidebarDrop;
  final Widget child;
  final Widget Function(HostCardDropArea)? bodyBuilder;

  @override
  State<ReorderableHostCard> createState() => _ReorderableHostCardState();
}

class _ReorderableHostCardState extends State<ReorderableHostCard> {
  final _after = ValueNotifier<bool?>(null);

  bool _isAfter(Offset offset) {
    final box = widget.cardKey.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return widget.gateway;
    // 标题始终挂载，长列表的插入位置取整张卡片的中点。
    final card = context.findRenderObject() as RenderSliver;
    final height = card.geometry?.scrollExtent ?? box.size.height;
    return box.globalToLocal(offset).dy + 1 >= height / 2;
  }

  @override
  void dispose() {
    _after.dispose();
    super.dispose();
  }

  Widget _target<T extends Object>({
    required String? Function(T) accept,
    required HostCardDrop? drop,
    required Offset anchor,
    required Widget child,
  }) {
    bool preview(DragTargetDetails<T> details) {
      final allowed = drop != null && accept(details.data) != null;
      _after.value = allowed ? _isAfter(details.offset + anchor) : null;
      return allowed;
    }

    return DragTarget<T>(
      onWillAcceptWithDetails: preview,
      onMove: preview,
      onLeave: (_) => _after.value = null,
      onAcceptWithDetails: (details) {
        final id = accept(details.data);
        _after.value = null;
        if (id != null) {
          drop?.call(id, after: _isAfter(details.offset + anchor));
        }
      },
      builder: (_, _, _) => child,
    );
  }

  Widget _dropArea(Widget child) => _target<HostTreeItem>(
    accept: (item) => _sidebarId(item, widget.gateway, widget.canAcceptService),
    drop: widget.onSidebarDrop,
    anchor: widget.gateway ? ReorderableHostCard.dragAnchor : Offset.zero,
    child: _target<String>(
      accept: (id) => id == widget.hostId ? null : id,
      drop: widget.onReorder,
      anchor: ReorderableHostCard.dragAnchor,
      child: child,
    ),
  );

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final key = ValueKey(
      widget.gateway
          ? 'global-proxy-gw-${widget.hostId}'
          : 'global-${widget.group.name}-svc-${widget.hostId}',
    );
    final border = BoxDecoration(
      color: AppTheme.cardSurface(context),
      border: Border.all(color: colors.border),
      borderRadius: BorderRadius.circular(8),
    );
    final header = _dropArea(
      KeyedSubtree(key: widget.cardKey, child: widget.child),
    );
    final groupKey = widget.gateway && widget.bodyBuilder != null;
    final title = SliverToBoxAdapter(
      child: groupKey ? header : KeyedSubtree(key: key, child: header),
    );
    final body = widget.bodyBuilder == null
        ? title
        : SliverMainAxisGroup(
            key: groupKey ? key : null,
            slivers: [title, widget.bodyBuilder!(_dropArea)],
          );
    final guide = BorderSide(
      color: colors.primary,
      width: widget.gateway ? AppTheme.treeDropGuideHeight : 2.5,
    );
    return SliverOpacity(
      opacity: widget.dragging ? 0.45 : 1,
      sliver: ValueListenableBuilder<bool?>(
        valueListenable: _after,
        child: DecoratedSliver(
          decoration: border,
          sliver: SliverPadding(padding: border.padding, sliver: body),
        ),
        builder: (_, after, child) => DecoratedSliver(
          position: DecorationPosition.foreground,
          decoration: BoxDecoration(
            border: after == null
                ? null
                : after
                ? Border(bottom: guide)
                : Border(top: guide),
          ),
          sliver: child,
        ),
      ),
    );
  }
}

/// 卡片内的一组编辑行，复用外层滚动视口与整张卡片的拖放判定。
class HostCardRows extends StatefulWidget {
  const HostCardRows({
    required this.count,
    required this.extent,
    required this.findIndex,
    required this.dropArea,
    required this.buildRow,
    this.addRepaintBoundaries = true,
    super.key,
  });

  final int count;
  final double? extent;
  final int? Function(Key) findIndex;
  final HostCardDropArea dropArea;
  final Widget Function(int) buildRow;
  final bool addRepaintBoundaries;

  @override
  State<HostCardRows> createState() => _HostCardRowsState();
}

class _HostCardRowsState extends State<HostCardRows> {
  @override
  void didUpdateWidget(HostCardRows oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.count != oldWidget.count) {
      // 追加屏外行时，已挂载的子项可能完全不变，仍须更新滚动范围。
      context.findRenderObject()?.markNeedsLayout();
    }
  }

  @override
  Widget build(BuildContext context) {
    final rows = SliverChildBuilderDelegate(
      (_, index) {
        final row = widget.buildRow(index);
        return KeyedSubtree(key: row.key, child: widget.dropArea(row));
      },
      childCount: widget.count,
      findChildIndexCallback: widget.findIndex,
      addRepaintBoundaries: widget.addRepaintBoundaries,
    );
    return widget.extent == null
        ? SliverList(delegate: rows)
        : SliverFixedExtentList(itemExtent: widget.extent!, delegate: rows);
  }
}
