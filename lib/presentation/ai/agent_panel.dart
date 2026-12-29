import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/ai/agent_api_codec.dart';
import '../../application/ai/agent_controller.dart';
import '../../application/ai/ai_settings_controller.dart';
import '../../application/ai/remote_code_schema.dart';
import '../../application/hosts/host_controller.dart';
import '../../application/session/session.dart';
import '../../application/session/session_controller.dart';
import '../../domain/ai/agent_skill.dart';
import '../../domain/ai/ai_model.dart';
import '../../domain/entities/host.dart';
import '../../domain/entities/host_tree_item.dart';
import '../../domain/entities/settings_tab.dart';
import '../components/app_copy_button.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_list_row.dart';
import '../components/app_menu.dart';
import '../components/app_panel_drill_down.dart';
import '../components/src/confirmation_dialog.dart';
import '../navigation/app_navigation.dart';
import '../navigation/app_notice.dart';
import '../rdp/rdp_certificate_prompt.dart';
import '../settings/settings_page.dart';
import '../shell/agent_sidebar_scope.dart';
import '../shell/connect_flow.dart';
import '../shell/widgets/host_tree_drag.dart';
import '../theme/app_theme.dart';
import '../workbench/workbench_controls.dart';
import '../workbench/workbench_icon_well.dart';
import 'agent_action_cards.dart';
import 'agent_context_indicator.dart';
import 'agent_history_view.dart';
import 'agent_input_controller.dart';
import 'agent_message_body.dart';
import 'agent_session_actions.dart';
import 'agent_session_input.dart';
import 'agent_slash_command.dart';
import 'agent_welcome.dart';

class const AgentPanel({
  final VoidCallback? onShowHistory,
  final ValueChanged<Session>? onShowStatus,
  final Widget? floatingTitle,
  super.key,
}) extends StatefulWidget {
  bool get primary => onShowHistory != null;
  double get _titleInset => primary ? AppTheme.aiTitleHeight : 0;
  @override
  State<AgentPanel> createState() => AgentPanelState();
}

// The active request identifies the listener and guards late connection results.
class _OpeningHost(final String name, final String? newHostId) {
  Worker? worker;
  bool pending = false;
}

class AgentPanelState extends State<AgentPanel> {
  static const _maxMessageLength = 20000;
  static const _bottomTolerance = 1.0;
  final _input = AgentInputController();
  final _sessionInput = GlobalKey<AgentSessionInputState>();
  final _focus = FocusNode();
  final _scroll = ScrollController();
  final _activityExpanded = Expando<bool>();
  final _processExpanded = Expando<({bool finished, bool expanded})>();
  late final AgentController _agent = Get.find<AgentController>();
  late final Worker _entries;
  late final StreamSubscription<DesktopVisionNotice> _visionWarnings;
  late final Worker _projectChanges;
  final _stickToBottom = ValueNotifier<bool>(true);
  final _modelPopover = shadcn.OverlayController();
  bool _bottomScheduled = false;
  bool _confirmingFullAccess = false;
  bool _showingHistory = false;
  _OpeningHost? _opening;

  bool attachingHost(String id) => _opening?.newHostId == id;
  bool get canRestoreConversation => _input.text.isEmpty && _opening == null;

