import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/ai/agent_controller.dart';
import '../../domain/ai/agent_conversation.dart';
import '../components/app_dialog.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_text_form_field.dart';
import '../navigation/app_navigation.dart';
import '../theme/app_theme.dart';

class AgentHistoryView extends StatefulWidget {
  const AgentHistoryView({
    required this.agent,
    required this.onBack,
    required this.onOpened,
    required this.onNewChat,
    super.key,
  });
  final AgentController agent;
  final VoidCallback onBack;
  final VoidCallback onOpened;
  final VoidCallback onNewChat;

  @override
  State<AgentHistoryView> createState() => _AgentHistoryViewState();
}

class _AgentHistoryViewState extends State<AgentHistoryView> {
  final _deleting = <String>{};
  final _search = TextEditingController();
  final _searchFocus = FocusNode();
  String? _openingId;
  AgentConversationSummary? _failedOpen;

  @override
  void initState() {
    super.initState();
    widget.agent.loadConversations();
  }

  @override
  void dispose() {
    _search.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  void _clearSearch() {
    _search.clear();
    _searchFocus.requestFocus();
  }

  bool _matches(AgentConversationSummary item, String query) {
    if (query.isEmpty) return true;
    return item.title.toLowerCase().contains(query) ||
        item.model.toLowerCase().contains(query);
  }

  Future<void> _open(AgentConversationSummary item) async {
    setState(() {
      _openingId = item.id;
      _failedOpen = null;
    });
    final opened = await widget.agent.openConversation(
      item.id,
      canApply: () => mounted && _openingId == item.id,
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
    _openingId = null;
    callback();
  }

  Future<void> _delete(AgentConversationSummary conversation) async {
    final confirmed = await AppNavigation.dialog<bool>(
      AppDialog(
        title: Text('删除对话'.tr),
        content: Text(
          '删除对话“@title”？此操作无法撤销。'.trParams({'title': conversation.title}),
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
    await widget.agent.deleteConversation(conversation.id);
    if (mounted) setState(() => _deleting.remove(conversation.id));
  }

  @override
  Widget build(BuildContext context) {
    final agent = widget.agent;
    final colors = shadcn.Theme.of(context).colorScheme;
    final muted = colors.mutedForeground;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () =>
            _leave(widget.onBack),
      },
      child: Focus(
        autofocus: true,
        child: Padding(
          padding: const EdgeInsets.all(10),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 8,
            children: [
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
                  final conversations = agent.conversations.toList();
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
                            : conversations.isEmpty
                            ? Center(child: Text('暂无历史对话'.tr))
                            : ValueListenableBuilder<TextEditingValue>(
                                valueListenable: _search,
                                builder: (context, value, _) {
                                  final query = value.text.trim().toLowerCase();
                                  final filtered = conversations
                                      .where((item) => _matches(item, query))
                                      .toList(growable: false);
                                  return Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.stretch,
                                    children: [
                                      AppTextFormField(
                                        key: const ValueKey(
                                          'agent-history-search',
                                        ),
                                        controller: _search,
                                        focusNode: _searchFocus,
                                        compact: true,
                                        decoration: AppInputDecoration(
                                          hintText: '搜索对话标题或模型'.tr,
                                          suffixIcon: value.text.isEmpty
                                              ? const AppIcon(
                                                  AppIcons.search,
                                                  size: 14,
                                                )
                                              : SizedBox.square(
                                                  dimension: 18,
                                                  child: AppIconButton.text(
                                                    key: const ValueKey(
                                                      'agent-history-search-clear',
                                                    ),
                                                    semanticLabel: '清空搜索'.tr,
                                                    tooltip: '清空搜索'.tr,
                                                    density: shadcn
                                                        .ButtonDensity
                                                        .compact,
                                                    onPressed: _clearSearch,
                                                    icon: const AppIcon(
                                                      AppIcons.x,
                                                      size: 12,
                                                    ),
                                                  ),
                                                ),
                                        ),
                                      ),
                                      const SizedBox(height: 8),
                                      Expanded(
                                        child: filtered.isEmpty
                                            ? Center(
                                                child: Text(
                                                  '无匹配对话'.tr,
                                                  style: TextStyle(
                                                    fontSize: 13,
                                                    color: muted,
                                                  ),
                                                ),
                                              )
                                            : ListView.separated(
                                                key: const ValueKey(
                                                  'agent-history-list',
                                                ),
                                                // 滚动条覆盖列表边缘，为整行及删除按钮预留独立空间。
                                                padding:
                                                    AppTheme.dialogScrollPadding(
                                                      context,
                                                    ),
                                                itemCount: filtered.length,
                                                separatorBuilder: (_, _) =>
                                                    const SizedBox(height: 6),
                                                itemBuilder: (_, index) {
                                                  final item = filtered[index];
                                                  final deleting = _deleting
                                                      .contains(item.id);
                                                  final isCurrent =
                                                      currentId == item.id;
                                                  final opening =
                                                      _openingId == item.id;
                                                  return Row(
                                                    children: [
                                                      Expanded(
                                                        child: shadcn.GhostButton(
                                                          key: ValueKey(
                                                            'agent-history-open-${item.id}',
                                                          ),
                                                          onPressed:
                                                              deleting ||
                                                                  opening
                                                              ? null
                                                              : () =>
                                                                    _open(item),
                                                          child: SizedBox(
                                                            width:
                                                                double.infinity,
                                                            child: Column(
                                                              crossAxisAlignment:
                                                                  CrossAxisAlignment
                                                                      .stretch,
                                                              children: [
                                                                Row(
                                                                  children: [
                                                                    Expanded(
                                                                      child: Text(
                                                                        item.title,
                                                                        maxLines:
                                                                            1,
                                                                        overflow:
                                                                            TextOverflow.ellipsis,
                                                                      ),
                                                                    ),
                                                                    if (opening)
                                                                      const SizedBox.square(
                                                                        dimension:
                                                                            14,
                                                                        child:
                                                                            shadcn.CircularProgressIndicator(),
                                                                      ),
                                                                    if (isCurrent) ...[
                                                                      const SizedBox(
                                                                        width:
                                                                            8,
                                                                      ),
                                                                      shadcn.OutlineBadge(
                                                                        key: ValueKey(
                                                                          'agent-history-current-${item.id}',
                                                                        ),
                                                                        child: Text(
                                                                          '当前对话'
                                                                              .tr,
                                                                          style: const TextStyle(
                                                                            fontSize:
                                                                                10,
                                                                          ),
                                                                        ),
                                                                      ),
                                                                    ],
                                                                  ],
                                                                ),
                                                                const SizedBox(
                                                                  height: 5,
                                                                ),
                                                                Text(
                                                                  '${item.updatedAt.toLocal().toString().substring(0, 16)} · ${item.model}',
                                                                  maxLines: 1,
                                                                  overflow:
                                                                      TextOverflow
                                                                          .ellipsis,
                                                                  style: TextStyle(
                                                                    fontSize:
                                                                        11,
                                                                    color:
                                                                        muted,
                                                                  ),
                                                                ),
                                                                const SizedBox(
                                                                  height: 3,
                                                                ),
                                                                Text(
                                                                  '@count 条消息'
                                                                      .trParams({
                                                                        'count':
                                                                            '${item.messageCount}',
                                                                      }),
                                                                  style: TextStyle(
                                                                    fontSize:
                                                                        10,
                                                                    color:
                                                                        muted,
                                                                  ),
                                                                ),
                                                              ],
                                                            ),
                                                          ),
                                                        ),
                                                      ),
                                                      AppIconButton(
                                                        key: ValueKey(
                                                          'agent-history-delete-${item.id}',
                                                        ),
                                                        semanticLabel:
                                                            '删除对话'.tr,
                                                        tooltip: '删除对话'.tr,
                                                        icon: const AppIcon(
                                                          AppIcons.trash2,
                                                          size: 15,
                                                        ),
                                                        onPressed: deleting
                                                            ? null
                                                            : () =>
                                                                  _delete(item),
                                                      ),
                                                    ],
                                                  );
                                                },
                                              ),
                                      ),
                                    ],
                                  );
                                },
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
}
