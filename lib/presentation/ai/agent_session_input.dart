import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/ai/agent_controller.dart';
import '../../application/session/session.dart';
import '../../domain/projects/code_project.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_indexed_selection.dart';
import '../components/app_text_form_field.dart';
import '../projects/project_center.dart';
import '../theme/app_theme.dart';
import '../workbench/workbench_controls.dart';
import 'agent_input_controller.dart';

typedef _MentionOption = ({
  Session session,
  String label,
  String reference,
  bool selected,
});

class _ContextOptions {
  const _ContextOptions({
    this.sessions = const [],
    this.projects,
    this.searchedProjects = false,
  });

  final List<_MentionOption> sessions;
  // null 隐藏项目分组，空列表仍提供项目管理入口。
  final List<CodeProject>? projects;
  final bool searchedProjects;

  int get count => sessions.length + (projects?.length ?? 0);
}

/// 输入 @ 或点击 +，在同一弹层中选择会话或远端项目。
class AgentSessionInput extends StatefulWidget {
  const AgentSessionInput({
    required this.agent,
    required this.controller,
    required this.focusNode,
    required this.modeControls,
    required this.sendButton,
    required this.onSend,
    this.primary = false,
    super.key,
  });

  /// Compute the same disambiguated `@reference` label used by the mention
  /// popover so drag-and-drop attaches identical inline references.
  static String referenceForSession(
    Session session,
    List<Session> selectableSessions,
  ) {
    final titles = <String, int>{};
    final counts = <String, int>{};
    final desktop = '远程桌面'.tr;
    final terminal = '终端'.tr;
    String? matchedLabel;
    int? matchedOrdinal;
    for (final item in selectableSessions) {
      final title = item.title;
      final label =
          '$title · ${item.kind == SessionKind.remoteDesktop ? desktop : terminal}';
      titles[title] = (titles[title] ?? 0) + 1;
      final ordinal = counts[label] = (counts[label] ?? 0) + 1;
      if (identical(item, session) ||
          (matchedLabel == null && item.id == session.id)) {
        matchedLabel = label;
        matchedOrdinal = ordinal;
      }
    }
    if (matchedLabel == null || matchedOrdinal == null) return session.title;
    if ((titles[session.title] ?? 0) <= 1) return session.title;
    return (counts[matchedLabel] ?? 0) > 1
        ? '$matchedLabel · $matchedOrdinal'
        : matchedLabel;
  }

  final AgentController agent;
  final AgentInputController controller;
  final FocusNode focusNode;
  final Widget modeControls;
  final Widget sendButton;
  final VoidCallback onSend;
  final bool primary;

  @override
  State<AgentSessionInput> createState() => AgentSessionInputState();
}

class AgentSessionInputState extends State<AgentSessionInput> {
  static final _mentionPattern = RegExp(r'@([^\r\n@]*)$');
  // 支持「请检查@项目」，普通邮箱和 SSH 登录地址中的 @ 不唤起候选。
  static final _mentionBoundary = RegExp(r'[\s\u3400-\u9fff，。！？、；：（【「『]');
  static final _termsPattern = RegExp(r'\s+');

  final _popover = shadcn.OverlayController();
  final _options = ValueNotifier(const _ContextOptions());
  final _scroll = ScrollController(keepScrollOffset: false);
  final _projectScroll = ScrollController(keepScrollOffset: false);
  final _highlight = ValueNotifier<int>(-1);
  TextEditingValue? _lastValue;
  ({int start, String? untilEdited})? _dismissedQuery;
  TextEditingValue? _buttonRequest;
  List<Object?> _lastOptions = [];
  int _revision = 0;
  late Worker _referencesWorker;

  @override
  void initState() {
    super.initState();
    widget.focusNode.addListener(_focusChanged);
    _listenReferences();
  }

  void _listenReferences() {
    widget.controller.addListener(_referencesChanged);
    _referencesWorker = ever(widget.agent.selectedSessions, (_) {
      final count = widget.controller.mentions.length;
      widget.controller.retainSessions(widget.agent.canReferenceSession);
      if (widget.controller.mentions.length != count) {
        // 连接失效只解除引用，不把留下的 @ 文字当作新搜索自动打开弹层。
        _dismissPopover();
      }
    });
    _referencesChanged();
  }

