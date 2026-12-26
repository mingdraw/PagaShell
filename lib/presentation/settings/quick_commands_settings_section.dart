import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/settings/settings_controller.dart';
import '../../domain/terminal/quick_command.dart';
import '../components/app_dialog.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_text_form_field.dart';
import '../navigation/app_navigation.dart';
import '../navigation/app_notice.dart';
import '../theme/app_theme.dart';
import 'settings_page_layout.dart';

const _monoCommandStyle = TextStyle(
  fontFamily: 'Cascadia Mono',
  fontFamilyFallback: ['Menlo', 'PingFang SC', 'Microsoft YaHei', 'monospace'],
  fontSize: 12,
  height: 1.35,
);

const _dragFeedbackAnchor = Offset(16, 16);

class _QuickGroupDrag {
  const _QuickGroupDrag(this.groupId);

  final String groupId;
}

class _QuickCommandDrag {
  const _QuickCommandDrag({required this.groupId, required this.commandId});

  final String groupId;
  final String commandId;
}

/// 设置标签中的「常用指令」管理页：按分组展开，支持增删改及拖拽排序。
class QuickCommandsSettingsSection extends StatefulWidget {
  const QuickCommandsSettingsSection({super.key});

  @override
  State<QuickCommandsSettingsSection> createState() =>
      _QuickCommandsSettingsSectionState();
}

