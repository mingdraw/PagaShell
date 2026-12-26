import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/ai/agent_controller.dart';
import '../../domain/ai/agent_conversation.dart';
import '../components/app_dialog.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_list_row.dart';
import '../components/app_menu.dart';
import '../components/app_text_form_field.dart';
import '../navigation/app_navigation.dart';
import '../shell/widgets/sidebar_search_field.dart';
import '../theme/app_theme.dart';
import '../workbench/workbench_icon_well.dart';

Future<bool> confirmAgentChatSwitch(AgentController agent) async {
  if (!agent.busy.value && agent.queuedCount == 0) return true;
  return await AppNavigation.dialog<bool>(
        AppDialog(
          title: Text('切换对话'.tr),
          content: Text('切换将停止当前请求并取消排队消息，确定继续吗？'.tr),
          actions: [
            shadcn.OutlineButton(
              onPressed: () => AppNavigation.closeDialog(result: false),
              child: Text('取消'.tr),
            ),
            shadcn.DestructiveButton(
              key: const ValueKey('agent-confirm-switch'),
              onPressed: () => AppNavigation.closeDialog(result: true),
              child: Text('停止并切换'.tr),
            ),
          ],
        ),
      ) ==
      true;
}

Future<void> renameAgentConversation(
  AgentController agent,
  AgentConversationSummary item,
) async {
  final title = await AppNavigation.dialog<String>(
    _RenameConversationDialog(item.title),
  );
  if (!agent.isClosed && title != null) {
    await agent.renameConversation(item.id, title);
  }
}

class AgentHistoryView extends StatefulWidget {
  const AgentHistoryView({
    required this.agent,
    required this.onBack,
    required this.onOpened,
    required this.onNewChat,
    this.onCurrentDeleted,
    this.pinned = false,
    super.key,
  });
  final AgentController agent;
  final VoidCallback onBack;
  final VoidCallback onOpened;
  final VoidCallback onNewChat;
  final VoidCallback? onCurrentDeleted;
  final bool pinned;

  @override
  State<AgentHistoryView> createState() => _AgentHistoryViewState();
}

class _AgentHistoryViewState extends State<AgentHistoryView> {
  final _deleting = <String>{};
  final _search = TextEditingController();
  final _searchText = ValueNotifier('');
  final _searchFocus = FocusNode();
  String? _openingId;
  AgentConversationSummary? _failedOpen;

  @override
  void initState() {
    super.initState();
    _search.addListener(() => _searchText.value = _search.text);
    widget.agent.loadConversations();
  }