  void _referencesChanged() {
    final value = widget.controller.value;
    final dismissed = _dismissedQuery;
    if (dismissed != null &&
        (_query(value)?.start != dismissed.start ||
            (dismissed.untilEdited != null &&
                value.text != dismissed.untilEdited))) {
      _dismissedQuery = null;
    }
    widget.agent.setReferencedSessions(widget.controller.sessions);
  }

  @override
  void didUpdateWidget(covariant AgentSessionInput oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focusNode != widget.focusNode) {
      oldWidget.focusNode.removeListener(_focusChanged);
      widget.focusNode.addListener(_focusChanged);
    }
    if (oldWidget.controller != widget.controller ||
        oldWidget.agent != widget.agent) {
      oldWidget.controller.removeListener(_referencesChanged);
      _referencesWorker.dispose();
      _listenReferences();
    }
  }

  @override
  void dispose() {
    widget.focusNode.removeListener(_focusChanged);
    widget.controller.removeListener(_referencesChanged);
    _referencesWorker.dispose();
    _popover.dispose();
    _options.dispose();
    _scroll.dispose();
    _projectScroll.dispose();
    _highlight.dispose();
    super.dispose();
  }

  bool _composing(TextEditingValue value) =>
      value.composing.isValid && !value.composing.isCollapsed;

  ({int start, int end, String query})? _query(TextEditingValue value) {
    if (!value.selection.isValid ||
        !value.selection.isCollapsed ||
        value.selection.baseOffset > value.text.length ||
        widget.controller.containsMentionAt(value.selection.baseOffset)) {
      return null;
    }
    final caret = value.selection.baseOffset;
    final match = _mentionPattern.firstMatch(value.text.substring(0, caret));
    if (match == null ||
        // 已选引用后的空格和普通文本不继续当作搜索词。
        widget.controller.containsMentionAt(match.start + 1) ||
        (match.start > 0 &&
            !_mentionBoundary.hasMatch(value.text[match.start - 1]))) {
      return null;
    }
    return (
      start: match.start,
      end: caret,
      query: match.group(1)!.trim().toLowerCase(),
    );
  }

  void _focusChanged() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _syncPopover();
    });
  }

  bool _requestedByButton(TextEditingValue value) =>
      _buttonRequest == value && !_composing(value);

  void openMentions() {
    if (_composing(widget.controller.value)) return;
    if (!widget.controller.selection.isValid) {
      widget.controller.selection = TextSelection.collapsed(
        offset: widget.controller.text.length,
      );
    }
    widget.focusNode.requestFocus();
    if (_popover.hasOpenOverlay &&
        _requestedByButton(widget.controller.value)) {
      _dismissPopover();
      return;
    }
    setState(() {
      // Esc 或取消项目确认后草稿可以完全相同，重新打开仍需同步候选和高亮。
      _lastValue = null;
      // 每次点击保留独立快照，旧弹层的关闭回调不清除新的打开请求。
      _buttonRequest = widget.controller.value.copyWith();
      _dismissedQuery = null;
    });
  }

  void _dismissPopover({bool untilEdited = false}) {
    final value = widget.controller.value;
    _buttonRequest = null;
    final query = _query(value);
    _dismissedQuery = query == null
        ? null
        : (start: query.start, untilEdited: untilEdited ? value.text : null);
    _popover.close();
  }

  void _syncPopover() {
    final value = widget.controller.value;
    final query = _query(value);
    if (widget.agent.project != null) {
      _dismissPopover();
      return;
    }
    if (_buttonRequest != value || !widget.focusNode.hasFocus) {
      _buttonRequest = null;
    }
    if (!widget.focusNode.hasFocus ||
        (query == null && !_requestedByButton(value)) ||
        (_dismissedQuery != null && query?.start == _dismissedQuery!.start)) {
      _popover.close();
      return;
    }
    if (_popover.hasOpenOverlay) return;
    final buttonRequest = _buttonRequest;
    unawaited(
      _popover
          .show<void>(
            context,
            shadcn.PopoverConfiguration(
              modal: false,
              regionGroupId: _popover,
              widthConstraint: shadcn.PopoverConstraint.flexible,
              anchorAlignment: Alignment.topLeft,
              alignment: Alignment.bottomLeft,
              offset: const Offset(0, -6),
              dismissBackdropFocus: false,
            ),
            adaptive: false,
            builder: _popoverContent,
          )
          .then((_) {
            if (mounted &&
                buttonRequest != null &&
                identical(buttonRequest, _buttonRequest)) {
              setState(() => _buttonRequest = null);
            }
          }),
    );
  }

  void _chooseSession(_MentionOption option) {
    final value = widget.controller.value;
    final query = _query(value);
    if (_composing(value) ||
        (query == null && !_requestedByButton(value)) ||
        _lastValue != value ||
        !widget.agent.canReferenceSession(option.session)) {
      return;
    }
    _buttonRequest = null;
    _popover.close();
    final selection = value.selection.isValid
        ? value.selection
        : TextSelection.collapsed(offset: value.text.length);
    widget.controller.insertSession(
      option.session,
      option.reference,
      query == null
          ? TextRange(start: selection.start, end: selection.end)
          : TextRange(start: query.start, end: query.end),
    );
    widget.focusNode.requestFocus();
  }

  void _chooseProject(CodeProject project) {
    final workspace = widget.agent.projects;
    final value = widget.controller.value;
    final query = _query(value);
    if (_composing(value) ||
        (query == null && !_requestedByButton(value)) ||
        _lastValue != value ||
        widget.agent.project != null ||
        workspace == null ||
        !workspace.enabled.value ||
        !workspace.projects.contains(project)) {
      return;
    }
    // @ 选择项目时仅移除查询。已绑定 SSH 的草稿不跨会话带入项目。
    final draft = query != null && widget.controller.mentions.isEmpty
        ? value.replaced(TextRange(start: query.start, end: query.end), '')
        : null;
    _dismissPopover(untilEdited: true);
    unawaited(
      referenceProjectInAgent(
        context,
        workspace,
        project,
        restoreDraft: draft == null || draft.text.trim().isEmpty
            ? null
            : () {
                widget.controller.value = draft;
                widget.focusNode.requestFocus();
              },
      ),
    );
  }

  void _accept() {
    final options = _options.value;
    if (options.count == 0) return;
    final index = _highlight.value.clamp(0, options.count - 1);
    if (index < options.sessions.length) {
      _chooseSession(options.sessions[index]);
    } else {
      _chooseProject(options.projects![index - options.sessions.length]);
    }
  }

  void _enter() {
    if (_composing(widget.controller.value)) return;
    if (_popover.hasOpenOverlay &&
        (_options.value.count > 0 || _buttonRequest != null)) {
      _accept();
    } else {
      _popover.close();
      widget.onSend();
    }
  }

  void _newline() {
    final value = widget.controller.value;
    final selection = value.selection.isValid
        ? value.selection
        : TextSelection.collapsed(offset: value.text.length);
    widget.controller.value = TextEditingValue(
      text: value.text.replaceRange(selection.start, selection.end, '\n'),
      selection: TextSelection.collapsed(offset: selection.start + 1),
    );
  }

  void _navigate(int direction) {
    final options = _options.value;
    if (options.count == 0) return;
    final selected = (_highlight.value + direction) % options.count;
    _highlight.value = selected;
    final sessions = options.sessions.length;
    final isProject = selected >= sessions;
    final index = isProject ? selected - sessions : selected;
    final count = isProject ? options.projects!.length : sessions;
    final scroll = isProject ? _projectScroll : _scroll;
    // 首尾循环时目标行还没挂载。列表用样例测量等高行，按实际滚动范围定位。
    for (final position in scroll.positions) {
      if (!position.hasContentDimensions || position.maxScrollExtent <= 0) {
        continue;
      }
      final height = position.viewportDimension;
      final extent = (height + position.maxScrollExtent) / count;
      final top = index * extent;
      if (top < position.pixels) {
        position.jumpTo(top);
      } else if (top + extent > position.pixels + height) {
        position.jumpTo(
          (top + extent - height).clamp(0.0, position.maxScrollExtent),
        );
      }
    }
  }

  Widget _popoverContent(BuildContext context) => TextFieldTapRegion(
    child: SizedBox(
      width: (MediaQuery.sizeOf(context).width - 32).clamp(0, 300),
      child: AppTheme.popoverCard(
        context,
        key: const ValueKey('agent-mention-popover'),
        padding: 6,
        child: ValueListenableBuilder(
          valueListenable: _options,
          builder: (context, options, _) {
            final heading = TextStyle(
              fontSize: 11,
              color: shadcn.Theme.of(context).colorScheme.mutedForeground,
            );
            final projects = options.projects;
            final showSessions = options.sessions.isNotEmpty;
            return ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: projects == null ? 240 : 300,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (showSessions)
                    Padding(
                      key: const ValueKey('agent-mention-group-sessions'),
                      padding: const EdgeInsets.fromLTRB(8, 4, 8, 6),
                      child: Text('会话'.tr, style: heading),
                    ),
                  if (options.count == 0)
                    Padding(
                      padding: const EdgeInsets.all(8),
                      child: Text(
                        (options.searchedProjects ? '没有匹配的会话或项目' : '没有匹配的会话')
                            .tr,
                        style: const TextStyle(fontSize: 12),
                      ),
                    )
                  else if (showSessions)
                    _groupList(
                      items: options.sessions,
                      scroll: _scroll,
                      total: options.count,
                      tooltip: (option) =>
                          '${option.label}\n${option.session.host.address}',
                      button: _button,
                    ),
                  if (projects != null) ...[
                    if (showSessions)
                      const Padding(
                        padding: EdgeInsets.only(top: 4),
                        child: shadcn.Divider(),
                      ),
                    Padding(
                      key: const ValueKey('agent-mention-group-projects'),
                      padding: const EdgeInsets.fromLTRB(8, 6, 8, 4),
                      child: Row(
                        children: [
                          Expanded(child: Text('远端项目'.tr, style: heading)),
                          AppIconButton.text(
                            key: const ValueKey('agent-manage-projects'),
                            density: shadcn.ButtonDensity.compact,
                            semanticLabel: '管理项目'.tr,
                            icon: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  '管理项目'.tr,
                                  style: const TextStyle(fontSize: 11),
                                ),
                                const AppIcon(AppIcons.chevronRight, size: 12),
                              ],
                            ),
                            onPressed: () {
                              _dismissPopover();
                              openProjectCenter();
                            },
                          ),
                        ],
                      ),
                    ),
                    if (projects.isNotEmpty)
                      _groupList(
                        items: projects,
                        scroll: _projectScroll,
                        start: options.sessions.length,
                        total: options.count,
                        tooltip: (project) =>
                            '${project.name}\n${project.address} · ${project.selector}',
                        button: _projectButton,
                      ),
                  ],
                ],
              ),
            );
          },
        ),
      ),
    ),
  );

  // 两组独立滚动，长会话列表不会把项目挤出弹层。键盘高亮共用连续序号。
  Widget _groupList<T>({
    required List<T> items,
    required ScrollController scroll,
    required int total,
    required String Function(T) tooltip,
    required Widget Function(T?, bool) button,
    int start = 0,
  }) => Flexible(
    child: ExcludeFocus(
      child: ListView.builder(
        key: ObjectKey(items),
        controller: scroll,
        shrinkWrap: true,
        padding: EdgeInsets.zero,
        prototypeItem: button(null, false),
        itemCount: items.length,
        itemBuilder: (context, index) {
          final item = items[index];
          return shadcn.Tooltip(
            tooltip: (context) =>
                AppTheme.tooltip(context, child: Text(tooltip(item))),
            child: MouseRegion(
              onEnter: (_) => _highlight.value = start + index,
              child: AppIndexedSelection(
                selection: _highlight,
                index: start + index,
                itemCount: total,
                builder: (context, highlighted) => button(item, highlighted),
              ),
            ),
          );
        },
      ),
    ),
  );

  Widget _projectButton(CodeProject? project, bool highlighted) =>
      shadcn.SelectedButton(
        key: project == null
            ? null
            : ValueKey('agent-mention-project-${project.id}'),
        value: highlighted,
        alignment: Alignment.centerLeft,
        onChanged: project == null ? null : (_) => _chooseProject(project),
        child: Row(
          children: [
            const AppIcon(AppIcons.folderOpen, size: 15),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    project?.name ?? ' ',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  Text(
                    project?.selector ?? ' ',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      color: shadcn.Theme.of(context)
                          .colorScheme
                          .mutedForeground,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      );

  Widget _button(_MentionOption? option, bool highlighted) =>
      shadcn.SelectedButton(
        key: option == null
            ? null
            : ValueKey('agent-mention-${option.session.id}'),
        value: highlighted,
        alignment: Alignment.centerLeft,
        onChanged: option == null ? null : (_) => _chooseSession(option),
        child: Row(
          children: [
            if (option == null)
              const SizedBox.square(dimension: 15)
            else
              AppIcon(
                option.selected
                    ? AppIcons.check
                    : AppIcons.forServiceType(option.session.host.serviceType),
                size: 15,
              ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                option?.label ?? ' ',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
      );

  List<_MentionOption> _search(
    List<Session> sessions,
    Set<String> selected,
    List<String> terms,
  ) {
    final titles = <String, int>{}, counts = <String, int>{};
    final matches = <(Session, String, int)>[];
    final desktop = '远程桌面'.tr;
    final terminal = '终端'.tr;
    // 序号按全部可用会话计算，按地址筛选后仍能准确引用同名项。
    for (final session in sessions) {
      final title = session.title;
      final label =
          '$title · ${session.kind == SessionKind.remoteDesktop ? desktop : terminal}';
      titles[title] = (titles[title] ?? 0) + 1;
      final ordinal = counts[label] = (counts[label] ?? 0) + 1;
      if (terms.isEmpty ||
          terms.every(
            '$title ${session.host.address}'.toLowerCase().contains,
          )) {
        matches.add((session, label, ordinal));
      }
    }
    return matches.map((match) {
      final (session, label, ordinal) = match;
      final display = counts[label]! > 1 ? '$label · $ordinal' : label;
      return (
        session: session,
        label: display,
        reference: titles[session.title]! > 1 ? display : session.title,
        selected: selected.contains(session.id),
      );
    }).toList();
  }

  @override
  Widget build(
    BuildContext context,
  ) => ValueListenableBuilder<TextEditingValue>(
    valueListenable: widget.controller,
    builder: (context, value, _) => Obx(() {
      final agent = widget.agent;
      final project = agent.project;
      final query = project == null ? _query(value) : null;
      final byButton = project == null && _requestedByButton(value);
      final workspace = agent.projects;
      final projectsEnabled = workspace != null && workspace.enabled.value;
      final projects = (byButton || query != null) && projectsEnabled
          ? workspace.projects.toList()
          : null;
      final selected = agent.selectedSessions();
      final sessions = query == null && !byButton
          ? const <Session>[]
          : agent.selectableSessions;
      final identities = <Object?>[
        query,
        byButton,
        if (projects != null) ...[
          '远端项目'.tr,
          for (final target in projects) ObjectKey(target),
        ],
        // Session.== 不比较连接句柄，同 ID 重连必须替换候选。
        for (final session in sessions) ObjectKey(session),
        for (final session in selected) session.id,
        '会话'.tr,
      ];
      if (_lastValue != value || !listEquals(_lastOptions, identities)) {
        _lastValue = value;
        _lastOptions = identities;
        final revision = ++_revision;
        final terms = byButton || query == null || query.query.isEmpty
            ? const <String>[]
            : query.query.split(_termsPattern);
        final matches = sessions.isEmpty
            ? const <_MentionOption>[]
            : _search(sessions, {
                for (final session in selected) session.id,
              }, terms);
        final filtered = terms.isEmpty
            ? projects
            : projects?.where((target) {
                final text =
                    '${target.name} ${target.selector} ${target.address}'
                        .toLowerCase();
                return terms.every(text.contains);
              }).toList();
        // 输入关键词后只显示有匹配项的分组，空查询保留「管理项目」。
        final hideEmpty = terms.isNotEmpty && filtered?.isEmpty == true;
        final options = _ContextOptions(
          sessions: matches,
          projects: hideEmpty ? null : filtered,
          searchedProjects: projects?.isNotEmpty == true,
        );
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || revision != _revision) return;
          _highlight.value = options.count == 0 ? -1 : 0;
          _options.value = options;
          _syncPopover();
        });
      }
      final header = project == null
          ? null
          : Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Row(
                children: [
                  const AppIcon(AppIcons.code, size: 14),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      '临时项目对话 · @name'.trParams({'name': project.target.name}),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                  AppIconButton.text(
                    key: const ValueKey('agent-exit-project'),
                    semanticLabel: '退出并清空临时对话'.tr,
                    tooltip: '退出并清空临时对话'.tr,
                    icon: const AppIcon(AppIcons.x, size: 13),
                    onPressed: agent.busy.value
                        ? null
                        : () => agent.selectProject(null),
                  ),
                ],
              ),
            );
      final editor = ListenableBuilder(
        listenable: _popover,
        builder: (context, _) => CallbackShortcuts(
          bindings: {
            if (!_composing(value)) ...{
              const SingleActivator(LogicalKeyboardKey.enter): _enter,
              const SingleActivator(LogicalKeyboardKey.numpadEnter): _enter,
              const SingleActivator(LogicalKeyboardKey.enter, shift: true):
                  _newline,
              const SingleActivator(
                LogicalKeyboardKey.numpadEnter,
                shift: true,
              ): _newline,
              if (_popover.hasOpenOverlay) ...{
                const SingleActivator(LogicalKeyboardKey.tab): _accept,
                const SingleActivator(LogicalKeyboardKey.arrowDown): () =>
                    _navigate(1),
                const SingleActivator(LogicalKeyboardKey.arrowUp): () =>
                    _navigate(-1),
                const SingleActivator(LogicalKeyboardKey.escape):
                    _dismissPopover,
              },
            },
          },
          child: AppTextFormField(
            key: const ValueKey('agent-input'),
            controller: widget.controller,
            focusNode: widget.focusNode,
            maxLines: 4,
            minLines: widget.primary ? 3 : 2,
            smartPunctuation: false,
            decoration: AppInputDecoration(
              fieldDecoration: widget.primary
                  ? const BoxDecoration()
                  : AppTheme.glassInput(context),
              hintText:
                  (project != null
                          ? '输入项目开发需求…'
                          : projectsEnabled
                          ? '输入消息，@ 选择会话或项目…'
                          : '输入消息，@ 选择会话…')
                      .tr,
              header: header,
              footer: Container(
                margin: widget.primary ? const EdgeInsets.only(top: 6) : null,
                padding: const EdgeInsets.only(top: 8),
                decoration: widget.primary
                    ? BoxDecoration(
                        border: Border(
                          top: BorderSide(
                            color: AppTheme.workbenchRowDivider(context),
                          ),
                        ),
                      )
                    : null,
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          if (project == null)
                            TapRegion(
                              groupId: _popover,
                              child: AppIconButton.text(
                                key: const ValueKey('agent-add-context'),
                                density: shadcn.ButtonDensity.compact,
                                semanticLabel: '添加上下文'.tr,
                                tooltip: '添加上下文'.tr,
                                icon: widget.primary
                                    ? SizedBox.square(
                                        dimension: 24,
                                        child: Center(
                                          child: AppIcon(
                                            AppIcons.plus,
                                            size: 17,
                                            color: AppTheme.workbenchAccent(
                                              context,
                                            ),
                                          ),
                                        ),
                                      )
                                    : const AppIcon(AppIcons.plus, size: 15),
                                onPressed: _composing(value)
                                    ? null
                                    : openMentions,
                              ),
                            ),
                          const SizedBox(width: 5),
                          if (project == null)
                            Expanded(child: widget.modeControls)
                          else
                            Expanded(
                              child: Text(
                                '逐次审批'.tr,
                                style: const TextStyle(fontSize: 11),
                              ),
                            ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 6),
                    widget.sendButton,
                  ],
                ),
              ),
            ),
          ),
        ),
      );
      if (!widget.primary) return editor;
      final theme = shadcn.Theme.of(context);
      return WorkbenchCommandSurface(
        surfaceKey: const ValueKey('ai-composer-surface'),
        focusNode: widget.focusNode,
        // 由整个输入区响应焦点，避免叠加文本框默认的第二层描边。
        child: shadcn.Theme(
          data: theme.copyWith(
            colorScheme: () => theme.colorScheme.copyWith(
              ring: () => shadcn.Colors.transparent,
              mutedForeground: () => AppTheme.workbenchSecondary(context),
            ),
          ),
          child: editor,
        ),
      );
    }),
  );
}