class _QuickCommandsSettingsSectionState
    extends State<QuickCommandsSettingsSection> {
  final _expandedGroupIds = <String>{};
  bool _dialogOpen = false;

  SettingsController get _settings => Get.find<SettingsController>();

  bool _isExpanded(String groupId) => _expandedGroupIds.contains(groupId);

  void _setGroupExpanded(String groupId, bool expanded) {
    setState(() {
      if (expanded) {
        _expandedGroupIds.add(groupId);
      } else {
        _expandedGroupIds.remove(groupId);
      }
    });
  }

  void _toggleGroupExpanded(String groupId) =>
      _setGroupExpanded(groupId, !_isExpanded(groupId));

  void _toggleAll(List<QuickCommandCategory> groups) {
    final anyExpanded = groups.any((group) => _isExpanded(group.id));
    setState(() {
      if (anyExpanded) {
        _expandedGroupIds.clear();
      } else {
        _expandedGroupIds.addAll(groups.map((group) => group.id));
      }
    });
  }

  Future<T?> _openDialog<T>(Widget dialog) async {
    if (_dialogOpen) return null;
    _dialogOpen = true;
    try {
      return await AppNavigation.dialog<T>(dialog);
    } finally {
      _dialogOpen = false;
    }
  }

  Future<void> _save(
    Future<void> operation, {
    String? expand,
    String? remove,
  }) async {
    try {
      await operation;
      if (!mounted) return;
      if (remove != null) _expandedGroupIds.remove(remove);
      if (expand != null && !_isExpanded(expand)) {
        _setGroupExpanded(expand, true);
      }
    } on QuickCommandsException catch (e) {
      if (mounted) AppNotice.error(e.message);
    }
  }

  Future<void> _editGroup([QuickCommandCategory? group]) async {
    final title = await _openDialog<String>(
      _GroupEditDialog(
        initialTitle: group?.title ?? '',
        existingTitles: [
          for (final item in _settings.customQuickCommandGroups)
            if (item.id != group?.id) item.title,
        ],
      ),
    );
    if (title == null || !mounted) return;
    await _save(
      group == null
          ? _settings.addQuickCommandGroup(title)
          : _settings.renameQuickCommandGroup(group.id, title),
    );
  }

  Future<void> _editCommand(
    QuickCommandCategory group, [
    QuickCommand? command,
  ]) async {
    final draft = await _openDialog<({String command, String summary})>(
      _CommandEditDialog(
        initialCommand: command?.command ?? '',
        initialSummary: command?.summary ?? '',
      ),
    );
    if (draft == null || !mounted) return;
    await _save(
      command == null
          ? _settings.addQuickCommand(
              group.id,
              command: draft.command,
              summary: draft.summary,
            )
          : _settings.updateQuickCommand(
              group.id,
              command.id,
              command: draft.command,
              summary: draft.summary,
            ),
      expand: command == null ? group.id : null,
    );
  }

  Future<void> _delete(
    QuickCommandCategory group, [
    QuickCommand? command,
  ]) async {
    final kind = command == null ? 'group' : 'cmd';
    final confirmed =
        await _openDialog<bool>(
          AppDialog(
            title: Text(
              command == null
                  ? '删除分组「@name」？'.trParams({'name': group.title})
                  : '删除指令？'.tr,
            ),
            content: command == null
                ? Text(
                    group.commands.isEmpty
                        ? '删除后无法恢复。'.tr
                        : '该分组包含 @count 条指令，删除后无法恢复。'.trParams({
                            'count': '${group.commands.length}',
                          }),
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 8,
                        ),
                        decoration: BoxDecoration(
                          color: AppTheme.surface(context),
                          border: Border.all(color: AppTheme.border(context)),
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          command.displayCommand,
                          style: _monoCommandStyle,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Text('删除后无法恢复。'.tr),
                    ],
                  ),
            actions: [
              shadcn.OutlineButton(
                onPressed: () => AppNavigation.closeDialog(result: false),
                child: Text('取消'.tr),
              ),
              shadcn.DestructiveButton(
                key: ValueKey('settings-quick-$kind-confirm-delete'),
                onPressed: () => AppNavigation.closeDialog(result: true),
                child: Text('删除'.tr),
              ),
            ],
          ),
        ) ==
        true;
    if (!confirmed || !mounted) return;
    await _save(
      command == null
          ? _settings.deleteQuickCommandGroup(group.id)
          : _settings.deleteQuickCommand(group.id, command.id),
      remove: command == null ? group.id : null,
    );
  }

  Future<void> _moveCommand(
    String fromGroupId,
    String commandId,
    String toGroupId, {
    String? targetCommandId,
    bool after = false,
  }) => _save(
    _settings.moveQuickCommand(
      fromGroupId,
      commandId,
      toGroupId,
      targetCommandId: targetCommandId,
      after: after,
    ),
    expand: fromGroupId == toGroupId ? null : toGroupId,
  );

  Widget _tree(List<QuickCommandCategory> groups, bool busy) {
    Widget row(int groupIndex, int index, {QuickCommand? prototype}) {
      final group = groups[groupIndex];
      final commands = group.commands;
      final expanded = index < 0 && _isExpanded(group.id);
      return shadcn.Data<shadcn.TreeNodeData<dynamic>>.inherit(
        data: shadcn.TreeNodeData(
          [
            shadcn.TreeNodeDepth(groupIndex, groups.length),
            if (index >= 0)
              shadcn.TreeNodeDepth(
                index,
                commands.isEmpty ? 1 : commands.length,
              ),
          ],
          shadcn.TreeItemNode(data: group, expanded: expanded),
          shadcn.BranchLine.path,
          true,
          true,
          null,
        ),
        child: index < 0
            ? _buildGroupTreeItem(
                context,
                group,
                expanded: expanded,
                busy: busy,
              )
            : commands.isEmpty
            ? _buildEmptyGroupTreeItem(context, group, busy: busy)
            : _buildCommandTreeItem(
                context,
                group,
                prototype ?? commands[index],
                busy: busy,
              ),
      );
    }

    // 长分组单独估算滚动范围，避免较矮的分组标题拉低指令行的平均高度。
    // 连续的小分组共用一份列表，避免为每个屏外分组挂载首行。
    final slivers = <Widget>[];
    var rows = <(int, int)>[];
    void flush() {
      final run = rows;
      if (run.isEmpty) return;
      slivers.add(
        SliverList.builder(
          itemCount: run.length,
          itemBuilder: (_, i) => row(run[i].$1, run[i].$2),
        ),
      );
      rows = [];
    }

    for (var i = 0; i < groups.length; i++) {
      final group = groups[i];
      rows.add((i, -1));
      if (!_isExpanded(group.id)) continue;
      final count = group.commands.length;
      if (count > 24) {
        flush();
        final groupIndex = i;
        // 长列表按两行指令、至多两行说明预留空间，字体与缩放由实际行决定。
        final sample = QuickCommand(
          id: 'extent-${group.id}',
          command: 'M\nM',
          summary: group.commands.any((c) => c.summary.isNotEmpty)
              ? 'M\nM'
              : '',
        );
        slivers.add(
          SliverPrototypeExtentList.builder(
            key: ValueKey((group.id, sample.summary.isNotEmpty)),
            prototypeItem: ExcludeFocus(
              child: row(groupIndex, 0, prototype: sample),
            ),
            itemCount: count,
            itemBuilder: (_, j) => row(groupIndex, j),
          ),
        );
      } else {
        final childCount = count == 0 ? 1 : count;
        for (var j = 0; j < childCount; j++) {
          rows.add((i, j));
        }
      }
    }
    flush();
    return SettingsSectionCard.sliver(
      context,
      key: const ValueKey('settings-quick-commands-tree'),
      padding: 8,
      slivers: slivers,
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    return Obx(() {
      if (!_settings.isLoaded.value) {
        return const SliverToBoxAdapter(
          child: Padding(
            padding: EdgeInsets.symmetric(vertical: 28),
            child: Center(child: shadcn.CircularProgressIndicator()),
          ),
        );
      }
      if (_settings.quickCommandsLoadFailed.value) {
        return SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 20),
            child: Column(
              children: [
                Text('常用指令读取失败，请重试'.tr),
                if (_settings.quickCommandsLoadError.value
                    case final failure?) ...[
                  const SizedBox(height: 6),
                  Text(
                    failure.key.trParams(failure.params),
                    style: TextStyle(
                      fontSize: 12,
                      color: colors.mutedForeground,
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                shadcn.OutlineButton(
                  onPressed: () =>
                      _save(_settings.reloadCustomQuickCommandGroups()),
                  child: Text('重试'.tr),
                ),
              ],
            ),
          ),
        );
      }

      final groups = _settings.customQuickCommandGroups.toList(growable: false);
      final busy = _settings.savingQuickCommands.value;
      final anyExpanded = groups.any((group) => _isExpanded(group.id));
      return SliverMainAxisGroup(
        key: const ValueKey('settings-quick-commands-section'),
        slivers: [
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.only(bottom: 14),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '自定义分组与运维指令，支持拖拽调整顺序，并显示在终端底部「常用指令」面板中。'.tr,
                      style: TextStyle(
                        fontSize: 12,
                        color: colors.mutedForeground,
                      ),
                    ),
                  ),
                  if (groups.isNotEmpty) ...[
                    const SizedBox(width: 8),
                    shadcn.OutlineButton(
                      key: const ValueKey('settings-quick-commands-toggle-all'),
                      size: shadcn.ButtonSize.small,
                      onPressed: () => _toggleAll(groups),
                      child: Text((anyExpanded ? '全部折叠' : '全部展开').tr),
                    ),
                  ],
                  const SizedBox(width: 8),
                  shadcn.PrimaryButton(
                    key: const ValueKey('settings-quick-commands-add-group'),
                    size: shadcn.ButtonSize.small,
                    leading: const AppIcon(AppIcons.plus, size: 14),
                    onPressed: busy ? null : () => unawaited(_editGroup()),
                    child: Text('新建分组'.tr),
                  ),
                ],
              ),
            ),
          ),
          if (groups.isEmpty)
            SliverToBoxAdapter(
              child: shadcn.Card(
                key: const ValueKey('settings-quick-commands-empty'),
                theme: SettingsSectionCard.cardTheme(context, padding: 20),
                child: Column(
                  children: [
                    AppIcon(
                      AppIcons.quickCommands,
                      size: 24,
                      color: colors.mutedForeground,
                    ),
                    const SizedBox(height: 10),
                    Text(
                      '还没有自定义指令分组'.tr,
                      style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '可按项目或运维场景创建分组（如 Kubernetes、业务发布），添加常用命令与说明提示。'.tr,
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        fontSize: 12,
                        color: colors.mutedForeground,
                        height: 1.5,
                      ),
                    ),
                    const SizedBox(height: 14),
                    shadcn.OutlineButton(
                      size: shadcn.ButtonSize.small,
                      leading: const AppIcon(AppIcons.plus, size: 14),
                      onPressed: busy ? null : () => unawaited(_editGroup()),
                      child: Text('新建分组'.tr),
                    ),
                  ],
                ),
              ),
            )
          else
            _tree(groups, busy),
        ],
      );
    });
  }

  Widget _buildGroupTreeItem(
    BuildContext context,
    QuickCommandCategory group, {
    required bool expanded,
    required bool busy,
  }) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final dangerColor = AppTheme.menuDanger(context);
    return _SortableDropSlot<_QuickGroupDrag>(
      key: ValueKey('settings-quick-group-slot-${group.id}'),
      canAccept: (drag) => !busy && drag.groupId != group.id,
      onDrop: (drag, after) => unawaited(
        _save(
          _settings.reorderQuickCommandGroup(
            drag.groupId,
            group.id,
            after: after,
          ),
        ),
      ),
      child: DragTarget<_QuickCommandDrag>(
        key: ValueKey('settings-quick-group-drop-${group.id}'),
        onWillAcceptWithDetails: (details) =>
            !busy && details.data.groupId != group.id,
        onAcceptWithDetails: (details) => unawaited(
          _moveCommand(details.data.groupId, details.data.commandId, group.id),
        ),
        builder: (context, candidate, _) {
          final receivingCommand = candidate.isNotEmpty;
          return AnimatedContainer(
            duration: const Duration(milliseconds: 100),
            margin: const EdgeInsets.symmetric(vertical: 2),
            padding: const EdgeInsets.symmetric(vertical: 2),
            decoration: BoxDecoration(
              color: receivingCommand
                  ? colors.primary.withValues(alpha: 0.1)
                  : AppTheme.surface(context),
              border: Border.all(
                color: receivingCommand
                    ? colors.primary.withValues(alpha: 0.5)
                    : AppTheme.border(context).withValues(alpha: 0.6),
              ),
              borderRadius: BorderRadius.circular(6),
            ),
            child: _IsolatedTreeItem(
              key: ValueKey('settings-quick-group-${group.id}'),
              expandable: true,
              onExpand: (next) => _setGroupExpanded(group.id, next),
              onPressed: () => _toggleGroupExpanded(group.id),
              leading: Row(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  _dragHandle(
                    _QuickGroupDrag(group.id),
                    id: group.id,
                    busy: busy,
                    feedback: _groupTitle(
                      group,
                      folderColor: colors.mutedForeground,
                    ),
                  ),
                  const SizedBox(width: 2),
                  AppIcon(
                    expanded ? AppIcons.folderOpen : AppIcons.folder,
                    size: 15,
                    color: colors.mutedForeground,
                  ),
                ],
              ),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  shadcn.OutlineButton(
                    key: ValueKey('settings-quick-group-add-cmd-${group.id}'),
                    size: shadcn.ButtonSize.small,
                    density: shadcn.ButtonDensity.dense,
                    leading: const AppIcon(AppIcons.plus, size: 13),
                    onPressed: busy
                        ? null
                        : () => unawaited(_editCommand(group)),
                    child: Text('添加指令'.tr),
                  ),
                  const SizedBox(width: 6),
                  AppIconButton(
                    key: ValueKey('settings-quick-group-rename-${group.id}'),
                    semanticLabel: '重命名分组'.tr,
                    tooltip: '重命名分组'.tr,
                    density: shadcn.ButtonDensity.compact,
                    onPressed: busy ? null : () => unawaited(_editGroup(group)),
                    icon: const AppIcon(AppIcons.pencil, size: 14),
                  ),
                  const SizedBox(width: 2),
                  AppIconButton(
                    key: ValueKey('settings-quick-group-delete-${group.id}'),
                    semanticLabel: '删除分组'.tr,
                    tooltip: '删除分组'.tr,
                    density: shadcn.ButtonDensity.compact,
                    onPressed: busy ? null : () => unawaited(_delete(group)),
                    icon: AppIcon(
                      AppIcons.trash2,
                      size: 14,
                      color: dangerColor,
                    ),
                  ),
                ],
              ),
              child: Align(
                alignment: Alignment.centerLeft,
                child: _groupTitle(group),
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildCommandTreeItem(
    BuildContext context,
    QuickCommandCategory group,
    QuickCommand command, {
    required bool busy,
  }) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final dangerColor = AppTheme.menuDanger(context);
    return _SortableDropSlot<_QuickCommandDrag>(
      key: ValueKey('settings-quick-cmd-slot-${command.id}'),
      canAccept: (drag) =>
          !busy && !(drag.groupId == group.id && drag.commandId == command.id),
      onDrop: (drag, after) => unawaited(
        _moveCommand(
          drag.groupId,
          drag.commandId,
          group.id,
          targetCommandId: command.id,
          after: after,
        ),
      ),
      child: _IsolatedTreeItem(
        key: ValueKey('settings-quick-cmd-${command.id}'),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  _dragHandle(
                    _QuickCommandDrag(groupId: group.id, commandId: command.id),
                    id: command.id,
                    busy: busy,
                    feedback: Text(
                      command.displayCommand,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: _monoCommandStyle.copyWith(
                        color: colors.foreground,
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Align(
                      alignment: Alignment.centerLeft,
                      child: DecoratedBox(
                        key: ValueKey('settings-quick-cmd-chip-${command.id}'),
                        decoration: BoxDecoration(
                          color: AppTheme.surface(context),
                          border: Border.all(color: AppTheme.border(context)),
                          borderRadius: BorderRadius.circular(5),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          child: Text(
                            command.displayCommand,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: _monoCommandStyle.copyWith(
                              color: colors.foreground,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  AppIconButton(
                    key: ValueKey('settings-quick-cmd-edit-${command.id}'),
                    semanticLabel: '编辑指令'.tr,
                    tooltip: '编辑指令'.tr,
                    density: shadcn.ButtonDensity.compact,
                    onPressed: busy
                        ? null
                        : () => unawaited(_editCommand(group, command)),
                    icon: const AppIcon(AppIcons.pencil, size: 14),
                  ),
                  const SizedBox(width: 2),
                  AppIconButton(
                    key: ValueKey('settings-quick-cmd-delete-${command.id}'),
                    semanticLabel: '删除指令'.tr,
                    tooltip: '删除指令'.tr,
                    density: shadcn.ButtonDensity.compact,
                    onPressed: busy
                        ? null
                        : () => unawaited(_delete(group, command)),
                    icon: AppIcon(
                      AppIcons.trash2,
                      size: 14,
                      color: dangerColor,
                    ),
                  ),
                ],
              ),
              if (command.summary.isNotEmpty) ...[
                const SizedBox(height: 3),
                Padding(
                  padding: const EdgeInsets.only(left: 26, right: 56),
                  child: Text(
                    command.summary,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: colors.mutedForeground,
                      height: 1.35,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildEmptyGroupTreeItem(
    BuildContext context,
    QuickCommandCategory group, {
    required bool busy,
  }) {
    final colors = shadcn.Theme.of(context).colorScheme;
    return DragTarget<_QuickCommandDrag>(
      key: ValueKey('settings-quick-group-empty-drop-${group.id}'),
      onWillAcceptWithDetails: (details) =>
          !busy && details.data.groupId != group.id,
      onAcceptWithDetails: (details) => unawaited(
        _moveCommand(details.data.groupId, details.data.commandId, group.id),
      ),
      builder: (context, candidate, _) {
        final active = candidate.isNotEmpty;
        return _IsolatedTreeItem(
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 100),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
            decoration: BoxDecoration(
              color: active ? colors.primary.withValues(alpha: 0.1) : null,
              border: active
                  ? Border.all(color: colors.primary.withValues(alpha: 0.6))
                  : null,
              borderRadius: BorderRadius.circular(6),
            ),
            child: Text(
              active ? '松开以将指令移入此分组'.tr : '该分组暂无指令，点击「添加指令」新增。'.tr,
              style: TextStyle(
                fontSize: 12,
                color: active ? colors.primary : colors.mutedForeground,
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _groupTitle(QuickCommandCategory group, {Color? folderColor}) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      if (folderColor != null) ...[
        AppIcon(AppIcons.folder, size: 15, color: folderColor),
        const SizedBox(width: 8),
      ],
      Flexible(
        child: Text(
          group.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
        ),
      ),
      const SizedBox(width: 8),
      shadcn.OutlineBadge(
        child: Text(
          '@count 条'.trParams({'count': '${group.commands.length}'}),
          style: const TextStyle(fontSize: 11),
        ),
      ),
    ],
  );

  Widget _dragHandle<T extends Object>(
    T data, {
    required String id,
    required bool busy,
    required Widget feedback,
  }) {
    final isGroup = data is _QuickGroupDrag;
    final kind = isGroup ? 'group' : 'cmd';
    return shadcn.Tooltip(
      tooltip: (context) => AppTheme.tooltip(
        context,
        child: Text((isGroup ? '拖拽排序分组' : '拖拽排序指令').tr),
      ),
      child: Builder(
        builder: (context) {
          final slot = context
              .findAncestorStateOfType<_SortableDropSlotState<T>>()!;
          return Draggable<T>(
            key: ValueKey('settings-quick-$kind-drag-$id'),
            data: data,
            maxSimultaneousDrags: busy ? 0 : 1,
            dragAnchorStrategy: (_, _, _) => _dragFeedbackAnchor,
            onDragStarted: () => slot.setDragging(true),
            onDragEnd: (_) => slot.setDragging(false),
            feedback: Opacity(
              opacity: 0.92,
              child: ConstrainedBox(
                constraints: BoxConstraints(maxWidth: isGroup ? 280 : 320),
                child: shadcn.SurfaceCard(
                  surfaceBlur: 0,
                  theme: shadcn.CardTheme(
                    padding: EdgeInsets.symmetric(
                      horizontal: isGroup ? 12 : 10,
                      vertical: isGroup ? 8 : 6,
                    ),
                  ),
                  child: feedback,
                ),
              ),
            ),
            child: MouseRegion(
              cursor: busy ? SystemMouseCursors.basic : SystemMouseCursors.grab,
              child: SizedBox(
                width: 22,
                height: isGroup ? 24 : 26,
                child: Center(
                  child: AppIcon(
                    AppIcons.dragVertical,
                    size: isGroup ? 15 : 14,
                    color: shadcn.Theme.of(context).colorScheme.mutedForeground,
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

/// 阻止 shadcn.TreeItem 将自身焦点/悬停状态透传给内部按钮和徽章，避免出现重叠的焦点外框。
class _IsolatedTreeItem extends StatefulWidget {
  const _IsolatedTreeItem({
    required this.child,
    this.leading,
    this.trailing,
    this.onPressed,
    this.onExpand,
    this.expandable,
    super.key,
  });

  final Widget child;
  final Widget? leading;
  final Widget? trailing;
  final VoidCallback? onPressed;
  final ValueChanged<bool>? onExpand;
  final bool? expandable;

  @override
  State<_IsolatedTreeItem> createState() => _IsolatedTreeItemState();
}

class _IsolatedTreeItemState extends State<_IsolatedTreeItem> {
  final _focusNode = FocusNode(canRequestFocus: false);

  @override
  void dispose() {
    _focusNode.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final parentTheme = shadcn.Theme.of(context);
    Widget wrapSlot(Widget slot) => shadcn.Theme(
      data: parentTheme,
      child: shadcn.WidgetStatesProvider.boundary(child: slot),
    );
    // FocusOutline 在 focused=false 时仍会对 width=0 的实线边框执行细线绘制，
    // 导致圆角行四角出现残留灰角；对 TreeItem 自身屏蔽 ring 颜色并在子槽位恢复。
    return shadcn.Theme(
      data: parentTheme.copyWith(
        colorScheme: () => parentTheme.colorScheme.copyWith(
          ring: () => shadcn.Colors.transparent,
        ),
      ),
      child: shadcn.TreeItem(
        focusNode: _focusNode,
        expandable: widget.expandable,
        onExpand: widget.onExpand,
        onPressed: widget.onPressed,
        leading: widget.leading == null ? null : wrapSlot(widget.leading!),
        trailing: widget.trailing == null ? null : wrapSlot(widget.trailing!),
        child: wrapSlot(widget.child),
      ),
    );
  }
}

class _SortableDropSlot<T extends Object> extends StatefulWidget {
  const _SortableDropSlot({
    required this.canAccept,
    required this.onDrop,
    required this.child,
    super.key,
  });

  final bool Function(T data) canAccept;
  final void Function(T data, bool after) onDrop;
  final Widget child;

  @override
  State<_SortableDropSlot<T>> createState() => _SortableDropSlotState<T>();
}

class _SortableDropSlotState<T extends Object>
    extends State<_SortableDropSlot<T>> {
  bool? _dropAfter;
  bool _dragging = false;

  void setDragging(bool value) {
    if (mounted) setState(() => _dragging = value);
  }

  bool _isAfter(DragTargetDetails<T> details) {
    final box = context.findRenderObject()! as RenderBox;
    final local = box.globalToLocal(details.offset + _dragFeedbackAnchor);
    return local.dy >= box.size.height / 2;
  }

  void _update(DragTargetDetails<T> details) {
    if (!widget.canAccept(details.data)) {
      if (_dropAfter != null) setState(() => _dropAfter = null);
      return;
    }
    final next = _isAfter(details);
    if (_dropAfter != next) setState(() => _dropAfter = next);
  }

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final dropAfter = _dropAfter;
    return DragTarget<T>(
      onWillAcceptWithDetails: (details) {
        final allowed = widget.canAccept(details.data);
        if (allowed) _update(details);
        return allowed;
      },
      onMove: _update,
      onLeave: (_) {
        if (_dropAfter != null) setState(() => _dropAfter = null);
      },
      onAcceptWithDetails: (details) {
        final after = _isAfter(details);
        setState(() => _dropAfter = null);
        if (widget.canAccept(details.data)) {
          widget.onDrop(details.data, after);
        }
      },
      builder: (context, _, _) => Stack(
        clipBehavior: Clip.none,
        children: [
          Opacity(opacity: _dragging ? 0.35 : 1, child: widget.child),
          if (dropAfter != null)
            Positioned(
              left: 2,
              right: 2,
              top: dropAfter ? null : -1,
              bottom: dropAfter ? -1 : null,
              height: AppTheme.treeDropGuideHeight,
              child: IgnorePointer(child: ColoredBox(color: colors.primary)),
            ),
        ],
      ),
    );
  }
}

class _GroupEditDialog extends StatefulWidget {
  const _GroupEditDialog({
    required this.existingTitles,
    this.initialTitle = '',
  });

  final List<String> existingTitles;
  final String initialTitle;

  @override
  State<_GroupEditDialog> createState() => _GroupEditDialogState();
}

class _GroupEditDialogState extends State<_GroupEditDialog> {
  final _form = GlobalKey<FormState>();
  late final _title = TextEditingController(text: widget.initialTitle);

  bool get _editing => widget.initialTitle.isNotEmpty;

  @override
  void dispose() {
    _title.dispose();
    super.dispose();
  }

  void _submit() {
    if (!(_form.currentState?.validate() ?? false)) return;
    AppNavigation.closeDialog(result: _title.text.trim());
  }

  @override
  Widget build(BuildContext context) => AppDialog(
    maxWidth: 400,
    title: Text((_editing ? '重命名分组' : '新建分组').tr),
    scrollable: true,
    content: Form(
      key: _form,
      child: AppTextFormField(
        key: const ValueKey('settings-quick-group-name-input'),
        controller: _title,
        autofocus: true,
        decoration: AppInputDecoration(
          labelText: '分组名称'.tr,
          hintText: '例如：Kubernetes、项目发布'.tr,
        ),
        validator: (value) => QuickCommandCategory.validateTitle(
          value,
          existingTitles: widget.existingTitles,
        )?.tr,
        onFieldSubmitted: (_) => _submit(),
      ),
    ),
    actions: [
      shadcn.OutlineButton(
        onPressed: () => AppNavigation.closeDialog<String>(),
        child: Text('取消'.tr),
      ),
      shadcn.PrimaryButton(
        key: const ValueKey('settings-quick-group-save'),
        onPressed: _submit,
        child: Text('保存'.tr),
      ),
    ],
  );
}

class _CommandEditDialog extends StatefulWidget {
  const _CommandEditDialog({
    this.initialCommand = '',
    this.initialSummary = '',
  });

  final String initialCommand;
  final String initialSummary;

  @override
  State<_CommandEditDialog> createState() => _CommandEditDialogState();
}

class _CommandEditDialogState extends State<_CommandEditDialog> {
  final _form = GlobalKey<FormState>();
  late final _command = TextEditingController(text: widget.initialCommand);
  late final _summary = TextEditingController(text: widget.initialSummary);

  bool get _editing => widget.initialCommand.isNotEmpty;

  @override
  void dispose() {
    _command.dispose();
    _summary.dispose();
    super.dispose();
  }

  void _submit() {
    if (!(_form.currentState?.validate() ?? false)) return;
    AppNavigation.closeDialog<({String command, String summary})>(
      result: (
        command: QuickCommand.normalizeCommand(_command.text),
        summary: _summary.text.trim(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => AppDialog(
    maxWidth: 460,
    title: Text((_editing ? '编辑指令' : '添加指令').tr),
    scrollable: true,
    content: Form(
      key: _form,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          AppTextFormField(
            key: const ValueKey('settings-quick-cmd-input'),
            controller: _command,
            autofocus: true,
            smartPunctuation: false,
            autocorrect: false,
            enableSuggestions: false,
            decoration: AppInputDecoration(
              labelText: '指令内容'.tr,
              hintText: '例如：kubectl get pods -A'.tr,
              helperText: '支持保留末尾空格，点击后将填入当前聚焦终端且不会自动执行'.tr,
            ),
            validator: (value) => QuickCommand.validateCommand(value)?.tr,
          ),
          const SizedBox(height: 14),
          AppTextFormField(
            key: const ValueKey('settings-quick-cmd-summary-input'),
            controller: _summary,
            decoration: AppInputDecoration(
              labelText: '用途说明'.tr,
              hintText: '悬停时显示的功能介绍（选填）'.tr,
            ),
            validator: (value) => QuickCommand.validateSummary(value)?.tr,
            onFieldSubmitted: (_) => _submit(),
          ),
        ],
      ),
    ),
    actions: [
      shadcn.OutlineButton(
        onPressed: () =>
            AppNavigation.closeDialog<({String command, String summary})>(),
        child: Text('取消'.tr),
      ),
      shadcn.PrimaryButton(
        key: const ValueKey('settings-quick-cmd-save'),
        onPressed: _submit,
        child: Text('保存'.tr),
      ),
    ],
  );
}
