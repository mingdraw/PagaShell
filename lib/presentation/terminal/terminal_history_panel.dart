import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/settings/settings_controller.dart';
import '../../domain/terminal/quick_command.dart';
import '../../domain/terminal/terminal_history.dart';
import '../components/app_copy_button.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_menu.dart';
import '../components/app_text_form_field.dart';
import '../navigation/app_navigation.dart';
import '../navigation/app_notice.dart';
import '../settings/shortcut_bindings.dart';
import '../theme/app_theme.dart';
import 'terminal_history_save_dialog.dart';

enum TerminalHistorySort { recent, frequent }

class _HistoryCache {
  const _HistoryCache(this.snapshot, this.updatedAt);

  final TerminalHistorySnapshot snapshot;
  final DateTime updatedAt;
}

typedef _IndexedHistoryEntry = ({
  TerminalHistoryEntry entry,
  String lower,
  int recencyOrder,
});

class TerminalHistoryPanel extends StatefulWidget {
  const TerminalHistoryPanel({
    required this.source,
    required this.active,
    required this.inputSyncEnabled,
    required this.searchFocusNode,
    required this.onSelectCommand,
    this.onExecuteCommand,
    this.onFocusTerminal,
    this.onTogglePanel,
    this.targetLabel,
    super.key,
  });

  final TerminalHistorySource? source;
  final bool active;
  final bool inputSyncEnabled;
  final FocusNode searchFocusNode;
  final ValueChanged<String> onSelectCommand;
  final ValueChanged<String>? onExecuteCommand;
  final VoidCallback? onFocusTerminal;
  final VoidCallback? onTogglePanel;
  final String? targetLabel;

  @override
  State<TerminalHistoryPanel> createState() => _TerminalHistoryPanelState();
}

class _TerminalHistoryPanelState extends State<TerminalHistoryPanel> {
  static final _cache = Expando<_HistoryCache>();
  static final _whitespace = RegExp(r'\s+');
  static const _pageStep = 8;

  final _search = TextEditingController();
  final _scroll = ScrollController(keepScrollOffset: false);
  final _selectedIndex = ValueNotifier<int?>(null);
  final _expandedCommands = <String>{};
  final _rowContexts = <int, BuildContext>{};

  TerminalHistorySnapshot? _snapshot;
  DateTime? _updatedAt;
  bool _loading = false;
  Object? _error;
  int _requestId = 0;

  TerminalHistorySort _sort = TerminalHistorySort.recent;
  List<String> _tokens = const [];
  List<_IndexedHistoryEntry> _indexedEntries = const [];
  List<TerminalHistoryEntry> _filtered = const [];
  ({PhysicalKeyboardKey key, bool execute})? _pendingEnter;
  bool _savingDialog = false;

  @override
  void initState() {
    super.initState();
    _restoreFromSource();
    if (widget.active) unawaited(_load(fromLifecycle: true));
  }

  @override
  void didUpdateWidget(TerminalHistoryPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    final sourceChanged = !identical(widget.source, oldWidget.source);
    if (sourceChanged) {
      _pendingEnter = null;
      _expandedCommands.clear();
      _selectedIndex.value = null;
      if (_scroll.hasClients) _scroll.jumpTo(0);
      _restoreFromSource();
    }
    if (widget.active && (sourceChanged || !oldWidget.active)) {
      unawaited(_load(fromLifecycle: true));
    }
  }

  void _restoreFromSource() {
    final source = widget.source;
    final cached = source == null ? null : _cache[source];
    _snapshot = cached?.snapshot;
    _updatedAt = cached?.updatedAt;
    _loading = false;
    _error = null;
    _rebuildIndex(resetSelection: true);
  }

  Future<void> _load({bool fromLifecycle = false}) async {
    final source = widget.source;
    final requestId = ++_requestId;
    if (source == null) {
      void clear() {
        _loading = false;
        _error = null;
        _snapshot = null;
        _updatedAt = null;
        _rebuildIndex(resetSelection: true);
      }

      if (fromLifecycle) {
        clear();
      } else if (mounted) {
        setState(clear);
      }
      return;
    }
    void start() {
      _loading = true;
      _error = null;
    }

    if (fromLifecycle) {
      start();
    } else {
      setState(start);
    }
    try {
      final snapshot = await Future.sync(source.readTerminalHistory)
          .timeout(const Duration(seconds: 5));
      final now = DateTime.now();
      _cache[source] = _HistoryCache(snapshot, now);
      if (!mounted ||
          requestId != _requestId ||
          !identical(source, widget.source)) {
        return;
      }
      setState(() {
        _snapshot = snapshot;
        _updatedAt = now;
        _loading = false;
        _error = null;
        _rebuildIndex(resetSelection: false);
      });
    } on Object catch (error) {
      if (!mounted ||
          requestId != _requestId ||
          !identical(source, widget.source)) {
        return;
      }
      setState(() {
        _loading = false;
        _error = error;
      });
    }
  }

  void _refresh() {
    if (!widget.active || widget.source == null || _loading) return;
    unawaited(_load());
  }