  void focusInput() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_showingHistory && _focus.canRequestFocus) {
        _focus.requestFocus();
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void resetDraft() {
    _clearOpening();
    _closeHistory(clearDraft: true);
    _scrollToBottom();
  }

  @override
  void didUpdateWidget(AgentPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.primary != widget.primary) {
      _modelPopover.close();
      _showingHistory = false;
    }
  }

  void _showHistory() {
    if (widget.onShowHistory case final show?) {
      show();
      return;
    }
    _modelPopover.close();
    _focus.unfocus();
    setState(() => _showingHistory = true);
  }

  void _closeHistory({bool clearDraft = false}) {
    if (clearDraft) _input.clear();
    setState(() => _showingHistory = false);
    focusInput();
  }

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_onScroll);
    _visionWarnings = _agent.visionWarnings.listen((notice) {
      if (mounted) {
        AppNotice.warning(
          notice.warning.message.trParams({'model': notice.model}),
        );
      }
    });
    _projectChanges = _agent.watchProject(() {
      _input.clear();
      if (_showingHistory && mounted) _closeHistory();
    });
    _entries = ever(_agent.entries, (_) {
      if (!mounted) return;
      if (_agent.entries.isEmpty) {
        _stickToBottom.value = true;
      } else {
        _scheduleScrollToBottom();
      }
    });
    _scheduleScrollToBottom();
  }

  void _onScroll() {
    if (!_scroll.hasClients) return;
    final position = _scroll.position;
    if (!position.hasContentDimensions) return;
    // A wheel or trackpad can move only a few pixels per event. Even this
    // small move away from the bottom must cancel a pending follow.
    _stickToBottom.value = position.extentAfter <= _bottomTolerance;
  }

  void _scrollToBottom() {
    _stickToBottom.value = true;
    _scheduleScrollToBottom();
  }

  void _toggleActivity(AgentEntry owner, bool expanded, {bool? finished}) {
    // 展开长记录时，让用户从点开的地方开始读。
    if (expanded) _stickToBottom.value = false;
    setState(() {
      if (finished == null) {
        _activityExpanded[owner] = expanded;
      } else {
        _processExpanded[owner] = (finished: finished, expanded: expanded);
      }
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _onScroll();
    });
  }

  void _scheduleScrollToBottom() {
    if (!_stickToBottom.value || _bottomScheduled) return;
    _bottomScheduled = true;
    final binding = WidgetsBinding.instance;
    binding.addPostFrameCallback((_) {
      _bottomScheduled = false;
      if (!mounted || !_stickToBottom.value || !_scroll.hasClients) return;
      final position = _scroll.position;
      if (position.pixels != position.maxScrollExtent) {
        position.jumpTo(position.maxScrollExtent);
      }
    });
    binding.ensureVisualUpdate();
  }

  @override
  void dispose() {
    _clearOpening();
    _entries.dispose();
    unawaited(_visionWarnings.cancel());
    _projectChanges.dispose();
    _scroll.removeListener(_onScroll);
    _stickToBottom.dispose();
    _modelPopover.dispose();
    _input.dispose();
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _insertToTerminal(String code) {
    if (_agent.project != null) return;
    if (widget.primary &&
        !(AgentSidebarScope.read(context)?.workspaceVisible ?? false)) {
      AppNotice.error('请先切换到要填入的 SSH 终端');
      return;
    }
    final sessions = Get.isRegistered<SessionController>()
        ? Get.find<SessionController>()
        : null;
    final id = sessions?.activeSessionId.value;
    showAgentTerminalInsertResult(
      id == null
          ? TerminalInsertResult.unavailable
          : sessions!.insertTextToSession(id, code),
      unavailable: '请先切换到要填入的 SSH 终端',
    );
  }

  /// 将终端选区追加为可编辑的草稿，保留已有输入。
  void quoteTerminalSelection(String text) {
    if (_agent.project != null) {
      AppNotice.error('请先退出临时项目对话');
      return;
    }
    final selection = text.trimRight();
    if (selection.isEmpty) return;
    final quote = selection.split('\n').map((line) => '> $line').join('\n');
    final draft = _input.text;
    final separator = draft.isEmpty ? '' : '\n\n';
    final updated = '$draft$separator$quote\n\n';
    if (updated.length > _maxMessageLength) {
      AppNotice.error('消息过长，请缩短后发送');
      return;
    }
    _input.value = TextEditingValue(
      text: updated,
      selection: TextSelection.collapsed(offset: updated.length),
    );
    if (_showingHistory) {
      _closeHistory();
    } else {
      _focus.requestFocus();
    }
  }

  Host? _droppedHost(HostTreeItem item) {
    if (item is! ServiceTerminalDrag ||
        _agent.project != null ||
        !Get.isRegistered<HostController>()) {
      return null;
    }
    return Get.find<HostController>().byId(item.id);
  }

  void attachSession(Session session) {
    if (!mounted || !_agent.canReferenceSession(session)) return;
    if (_input.sessions.any((item) => identical(item, session))) {
      _focus.requestFocus();
      return;
    }
    final hadText = _input.text.isNotEmpty;
    final reference = AgentSessionInput.referenceForSession(
      session,
      _agent.selectableSessions,
    );
    _input.insertSession(session, reference, const TextRange.collapsed(0));
    if (hadText) {
      _input.selection = TextSelection.collapsed(offset: _input.text.length);
    }
    _focus.requestFocus();
  }

  void _clearOpening() {
    _opening?.worker?.dispose();
    _opening = null;
  }

  /// Open (or reuse/focus) a configured service and attach its `@session`
  /// reference to the AI input box so the user can ask about or adjust it.
  Future<void> openAndAttachHost(Host host) async {
    if (_agent.project != null) {
      AppNotice.error('请先退出临时项目对话');
      return;
    }
    if (_showingHistory) _closeHistory();
    if (!Get.isRegistered<SessionController>()) return;
    final sessions = Get.find<SessionController>();
    final effectiveHost = sessions.connectionHost(host);
    if (effectiveHost.supportsSshChannels && !_agent.useSshTerminal) {
      _clearOpening();
      final opening = _OpeningHost(host.name, host.id);
      setState(() => _opening = opening);
      bool cancelled() => !mounted || !identical(_opening, opening);
      try {
        final outcome = await _agent.connectBackgroundHost(
          host.id,
          cancelled: cancelled,
        );
        if (cancelled()) return;
        if (outcome.session case final session?) {
          attachSession(session);
        } else {
          AppNotice.error(
            outcome.hostKeyRejected
                ? '后台 SSH 连接已拒绝，请先在终端核验主机指纹。'
                : '后台 SSH 连接失败，请检查网络和已保存的凭据。',
          );
        }
      } on Object {
        if (!cancelled()) AppNotice.error('后台 SSH 连接失败，请检查网络和已保存的凭据。');
      } finally {
        if (!cancelled()) setState(_clearOpening);
      }
      return;
    }
    final expectedKind = effectiveHost.isDesktop
        ? SessionKind.remoteDesktop
        : SessionKind.terminal;
    bool matches(Session s) =>
        s.host.id == effectiveHost.id &&
        s.kind == expectedKind &&
        (expectedKind != SessionKind.terminal ||
            s.host.moshEnabled == effectiveHost.moshEnabled);
    bool usable(Session s) => matches(s) && s.phase == SessionPhase.ready;
    final active = sessions.activeSession;
    final ready = active != null && usable(active)
        ? active
        : sessions.sessions.firstWhereOrNull(usable);
    if (ready != null) {
      if (!widget.primary) sessions.activate(ready.id);
      attachSession(ready);
      return;
    }
    final alive = sessions.sessions.firstWhereOrNull(
      (s) => matches(s) && s.phase.isAlive,
    );
    if (alive != null && !widget.primary) sessions.activate(alive.id);
    if (!mounted) return;

    _clearOpening();
    final opening = _OpeningHost(
      host.name,
      alive == null ? effectiveHost.id : null,
    );
    final existingIds = {
      if (alive == null)
        for (final s in sessions.sessions) s.id,
    };
    bool current() => mounted && identical(_opening, opening);
    Session? createdIn(SessionPhase phase) =>
        sessions.sessions.firstWhereOrNull(
          (s) => !existingIds.contains(s.id) && matches(s) && s.phase == phase,
        );

    void check() {
      if (!current()) return;
      final session = alive == null
          ? createdIn(SessionPhase.hostKeyPending)
          : sessions.sessionById(alive.id);
      // A reused session has no connect future. Its state drives completion.
      if (alive != null &&
          (session == null ||
              !session.phase.isAlive ||
              session.phase == SessionPhase.ready)) {
        setState(_clearOpening);
        if (session != null && _agent.canReferenceSession(session)) {
          attachSession(session);
        } else if (widget.primary && session?.phase == SessionPhase.failed) {
          sessions.activate(alive.id);
        }
        return;
      }
      final pending = session?.phase == SessionPhase.hostKeyPending;
      if (opening.pending == pending) return;
      setState(() => opening.pending = pending);
      // SSH 指纹确认在终端页内，不能让它留在已收起的工作区里。
      if (widget.primary && pending) sessions.activate(session!.id);
    }

    opening.worker = ever(sessions.sessions, (_) => check());
    setState(() => _opening = opening);
    if (alive != null) {
      check();
      return;
    }
    try {
      await connectToHost(context, host);
      if (!current()) return;
    } finally {
      if (current()) setState(_clearOpening);
    }
    final opened =
        sessions.sessions.firstWhereOrNull(
          (s) =>
              !existingIds.contains(s.id) &&
              s.host.id == effectiveHost.id &&
              _agent.canReferenceSession(s),
        ) ??
        switch (sessions.activeSession) {
          final active?
              when matches(active) && _agent.canReferenceSession(active) =>
            active,
          _ => null,
        };
    if (opened != null) {
      attachSession(opened);
    } else if (widget.primary) {
      final failed = createdIn(SessionPhase.failed);
      if (failed != null) sessions.activate(failed.id);
    }
  }

  void _send() {
    if (_input.text.trim().isEmpty ||
        (_input.value.composing.isValid &&
            !_input.value.composing.isCollapsed)) {
      return;
    }
    final text = _input.text;
    if (AgentSlashCommand.parse(text) case final action?) {
      unawaited(_runCommand(action.command, action.argument));
      return;
    }
    if (_agent.currentModel == null) return;
    if (text.trim().length > _maxMessageLength) {
      _agent.error.value = '消息过长，请缩短后发送';
      return;
    }
    final targets = _input.sessions;
    final labels = _input.referenceLabels;
    final mentions = [
      for (final mention in _input.mentions)
        AgentSessionMentionRange(
          start: mention.range.start,
          end: mention.range.end,
          session: mention.session,
        ),
    ];
    _scrollToBottom();
    _input.clear();
    _focus.requestFocus();
    unawaited(
      _agent.send(
        text,
        referencedSessions: targets,
        referenceLabels: labels,
        mentions: mentions,
      ),
    );
  }

  void _recallQueued(AgentQueuedItem item) {
    final existing = _input.text;
    final hasExisting = existing.trim().isNotEmpty;
    final combined = hasExisting ? '$existing\n${item.text}' : item.text;
    if (combined.length > _maxMessageLength) {
      AppNotice.error('消息过长，请缩短后发送');
      return;
    }
    final recalled = _agent.recallQueued(item.id);
    if (recalled == null) return;
    final offset = hasExisting ? existing.length + 1 : 0;
    final restoredMentions = <AgentSessionMention>[
      if (hasExisting) ..._input.mentions,
      for (final mention in recalled.mentions)
        if (_agent.canReferenceSession(mention.session))
          AgentSessionMention(
            range: TextRange(
              start: mention.start + offset,
              end: mention.end + offset,
            ),
            session: mention.session,
          ),
    ];
    _input.restoreDraft(combined, restoredMentions);
    if (_showingHistory) {
      _closeHistory();
    } else {
      _focus.requestFocus();
    }
  }

  void _sendQueuedNow(AgentQueuedItem item) {
    if (_agent.sendQueuedNow(item.id)) _scrollToBottom();
  }

  void _deleteQueued(AgentQueuedItem item) {
    _agent.removeQueued(item.id);
  }

  @override
  Widget build(BuildContext context) {
    final settings = Get.find<AiSettingsController>();
    final colors = shadcn.Theme.of(context).colorScheme;
    return ColoredBox(
      key: const ValueKey('agent-panel'),
      color: widget.primary
          ? const Color(0x00000000)
          : AppTheme.shellSidebar(context),
      child: DragTarget<HostTreeItem>(
        key: const ValueKey('agent-service-drop'),
        onWillAcceptWithDetails: (details) =>
            _droppedHost(details.data) != null,
        onAcceptWithDetails: (details) {
          if (_droppedHost(details.data) case final host?) {
            unawaited(openAndAttachHost(host));
          }
        },
        builder: (context, candidates, _) {
          final hovered = candidates.isEmpty
              ? null
              : _droppedHost(candidates.first!);
          return Stack(
            fit: StackFit.expand,
            children: [
              AppPanelDrillDown(
                panel: _conversation(settings, colors),
                details: _showingHistory
                    ? AgentHistoryView(
                        agent: _agent,
                        onBack: _closeHistory,
                        onOpened: () => _closeHistory(clearDraft: true),
                        onNewChat: () {
                          _agent.clear();
                          _closeHistory(clearDraft: true);
                        },
                      )
                    : null,
              ),
              if (widget.primary)
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  height: AppTheme.aiTitleFadeHeight,
                  child: _conversationHeader(colors),
                ),
              if (hovered != null)
                Positioned.fill(
                  child: IgnorePointer(
                    child: DecoratedBox(
                      key: const ValueKey('agent-service-drop-overlay'),
                      decoration: BoxDecoration(
                        color: colors.primary.withValues(alpha: 0.06),
                        border: Border.all(color: colors.primary, width: 2),
                      ),
                      child: Center(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: AppTheme.surface(context),
                              border: Border.all(
                                color: colors.primary.withValues(alpha: 0.5),
                              ),
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 10,
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  AppIcon(
                                    AppIcons.forHost(hovered),
                                    size: 15,
                                    color: colors.primary,
                                  ),
                                  const SizedBox(width: 8),
                                  Flexible(
                                    child: Text(
                                      '松开以打开「@name」并关联到对话'.trParams({
                                        'name': hovered.name,
                                      }),
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w500,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }

  // The gradient and the usage label stay in the same row when the title
  // moves up to the window header. Leave the welcome screen unobstructed.
  Widget _conversationHeader(shadcn.ColorScheme colors) => Obx(() {
    if (_agent.currentConversationId.value == null && _agent.entries.isEmpty) {
      return const SizedBox.shrink();
    }
    return Stack(
      key: const ValueKey('ai-conversation-header'),
      fit: StackFit.expand,
      children: [
        _titleFade(context),
        Positioned(
          top: 0,
          left: AppTheme.aiTitleLeft,
          right: AppTheme.aiTitleLeft,
          height: AppTheme.aiTitleHeight,
          child: _heading(widget.floatingTitle, colors),
        ),
      ],
    );
  });

  Widget _titleFade(BuildContext context) {
    final background = AppTheme.isGlass(context)
        ? AppTheme.workbenchCanvas(context).withValues(alpha: 1)
        : AppTheme.workbenchHeader(context);
    return IgnorePointer(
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
    );
  }

  Widget _standardTitle() => Obx(() {
    final title = _agent.currentConversation?.title.trim() ?? '';
    final label = Text(
      title.isEmpty ? 'AI助手'.tr : title,
      key: const ValueKey('agent-conversation-title'),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: const TextStyle(fontWeight: FontWeight.w600),
    );
    if (title.isEmpty) return label;
    return shadcn.Tooltip(
      tooltip: (context) => AppTheme.tooltip(context, child: Text(title)),
      child: label,
    );
  });

  // Both layouts share one line, with the usage readout at the right edge.
  Widget _heading(Widget? title, shadcn.ColorScheme colors) => LayoutBuilder(
    builder: (context, bounds) => Row(
      children: [
        Expanded(
          child: Align(
            alignment: Alignment.centerLeft,
            widthFactor: 1,
            heightFactor: 1,
            child: title,
          ),
        ),
        Obx(() => _contextInfo(context, colors, bounds.maxWidth)),
      ],
    ),
  );

  Widget _conversation(
    AiSettingsController settings,
    shadcn.ColorScheme colors,
  ) => Column(
    children: [
      if (!widget.primary)
        Padding(
          key: const ValueKey('agent-standard-toolbar'),
          padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
          child: Row(
            children: [
              const AppIcon(AppIcons.bot, size: 17),
              const SizedBox(width: 8),
              Expanded(child: _heading(_standardTitle(), colors)),
              Obx(
                () => _agent.project != null
                    ? const SizedBox.shrink()
                    : AppIconButton(
                        key: const ValueKey('agent-history'),
                        semanticLabel: '历史对话'.tr,
                        tooltip: '历史对话'.tr,
                        icon: const AppIcon(
                          AppIcons.history,
                          size: AppTheme.toolbarIconSize,
                        ),
                        onPressed: _showHistory,
                      ),
              ),
              AppIconButton(
                key: const ValueKey('agent-new-chat'),
                semanticLabel: '新对话'.tr,
                tooltip: '新对话'.tr,
                icon: const AppIcon(
                  AppIcons.squarePen,
                  size: AppTheme.toolbarIconSize,
                ),
                onPressed: () {
                  _agent.clear();
                  _input.clear();
                },
              ),
              AppIconButton(
                semanticLabel: 'AI 设置'.tr,
                tooltip: 'AI 设置'.tr,
                icon: const AppIcon(
                  AppIcons.settings2,
                  size: AppTheme.toolbarIconSize,
                ),
                onPressed: () => openSettingsPage(tab: SettingsTab.ai),
              ),
            ],
          ),
        ),
      Expanded(
        child: Align(
          alignment: Alignment.topCenter,
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: widget.primary
                  ? AppTheme.aiChatMaxWidth
                  : double.infinity,
            ),
            child: widget.primary
                ? LayoutBuilder(
                    builder: (context, size) => _conversationBody(
                      settings,
                      colors,
                      inset: AppTheme.workbenchHorizontalPadding(size.maxWidth),
                      compact:
                          size.maxWidth <
                          440 * MediaQuery.textScalerOf(context).scale(12) / 12,
                    ),
                  )
                : _conversationBody(settings, colors),
          ),
        ),
      ),
    ],
  );

  bool get _showHistoryError =>
      _agent.project == null && _agent.historyError.value != null;

  // Older conversations only stored a flag, without a point in the timeline.
  bool get _legacyCompaction =>
      _agent.historyTrimmed.value &&
      !_agent.entries.any((entry) => entry.kind == AgentEntryKind.compaction);

  Widget _contextInfo(
    BuildContext context,
    shadcn.ColorScheme colors,
    double available,
  ) {
    final usage = _agent.inputUsage.value;
    final legacy = _legacyCompaction;
    if (usage == null && !legacy) return const SizedBox.shrink();
    final rate = usage?.hitRate;
    final percent = rate == null ? null : (rate * 100).toStringAsFixed(1);
    final total = usage == null
        ? null
        : '累计输入 @count Token'.trParams({'count': usage.input.toString()});
    final status = [
      if (legacy) (_agent.remoteSummary.value ? '上下文已远程压缩' : '上下文已本地压缩').tr,
      if (percent != null)
        '缓存命中 @rate%'.trParams({'rate': percent})
      else
        ?total,
    ];
    final details = [
      if (_agent.historyTrimmed.value) '对话原文仍可在聊天记录中查看'.tr,
      if (rate != null) ?total,
      if (usage != null)
        rate == null
            ? '服务商未返回缓存用量'.tr
            : '缓存读取 @cached / @measured Token，仅统计返回缓存用量的请求'.trParams({
                'cached': usage.cached.toString(),
                'measured': usage.measured.toString(),
              }),
    ];
    final full = status.join(' · ');
    final width = available * (widget.primary ? 0.50 : 0.58);
    final padding = EdgeInsets.only(left: 8, right: widget.primary ? 0 : 6);
    final style = DefaultTextStyle.of(context).style
        .copyWith(fontSize: 11, color: colors.mutedForeground);
    // Keep the percentage readable even with a long translation or large type.
    bool fits(String text) =>
        TextPainter.computeWidth(
          text: TextSpan(text: text, style: style),
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
          maxLines: 1,
        ) <=
        width - padding.horizontal;
    var label = full;
    if ((status.length > 1 || percent != null) && !fits(full)) {
      label = status.last;
      if (percent != null && (label == full || !fits(label))) {
        label = '$percent%';
      }
    }
    return ConstrainedBox(
      constraints: BoxConstraints(maxWidth: width),
      child: Padding(
        padding: padding,
        child: shadcn.Tooltip(
          tooltip: (context) => AppTheme.tooltip(
            context,
            child: Text([full, ...details].join('\n')),
          ),
          child: Text(
            label,
            key: const ValueKey('agent-context-info'),
            semanticsLabel: label == full ? null : full,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: style,
          ),
        ),
      ),
    );
  }

  Widget _conversationBody(
    AiSettingsController settings,
    shadcn.ColorScheme colors, {
    double inset = 12,
    bool compact = false,
  }) => Column(
    mainAxisAlignment: widget.primary
        ? MainAxisAlignment.center
        : MainAxisAlignment.start,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Obx(
        () => !_showHistoryError
            ? const SizedBox.shrink()
            : Padding(
                padding: EdgeInsets.fromLTRB(12, widget._titleInset, 12, 0),
                child: shadcn.GhostButton(
                  onPressed: _showHistory,
                  child: Text(
                    _agent.historyError.value!.tr,
                    style: TextStyle(fontSize: 11, color: colors.destructive),
                  ),
                ),
              ),
      ),
      const SizedBox(height: 6),
      Flexible(
        fit: widget.primary ? FlexFit.loose : FlexFit.tight,
        child: Obx(() {
          final entries = _agent.entries();
          if (entries.isEmpty) {
            if (widget.primary && _agent.project == null) {
              return Padding(
                padding: EdgeInsets.symmetric(horizontal: inset),
                child: AgentWelcomeHeader(
                  onConfigure: _agent.currentModel == null
                      ? () => openSettingsPage(tab: SettingsTab.ai)
                      : null,
                ),
              );
            }
            return _welcome();
          }
          final rows = _messageRows(entries);
          final rowIndices = {
            for (var i = 0; i < rows.length; i++) rows[i].key: i,
          };
          return Stack(
            fit: StackFit.expand,
            children: [
              NotificationListener<ScrollMetricsNotification>(
                onNotification: (notification) {
                  if (notification.depth == 0 &&
                      notification.metrics.extentAfter > 0) {
                    _scheduleScrollToBottom();
                  }
                  return false;
                },
                child: ListView.builder(
                  key: const ValueKey('agent-messages'),
                  controller: _scroll,
                  // 只在开头留空，滚动时正文从悬浮标题下方穿过。
                  padding: EdgeInsets.fromLTRB(
                    inset,
                    12 + (_showHistoryError ? 0 : widget._titleInset),
                    inset,
                    12,
                  ),
                  itemCount: rows.length,
                  findChildIndexCallback: (key) => rowIndices[key],
                  itemBuilder: (context, index) {
                    final row = rows[index];
                    return KeyedSubtree(key: row.key, child: row.build());
                  },
                ),
              ),
              Positioned(
                left: 0,
                right: 0,
                bottom: 10,
                child: ValueListenableBuilder<bool>(
                  valueListenable: _stickToBottom,
                  builder: (context, sticky, child) =>
                      sticky ? const SizedBox.shrink() : child!,
                  child: Center(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: AppTheme.isGlass(context)
                            ? shadcn.Theme.of(context).colorScheme.popover
                            : AppTheme.surface(context),
                        borderRadius: BorderRadius.circular(16),
                        boxShadow: const [
                          BoxShadow(color: Color(0x33000000), blurRadius: 8),
                        ],
                      ),
                      child: shadcn.OutlineButton(
                        key: const ValueKey('agent-scroll-bottom'),
                        size: shadcn.ButtonSize.small,
                        onPressed: _scrollToBottom,
                        leading: const AppIcon(AppIcons.arrowDown, size: 13),
                        child: Text('回到底部'.tr),
                      ),
                    ),
                  ),
                ),
              ),
              Obx(
                () => switch (_agent.pendingDesktopCertificate.value) {
                  final session? => RdpToolCertificateCard(
                    session,
                    inChat: true,
                  ),
                  null => const SizedBox.shrink(),
                },
              ),
            ],
          );
        }),
      ),
      Obx(
        () => _agent.busy.value
            ? _AgentActivityBar(agent: _agent)
            : const SizedBox.shrink(),
      ),
      Obx(
        () => !_agent.canContinueTurn.value
            ? const SizedBox.shrink()
            : Padding(
                padding: const EdgeInsets.fromLTRB(12, 2, 12, 8),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        '已达到单轮工具步数上限（24 步），已保留完成的步骤。'.tr,
                        style: const TextStyle(fontSize: 11),
                      ),
                    ),
                    const SizedBox(width: 8),
                    shadcn.OutlineButton(
                      key: const ValueKey('agent-continue'),
                      size: shadcn.ButtonSize.small,
                      onPressed: () => unawaited(_agent.continueLastTurn()),
                      child: Text('继续执行'.tr),
                    ),
                  ],
                ),
              ),
      ),
      _AgentRequestNotice(agent: _agent),
      if (_opening case final opening?)
        Container(
          key: const ValueKey('agent-opening-host'),
          margin: const EdgeInsets.fromLTRB(12, 0, 12, 8),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          decoration: BoxDecoration(
            color: opening.pending
                ? AppTheme.serverStatusWarningColor.withValues(alpha: 0.08)
                : AppTheme.surface(context),
            border: Border.all(
              color: opening.pending
                  ? AppTheme.serverStatusWarningColor.withValues(alpha: 0.35)
                  : AppTheme.border(context),
            ),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            children: [
              opening.pending
                  ? const AppIcon(
                      AppIcons.shieldAlert,
                      size: 14,
                      color: AppTheme.serverStatusWarningColor,
                    )
                  : _AgentThinkingDots(color: colors.primary),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  (opening.pending ? '正在等待确认「@name」的主机指纹…' : '正在打开「@name」…')
                      .trParams({'name': opening.name}),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    color: opening.pending
                        ? AppTheme.serverStatusWarningColor
                        : colors.foreground,
                  ),
                ),
              ),
            ],
          ),
        ),
      Container(
        margin: widget.primary
            ? EdgeInsets.fromLTRB(inset, 8, inset, inset)
            : null,
        decoration: widget.primary
            ? null
            : BoxDecoration(
                border: Border(
                  top: BorderSide(color: AppTheme.border(context)),
                ),
              ),
        padding: widget.primary ? EdgeInsets.zero : const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Obx(
              () => _agent.modesError.value == null
                  ? const SizedBox.shrink()
                  : Row(
                      children: [
                        Expanded(
                          child: Text(
                            _agent.modesError.value!.tr,
                            key: const ValueKey('agent-modes-error'),
                            style: TextStyle(
                              fontSize: 11,
                              color: colors.destructive,
                            ),
                          ),
                        ),
                        shadcn.GhostButton(
                          onPressed: _agent.retryModes,
                          size: shadcn.ButtonSize.small,
                          child: Text('重试'.tr),
                        ),
                      ],
                    ),
            ),
            Obx(() {
              final items = _agent.queuedItems;
              if (items.isEmpty) return const SizedBox.shrink();
              return Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: _AgentQueueDock(
                  items: items,
                  onSendNow: _sendQueuedNow,
                  onEdit: _recallQueued,
                  onDelete: _deleteQueued,
                ),
              );
            }),
            CallbackShortcuts(
              bindings: {
                const SingleActivator(LogicalKeyboardKey.enter, control: true):
                    _send,
                const SingleActivator(LogicalKeyboardKey.enter, meta: true):
                    _send,
              },
              child: Obx(() {
                final hasApi = settings.state.value.apiConfig != null;
                final queuing = _agent.busy.value;
                return AgentSessionInput(
                  key: _sessionInput,
                  primary: widget.primary,
                  agent: _agent,
                  controller: _input,
                  focusNode: _focus,
                  onSend: _send,
                  modeControls: _ComposerControlsRow(
                    model: _modelSelector(),
                    reasoning: _reasoningSelector(compact: compact),
                    access: _accessSelector(),
                  ),
                  sendButton: ValueListenableBuilder<TextEditingValue>(
                    valueListenable: _input,
                    builder: (context, value, _) {
                      final canSend =
                          (hasApi ||
                              AgentSlashCommand.parse(value.text) != null) &&
                          value.text.trim().isNotEmpty;
                      if (widget.primary) {
                        return WorkbenchPrimaryButton(
                          buttonKey: const ValueKey('agent-send'),
                          icon: queuing ? null : AppIcons.send,
                          iconOnly: compact && !queuing,
                          label: (queuing ? '加入队列' : '发送').tr,
                          onPressed: canSend ? _send : null,
                        );
                      }
                      return shadcn.PrimaryButton(
                        key: const ValueKey('agent-send'),
                        onPressed: canSend ? _send : null,
                        size: shadcn.ButtonSize.small,
                        child: Text((queuing ? '加入队列' : '发送').tr),
                      );
                    },
                  ),
                );
              }),
            ),
          ],
        ),
      ),
      if (widget.primary)
        Obx(() {
          if (_agent.entries.isNotEmpty ||
              _agent.project != null ||
              _agent.currentModel == null) {
            return const SizedBox.shrink();
          }
          return Padding(
            padding: EdgeInsets.fromLTRB(inset, 0, inset, 8),
            child: AgentPromptActions(onInsert: _insertPrompt),
          );
        }),
    ],
  );

  Future<void> _runCommand(AgentSlashCommand command, String argument) async {
    final anchor = _sessionInput.currentContext;
    if (anchor == null) return;
    final draft = _input.text;
    void clearCommand() {
      if (_input.text != draft) return;
      _input.clear();
      _focus.requestFocus();
    }

    switch (command) {
      case AgentSlashCommand.compact:
        if (argument.isNotEmpty) {
          AppNotice.error('压缩指令无需参数');
          return;
        }
        clearCommand();
        await compactAgentContext(_agent);
      case AgentSlashCommand.model:
        final current = _agent.currentModel;
        if (current == null || argument.isEmpty) {
          clearCommand();
          await _openModelPicker(anchor);
          return;
        }
        try {
          final models = await _agent.ensureCachedModels();
          if (!mounted ||
              _input.text != draft ||
              _agent.currentModel?.secretRef != current.secretRef) {
            return;
          }
          if (!models.contains(argument)) {
            AppNotice.error('未找到该模型，请输入 /model 查看可用模型');
            return;
          }
          clearCommand();
          await _selectActiveModel(argument);
        } on AgentApiException catch (error) {
          if (mounted) AppNotice.error(error.message);
        } on Object {
          if (mounted) AppNotice.error('模型列表获取失败，请检查 API 地址或手动填写模型 ID');
        }
      case AgentSlashCommand.reasoning:
        final options = _agent.reasoningOptions;
        if (!_agent.modesLoaded || options.length < 2) {
          AppNotice.error('当前模型不支持切换思考模式');
          return;
        }
        if (argument.isEmpty) {
          clearCommand();
          _openReasoningPicker(anchor);
          return;
        }
        final value = switch (argument.toLowerCase()) {
          'off' || '关闭' || '關閉' => 'none',
          'on' || '开启' || '開啟' => 'enabled',
          '自动' || '自動' => 'auto',
          final name => name,
        };
        final effort = options
            .where(
              (option) =>
                  option.name == value ||
                  option.label == value ||
                  option.label.tr.toLowerCase() == value,
            )
            .firstOrNull;
        if (effort == null) {
          AppNotice.error('此思考强度不可用，请输入 /reasoning 查看可用选项');
          return;
        }
        clearCommand();
        _agent.selectReasoningEffort(effort);
    }
  }

  Future<void> _selectActiveModel(String modelId) async {
    _modelPopover.close();
    try {
      await _agent.selectActiveModel(modelId);
    } on Object {
      if (mounted) AppNotice.error('模型切换保存失败，请重试');
    }
  }

  Future<void> _openModelPicker(BuildContext anchorContext) async {
    final current = _agent.currentModel;
    if (current == null) {
      openSettingsPage(tab: SettingsTab.ai);
      return;
    }
    if (_modelPopover.hasOpenOverlay) {
      _modelPopover.close();
      return;
    }
    var models = _agent.availableModels;
    if (current.cachedModels.isEmpty) {
      try {
        models = await _agent.ensureCachedModels();
      } on AgentApiException catch (error) {
        if (mounted) AppNotice.error(error.message);
        models = _agent.availableModels;
      } on Object {
        if (mounted) AppNotice.error('模型列表获取失败，请检查 API 地址或手动填写模型 ID');
        models = _agent.availableModels;
      }
      if (!mounted || !anchorContext.mounted) return;
    }
    final latest = _agent.currentModel;
    if (latest == null) return;
    final options = models.isEmpty ? [latest.model] : models;
    unawaited(
      _modelPopover.show<void>(
        anchorContext,
        const shadcn.PopoverConfiguration(
          widthConstraint: shadcn.PopoverConstraint.flexible,
          anchorAlignment: Alignment.topLeft,
          alignment: Alignment.bottomLeft,
          offset: Offset(0, -6),
        ),
        adaptive: false,
        builder: (_) => _AgentModelPicker(
          models: options,
          selected: latest.model,
          onSelected: (id) => unawaited(_selectActiveModel(id)),
        ),
      ),
    );
  }

  Widget _modelSelector() => Builder(
    builder: (anchorContext) => Obx(() {
      final current = _agent.currentModel;
      final loading = _agent.loadingModels.value;
      final colors = shadcn.Theme.of(anchorContext).colorScheme;
      final modelName = current?.model ?? '未选择模型'.tr;
      final label = current == null
          ? '配置 AI 模型'.tr
          : '${'切换模型'.tr} · ${current.model}';
      return AppIconButton.text(
        key: const ValueKey('agent-model-select'),
        semanticLabel: label,
        tooltip: current?.model ?? '配置 AI 模型'.tr,
        density: shadcn.ButtonDensity.compact,
        onPressed: loading
            ? null
            : () => unawaited(_openModelPicker(anchorContext)),
        icon: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (loading) ...[
              const SizedBox.square(
                dimension: 11,
                child: shadcn.CircularProgressIndicator(),
              ),
              const SizedBox(width: 3),
            ],
            Flexible(
              child: Text(
                modelName,
                key: const ValueKey('agent-model-name'),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                softWrap: false,
                style: TextStyle(
                  fontSize: widget.primary ? 12 : 11,
                  fontWeight: widget.primary ? FontWeight.w600 : null,
                  color: current == null ? colors.mutedForeground : null,
                ),
              ),
            ),
            if (current != null && !loading) ...[
              const SizedBox(width: 1),
              AppIcon(
                AppIcons.chevronDown,
                size: 11,
                color: colors.mutedForeground,
              ),
            ],
          ],
        ),
      );
    }),
  );

  void _openReasoningPicker(BuildContext context) {
    shadcn.showDropdown<void>(
      context: context,
      builder: (_) => shadcn.DropdownMenu(
        children: appMenuItems<AiReasoningEffort>(
          [
            for (final effort in _agent.reasoningOptions)
              (effort, effort.label.tr),
          ],
          _agent.selectReasoningEffort,
          selectedValue: _agent.activeReasoningEffort,
        ),
      ),
    );
  }

  Widget _reasoningSelector({required bool compact}) => Builder(
    builder: (context) => Obx(() {
      final options = _agent.reasoningOptions;
      final selected = _agent.activeReasoningEffort;
      final label = '${'思考强度'.tr} · ${selected.label.tr}';
      return AppIconButton.text(
        key: const ValueKey('agent-reasoning-select'),
        semanticLabel: label,
        tooltip: compact ? label : null,
        density: shadcn.ButtonDensity.compact,
        onPressed: !_agent.modesLoaded || options.length < 2
            ? null
            : () => _openReasoningPicker(context),
        icon: compact
            ? const SizedBox.square(
                dimension: 24,
                child: Center(child: AppIcon(AppIcons.brain, size: 15)),
              )
            : Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  AppIcon(AppIcons.brain, size: widget.primary ? 14 : 13),
                  SizedBox(width: widget.primary ? 4 : 2),
                  Flexible(
                    child: Text(
                      selected.label.tr,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      softWrap: false,
                      style: TextStyle(fontSize: widget.primary ? 12 : 11),
                    ),
                  ),
                ],
              ),
      );
    }),
  );

  Future<void> _selectAccessMode(AgentAccessMode mode) async {
    if (mode == _agent.accessMode.value || _confirmingFullAccess) return;
    if (mode == AgentAccessMode.fullAccess) {
      _confirmingFullAccess = true;
      try {
        final confirmed = await AppNavigation.dialog<bool>(
          confirmationDialog(
            title: '启用完全访问？'.tr,
            content: Text(
              '白名单内的只读命令可自动运行。本地无法判断的命令会交给当前模型复核，可能产生费用。确认只读后按 AI 设置执行，变更仍需批准。'
                  .tr,
            ),
            action: '启用完全访问'.tr,
            actionKey: const ValueKey('agent-confirm-full-access'),
            destructive: true,
          ),
        );
        if (!mounted || confirmed != true) return;
      } finally {
        _confirmingFullAccess = false;
      }
    }
    _agent.selectAccessMode(mode);
  }

  Widget _accessSelector() => Builder(
    builder: (context) => Obx(() {
      final selected = _agent.accessMode.value;
      final isFull = selected == AgentAccessMode.fullAccess;
      final isReadOnly = selected == AgentAccessMode.approveWrites;
      final label = '${'审核模式'.tr} · ${selected.label.tr}';
      const accent = AppTheme.serverStatusWarningColor;
      return AppIconButton.text(
        key: const ValueKey('agent-access-select'),
        semanticLabel: label,
        tooltip: isFull
            ? '白名单内或模型确认只读的命令按 AI 设置自动运行。'.tr
            : isReadOnly
            ? '本地无法判断的命令会交给当前模型复核，可能产生费用。确认只读后自动执行，变更仍需批准。'.tr
            : label,
        density: shadcn.ButtonDensity.compact,
        onPressed: !_agent.modesLoaded
            ? null
            : () {
                shadcn.showDropdown<void>(
                  context: context,
                  builder: (_) => shadcn.DropdownMenu(
                    children: appMenuItems<AgentAccessMode>(
                      [
                        for (final mode in AgentAccessMode.values)
                          (mode, mode.label.tr),
                      ],
                      (mode) => unawaited(_selectAccessMode(mode)),
                      selectedValue: selected,
                    ),
                  ),
                );
              },
        icon: Container(
          padding: isFull
              ? const EdgeInsets.symmetric(horizontal: 4, vertical: 1)
              : EdgeInsets.zero,
          decoration: isFull
              ? BoxDecoration(
                  border: Border.all(color: accent.withValues(alpha: 0.65)),
                  borderRadius: BorderRadius.circular(5),
                )
              : null,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              AppIcon(
                isFull ? AppIcons.shieldOff : AppIcons.shieldCheck,
                size: widget.primary ? 14 : 13,
                color: isFull ? accent : null,
              ),
              SizedBox(width: widget.primary ? 4 : 2),
              Flexible(
                child: Text(
                  selected.label.tr,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  softWrap: false,
                  style: TextStyle(
                    fontSize: widget.primary ? 12 : 11,
                    color: isFull
                        ? accent
                        : isReadOnly
                        ? StatusColors.ready
                        : null,
                    fontWeight: isFull || isReadOnly ? FontWeight.w600 : null,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    }),
  );

  void _insertPrompt(String prompt) {
    final draft = _input.text.trimRight();
    final text = draft.isEmpty
        ? prompt
        : draft.endsWith(prompt)
        ? draft
        : '$draft $prompt';
    _input.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    _focus.requestFocus();
  }

  Widget _welcome() {
    final colors = shadcn.Theme.of(context).colorScheme;
    final project = _agent.project;
    final caps = project?.capabilities;
    final remoteCode = project == null && _agent.remoteCodeEnabled;
    final prompts = [
      if (caps != null) ...[
        (
          icon: AppIcons.settings2,
          prompt: '查看当前项目的可用能力',
          subtitle: '项目权限、索引和预设任务',
        ),
        if (caps.view)
          (
            icon: AppIcons.folderOpen,
            prompt: '梳理项目结构和测试入口',
            subtitle: '先查找文件和关键符号',
          ),
        if (caps.git)
          (
            icon: AppIcons.code,
            prompt: '检查当前项目的 Git 变更',
            subtitle: caps.code ? '按文件查看差异' : '列出已修改的文件',
          ),
        if (caps.tasks.isNotEmpty)
          (
            icon: AppIcons.terminal,
            prompt: '汇总最近的构建和测试结果',
            subtitle: '查看任务状态和测试统计',
          ),
      ] else ...[
        if (remoteCode)
          (icon: AppIcons.code, prompt: '梳理项目结构和测试入口', subtitle: '请补充远端项目路径'),
        (
          icon: AppIcons.folderOpen,
          prompt: '全面巡检服务器状态与资源瓶颈',
          subtitle: '系统基线、进程、磁盘和监听端口',
        ),
        (
          icon: AppIcons.terminal,
          prompt: '排查 SSH 服务或端口异常',
          subtitle: 'Linux/macOS 排障、资源、网络、服务与安全命令建议',
        ),
        (
          icon: AppIcons.folderOpen,
          prompt: '分析并优化当前 MySQL 配置',
          subtitle: '内存预算、运行指标和配置变更',
        ),
        (
          icon: AppIcons.settings2,
          prompt: '调优系统文件句柄与内核参数',
          subtitle: '内核、PAM、systemd 与运行态复验',
        ),
      ],
    ];
    return SingleChildScrollView(
      padding: const EdgeInsets.all(18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SizedBox(height: 8),
          Row(
            children: [
              Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: AppTheme.surface(context),
                  border: Border.all(color: AppTheme.border(context)),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: const AppIcon(AppIcons.bot, size: 18),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  project?.target.name ??
                      (remoteCode ? '运维与开发助手' : '你的运维助手').tr,
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          Text(
            (project != null
                    ? '当前为临时项目对话，仅使用此项目已获准的工具。退出后清空对话。'
                    : remoteCode
                    ? '除了巡检和配置服务器，还可以搜索和修改远端代码，在服务器上构建和测试。'
                    : '巡检服务器、运行命令，并审阅、应用和回滚配置。')
                .tr,
            style: TextStyle(
              fontSize: 12,
              height: 1.7,
              color: colors.mutedForeground,
            ),
          ),
          const SizedBox(height: 18),
          Text(
            '内置能力'.tr,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: colors.mutedForeground,
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              if (remoteCode)
                shadcn.Tooltip(
                  tooltip: (context) => AppTheme.tooltip(
                    context,
                    child: Text(
                      RemoteCodeTool.values
                          .map((tool) => tool.label.tr)
                          .join('\n'),
                    ),
                  ),
                  child: shadcn.OutlineBadge(child: Text('远端代码开发'.tr)),
                ),
              if (project != null && caps != null) ...[
                shadcn.OutlineBadge(
                  child: Text(project.target.access.label.tr),
                ),
                if (caps.writable) shadcn.OutlineBadge(child: Text('补丁需审批'.tr)),
                if (caps.git) const shadcn.OutlineBadge(child: Text('Git')),
                if (caps.languages.isNotEmpty)
                  const shadcn.OutlineBadge(child: Text('LSP')),
                if (caps.tasks.isNotEmpty)
                  shadcn.OutlineBadge(child: Text('后台任务'.tr)),
              ] else
                for (final skill in AgentSkill.builtIn)
                  shadcn.Tooltip(
                    tooltip: (context) => AppTheme.tooltip(
                      context,
                      child: Text(skill.description.tr),
                    ),
                    child: shadcn.OutlineBadge(child: Text(skill.title.tr)),
                  ),
            ],
          ),
          const SizedBox(height: 18),
          Text(
            '常见提问'.tr,
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w600,
              color: colors.mutedForeground,
            ),
          ),
          const SizedBox(height: 8),
          for (var i = 0; i < prompts.length; i++) ...[
            DecoratedBox(
              decoration: BoxDecoration(
                color: AppTheme.surface(context),
                border: Border.all(color: AppTheme.border(context)),
                borderRadius: BorderRadius.circular(8),
              ),
              child: AppSurfaceAction(
                key: ValueKey('agent-welcome-prompt-$i'),
                borderRadius: BorderRadius.circular(8),
                onTap: () {
                  // 已选的终端引用属于草稿，使用示例时保留引用及其连接身份。
                  var text = prompts[i].prompt.tr;
                  if (remoteCode && _input.mentions.isNotEmpty) {
                    final draft = _input.text.trimRight();
                    text = draft.endsWith(text) ? draft : '$draft $text';
                  }
                  _input.value = TextEditingValue(
                    text: text,
                    selection: TextSelection.collapsed(offset: text.length),
                  );
                  _focus.requestFocus();
                },
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  child: Row(
                    children: [
                      AppIcon(prompts[i].icon, size: 15, color: colors.primary),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              prompts[i].prompt.tr,
                              style: const TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              prompts[i].subtitle.tr,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 11,
                                color: colors.mutedForeground,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 6),
                      AppIcon(
                        AppIcons.arrowRight,
                        size: 13,
                        color: colors.mutedForeground,
                      ),
                    ],
                  ),
                ),
              ),
            ),
            const SizedBox(height: 8),
          ],
          const SizedBox(height: 6),
          Obx(
            () => Get.find<AiSettingsController>().state.value.apiConfig == null
                ? shadcn.OutlineButton(
                    key: const ValueKey('agent-configure-model'),
                    onPressed: () => openSettingsPage(tab: SettingsTab.ai),
                    child: Text('配置 AI 模型'.tr),
                  )
                : const SizedBox.shrink(),
          ),
        ],
      ),
    );
  }

  List<_AgentMessageRow> _messageRows(List<AgentEntry> entries) {
    final rows = <_AgentMessageRow>[];
    final paused = _agent.pausedEntry;
    for (var start = 0; start < entries.length;) {
      final first = entries[start];
      if (first.kind == AgentEntryKind.user &&
          first.requestState.value == AgentRequestState.queued) {
        start++;
        continue;
      }
      final user = first.kind == AgentEntryKind.user ? first : null;
      final state = user?.requestState.value;
      var end = start + 1;
      AgentEntry? executing;
      AgentEntry? reply;
      var pending = false;
      while (end < entries.length && entries[end].kind != AgentEntryKind.user) {
        final entry = entries[end++];
        // 后续有工具、命令或另一段回复时，前面的文字是本轮进度说明。
        // 流式思考可能晚于正文到达，不改变最后一段回复的归属。
        if (entry.kind != AgentEntryKind.reasoning &&
            entry.kind != AgentEntryKind.compaction) {
          reply = entry.kind == AgentEntryKind.assistant ? entry : null;
        }
        final command = entry.command;
        if (state == AgentRequestState.running && command != null) {
          if (command.state.value == AgentCommandState.pending) pending = true;
          if (command.executing) executing = entry;
        }
      }
      // 工具达到上限时请求也会标为 completed，等继续执行结束后再收起。
      final finished =
          user != null &&
          user != paused &&
          (state == AgentRequestState.completed ||
              (state == null && reply != null));
      // 新命令开始时展示操作入口，仍允许用户单独收起正在执行的命令。
      final owner = executing ?? user;
      final choice = owner == null ? null : _processExpanded[owner];
      final expanded =
          pending ||
          (choice != null && choice.finished == finished
              ? choice.expanded
              : !finished);
      var started = false;
      for (var i = start; i < end;) {
        final entry = entries[i++];
        final inProcess =
            entry.kind.isActivity ||
            entry.kind == AgentEntryKind.command ||
            (entry.kind == AgentEntryKind.assistant && entry != reply);
        if (user != null && inProcess) {
          if (!started) {
            started = true;
            rows.add((
              key: ValueKey(user),
              build: () => Padding(
                padding: EdgeInsets.only(bottom: expanded ? 4 : 8),
                child: _AgentProcessHeader(
                  entry: user,
                  running: state == AgentRequestState.running,
                  expanded: expanded,
                  status: user == paused ? '等待继续'.tr : null,
                  onPressed: pending
                      ? null
                      : () => _toggleActivity(
                          owner!,
                          !expanded,
                          finished: finished,
                        ),
                ),
              ),
            ));
          }
          if (!expanded) continue;
        }
        // 只把连续的思考和工具记录放进同一条时间线。命令及输出仍用原卡片。
        final key = ObjectKey(entry);
        if (entry.kind.isActivity) {
          final group = [entry];
          while (i < end && entries[i].kind.isActivity) {
            group.add(entries[i++]);
          }
          final open = _activityExpanded[entry] ?? false;
          rows.add((
            key: key,
            build: () => _AgentActivityTimeline(
              entries: group,
              expanded: open,
              onPressed: () => _toggleActivity(entry, !open),
            ),
          ));
        } else if (widget.primary &&
            finished &&
            entry == reply &&
            user.hadSessionReferences) {
          rows.add((
            key: key,
            build: () => Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _entry(entry),
                AgentSessionActions(
                  links: user.sessionLinks,
                  onShowStatus: widget.onShowStatus,
                  onMention: () => _sessionInput.currentState?.openMentions(),
                ),
              ],
            ),
          ));
        } else {
          rows.add((key: key, build: () => _entry(entry)));
        }
      }
      start = end;
    }
    if (_agent.activityPhase.value == AgentActivityPhase.compacting) {
      rows.add((
        key: const ValueKey('agent-compacting'),
        build: () => const _AgentCompactionRow('正在远程压缩上下文', running: true),
      ));
    }
    return rows;
  }

  Widget _entry(AgentEntry entry) {
    if (entry.kind == AgentEntryKind.compaction) {
      return _AgentCompactionRow(entry.text);
    }
    if (entry.command case final proposal?) {
      return AgentCommandCard(
        key: ObjectKey(proposal),
        proposal: proposal,
        agent: _agent,
      );
    }
    if (entry.archivedCommand case final command?) {
      return ArchivedCommandCard(command: command);
    }
    if (entry.fileChange case final change?) {
      return AgentFileChangeCard(
        key: ObjectKey(change),
        proposal: change,
        agent: _agent,
      );
    }
    if (entry.archivedFileChange case final change?) {
      return ArchivedFileChangeCard(change: change);
    }
    if (entry.kind != AgentEntryKind.user) {
      return _AgentReply(
        entry: entry,
        primary: widget.primary,
        onInsertToTerminal: _agent.project == null ? _insertToTerminal : null,
      );
    }
    return Container(
      margin: EdgeInsets.only(bottom: widget.primary ? 16 : 12),
      padding: widget.primary
          ? const EdgeInsets.symmetric(horizontal: 14, vertical: 12)
          : const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: widget.primary
            ? AppTheme.workbenchSurface(context)
            : AppTheme.surface(context),
        gradient: AppTheme.glassHighlight(context, panel: true),
        borderRadius: BorderRadius.circular(
          widget.primary ? AppTheme.workbenchPanelRadius : 8,
        ),
        border: widget.primary
            ? Border.all(color: AppTheme.workbenchBorder(context))
            : null,
        boxShadow: widget.primary
            ? AppTheme.workbenchCardShadow(context)
            : null,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              if (widget.primary) ...[
                AppIcon(
                  AppIcons.account,
                  size: 16,
                  color: AppTheme.workbenchSecondary(context),
                ),
                const SizedBox(width: 6),
              ],
              Text(
                '你'.tr,
                style: TextStyle(
                  fontSize: widget.primary ? 12 : 11,
                  color: widget.primary
                      ? AppTheme.workbenchSecondary(context)
                      : null,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Obx(() {
                  final state = entry.requestState.value;
                  final label = switch (state) {
                    AgentRequestState.queued => '排队中',
                    AgentRequestState.running when entry.steeredPending =>
                      '已加入当前思考',
                    AgentRequestState.running => '处理中…',
                    AgentRequestState.failed => '请求失败',
                    AgentRequestState.cancelled => '已取消',
                    _ => '',
                  };
                  final canRetry =
                      (state == AgentRequestState.failed ||
                          state == AgentRequestState.cancelled) &&
                      _agent.currentModel != null;
                  return Row(
                    children: [
                      Expanded(
                        child: Text(
                          label.tr,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            color: state == AgentRequestState.failed
                                ? shadcn.Theme.of(context)
                                      .colorScheme
                                      .destructive
                                : shadcn.Theme.of(context)
                                      .colorScheme
                                      .mutedForeground,
                          ),
                        ),
                      ),
                      if (canRetry)
                        shadcn.GhostButton(
                          key: const ValueKey('agent-entry-retry'),
                          size: shadcn.ButtonSize.small,
                          density: shadcn.ButtonDensity.compact,
                          onPressed: () => unawaited(_agent.retry(entry)),
                          child: Text(
                            '重试'.tr,
                            style: const TextStyle(fontSize: 11),
                          ),
                        ),
                    ],
                  );
                }),
              ),
            ],
          ),
          SizedBox(height: widget.primary ? 7 : 4),
          shadcn.SelectableText(
            entry.text,
            style: const TextStyle(fontSize: 13, height: 1.6),
          ),
          Obx(
            () => entry.requestError.value == null
                ? const SizedBox.shrink()
                : Padding(
                    padding: const EdgeInsets.only(top: 6),
                    child: Text(
                      entry.requestError.value!.tr,
                      style: TextStyle(
                        fontSize: 11,
                        color: shadcn.Theme.of(context).colorScheme.destructive,
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}

class const _AgentCompactionRow(
  final String label, {
  final bool running = false,
}) extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final separator = Expanded(
      child: Container(height: 1, color: AppTheme.border(context)),
    );
    return Padding(
      padding: const EdgeInsets.only(top: 4, bottom: 14),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        spacing: 8,
        children: [
          separator,
          if (running)
            _AgentThinkingDots(color: colors.primary, dotSize: 3.5)
          else
            AppIcon(AppIcons.layers, size: 14, color: colors.mutedForeground),
          Flexible(
            flex: 6,
            child: Text(
              label.tr,
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 12, color: colors.mutedForeground),
            ),
          ),
          separator,
        ],
      ),
    );
  }
}

