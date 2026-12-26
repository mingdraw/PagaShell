part of 'agent_workspace.dart';

/// 管理页与标准工作区使用同一个标签容器，左右工具栏只占用实际重叠的宽度。
class _AiModeTabs extends StatelessWidget {
  const _AiModeTabs({
    required this.pages,
    required this.selectedId,
    required this.windowWidth,
    required this.leadingWidth,
    required this.trailingWidth,
    required this.title,
    required this.onChat,
    required this.child,
  });

  final List<SessionTab> pages;
  final String? selectedId;
  final double windowWidth;
  final double leadingWidth;
  final double trailingWidth;
  final Widget title;
  final VoidCallback onChat;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final controller = Get.find<SessionController>();
    final pane = SessionTabPane(
      key: const ValueKey('ai-management-pane'),
      sessionsById: {
        for (final tab in pages)
          tab.selectedSessionId: controller.sessionById(tab.selectedSessionId)!,
      },
      tabs: pages,
      tabsById: {for (final tab in pages) tab.id: tab},
      activeId: pages
          .firstWhereOrNull((tab) => tab.selectedSessionId == selectedId)
          ?.id,
      onSelectChat: onChat,
      child: child,
    );
    return LayoutBuilder(
      builder: (context, bounds) {
        final side = windowWidth - bounds.maxWidth;
        final left = math.max(0.0, leadingWidth - side);
        // 始终保留标签容器。只有对话时，在可拖动的空白处显示标题。
        final inset =
            left + shadcn.Theme.of(context).scaling + AppTheme.aiTitleLeft;
        final drag =
            (bounds.maxWidth -
                    inset -
                    trailingWidth -
                    AppTheme.sessionTabMinWidth)
                .clamp(0.0, AppTheme.windowDragWidth);
        return Stack(
          fit: StackFit.expand,
          children: [
            WorkspaceHeaderInsets(
              insets: EdgeInsets.only(left: left, right: trailingWidth),
              child: pane,
            ),
            if (pages.isEmpty)
              Positioned(
                top: 0,
                height: AppTheme.windowHeaderHeight,
                left: inset,
                right: trailingWidth + drag,
                child: Align(alignment: Alignment.centerLeft, child: title),
              ),
          ],
        );
      },
    );
  }
}

/// 标题只监听当前对话及历史摘要，命名完成和手动改名都不用重建消息列表。
class _AiConversationTitle extends StatelessWidget {
  const _AiConversationTitle({
    required this.agent,
    required this.floating,
    required this.onNewChat,
  });

  final AgentController agent;
  final bool floating;
  final VoidCallback onNewChat;

  @override
  Widget build(BuildContext context) => Obx(() {
    final id = agent.currentConversationId.value;
    if (id == null) return const SizedBox.shrink();
    final item = agent.conversations.firstWhereOrNull((item) => item.id == id);
    if (item == null || item.title.isEmpty) return const SizedBox.shrink();
    final title = Row(
      key: ValueKey(floating ? 'ai-floating-title' : 'ai-window-title'),
      mainAxisSize: MainAxisSize.min,
      children: [
        Flexible(
          child: IgnorePointer(
            child: Text(
              item.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: floating
                  ? AppTheme.workbenchPanelTitleStyle
                  : AppTheme.workbenchPanelTitleStyle.copyWith(fontSize: 14),
            ),
          ),
        ),
        WindowHeaderButton(
          child: AppMenuButton<String>(
            key: const ValueKey('ai-title-menu'),
            icon: const AppIcon(AppIcons.chevronDown, size: 14),
            semanticLabel: '更多操作'.tr,
            tooltip: '更多操作'.tr,
            items: [('rename', '重命名'.tr), ('new', '新对话'.tr)],
            icons: const {'new': AppIcons.squarePen},
            onSelected: (action) {
              if (action == 'rename') {
                unawaited(renameAgentConversation(agent, item));
              } else if (action == 'new') {
                onNewChat();
              }
            },
          ),
        ),
      ],
    );
    if (!floating) return title;
    final background = AppTheme.isGlass(context)
        ? AppTheme.workbenchCanvas(context).withValues(alpha: 1)
        : AppTheme.workbenchHeader(context);
    return Stack(
      children: [
        Positioned.fill(
          child: IgnorePointer(
            child: DecoratedBox(
              key: const ValueKey('ai-title-fade'),
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    background,
                    background.withValues(alpha: 0.95),
                    background.withValues(alpha: 0.25),
                    background.withValues(alpha: 0),
                  ],
                  stops: const [0, 0.35, 0.8, 1],
                ),
              ),
            ),
          ),
        ),
        SizedBox(
          height: AppTheme.aiTitleHeight,
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: AppTheme.aiTitleLeft,
            ),
            child: Align(alignment: Alignment.centerLeft, child: title),
          ),
        ),
      ],
    );
  });
}