  void _rebuildIndex({required bool resetSelection}) {
    final entries = _snapshot?.entries ?? const <TerminalHistoryEntry>[];
    _indexedEntries = [
      for (var i = 0; i < entries.length; i++)
        (
          entry: entries[i],
          lower: entries[i].command.toLowerCase(),
          recencyOrder: i,
        ),
    ];
    _recomputeFiltered(resetSelection: resetSelection);
  }

  void _recomputeFiltered({required bool resetSelection}) {
    final matched = <_IndexedHistoryEntry>[
      for (final item in _indexedEntries)
        if (_tokens.isEmpty || _tokens.every(item.lower.contains)) item,
    ];
    if (_sort == TerminalHistorySort.frequent) {
      matched.sort((a, b) {
        final countCompare = b.entry.count.compareTo(a.entry.count);
        return countCompare != 0
            ? countCompare
            : a.recencyOrder.compareTo(b.recencyOrder);
      });
    }
    _filtered = [for (final item in matched) item.entry];
    if (_filtered.isEmpty || resetSelection) {
      _selectedIndex.value = null;
    } else if (_selectedIndex.value case final current?) {
      _selectedIndex.value = current.clamp(0, _filtered.length - 1);
    }
  }

  void _onSearchChanged(String value) {
    final nextTokens = value
        .trim()
        .toLowerCase()
        .split(_whitespace)
        .where((token) => token.isNotEmpty)
        .toList(growable: false);
    if (_scroll.hasClients) _scroll.jumpTo(0);
    setState(() {
      _tokens = nextTokens;
      _recomputeFiltered(resetSelection: true);
    });
  }

  void _clearSearch() {
    _search.clear();
    _onSearchChanged('');
    widget.searchFocusNode.requestFocus();
  }

  void _setSort(TerminalHistorySort sort) {
    if (_sort == sort) return;
    if (_scroll.hasClients) _scroll.jumpTo(0);
    setState(() {
      _sort = sort;
      _recomputeFiltered(resetSelection: true);
    });
  }

  void _toggleExpanded(String command) {
    setState(() {
      if (!_expandedCommands.add(command)) {
        _expandedCommands.remove(command);
      }
    });
  }

  void _moveSelection(int delta, {required bool wrap}) {
    if (_filtered.isEmpty) return;
    final current = _selectedIndex.value;
    final int next;
    if (current == null) {
      next = wrap && delta < 0 ? _filtered.length - 1 : 0;
    } else {
      final clamped = current.clamp(0, _filtered.length - 1);
      next = wrap
          ? (clamped + delta) % _filtered.length
          : (clamped + delta).clamp(0, _filtered.length - 1);
    }
    _selectedIndex.value = next;
    _revealSelected();
  }

  void _jumpSelection(int index) {
    if (_filtered.isEmpty) return;
    _selectedIndex.value = index.clamp(0, _filtered.length - 1);
    _revealSelected();
  }