  @override
  void dispose() {
    _search.dispose();
    _searchText.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _clearSearch() {
    _search.clear();
    _searchFocus.requestFocus();
  }

  Future<void> _open(AgentConversationSummary item) async {
    final active = widget.agent.currentConversationId.value;
    final busy = widget.agent.busy.value;
    if (widget.pinned) {
      if (active == item.id) {
        _leave(widget.onBack);
        return;
      }
      if (!await confirmAgentChatSwitch(widget.agent) || !mounted) return;
    }
    setState(() {
      _openingId = item.id;
      _failedOpen = null;
    });
    final opened = await widget.agent.openConversation(
      item.id,
      canApply: () =>
          mounted &&
          _openingId == item.id &&
          (!widget.pinned ||
              (widget.agent.project == null &&
                  widget.agent.currentConversationId.value == active &&
                  (busy || !widget.agent.busy.value))),
    );
    if (!mounted || _openingId != item.id) return;
    setState(() {
      _openingId = null;
      if (!opened && widget.agent.historyError.value != null) {
        _failedOpen = item;
      }
    });
    if (opened) widget.onOpened();
  }

  void _leave(VoidCallback callback) {
    if (_openingId != null) setState(() => _openingId = null);
    callback();
  }

  Future<void> _delete(AgentConversationSummary conversation) async {
    final stopsRequest =
        widget.pinned &&
        widget.agent.currentConversationId.value == conversation.id &&
        (widget.agent.busy.value || widget.agent.queuedCount > 0);
    final confirmed = await AppNavigation.dialog<bool>(
      AppDialog(
        title: Text('删除对话'.tr),
        content: Text(
          (stopsRequest
                  ? '删除对话“@title”将停止当前请求并取消排队消息。此操作无法撤销。'
                  : '删除对话“@title”？此操作无法撤销。')
              .trParams({'title': conversation.title}),
        ),
        actions: [
          shadcn.OutlineButton(
            onPressed: () => AppNavigation.closeDialog(result: false),
            child: Text('取消'.tr),
          ),
          shadcn.DestructiveButton(
            key: const ValueKey('agent-history-confirm-delete'),
            onPressed: () => AppNavigation.closeDialog(result: true),
            child: Text('删除'.tr),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    setState(() {
      _deleting.add(conversation.id);
      if (_failedOpen?.id == conversation.id) _failedOpen = null;
      if (_openingId == conversation.id) _openingId = null;
    });
    final wasCurrent =
        widget.agent.currentConversationId.value == conversation.id;
    final deleted = await widget.agent.deleteConversation(conversation.id);
    if (mounted &&
        widget.pinned &&
        deleted &&
        wasCurrent &&
        widget.agent.currentConversationId.value == null) {
      widget.onCurrentDeleted?.call();
    }
    if (mounted) setState(() => _deleting.remove(conversation.id));
  }

  @override
  Widget build(BuildContext context) {
    final agent = widget.agent;
    final colors = shadcn.Theme.of(context).colorScheme;
    final muted = widget.pinned
        ? AppTheme.workbenchSecondary(context)
        : colors.mutedForeground;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            _leave(widget.onBack),
      },
      child: Focus(
        autofocus: !widget.pinned,
        child: Padding(
          padding: widget.pinned
              ? const EdgeInsets.only(top: 8)
              : const EdgeInsets.all(10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 8,
            children: [
              if (widget.pinned) ...[
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  child: LayoutBuilder(
                    builder: (context, size) {
                      final scale =
                          MediaQuery.textScalerOf(context).scale(12) / 12;
                      final narrow = size.maxWidth < 190 * scale;
                      return ValueListenableBuilder<String>(
                        valueListenable: _searchText,
                        builder: (context, _, _) => SidebarSearchField(
                          fieldKey: const ValueKey('agent-history-search'),
                          clearKey: const ValueKey(
                            'agent-history-search-clear',
                          ),
                          controller: _search,
                          focusNode: _searchFocus,
                          hint: (narrow ? '搜索对话' : '搜索对话标题或模型').tr,
                          onClear: _clearSearch,
                        ),
                      );
                    },
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  child: Obx(() {
                    final selected = agent.currentConversationId.value == null;
                    final accent = AppTheme.workbenchAccent(context);
                    return AppSurfaceAction(
                      key: const ValueKey('agent-history-new-chat'),
                      onTap: () => _leave(widget.onNewChat),
                      selected: selected,
                      hoverColor: AppTheme.workbenchTint(context),
                      selectedColor: AppTheme.workbenchTint(
                        context,
                        selected: true,
                      ),
                      borderRadius: BorderRadius.circular(7),
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 9),
                        height: AppTheme.sidebarItemHeight,
                        child: Row(
                          spacing: 9,
                          children: [
                            AppIcon(
                              AppIcons.squarePen,
                              size: AppTheme.sidebarIconSize,
                              color: accent,
                            ),
                            Expanded(
                              child: Text(
                                '新对话'.tr,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                  color: selected ? accent : null,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  }),
                ),
              ] else
                Row(
                  children: [
                    AppIconButton(
                      key: const ValueKey('agent-history-back'),
                      semanticLabel: '返回'.tr,
                      tooltip: '返回'.tr,
                      onPressed: () => _leave(widget.onBack),
                      icon: const AppIcon(AppIcons.arrowLeft, size: 16),
                    ),
                    Expanded(
                      child: Text(
                        '历史对话'.tr,
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                    ),
                    AppIconButton(
                      key: const ValueKey('agent-history-new-chat'),
                      semanticLabel: '新对话'.tr,
                      tooltip: '新对话'.tr,
                      onPressed: () => _leave(widget.onNewChat),
                      icon: const AppIcon(AppIcons.squarePen, size: 16),
                    ),
                  ],
                ),
              Expanded(
                child: Obx(() {
                  final conversations = agent.conversations.toList(
                    growable: false,
                  );
                  final currentId = agent.currentConversationId.value;
                  final failedOpen = _failedOpen;
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (agent.historyError.value != null) ...[
                        Text(
                          agent.historyError.value!.tr,
                          key: const ValueKey('agent-history-error'),
                          style: TextStyle(
                            fontSize: 12,
                            color: colors.destructive,
                          ),
                        ),
                        Align(
                          alignment: Alignment.centerRight,
                          child: shadcn.GhostButton(
                            onPressed:
                                agent.loadingHistory.value || _openingId != null
                                ? null
                                : failedOpen != null &&
                                      !agent.historyLoadFailed.value
                                ? () => _open(failedOpen)
                                : agent.retryHistory,
                            child: Text('重试'.tr),
                          ),
                        ),
                      ],
                      Expanded(
                        child: agent.loadingHistory.value
                            ? const Center(
                                child: shadcn.CircularProgressIndicator(),
                              )
                            : conversations.isEmpty && !widget.pinned
                            ? Center(child: Text('暂无历史对话'.tr))
                            : _conversationList(
                                conversations,
                                currentId,
                                muted,
                              ),
                      ),
                    ],
                  );
                }),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _conversationList(
    List<AgentConversationSummary> conversations,
    String? currentId,
    Color muted,
  ) => ValueListenableBuilder<String>(
    valueListenable: _searchText,
    builder: (context, text, _) {
      final query = text.trim().toLowerCase();
      final now = DateTime.now();
      final today = DateTime(now.year, now.month, now.day);
      final yesterday = DateTime(now.year, now.month, now.day - 1);
      String group(AgentConversationSummary item) {
        final date = item.updatedAt.toLocal();
        if (!date.isBefore(today)) return '今天'.tr;
        return date.isBefore(yesterday) ? '更早'.tr : '昨天'.tr;
      }

      final filtered = query.isEmpty
          ? conversations
          : [
              for (final item in conversations)
                if (item.title.toLowerCase().contains(query) ||
                    item.model.toLowerCase().contains(query))
                  item,
            ];
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!widget.pinned) ...[
            AppTextFormField(
              key: const ValueKey('agent-history-search'),
              controller: _search,
              focusNode: _searchFocus,
              compact: true,
              decoration: AppInputDecoration(
                hintText: '搜索对话标题或模型'.tr,
                suffixIcon: text.isEmpty
                    ? const AppIcon(AppIcons.search, size: 14)
                    : SizedBox.square(
                        dimension: 18,
                        child: AppIconButton.text(
                          key: const ValueKey('agent-history-search-clear'),
                          semanticLabel: '清空搜索'.tr,
                          tooltip: '清空搜索'.tr,
                          density: shadcn.ButtonDensity.compact,
                          onPressed: _clearSearch,
                          icon: const AppIcon(AppIcons.x, size: 12),
                        ),
                      ),
              ),
            ),
            const SizedBox(height: 8),
          ],
          Expanded(
            child: filtered.isEmpty
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      spacing: 10,
                      children: [
                        if (widget.pinned)
                          WorkbenchIconWell(
                            icon: conversations.isEmpty
                                ? AppIcons.history
                                : AppIcons.search,
                            color: muted,
                            size: 36,
                            iconSize: 18,
                          ),
                        Text(
                          (conversations.isEmpty ? '暂无历史对话' : '无匹配对话').tr,
                          style: TextStyle(fontSize: 13, color: muted),
                        ),
                      ],
                    ),
                  )
                : ListView.separated(
                    key: const ValueKey('agent-history-list'),
                    // 滚动条覆盖列表边缘，为整行及删除按钮预留独立空间。
                    padding: widget.pinned
                        ? EdgeInsetsDirectional.only(
                            start: 10,
                            end:
                                AppTheme.dialogScrollbarGutter *
                                shadcn.Theme.of(context).scaling,
                            bottom: 8,
                          )
                        : AppTheme.dialogScrollPadding(context),
                    itemCount: filtered.length,
                    separatorBuilder: (_, _) =>
                        SizedBox(height: widget.pinned ? 2 : 6),
                    itemBuilder: (_, index) {
                      final item = filtered[index];
                      if (!widget.pinned) {
                        return _conversationRow(item, currentId, muted);
                      }
                      final label = group(item);
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (index == 0 || label != group(filtered[index - 1]))
                            Padding(
                              padding: const EdgeInsets.fromLTRB(8, 8, 6, 4),
                              child: Text(
                                label,
                                style: TextStyle(
                                  fontSize: 12,
                                  color: muted,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          _conversationRow(item, currentId, muted),
                        ],
                      );
                    },
                  ),
          ),
        ],
      );
    },
  );

  Widget _conversationRow(
    AgentConversationSummary item,
    String? currentId,
    Color muted,
  ) {
    final deleting = _deleting.contains(item.id);
    final isCurrent = currentId == item.id;
    final opening = _openingId == item.id;
    if (widget.pinned) {
      final actions = [('rename', '重命名'.tr), ('delete', '删除对话'.tr)];
      void onAction(String action) {
        if (action == 'rename') {
          renameAgentConversation(widget.agent, item);
        } else if (action == 'delete') {
          _delete(item);
        }
      }

      final row = AppSurfaceAction(
        key: ValueKey('agent-history-open-${item.id}'),
        onTap: deleting || opening ? null : () => _open(item),
        selected: isCurrent,
        selectedColor: AppTheme.workbenchTint(context, selected: true),
        hoverColor: AppTheme.workbenchTint(context),
        borderRadius: BorderRadius.circular(7),
        child: Container(
          constraints: const BoxConstraints(
            minHeight: AppTheme.sidebarItemHeight,
          ),
          padding: const EdgeInsets.fromLTRB(9, 2, 4, 2),
          child: Row(
            spacing: 9,
            children: [
              AppIcon(
                AppIcons.chat,
                size: AppTheme.sidebarIconSize,
                color: isCurrent ? AppTheme.workbenchAccent(context) : muted,
              ),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(
                      item.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: isCurrent ? FontWeight.w600 : null,
                        color: isCurrent
                            ? AppTheme.workbenchAccent(context)
                            : null,
                      ),
                    ),
                    if (isCurrent)
                      Obx(
                        () => widget.agent.busy.value
                            ? Text(
                                widget.agent.effectiveActivityPhase.label.tr,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(fontSize: 11, color: muted),
                              )
                            : const SizedBox.shrink(),
                      ),
                  ],
                ),
              ),
              if (opening || deleting)
                const SizedBox.square(
                  dimension: 15,
                  child: shadcn.CircularProgressIndicator(),
                )
              else
                AppMenuButton<String>(
                  key: ValueKey('agent-history-menu-${item.id}'),
                  semanticLabel: '更多操作'.tr,
                  tooltip: '更多操作'.tr,
                  icon: AppIcon(AppIcons.ellipsis, size: 15, color: muted),
                  items: actions,
                  onSelected: onAction,
                ),
            ],
          ),
        ),
      );
      if (opening || deleting) return row;
      return shadcn.ContextMenu(
        items: appMenuItems(actions, onAction),
        child: row,
      );
    }
    return Row(
      children: [
        Expanded(
          child: shadcn.GhostButton(
            key: ValueKey('agent-history-open-${item.id}'),
            onPressed: deleting || opening ? null : () => _open(item),
            child: SizedBox(
              width: double.infinity,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          item.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (opening)
                        const SizedBox.square(
                          dimension: 14,
                          child: shadcn.CircularProgressIndicator(),
                        ),
                      if (isCurrent) ...[
                        const SizedBox(width: 8),
                        shadcn.OutlineBadge(
                          key: ValueKey('agent-history-current-${item.id}'),
                          child: Text(
                            '当前对话'.tr,
                            style: const TextStyle(fontSize: 10),
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 5),
                  Text(
                    '${item.updatedAt.toLocal().toString().substring(0, 16)} · ${item.model}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 11, color: muted),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    '@count 条消息'.trParams({'count': '${item.messageCount}'}),
                    style: TextStyle(fontSize: 10, color: muted),
                  ),
                ],
              ),
            ),
          ),
        ),
        AppIconButton(
          key: ValueKey('agent-history-rename-${item.id}'),
          semanticLabel: '重命名对话'.tr,
          tooltip: '重命名对话'.tr,
          icon: const AppIcon(AppIcons.pencil, size: 15),
          onPressed: deleting || opening
              ? null
              : () => renameAgentConversation(widget.agent, item),
        ),
        AppIconButton(
          key: ValueKey('agent-history-delete-${item.id}'),
          semanticLabel: '删除对话'.tr,
          tooltip: '删除对话'.tr,
          icon: const AppIcon(AppIcons.trash2, size: 15),
          onPressed: deleting ? null : () => _delete(item),
        ),
      ],
    );
  }
}

class _RenameConversationDialog extends StatefulWidget {
  const _RenameConversationDialog(this.title);
  final String title;

  @override
  State<_RenameConversationDialog> createState() =>
      _RenameConversationDialogState();
}

class _RenameConversationDialogState extends State<_RenameConversationDialog> {
  final _form = GlobalKey<FormState>();
  late final _title = TextEditingController(text: widget.title)
    ..selection = TextSelection(
      baseOffset: 0,
      extentOffset: widget.title.length,
    );

  @override
  void dispose() {
    _title.dispose();
    super.dispose();
  }

  void _submit() {
    if (_form.currentState?.validate() != true) return;
    AppNavigation.closeDialog(result: _title.text.trim());
  }

  @override
  Widget build(BuildContext context) => AppDialog(
    maxWidth: 400,
    title: Text('重命名对话'.tr),
    scrollable: true,
    content: Form(
      key: _form,
      child: AppTextFormField(
        key: const ValueKey('agent-history-title'),
        controller: _title,
        autofocus: true,
        decoration: AppInputDecoration(labelText: '对话标题'.tr),
        validator: (value) {
          final text = value?.trim() ?? '';
          if (text.isEmpty) return '请输入对话标题'.tr;
          if (text.runes.length > AgentController.maxTitleLength) {
            return '对话标题不能超过 @count 个字符'.trParams({
              'count': AgentController.maxTitleLength.toString(),
            });
          }
          return null;
        },
        onFieldSubmitted: (_) => _submit(),
      ),
    ),
    actions: [
      shadcn.OutlineButton(
        onPressed: () => AppNavigation.closeDialog<String>(),
        child: Text('取消'.tr),
      ),
      shadcn.PrimaryButton(
        key: const ValueKey('agent-history-save-title'),
        onPressed: _submit,
        child: Text('保存'.tr),
      ),
    ],
  );
}