class const _AgentActivityBar({required final AgentController agent})
    extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    return Obx(() {
      final phase = agent.effectiveActivityPhase;
      final detail = agent.activityDetail.value;
      final waiting = phase == AgentActivityPhase.waitingForConfirmation;
      final executing = phase == AgentActivityPhase.executingCommand;
      const warning = AppTheme.serverStatusWarningColor;
      final background = waiting
          ? warning.withValues(alpha: 0.08)
          : AppTheme.surface(context);
      final borderColor = waiting
          ? warning.withValues(alpha: 0.35)
          : AppTheme.border(context);
      final indicator = waiting
          ? const AppIcon(AppIcons.shieldAlert, size: 14, color: warning)
          : executing
          ? const Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                AppIcon(AppIcons.terminal, size: 13, color: StatusColors.ready),
                SizedBox(width: 5),
                _AgentThinkingDots(color: StatusColors.ready, dotSize: 3.5),
              ],
            )
          : _AgentThinkingDots(color: colors.primary);
      return Container(
        margin: const EdgeInsets.fromLTRB(12, 2, 12, 8),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(
          color: background,
          border: Border.all(color: borderColor),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Row(
          children: [
            indicator,
            const SizedBox(width: 8),
            Expanded(
              child: Row(
                children: [
                  Flexible(
                    child: Text(
                      phase.label.tr,
                      key: const ValueKey('agent-activity'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                        color: waiting ? warning : colors.foreground,
                      ),
                    ),
                  ),
                  if (detail != null && detail != phase.label) ...[
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        detail.tr,
                        key: const ValueKey('agent-activity-detail'),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          color: colors.mutedForeground,
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 8),
            shadcn.OutlineButton(
              key: const ValueKey('agent-stop'),
              onPressed: agent.stop,
              size: shadcn.ButtonSize.small,
              leading: const AppIcon(AppIcons.square, size: 10),
              child: Text('停止'.tr),
            ),
          ],
        ),
      );
    });
  }
}