  void _revealSelected() {
    final index = _selectedIndex.value;
    if (index == null || index < 0 || index >= _filtered.length) return;
    if (!_scroll.hasClients || !_scroll.position.hasContentDimensions) return;
    final ctx = _rowContexts[index];
    if (_ensureContextVisible(ctx)) return;
    final position = _scroll.position;
    final target = _filtered.length <= 1
        ? 0.0
        : (index / (_filtered.length - 1)) * position.maxScrollExtent;
    position.jumpTo(target.clamp(0.0, position.maxScrollExtent));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final current = _selectedIndex.value;
      if (current != null) _ensureContextVisible(_rowContexts[current]);
    });
  }

  bool _ensureContextVisible(BuildContext? ctx) {
    if (ctx == null || !ctx.mounted || !_scroll.hasClients) return false;
    final renderObject = ctx.findRenderObject();
    final viewport = renderObject == null
        ? null
        : RenderAbstractViewport.maybeOf(renderObject);
    if (renderObject == null || viewport == null) return false;
    final position = _scroll.position;
    final top = viewport.getOffsetToReveal(renderObject, 0.0).offset;
    final bottom = viewport.getOffsetToReveal(renderObject, 1.0).offset;
    final current = position.pixels;
    final double target;
    if (current > top) {
      target = top;
    } else if (current < bottom) {
      target = bottom;
    } else {
      return true;
    }
    position.jumpTo(target.clamp(0.0, position.maxScrollExtent));
    return true;
  }

  void _activateSelected({required bool execute}) {
    if (_filtered.isEmpty) return;
    final index = (_selectedIndex.value ?? 0).clamp(0, _filtered.length - 1);
    final entry = _filtered[index];
    if (execute) {
      _executeEntry(entry);
    } else {
      widget.onSelectCommand(entry.command);
    }
  }

  void _executeEntry(TerminalHistoryEntry entry) {
    if (widget.inputSyncEnabled) {
      AppNotice.error('同步输入开启时仅支持填入，请检查后按回车执行');
      return;
    }
    if (entry.isMultiline) {
      AppNotice.error('多行命令仅支持填入，请检查后按回车执行');
      return;
    }
    final execute = widget.onExecuteCommand;
    if (execute == null) {
      widget.onSelectCommand(entry.command);
      return;
    }
    execute(entry.command);
  }

  Future<void> _saveToQuickCommands(TerminalHistoryEntry entry) async {
    if (_savingDialog ||
        !Get.isRegistered<SettingsController>() ||
        QuickCommand.validateCommand(entry.command) != null) {
      return;
    }
    _savingDialog = true;
    try {
      await AppNavigation.dialog<void>(
        SaveHistoryQuickCommandDialog(initialCommand: entry.command),
      );
    } finally {
      _savingDialog = false;
    }
  }

  KeyEventResult _onPanelKeyEvent(FocusNode node, KeyEvent event) {
    if (!widget.active) return KeyEventResult.ignored;
    if (event is KeyDownEvent &&
        shortcutBindingsOf(context)
            .accepts(AppShortcut.terminalHistory, event)) {
      widget.onTogglePanel?.call();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  KeyEventResult _onSearchKeyEvent(FocusNode node, KeyEvent event) {
    if (!widget.active) return KeyEventResult.ignored;
    final isEnter =
        event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter;
    if (isEnter && event is KeyUpEvent) {
      final pending = _pendingEnter;
      if (pending == null || event.physicalKey != pending.key) {
        return KeyEventResult.ignored;
      }
      _pendingEnter = null;
      if (!event.synthesized && _search.value.composing.isCollapsed) {
        _activateSelected(execute: pending.execute);
      }
      return KeyEventResult.handled;
    }
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (isEnter && event is KeyDownEvent) _pendingEnter = null;
    if (event is KeyDownEvent &&
        shortcutBindingsOf(context)
            .accepts(AppShortcut.terminalHistory, event)) {
      widget.onTogglePanel?.call();
      return KeyEventResult.handled;
    }
    if (!_search.value.composing.isCollapsed) {
      return KeyEventResult.skipRemainingHandlers;
    }

    final keyboard = HardwareKeyboard.instance;
    final ctrlOnly =
        keyboard.isControlPressed &&
        !keyboard.isMetaPressed &&
        !keyboard.isAltPressed;
    switch (event.logicalKey) {
      case LogicalKeyboardKey.escape:
        if (event is KeyDownEvent) {
          if (_search.text.isNotEmpty) {
            _clearSearch();
          } else {
            widget.onFocusTerminal?.call();
          }
        }
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowDown:
        _moveSelection(1, wrap: true);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.arrowUp:
        _moveSelection(-1, wrap: true);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.keyN when ctrlOnly:
        _moveSelection(1, wrap: true);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.keyP when ctrlOnly:
        _moveSelection(-1, wrap: true);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.pageDown:
        _moveSelection(_pageStep, wrap: false);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.pageUp:
        _moveSelection(-_pageStep, wrap: false);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.home:
        if (_filtered.isNotEmpty) _jumpSelection(0);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.end:
        if (_filtered.isNotEmpty) _jumpSelection(_filtered.length - 1);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.enter:
      case LogicalKeyboardKey.numpadEnter:
        if (event is KeyRepeatEvent || _filtered.isEmpty) {
          return KeyEventResult.handled;
        }
        // Wait for KeyUpEvent so repeats cannot leak into the focused terminal.
        _pendingEnter = (
          key: event.physicalKey,
          execute: keyboard.isShiftPressed,
        );
        return KeyEventResult.handled;
      default:
        return KeyEventResult.ignored;
    }
  }

  @override
  void dispose() {
    _rowContexts.clear();
    _selectedIndex.dispose();
    _scroll.dispose();
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final hasSource = widget.source != null;
    final snapshot = _snapshot;
    return Focus(
      skipTraversal: true,
      onKeyEvent: _onPanelKeyEvent,
      child: ColoredBox(
        key: const ValueKey('terminal-history-panel'),
        color: AppTheme.terminalBackground,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _header(hasSource: hasSource, snapshot: snapshot),
            if (widget.targetLabel case final label?)
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 6),
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: _mutedStyle,
                ),
              ),
            if (widget.inputSyncEnabled)
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
                child: DecoratedBox(
                  key: const ValueKey('terminal-history-sync-banner'),
                  decoration: BoxDecoration(
                    color: StatusColors.connecting.withValues(alpha: .12),
                    border: Border.all(
                      color: StatusColors.connecting.withValues(alpha: .35),
                    ),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 6,
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Padding(
                          padding: EdgeInsets.only(top: 1),
                          child: AppIcon(
                            AppIcons.arrowLeftRight,
                            size: 13,
                            color: StatusColors.connecting,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            '同步输入已开启。点击填入本页签的所有窗格，按回车执行。'.tr,
                            style: const TextStyle(
                              fontSize: 11,
                              color: AppTheme.terminalForeground,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: Focus(
                skipTraversal: true,
                onKeyEvent: _onSearchKeyEvent,
                child: Semantics(
                  label: '搜索命令历史'.tr,
                  child: ValueListenableBuilder<TextEditingValue>(
                    valueListenable: _search,
                    builder: (context, value, _) => AppTextFormField(
                      key: const ValueKey('terminal-history-search'),
                      controller: _search,
                      focusNode: widget.searchFocusNode,
                      compact: true,
                      enableSuggestions: false,
                      autocorrect: false,
                      smartPunctuation: false,
                      decoration: AppInputDecoration(
                        hintText: '搜索命令历史'.tr,
                        suffixIcon: value.text.isEmpty
                            ? const AppIcon(AppIcons.search, size: 14)
                            : SizedBox.square(
                                dimension: 18,
                                child: AppIconButton.text(
                                  key: const ValueKey(
                                    'terminal-history-search-clear',
                                  ),
                                  semanticLabel: '清空搜索'.tr,
                                  tooltip: '清空搜索'.tr,
                                  density: shadcn.ButtonDensity.compact,
                                  onPressed: _clearSearch,
                                  icon: const AppIcon(AppIcons.x, size: 12),
                                ),
                              ),
                      ),
                      onChanged: _onSearchChanged,
                    ),
                  ),
                ),
              ),
            ),
            if (hasSource &&
                snapshot != null &&
                snapshot.supported &&
                snapshot.entries.isNotEmpty)
              _filterBar(snapshot.entries.length),
            if (_error != null && snapshot != null) _refreshErrorBanner(),
            if (!(hasSource &&
                snapshot != null &&
                snapshot.supported &&
                snapshot.entries.isNotEmpty))
              const SizedBox(height: 8),
            Expanded(child: _body(context)),
            _footer(),
          ],
        ),
      ),
    );
  }

  Widget _header({
    required bool hasSource,
    required TerminalHistorySnapshot? snapshot,
  }) => SizedBox(
    height: 44,
    child: Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 8, 0),
      child: Row(
        children: [
          const AppIcon(
            AppIcons.history,
            size: 15,
            color: AppTheme.serverStatusCpuColor,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: LayoutBuilder(
              builder: (_, constraints) {
                final shell = snapshot?.shell;
                final updated = _updatedAt;
                final showShell =
                    shell != null &&
                    shell.isNotEmpty &&
                    constraints.maxWidth >= 120;
                final showUpdated =
                    updated != null && constraints.maxWidth >= 190;
                return Row(
                  children: [
                    Flexible(
                      child: Text(
                        '命令历史'.tr,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    if (showShell) ...[
                      const SizedBox(width: 6),
                      Container(
                        key: const ValueKey('terminal-history-shell'),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 5,
                          vertical: 1,
                        ),
                        decoration: BoxDecoration(
                          color: AppTheme.terminalControlBackground,
                          border: Border.all(color: AppTheme.terminalBorder),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: Text(
                          shell == 'powershell' ? 'pwsh' : shell,
                          style: shadcn.Theme.of(context).typography.mono
                              .copyWith(
                                fontSize: 10,
                                color: AppTheme.terminalMutedForeground,
                              ),
                        ),
                      ),
                    ],
                    if (showUpdated) ...[
                      const SizedBox(width: 6),
                      Text(
                        _formatTime(updated),
                        key: const ValueKey('terminal-history-updated'),
                        maxLines: 1,
                        style: const TextStyle(
                          fontSize: 10,
                          color: AppTheme.terminalMutedForeground,
                          fontFeatures: [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ],
                );
              },
            ),
          ),
          AppIconButton(
            key: const ValueKey('terminal-history-refresh'),
            semanticLabel: '刷新命令历史'.tr,
            tooltip: '刷新命令历史'.tr,
            icon: AppIcon(
              _loading ? AppIcons.hourglass : AppIcons.refreshCw,
              size: 15,
            ),
            onPressed: widget.active && hasSource && !_loading
                ? _refresh
                : null,
          ),
        ],
      ),
    ),
  );

  Widget _filterBar(int totalCount) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
    child: LayoutBuilder(
      builder: (_, constraints) {
        final shownCount = _filtered.length;
        final count = Text(
          _tokens.isEmpty
              ? '共 @total 条'.trParams({'total': '$totalCount'})
              : '@shown / @total 条'.trParams({
                  'shown': '$shownCount',
                  'total': '$totalCount',
                }),
          key: const ValueKey('terminal-history-count'),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: _mutedStyle.copyWith(
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        );
        final sortControl = SizedBox(
          width: 112,
          child: Semantics(
            label: '历史排序'.tr,
            child: shadcn.RadioGroup<TerminalHistorySort>(
              key: const ValueKey('terminal-history-sort'),
              value: _sort,
              onChanged: _setSort,
              child: Row(
                children: [
                  for (final option in TerminalHistorySort.values) ...[
                    if (option != TerminalHistorySort.values.first)
                      const SizedBox(width: 4),
                    Expanded(
                      child: shadcn.RadioCard<TerminalHistorySort>(
                        key: ValueKey('terminal-history-sort-${option.name}'),
                        value: option,
                        theme: const shadcn.RadioCardTheme(
                          padding: EdgeInsets.symmetric(
                            horizontal: 4,
                            vertical: 2,
                          ),
                        ),
                        child: Center(
                          child: Text(
                            (option == TerminalHistorySort.recent ? '最近' : '常用')
                                .tr,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(fontSize: 10),
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
        if (constraints.maxWidth < 256) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [count, const SizedBox(height: 5), sortControl],
          );
        }
        return Row(
          children: [
            Expanded(child: count),
            const SizedBox(width: 6),
            sortControl,
          ],
        );
      },
    ),
  );

  Widget _refreshErrorBanner() => Padding(
    padding: const EdgeInsets.fromLTRB(10, 0, 10, 6),
    child: DecoratedBox(
      key: const ValueKey('terminal-history-refresh-error'),
      decoration: BoxDecoration(
        color: StatusColors.failed.withValues(alpha: .08),
        border: Border.all(color: StatusColors.failed.withValues(alpha: .3)),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
        child: Row(
          children: [
            Expanded(
              child: Text(
                '更新失败，显示上次数据'.tr,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: _mutedStyle.copyWith(color: StatusColors.failed),
              ),
            ),
            const SizedBox(width: 6),
            shadcn.TextButton(
              size: shadcn.ButtonSize.small,
              density: shadcn.ButtonDensity.compact,
              onPressed: widget.active && !_loading ? _refresh : null,
              child: Text(
                '重试'.tr,
                style: const TextStyle(
                  fontSize: 11,
                  color: StatusColors.failed,
                ),
              ),
            ),
          ],
        ),
      ),
    ),
  );

  Widget _body(BuildContext context) {
    if (widget.source == null) {
      return _emptyState(icon: AppIcons.terminal, title: '当前终端未就绪，无法填入指令'.tr);
    }
    final snapshot = _snapshot;
    if (snapshot == null && _loading) {
      return _emptyState(title: '正在读取命令历史…'.tr);
    }
    if (snapshot == null && _error != null) {
      return _emptyState(
        icon: AppIcons.circleAlert,
        iconColor: StatusColors.failed,
        title: '命令历史读取失败'.tr,
        action: shadcn.OutlineButton(
          key: const ValueKey('terminal-history-retry'),
          size: shadcn.ButtonSize.small,
          onPressed: widget.active ? _refresh : null,
          child: Text('重试'.tr),
        ),
      );
    }
    if (snapshot != null && !snapshot.supported) {
      return _emptyState(
        icon: AppIcons.history,
        title: '暂不支持当前 Shell 的历史记录'.tr,
        subtitle: '支持 Bash、Zsh、Fish、Ash 与 PowerShell 的常用历史文件'.tr,
      );
    }
    final commands = snapshot?.entries ?? const [];
    if (commands.isEmpty) {
      return _emptyState(
        icon: AppIcons.history,
        title: '暂无已保存的命令'.tr,
        subtitle: 'Shell 写入历史文件后，点击刷新即可查看'.tr,
      );
    }
    if (_filtered.isEmpty) {
      return _emptyState(
        icon: AppIcons.search,
        title: '没有匹配的结果'.tr,
        action: shadcn.OutlineButton(
          key: const ValueKey('terminal-history-empty-clear'),
          size: shadcn.ButtonSize.small,
          onPressed: _clearSearch,
          child: Text('清空搜索'.tr),
        ),
      );
    }
    final monoStyle = shadcn.Theme.of(context).typography.mono.copyWith(
      fontSize: 12,
      height: 1.38,
      color: AppTheme.terminalForeground,
    );
    final canSaveQuick = Get.isRegistered<SettingsController>();
    return ListView.builder(
      key: const ValueKey('terminal-history-list'),
      controller: _scroll,
      padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
      itemCount: _filtered.length,
      itemBuilder: (context, index) {
        final entry = _filtered[index];
        final expanded = _expandedCommands.contains(entry.command);
        final canRun =
            !entry.isMultiline &&
            !widget.inputSyncEnabled &&
            widget.onExecuteCommand != null;
        final canSave =
            canSaveQuick && QuickCommand.validateCommand(entry.command) == null;
        return Padding(
          padding: const EdgeInsets.only(bottom: 4),
          child: _NullableIndexedSelection(
            selection: _selectedIndex,
            index: index,
            builder: (context, selected) => _HistoryCommandRow(
              index: index,
              entry: entry,
              selected: selected,
              expanded: expanded,
              tokens: _tokens,
              monoStyle: monoStyle,
              highlightCount: _sort == TerminalHistorySort.frequent,
              canRun: canRun,
              canSaveQuick: canSave,
              rowContexts: _rowContexts,
              onHover: () {
                if (_selectedIndex.value != null) _selectedIndex.value = null;
              },
              onSelect: () {
                _selectedIndex.value = null;
                widget.onSelectCommand(entry.command);
              },
              onRun: canRun
                  ? () {
                      _selectedIndex.value = null;
                      _executeEntry(entry);
                    }
                  : null,
              onToggleExpand: () => _toggleExpanded(entry.command),
              onSaveQuick: canSave
                  ? () => unawaited(_saveToQuickCommands(entry))
                  : null,
            ),
          ),
        );
      },
    );
  }

  Widget _emptyState({
    required String title,
    AppIcons? icon,
    Color iconColor = AppTheme.terminalMutedForeground,
    String? subtitle,
    Widget? action,
  }) => Center(
    child: Padding(
      padding: const EdgeInsets.all(20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            AppIcon(icon, size: 24, color: iconColor),
            const SizedBox(height: 8),
          ],
          Text(
            title,
            textAlign: TextAlign.center,
            style: const TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w500,
              color: AppTheme.terminalForeground,
            ),
          ),
          if (subtitle != null) ...[
            const SizedBox(height: 4),
            Text(subtitle, textAlign: TextAlign.center, style: _mutedStyle),
          ],
          if (action != null) ...[const SizedBox(height: 10), action],
        ],
      ),
    ),
  );

  Widget _footer() {
    final hint = widget.inputSyncEnabled
        ? '仅显示已保存的命令，确认后再按回车执行'.tr
        : '点击或 ↵ 填入终端 · ⇧↵ 直接执行'.tr;
    return DecoratedBox(
      decoration: const BoxDecoration(
        border: Border(top: BorderSide(color: AppTheme.terminalBorder)),
      ),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(10, 6, 10, 8),
        child: shadcn.Tooltip(
          tooltip: (_) => shadcn.TooltipContainer(
            child: Text('仅显示 Shell 已保存的历史命令，刷新可同步最新记录'.tr),
          ),
          child: Text(
            hint,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: _mutedStyle,
          ),
        ),
      ),
    );
  }

  static String _formatTime(DateTime time) => [
    time.hour,
    time.minute,
    time.second,
  ].map((n) => n.toString().padLeft(2, '0')).join(':');

  static const _mutedStyle = TextStyle(
    color: AppTheme.terminalMutedForeground,
    fontSize: 11,
  );
}

class _NullableIndexedSelection extends StatefulWidget {
  const _NullableIndexedSelection({
    required this.selection,
    required this.index,
    required this.builder,
  });

  final ValueListenable<int?> selection;
  final int index;
  final Widget Function(BuildContext, bool) builder;

  @override
  State<_NullableIndexedSelection> createState() =>
      _NullableIndexedSelectionState();
}

class _NullableIndexedSelectionState extends State<_NullableIndexedSelection> {
  bool get _matches => widget.selection.value == widget.index;
  late bool _selected;

  @override
  void initState() {
    super.initState();
    _selected = _matches;
    widget.selection.addListener(_onSelection);
  }

  @override
  void didUpdateWidget(covariant _NullableIndexedSelection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selection != widget.selection) {
      oldWidget.selection.removeListener(_onSelection);
      widget.selection.addListener(_onSelection);
    }
    _selected = _matches;
  }

  void _onSelection() {
    final selected = _matches;
    if (_selected != selected) setState(() => _selected = selected);
  }

  @override
  void dispose() {
    widget.selection.removeListener(_onSelection);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, _selected);
}

class _HistoryCommandRow extends StatefulWidget {
  const _HistoryCommandRow({
    required this.index,
    required this.entry,
    required this.selected,
    required this.expanded,
    required this.tokens,
    required this.monoStyle,
    required this.highlightCount,
    required this.canRun,
    required this.canSaveQuick,
    required this.rowContexts,
    required this.onSelect,
    required this.onToggleExpand,
    this.onHover,
    this.onRun,
    this.onSaveQuick,
  });

  final int index;
  final TerminalHistoryEntry entry;
  final bool selected;
  final bool expanded;
  final List<String> tokens;
  final TextStyle monoStyle;
  final bool highlightCount;
  final bool canRun;
  final bool canSaveQuick;
  final Map<int, BuildContext> rowContexts;
  final VoidCallback onSelect;
  final VoidCallback onToggleExpand;
  final VoidCallback? onHover;
  final VoidCallback? onRun;
  final VoidCallback? onSaveQuick;

  @override
  State<_HistoryCommandRow> createState() => _HistoryCommandRowState();
}

class _HistoryCommandRowState extends State<_HistoryCommandRow> {
  bool _hovered = false;

  bool get _isExpandable =>
      widget.entry.isMultiline || widget.entry.command.length > 56;

  @override
  void initState() {
    super.initState();
    widget.rowContexts[widget.index] = context;
  }

  @override
  void didUpdateWidget(_HistoryCommandRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.index != widget.index &&
        identical(widget.rowContexts[oldWidget.index], context)) {
      widget.rowContexts.remove(oldWidget.index);
    }
    widget.rowContexts[widget.index] = context;
  }

  @override
  void dispose() {
    if (identical(widget.rowContexts[widget.index], context)) {
      widget.rowContexts.remove(widget.index);
    }
    super.dispose();
  }

  void _showContextMenu(TapUpDetails details) {
    final entry = widget.entry;
    final items = <(String, String)>[
      ('insert', '填入终端'.tr),
      ('run', '填入并执行'.tr),
      ('copy', '复制命令'.tr),
      if (_isExpandable)
        ('toggle-expand', (widget.expanded ? '收起完整命令' : '展开完整命令').tr),
      if (widget.canSaveQuick) ('save-quick', '添加到常用指令…'.tr),
    ];
    final disabled = <String>{if (!widget.canRun) 'run'};
    final icons = <String, AppIcons>{
      'insert': AppIcons.terminal,
      'run': AppIcons.play,
      'copy': AppIcons.copy,
      'toggle-expand': widget.expanded
          ? AppIcons.chevronUp
          : AppIcons.chevronDown,
      'save-quick': AppIcons.quickCommands,
    };
    shadcn.showDropdown<void>(
      context: context,
      position: details.globalPosition,
      alignment: Alignment.topLeft,
      anchorAlignment: Alignment.topRight,
      offset: const Offset(4, 0),
      follow: false,
      builder: (_) => shadcn.DropdownMenu(
        children: appMenuItems<String>(
          items,
          (action) {
            if (!mounted) return;
            switch (action) {
              case 'insert':
                widget.onSelect();
              case 'run':
                widget.onRun?.call();
              case 'copy':
                unawaited(copyAppText(entry.command));
              case 'toggle-expand':
                widget.onToggleExpand();
              case 'save-quick':
                widget.onSaveQuick?.call();
            }
          },
          disabledValues: disabled,
          icons: icons,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final entry = widget.entry;
    final hasMetadata =
        entry.executedAt != null || entry.count > 1 || entry.isMultiline;
    final showActions = _hovered || widget.selected;
    final commandWidget = _commandDisplay();
    final content = !widget.expanded && _isExpandable
        ? shadcn.Tooltip(
            alignment: Alignment.bottomCenter,
            anchorAlignment: Alignment.topCenter,
            waitDuration: const Duration(milliseconds: 380),
            tooltip: (_) => shadcn.TooltipContainer(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 340),
                child: Builder(
                  builder: (tooltipContext) => Text(
                    entry.command,
                    maxLines: 12,
                    overflow: TextOverflow.ellipsis,
                    style: widget.monoStyle.copyWith(
                      fontSize: 11,
                      height: 1.4,
                      color: shadcn.Theme.of(tooltipContext)
                          .colorScheme
                          .primaryForeground,
                    ),
                  ),
                ),
              ),
            ),
            child: commandWidget,
          )
        : commandWidget;

    return MouseRegion(
      onEnter: (_) {
        setState(() => _hovered = true);
        widget.onHover?.call();
      },
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onSecondaryTapUp: _showContextMenu,
        child: Stack(
          children: [
            ExcludeFocus(
              child: Semantics(
                button: true,
                label: entry.command,
                child: MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: GestureDetector(
                    key: ValueKey('terminal-history-item-${widget.index}'),
                    behavior: HitTestBehavior.opaque,
                    onTap: widget.onSelect,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(6),
                        color: showActions
                            ? AppTheme.terminalControlBackground
                            : const Color(0x00000000),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            content,
                            if (hasMetadata) ...[
                              const SizedBox(height: 4),
                              _metadataRow(entry),
                            ],
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            if (showActions)
              Positioned(top: 4, right: 4, child: _floatingActions(entry)),
          ],
        ),
      ),
    );
  }

  Widget _commandDisplay() {
    final command = widget.entry.command;
    final maxLines = widget.expanded ? null : 2;
    final overflow = widget.expanded ? null : TextOverflow.ellipsis;
    if (widget.tokens.isEmpty) {
      return Text(
        command,
        maxLines: maxLines,
        overflow: overflow,
        style: widget.monoStyle,
      );
    }
    final lower = command.toLowerCase();
    if (lower.length != command.length) {
      return Text(
        command,
        maxLines: maxLines,
        overflow: overflow,
        style: widget.monoStyle,
      );
    }
    final intervals = <(int, int)>[];
    for (final token in widget.tokens) {
      var start = 0;
      while (true) {
        final index = lower.indexOf(token, start);
        if (index < 0) break;
        intervals.add((index, index + token.length));
        start = index + token.length;
      }
    }
    if (intervals.isEmpty) {
      return Text(
        command,
        maxLines: maxLines,
        overflow: overflow,
        style: widget.monoStyle,
      );
    }
    intervals.sort(
      (a, b) => a.$1 != b.$1 ? a.$1.compareTo(b.$1) : a.$2.compareTo(b.$2),
    );
    final merged = <(int, int)>[];
    for (final range in intervals) {
      if (merged.isEmpty || range.$1 > merged.last.$2) {
        merged.add(range);
      } else if (range.$2 > merged.last.$2) {
        merged[merged.length - 1] = (merged.last.$1, range.$2);
      }
    }
    final highlightStyle = widget.monoStyle.copyWith(
      backgroundColor: AppTheme.terminalSearchMatch,
      color: AppTheme.terminalSearchOption,
      fontWeight: FontWeight.w600,
    );
    final spans = <TextSpan>[];
    var cursor = 0;
    for (final (start, end) in merged) {
      if (start > cursor) {
        spans.add(TextSpan(text: command.substring(cursor, start)));
      }
      spans.add(
        TextSpan(text: command.substring(start, end), style: highlightStyle),
      );
      cursor = end;
    }
    if (cursor < command.length) {
      spans.add(TextSpan(text: command.substring(cursor)));
    }
    return Text.rich(
      TextSpan(children: spans, style: widget.monoStyle),
      maxLines: maxLines,
      overflow: overflow,
    );
  }

  Widget _metadataRow(TerminalHistoryEntry entry) => Wrap(
    spacing: 6,
    runSpacing: 2,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      if (entry.executedAt case final executedAt?) _timeBadge(executedAt),
      if (entry.count > 1)
        _pill(
          text: '×${entry.count}',
          color: widget.highlightCount
              ? AppTheme.serverStatusCpuColor
              : AppTheme.terminalMutedForeground,
        ),
      if (entry.isMultiline)
        _pill(
          text: '@lines 行'.trParams({'lines': '${entry.lineCount}'}),
          color: AppTheme.serverStatusMemoryColor,
        ),
    ],
  );

  Widget _timeBadge(DateTime utcTime) {
    final local = utcTime.toLocal();
    final full =
        '${local.year}-${_pad2(local.month)}-${_pad2(local.day)} '
        '${_pad2(local.hour)}:${_pad2(local.minute)}:${_pad2(local.second)}';
    return shadcn.Tooltip(
      tooltip: (_) => shadcn.TooltipContainer(child: Text(full)),
      child: Text(
        _relativeTime(local),
        style: const TextStyle(
          fontSize: 10,
          color: AppTheme.terminalMutedForeground,
          fontFeatures: [FontFeature.tabularFigures()],
        ),
      ),
    );
  }

  Widget _pill({required String text, required Color color}) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 0.5),
    decoration: BoxDecoration(
      color: color.withValues(alpha: .12),
      borderRadius: BorderRadius.circular(4),
    ),
    child: Text(
      text,
      style: TextStyle(
        fontSize: 10,
        color: color,
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
    ),
  );

  Widget _floatingActions(TerminalHistoryEntry entry) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      IgnorePointer(
        child: SizedBox(
          width: 14,
          height: 24,
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.centerLeft,
                end: Alignment.centerRight,
                colors: [
                  AppTheme.terminalControlBackground.withValues(alpha: 0),
                  AppTheme.terminalControlBackground,
                ],
              ),
            ),
          ),
        ),
      ),
      DecoratedBox(
        key: ValueKey('terminal-history-actions-${widget.index}'),
        decoration: BoxDecoration(
          color: AppTheme.terminalControlBackground,
          borderRadius: BorderRadius.circular(5),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_isExpandable)
              SizedBox.square(
                dimension: 22,
                child: AppIconButton(
                  key: ValueKey('terminal-history-expand-${widget.index}'),
                  semanticLabel: (widget.expanded ? '收起完整命令' : '展开完整命令').tr,
                  tooltip: (widget.expanded ? '收起完整命令' : '展开完整命令').tr,
                  density: shadcn.ButtonDensity.compact,
                  icon: AppIcon(
                    widget.expanded ? AppIcons.chevronUp : AppIcons.chevronDown,
                    size: 12,
                  ),
                  onPressed: widget.onToggleExpand,
                ),
              ),
            if (widget.canRun && widget.onRun != null)
              SizedBox.square(
                dimension: 22,
                child: AppIconButton(
                  key: ValueKey('terminal-history-run-${widget.index}'),
                  semanticLabel: '填入并执行'.tr,
                  tooltip: '填入并执行'.tr,
                  density: shadcn.ButtonDensity.compact,
                  icon: const AppIcon(
                    AppIcons.play,
                    size: 12,
                    color: AppTheme.serverStatusCpuColor,
                  ),
                  onPressed: widget.onRun,
                ),
              ),
            SizedBox.square(
              dimension: 22,
              child: AppCopyButton(
                key: ValueKey('terminal-history-copy-${widget.index}'),
                text: entry.command,
                size: 12,
                semanticLabel: '复制命令'.tr,
              ),
            ),
            if (widget.canSaveQuick && widget.onSaveQuick != null)
              SizedBox.square(
                dimension: 22,
                child: AppIconButton(
                  key: ValueKey('terminal-history-save-${widget.index}'),
                  semanticLabel: '添加到常用指令'.tr,
                  tooltip: '添加到常用指令'.tr,
                  density: shadcn.ButtonDensity.compact,
                  icon: const AppIcon(AppIcons.quickCommands, size: 12),
                  onPressed: widget.onSaveQuick,
                ),
              ),
          ],
        ),
      ),
    ],
  );

  static String _relativeTime(DateTime local) {
    final now = DateTime.now();
    final diff = now.difference(local);
    if (diff.isNegative || diff.inMinutes < 1) return '刚刚'.tr;
    if (diff.inHours < 1) {
      return '@count 分钟前'.trParams({'count': '${diff.inMinutes}'});
    }
    final nowDay = DateTime(now.year, now.month, now.day);
    final localDay = DateTime(local.year, local.month, local.day);
    final daysAgo = nowDay.difference(localDay).inDays;
    if (daysAgo == 0) {
      return '@count 小时前'.trParams({'count': '${diff.inHours}'});
    }
    final time = '${_pad2(local.hour)}:${_pad2(local.minute)}';
    if (daysAgo == 1) return '昨天 @time'.trParams({'time': time});
    if (local.year == now.year) {
      return '${_pad2(local.month)}-${_pad2(local.day)} $time';
    }
    return '${local.year}-${_pad2(local.month)}-${_pad2(local.day)}';
  }

  static String _pad2(int value) => value.toString().padLeft(2, '0');
}
