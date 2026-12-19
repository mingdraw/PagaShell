import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/ai/agent_controller.dart';
import '../../application/session/session.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_indexed_selection.dart';
import '../components/app_text_form_field.dart';
import '../projects/project_center.dart';
import '../theme/app_theme.dart';
import 'agent_input_controller.dart';

typedef _MentionOption = ({
  Session session,
  String label,
  String reference,
  bool selected,
});

/// @ 和 + 共用按来源分组的弹层；连接句柄只由用户选择，保留输入焦点。
class AgentSessionInput extends StatefulWidget {
  const AgentSessionInput({
    required this.agent,
    required this.controller,
    required this.focusNode,
    required this.modeControls,
    required this.sendButton,
    required this.onSend,
    super.key,
  });

  final AgentController agent;
  final AgentInputController controller;
  final FocusNode focusNode;
  final Widget modeControls;
  final Widget sendButton;
  final VoidCallback onSend;

  @override
  State<AgentSessionInput> createState() => _AgentSessionInputState();
}

class _AgentSessionInputState extends State<AgentSessionInput> {
  static final _mentionPattern = RegExp(r'@([^\r\n@]*)$');
  static final _whitespacePattern = RegExp(r'\s');
  static final _termsPattern = RegExp(r'\s+');

  final _popover = shadcn.OverlayController();
  final _options = ValueNotifier<List<_MentionOption>>(const []);
  final _scroll = ScrollController(keepScrollOffset: false);
  final _highlight = ValueNotifier<int>(-1);
  TextEditingValue? _lastValue;
  int? _dismissedMentionStart;
  TextEditingValue? _buttonRequest;
  bool _sshOnly = false;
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
    if (_dismissedMentionStart != null &&
        _query(value)?.start != _dismissedMentionStart) {
      _dismissedMentionStart = null;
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
            !_whitespacePattern.hasMatch(value.text[match.start - 1]))) {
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

  void _openMentions({bool sshOnly = false}) {
    if (_composing(widget.controller.value)) return;
    if (!widget.controller.selection.isValid) {
      widget.controller.selection = TextSelection.collapsed(
        offset: widget.controller.text.length,
      );
    }
    widget.focusNode.requestFocus();
    if (_popover.hasOpenOverlay) return;
    setState(() {
      // 每次点击保留独立快照，旧弹层的关闭回调不清除新的打开请求。
      _buttonRequest = widget.controller.value.copyWith();
      _sshOnly = sshOnly;
      _dismissedMentionStart = null;
    });
  }

  void _dismissPopover() {
    final value = widget.controller.value;
    _buttonRequest = null;
    _dismissedMentionStart = _query(value)?.start;
    _popover.close();
  }

  void _syncPopover() {
    final value = widget.controller.value;
    final query = _query(value);
    if (_requestedByButton(value) &&
        _sshOnly &&
        !widget.agent.remoteCodeEnabled) {
      _dismissPopover();
      return;
    }
    if (_buttonRequest != value || !widget.focusNode.hasFocus) {
      _buttonRequest = null;
    }
    if (!widget.focusNode.hasFocus ||
        (query == null && !_requestedByButton(value)) ||
        (_dismissedMentionStart != null &&
            query?.start == _dismissedMentionStart)) {
      _popover.close();
      return;
    }
    if (_popover.hasOpenOverlay) return;
    final buttonRequest = _buttonRequest;
    unawaited(
      _popover
          .show<void>(
            context,
            const shadcn.PopoverConfiguration(
              widthConstraint: shadcn.PopoverConstraint.flexible,
              anchorAlignment: Alignment.topLeft,
              alignment: Alignment.bottomLeft,
              offset: Offset(0, -6),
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
    final sshOnly = _requestedByButton(value) && _sshOnly;
    if (_composing(value) ||
        (query == null && !_requestedByButton(value)) ||
        (sshOnly && !widget.agent.supportsRemoteCode(option.session)) ||
        !widget.agent.canReferenceSession(option.session)) {
      return;
    }
    _buttonRequest = null;
    _popover.close();
    final selection = value.selection.isValid
        ? value.selection
        : TextSelection.collapsed(offset: value.text.length);
    // 远端开发入口为整条草稿选择终端，不覆盖用户正在编辑的选区。
    final prepend = sshOnly && query == null;
    widget.controller.insertSession(
      option.session,
      option.reference,
      prepend
          ? const TextRange.collapsed(0)
          : query == null
          ? TextRange(start: selection.start, end: selection.end)
          : TextRange(start: query.start, end: query.end),
    );
    if (prepend && value.text.isNotEmpty) {
      widget.controller.selection = TextSelection.collapsed(
        offset: widget.controller.text.length,
      );
    }
    widget.focusNode.requestFocus();
  }

  void _accept() {
    final options = _options.value;
    if (options.isEmpty) return;
    _chooseSession(options[_highlight.value.clamp(0, options.length - 1)]);
  }

  void _enter() {
    if (_composing(widget.controller.value)) return;
    if (_popover.hasOpenOverlay && _options.value.isNotEmpty) {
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
    final count = _options.value.length;
    if (count == 0) return;
    final index = (_highlight.value + direction) % count;
    _highlight.value = index;
    // 首尾循环时目标行还没挂载。列表用样例测量等高行，按实际滚动范围定位。
    for (final position in _scroll.positions) {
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
      child: shadcn.SurfaceCard(
        key: const ValueKey('agent-mention-popover'),
        theme: const shadcn.CardTheme(padding: EdgeInsets.all(6)),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 240),
          child: ValueListenableBuilder(
            valueListenable: _options,
            builder: (context, options, _) => Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  key: const ValueKey('agent-mention-group-sessions'),
                  padding: const EdgeInsets.fromLTRB(8, 4, 8, 6),
                  child: Text(
                    (_buttonRequest != null && _sshOnly ? 'SSH 终端' : '会话').tr,
                    style: TextStyle(
                      fontSize: 11,
                      color: shadcn.Theme.of(context)
                          .colorScheme
                          .mutedForeground,
                    ),
                  ),
                ),
                if (options.isEmpty)
                  Padding(
                    padding: const EdgeInsets.all(8),
                    child: Text(
                      '没有匹配的会话'.tr,
                      style: const TextStyle(fontSize: 12),
                    ),
                  )
                else
                  Flexible(
                    child: ExcludeFocus(
                      child: ListView.builder(
                        key: ObjectKey(options),
                        controller: _scroll,
                        shrinkWrap: true,
                        padding: EdgeInsets.zero,
                        prototypeItem: _button(null, false),
                        itemCount: options.length,
                        itemBuilder: (context, index) =>
                            _option(options[index], index, options.length),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    ),
  );

  Widget _option(_MentionOption option, int index, int count) => shadcn.Tooltip(
    tooltip: (_) => shadcn.TooltipContainer(
      child: Text('${option.label}\n${option.session.host.address}'),
    ),
    child: MouseRegion(
      onEnter: (_) => _highlight.value = index,
      child: AppIndexedSelection(
        selection: _highlight,
        index: index,
        itemCount: count,
        builder: (context, highlighted) => _button(option, highlighted),
      ),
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
    String query, {
    required bool sshOnly,
  }) {
    final terms = query
        .split(_termsPattern)
        .where((term) => term.isNotEmpty)
        .toList();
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
      if (sshOnly && !widget.agent.supportsRemoteCode(session)) continue;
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

  Widget _remoteCodeHeader(BuildContext context, TextEditingValue value) {
    final agent = widget.agent;
    final count = agent.selectedSessions.where(agent.supportsRemoteCode).length;
    final ready = count > 0;
    final available = ready || agent.hasRemoteCodeSession;
    final muted = shadcn.Theme.of(context).colorScheme.mutedForeground;
    final color = ready ? AppTheme.agentMentionForeground(context) : muted;
    return Padding(
      key: const ValueKey('agent-remote-code'),
      padding: const EdgeInsets.only(bottom: 6),
      child: Wrap(
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        spacing: 6,
        runSpacing: 4,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 6,
            children: [
              AppIcon(AppIcons.code, size: 15, color: color),
              Flexible(
                child: Text(
                  '远端开发'.tr,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w500,
                    color: color,
                  ),
                ),
              ),
            ],
          ),
          if (ready || !available)
            Text(
              ready
                  ? '已引用 @count 个 SSH 终端'.trParams({'count': '$count'})
                  : '请先连接 SSH'.tr,
              style: TextStyle(fontSize: 11, color: color),
            )
          else
            AppIconButton.text(
              key: const ValueKey('agent-pick-ssh'),
              density: shadcn.ButtonDensity.compact,
              semanticLabel: '引用 SSH 终端'.tr,
              icon: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 2,
                children: [
                  Flexible(
                    child: Text(
                      '引用 SSH 终端'.tr,
                      style: const TextStyle(fontSize: 11),
                    ),
                  ),
                  const AppIcon(AppIcons.chevronDown, size: 13),
                ],
              ),
              onPressed: _composing(value)
                  ? null
                  : () => _openMentions(sshOnly: true),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) =>
      ValueListenableBuilder<TextEditingValue>(
        valueListenable: widget.controller,
        builder: (context, value, _) => Obx(() {
          final agent = widget.agent;
          final project = agent.project;
          final query = project == null ? _query(value) : null;
          final byButton = project == null && _requestedByButton(value);
          final remoteCode = project == null && agent.remoteCodeEnabled;
          final sshOnly = byButton && _sshOnly;
          final selected = agent.selectedSessions();
          final sessions = query == null && !byButton
              ? const <Session>[]
              : agent.selectableSessions;
          final identities = <Object?>[
            query,
            byButton,
            sshOnly,
            if (sshOnly) remoteCode,
            // Session.== 不比较连接句柄，同 ID 重连必须替换候选。
            for (final session in sessions) ObjectKey(session),
            for (final session in selected) session.id,
            '会话'.tr,
          ];
          if (_lastValue != value || !listEquals(_lastOptions, identities)) {
            _lastValue = value;
            _lastOptions = identities;
            final revision = ++_revision;
            final options = sessions.isEmpty
                ? const <_MentionOption>[]
                : _search(
                    sessions,
                    {for (final session in selected) session.id},
                    query?.query ?? '',
                    sshOnly: sshOnly,
                  );
            WidgetsBinding.instance.addPostFrameCallback((_) {
              if (!mounted || revision != _revision) return;
              _highlight.value = options.isEmpty ? -1 : 0;
              _options.value = options;
              _syncPopover();
            });
          }
          final header = project == null
              ? remoteCode
                    ? _remoteCodeHeader(context, value)
                    : null
              : Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Row(
                    children: [
                      const AppIcon(AppIcons.code, size: 14),
                      const SizedBox(width: 6),
                      Expanded(
                        child: Text(
                          '临时项目对话 · @name'.trParams({
                            'name': project.target.name,
                          }),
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
          final showProjects = agent.projects?.enabled.value == true;
          return ListenableBuilder(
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
                minLines: 2,
                smartPunctuation: false,
                decoration: AppInputDecoration(
                  hintText: (project == null ? '输入消息，@ 选择会话…' : '输入项目开发需求…').tr,
                  header: header,
                  footer: Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Expanded(
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.center,
                            children: [
                              if (showProjects)
                                AppIconButton.text(
                                  key: const ValueKey('agent-pick-project'),
                                  density: shadcn.ButtonDensity.compact,
                                  semanticLabel: '引用远端项目'.tr,
                                  tooltip: '引用远端项目'.tr,
                                  icon: const AppIcon(AppIcons.code, size: 15),
                                  onPressed: _composing(value)
                                      ? null
                                      : openProjectCenter,
                                ),
                              if (project == null)
                                AppIconButton.text(
                                  key: const ValueKey('agent-add-context'),
                                  density: shadcn.ButtonDensity.compact,
                                  semanticLabel: '添加上下文'.tr,
                                  icon: const AppIcon(AppIcons.plus, size: 15),
                                  onPressed: _composing(value)
                                      ? null
                                      : _openMentions,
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
        }),
      );
}