class const _AgentThinkingDots({
  required final Color color,
  final double dotSize = 4.5,
}) extends StatefulWidget {
  @override
  State<_AgentThinkingDots> createState() => _AgentThinkingDotsState();
}

class _AgentThinkingDotsState extends State<_AgentThinkingDots>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1200),
  )..repeat();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _controller,
    builder: (context, _) => Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var i = 0; i < 3; i++) ...[
          if (i > 0) const SizedBox(width: 3),
          Builder(
            builder: (context) {
              final phase = (_controller.value + i * 0.22) % 1.0;
              final wave = (math.sin(phase * math.pi * 2) + 1) / 2;
              final opacity = 0.28 + wave * 0.72;
              final scale = 0.78 + wave * 0.27;
              return Transform.scale(
                scale: scale,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: widget.color.withValues(alpha: opacity),
                    shape: BoxShape.circle,
                  ),
                  child: SizedBox.square(dimension: widget.dotSize),
                ),
              );
            },
          ),
        ],
      ],
    ),
  );
}

class const _AgentQueueDock({
  required final List<AgentQueuedItem> items,
  required final ValueChanged<AgentQueuedItem> onSendNow,
  required final ValueChanged<AgentQueuedItem> onEdit,
  required final ValueChanged<AgentQueuedItem> onDelete,
}) extends StatelessWidget {
  static final _lineBreaks = RegExp(r'\s*\n+\s*');

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final border = AppTheme.border(context);
    return Container(
      key: const ValueKey('agent-queue-dock'),
      decoration: BoxDecoration(
        color: AppTheme.surface(context),
        border: Border.all(color: border),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 6, 10, 4),
            child: Row(
              children: [
                AppIcon(
                  AppIcons.layers,
                  size: 12,
                  color: colors.mutedForeground,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    '排队消息 (@count)'.trParams({'count': '${items.length}'}),
                    key: const ValueKey('agent-queue-header'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: colors.mutedForeground,
                    ),
                  ),
                ),
              ],
            ),
          ),
          Container(height: 1, color: border),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 148),
            child: ListView.separated(
              shrinkWrap: true,
              primary: false,
              padding: const EdgeInsets.symmetric(vertical: 2),
              itemCount: items.length,
              separatorBuilder: (context, _) =>
                  Container(height: 1, color: border.withValues(alpha: 0.45)),
              itemBuilder: (context, index) {
                final item = items[index];
                final preview = item.text.replaceAll(_lineBreaks, ' ');
                return Padding(
                  key: ValueKey('agent-queue-item-${item.id}'),
                  padding: const EdgeInsets.fromLTRB(10, 4, 6, 4),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          preview,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 12, height: 1.35),
                        ),
                      ),
                      const SizedBox(width: 4),
                      AppIconButton(
                        key: ValueKey('agent-queue-send-now-${item.id}'),
                        density: shadcn.ButtonDensity.iconDense,
                        semanticLabel: '直接发送，加入当前思考'.tr,
                        tooltip: '直接发送，加入当前思考'.tr,
                        icon: const AppIcon(AppIcons.send, size: 13),
                        onPressed: () => onSendNow(item),
                      ),
                      AppIconButton(
                        key: ValueKey('agent-queue-edit-${item.id}'),
                        density: shadcn.ButtonDensity.iconDense,
                        semanticLabel: '撤回编辑'.tr,
                        tooltip: '撤回编辑'.tr,
                        icon: const AppIcon(AppIcons.pencil, size: 13),
                        onPressed: () => onEdit(item),
                      ),
                      AppIconButton(
                        key: ValueKey('agent-queue-delete-${item.id}'),
                        density: shadcn.ButtonDensity.iconDense,
                        semanticLabel: '删除'.tr,
                        tooltip: '删除'.tr,
                        icon: AppIcon(
                          AppIcons.trash2,
                          size: 13,
                          color: colors.mutedForeground,
                        ),
                        onPressed: () => onDelete(item),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class const _AgentRequestNotice({required final AgentController agent})
    extends StatelessWidget {
  @override
  Widget build(BuildContext context) => Obx(() {
    // Keep a failure in sight while the next queued message starts. Each
    // original user message also keeps its own status in the transcript.
    AgentEntry? failed;
    for (var i = agent.entries.length - 1; i >= 0; i--) {
      final entry = agent.entries[i];
      if (entry.kind != AgentEntryKind.user) continue;
      final state = entry.requestState.value;
      if (state == AgentRequestState.failed) failed = entry;
      if (state == AgentRequestState.completed ||
          state == AgentRequestState.failed ||
          state == AgentRequestState.cancelled) {
        break;
      }
    }
    final failure = failed;
    final requestError = failure?.requestError.value;
    final error = agent.error.value ?? requestError;
    if (error == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
      child: Row(
        children: [
          Expanded(
            child: Text(
              error.tr,
              key: const ValueKey('agent-error'),
              style: TextStyle(
                fontSize: 12,
                color: shadcn.Theme.of(context).colorScheme.destructive,
              ),
            ),
          ),
          if (failure != null &&
              requestError == error &&
              agent.currentModel != null)
            shadcn.GhostButton(
              key: const ValueKey('agent-error-retry'),
              size: shadcn.ButtonSize.small,
              density: shadcn.ButtonDensity.compact,
              onPressed: agent.busy.value
                  ? null
                  : () => unawaited(agent.retry(failure)),
              child: Text('重试'.tr),
            ),
        ],
      ),
    );
  });
}

class const _AgentReply({
  required final AgentEntry entry,
  required final bool primary,
  required final ValueChanged<String>? onInsertToTerminal,
}) extends StatelessWidget {
  @override
  Widget build(BuildContext context) => RepaintBoundary(
    child: Obx(() {
      final text = entry.text;
      final state = entry.requestState.value;
      final colors = shadcn.Theme.of(context).colorScheme;
      return Padding(
        padding: const EdgeInsets.only(bottom: 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                if (primary) ...[
                  WorkbenchIconWell(
                    icon: AppIcons.bot,
                    color: AppTheme.workbenchAccent(context),
                    tinted: true,
                    size: 24,
                    iconSize: 15,
                    radius: 7,
                  ),
                  const SizedBox(width: 7),
                ],
                Text(
                  'Agent',
                  style: TextStyle(
                    fontSize: primary ? 13 : 11,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (state == AgentRequestState.failed ||
                    state == AgentRequestState.cancelled) ...[
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      '已中断'.tr,
                      key: const ValueKey('agent-reply-interrupted'),
                      style: TextStyle(
                        fontSize: 11,
                        color: colors.mutedForeground,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
                if (text.trim().isNotEmpty) ...[
                  const Spacer(),
                  AppCopyButton(
                    text: text,
                    size: primary ? 14 : 12,
                    semanticLabel: '复制回复'.tr,
                    resetOnTextChange: false,
                  ),
                ],
              ],
            ),
            SizedBox(height: primary ? 8 : 4),
            AgentMessageBody(
              text,
              key: const ValueKey('agent-reply-body'),
              streaming: state == AgentRequestState.running,
              // 可以查看和复制正在输出的代码，但不能把未完成的命令填入终端。
              onInsertToTerminal: state == AgentRequestState.running
                  ? null
                  : onInsertToTerminal,
            ),
          ],
        ),
      );
    }),
  );
}

String _agentElapsedLabel(int? elapsed, {bool running = false}) {
  // 旧对话没有整轮计时，不能用零散的工具耗时推算。
  if (elapsed == null) {
    return running ? '用时 @seconds 秒'.trParams({'seconds': '0'}) : '执行过程'.tr;
  }
  if (elapsed < 1000) {
    return running ? '用时 @seconds 秒'.trParams({'seconds': '0'}) : '用时不足 1 秒'.tr;
  }
  final duration = Duration(milliseconds: elapsed);
  final units = <String, String>{
    'days': '${duration.inDays}',
    'hours': '${duration.inHours % 24}',
    'minutes': '${duration.inMinutes % 60}',
    'seconds': '${duration.inSeconds % 60}',
  };
  if (duration.inDays > 0) {
    return '用时 @days 天 @hours 小时 @minutes 分 @seconds 秒'.trParams(units);
  }
  if (duration.inHours > 0) {
    return '用时 @hours 小时 @minutes 分 @seconds 秒'.trParams(units);
  }
  if (duration.inMinutes > 0) {
    return '用时 @minutes 分 @seconds 秒'.trParams(units);
  }
  return '用时 @seconds 秒'.trParams(units);
}

// 保持惰性构建，索引只需要稳定的行键。
typedef _AgentMessageRow = ({Key key, Widget Function() build});

class const _AgentProcessHeader({
  required final AgentEntry entry,
  required final bool running,
  required final bool expanded,
  required final String? status,
  required final VoidCallback? onPressed,
}) extends StatefulWidget {
  @override
  State<_AgentProcessHeader> createState() => _AgentProcessHeaderState();
}

class _AgentProcessHeaderState extends State<_AgentProcessHeader> {
  Timer? _timer;

  bool get _shouldTick =>
      widget.running &&
      widget.status == null &&
      widget.entry.isTurnTimerRunning;

  @override
  void initState() {
    super.initState();
    _syncTimer();
  }

  @override
  void didUpdateWidget(covariant _AgentProcessHeader oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.entry != widget.entry || _shouldTick != (_timer != null)) {
      _syncTimer();
    }
  }

  void _syncTimer() {
    _timer?.cancel();
    _timer = null;
    if (!_shouldTick) return;
    final elapsed = widget.entry.turnElapsedMs ?? 0;
    final remainder = elapsed < 0 ? 0 : elapsed % 1000;
    final delayMs = math.max(16, 1000 - remainder);
    _timer = Timer(Duration(milliseconds: delayMs), () {
      setState(() {});
      _syncTimer();
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _AgentDisclosureButton(
    key: const ValueKey('agent-process-toggle'),
    expanded: widget.expanded,
    tabularFigures: widget.status == null,
    label:
        widget.status ??
        _agentElapsedLabel(widget.entry.turnElapsedMs, running: widget.running),
    onPressed: widget.onPressed,
  );
}

class const _AgentDisclosureButton({
  required final bool expanded,
  required final String label,
  required final VoidCallback? onPressed,
  final bool tabularFigures = false,
  super.key,
}) extends StatelessWidget {
  @override
  Widget build(BuildContext context) => Semantics(
    expanded: expanded,
    child: shadcn.GhostButton(
      onPressed: onPressed,
      leading: AppIcon(
        expanded ? AppIcons.chevronDown : AppIcons.chevronRight,
        size: 14,
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 12,
          color: shadcn.Theme.of(context).colorScheme.mutedForeground,
          fontFeatures: tabularFigures
              ? const [FontFeature.tabularFigures()]
              : null,
        ),
      ),
    ),
  );
}

class const _AgentActivityTimeline({
  required final List<AgentEntry> entries,
  required final bool expanded,
  required final VoidCallback onPressed,
}) extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      decoration: BoxDecoration(
        border: Border.all(color: AppTheme.border(context)),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _AgentDisclosureButton(
            key: const ValueKey('agent-activity-timeline-toggle'),
            expanded: expanded,
            onPressed: onPressed,
            label: '思考与工具调用'.tr,
          ),
          if (expanded)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 2, 12, 10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final entry in entries)
                    _AgentActivityItem(key: ObjectKey(entry), entry: entry),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class const _AgentActivityItem({required final AgentEntry entry, super.key})
    extends StatelessWidget {
  @override
  Widget build(BuildContext context) => Obx(() {
    final color = shadcn.Theme.of(context).colorScheme.mutedForeground;
    final text = entry.text;
    final summary = entry.toolSummary;
    final reasoningStyle = TextStyle(fontSize: 12, color: color);
    final detailStyle = TextStyle(fontSize: 11, color: color);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: entry.kind == AgentEntryKind.reasoning
          ? AgentStreamingText(
              text: text,
              streaming: entry.requestState.value == AgentRequestState.running,
              style: reasoningStyle,
              buildFinal: (text) =>
                  shadcn.SelectableText(text, style: reasoningStyle),
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  text.tr,
                  style: const TextStyle(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                if (summary != null) ...[
                  if (summary.target case final target?)
                    Text(
                      '目标：@host'.trParams({'host': target}),
                      style: detailStyle,
                    ),
                  Text(
                    summary.cancelled
                        ? '工具调用已取消'.tr
                        : summary.elapsedMs == null
                        ? '等待工具结果'.tr
                        : '耗时 @ms ms · 输出 @count 字符'.trParams({
                            'ms': '${summary.elapsedMs}',
                            'count': '${summary.outputLength ?? 0}',
                          }),
                    style: detailStyle,
                  ),
                ],
              ],
            ),
    );
  });
}

class const _AgentModelPicker({
  required final List<String> models,
  required final String selected,
  required final ValueChanged<String> onSelected,
}) extends StatefulWidget {
  @override
  State<_AgentModelPicker> createState() => _AgentModelPickerState();
}

class _AgentModelPickerState extends State<_AgentModelPicker> {
  String _query = '';

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final filtered = _query.isEmpty
        ? widget.models
        : widget.models
              .where((id) => id.toLowerCase().contains(_query))
              .toList();
    return shadcn.WidgetStatesProvider.boundary(
      child: SizedBox(
        width: (MediaQuery.sizeOf(context).width - 32).clamp(180.0, 260.0),
        child: AppTheme.popoverCard(
          context,
          key: const ValueKey('agent-model-popover'),
          padding: 6,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (widget.models.length > 6) ...[
                shadcn.TextField(
                  key: const ValueKey('agent-model-search'),
                  onChanged: (text) {
                    final next = text.trim().toLowerCase();
                    if (next != _query) setState(() => _query = next);
                  },
                  placeholder: Text(
                    '搜索模型…'.tr,
                    style: const TextStyle(fontSize: 12),
                  ),
                  style: const TextStyle(fontSize: 12),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 6,
                  ),
                ),
                const SizedBox(height: 6),
              ],
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 220),
                child: filtered.isEmpty
                    ? Padding(
                        padding: const EdgeInsets.all(8),
                        child: Text(
                          '没有匹配的模型'.tr,
                          style: TextStyle(
                            fontSize: 12,
                            color: colors.mutedForeground,
                          ),
                        ),
                      )
                    : ListView.builder(
                        key: ValueKey(_query),
                        padding: EdgeInsets.zero,
                        primary: false,
                        shrinkWrap: true,
                        itemCount: filtered.length,
                        itemBuilder: (context, index) {
                          final id = filtered[index];
                          return shadcn.SelectedButton(
                            key: ValueKey('agent-model-option-$id'),
                            value: id == widget.selected,
                            alignment: Alignment.centerLeft,
                            onChanged: (_) => widget.onSelected(id),
                            child: Row(
                              children: [
                                SizedBox.square(
                                  dimension: 14,
                                  child: id == widget.selected
                                      ? const AppIcon(AppIcons.check, size: 13)
                                      : null,
                                ),
                                const SizedBox(width: 6),
                                Expanded(
                                  child: Text(
                                    id,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 12),
                                  ),
                                ),
                              ],
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ComposerControlsRowParentData
    extends ContainerBoxParentData<RenderBox> {}

/// 单行紧密排列输入框底部控制项：空间不足时不换行，优先压缩首位模型名称并以省略号显示。
class _ComposerControlsRow extends MultiChildRenderObjectWidget {
  _ComposerControlsRow({
    required Widget model,
    required Widget reasoning,
    required Widget access,
  }) : super(children: [model, reasoning, access]);

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderComposerControlsRow();
}

class _RenderComposerControlsRow extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _ComposerControlsRowParentData>,
        RenderBoxContainerDefaultsMixin<
          RenderBox,
          _ComposerControlsRowParentData
        > {
  static const _spacing = 6.0;
  static const _minModelWidth = 36.0;
  RenderBox get _model => firstChild!;
  RenderBox get _reasoning => childAfter(_model)!;
  RenderBox get _access => lastChild!;

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _ComposerControlsRowParentData) {
      child.parentData = _ComposerControlsRowParentData();
    }
  }

  @override
  double computeMinIntrinsicWidth(double height) => 0;

  @override
  double computeMaxIntrinsicWidth(double height) =>
      _model.getMaxIntrinsicWidth(height) +
      _reasoning.getMaxIntrinsicWidth(height) +
      _access.getMaxIntrinsicWidth(height) +
      2 * _spacing;

  double _tallest(double Function(RenderBox) measure) => math.max(
    measure(_model),
    math.max(measure(_reasoning), measure(_access)),
  );

  @override
  double computeMinIntrinsicHeight(double width) =>
      _tallest((item) => item.getMinIntrinsicHeight(width));

  @override
  double computeMaxIntrinsicHeight(double width) =>
      _tallest((item) => item.getMaxIntrinsicHeight(width));

  @override
  double? computeDistanceToActualBaseline(TextBaseline baseline) =>
      defaultComputeDistanceToFirstActualBaseline(baseline);

  @override
  void performLayout() {
    final available = math.max(0.0, constraints.maxWidth - 2 * _spacing);
    void fit(RenderBox item, double width) => item.layout(
      BoxConstraints(maxWidth: width, maxHeight: constraints.maxHeight),
      parentUsesSize: true,
    );
    fit(_reasoning, available);
    fit(_access, available);
    final modes = _reasoning.size.width + _access.size.width;
    final minimum = math.min(_minModelWidth, available);
    if (modes + minimum <= available) {
      fit(_model, available - modes);
    } else {
      // 窄栏先为模型留出最小空间，再按两个模式按钮的自然宽度分配余量。
      fit(_model, math.min(minimum, available * 0.34));
      final remaining = math.max(0.0, available - _model.size.width);
      if (modes > remaining) {
        // The reasoning icon needs a minimum of its own when the queue button
        // and full-access badge both grow, regardless of the label lengths.
        final share = remaining * (_reasoning.size.width / modes);
        fit(_reasoning, math.max(share, math.min(22.0, remaining * .4)));
        fit(_access, math.max(0.0, remaining - _reasoning.size.width));
      }
    }
    final rowHeight = _tallest((item) => item.size.height);
    var x = 0.0;
    for (var item = firstChild; item != null; item = childAfter(item)) {
      final data = item.parentData! as _ComposerControlsRowParentData;
      data.offset = Offset(x, (rowHeight - item.size.height) / 2);
      x += item.size.width + _spacing;
    }
    size = constraints.constrain(Size(x - _spacing, rowHeight));
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);

  @override
  void paint(PaintingContext context, Offset offset) =>
      defaultPaint(context, offset);
}
