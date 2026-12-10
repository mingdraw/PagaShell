import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../domain/terminal/terminal_history.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_list_row.dart';
import '../components/app_text_form_field.dart';
import '../theme/app_theme.dart';

class TerminalHistoryPanel extends StatefulWidget {
  const TerminalHistoryPanel({
    required this.source,
    required this.active,
    required this.inputSyncEnabled,
    required this.searchFocusNode,
    required this.onSelectCommand,
    this.targetLabel,
    super.key,
  });

  final TerminalHistorySource? source;
  final bool active;
  final bool inputSyncEnabled;
  final FocusNode searchFocusNode;
  final ValueChanged<String> onSelectCommand;
  final String? targetLabel;

  @override
  State<TerminalHistoryPanel> createState() => _TerminalHistoryPanelState();
}

class _TerminalHistoryPanelState extends State<TerminalHistoryPanel> {
  final _search = TextEditingController();
  final _scroll = ScrollController(keepScrollOffset: false);
  Future<List<String>>? _entries;
  String _query = '';

  @override
  void initState() {
    super.initState();
    if (widget.active) _entries = _load();
  }

  @override
  void didUpdateWidget(TerminalHistoryPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    final sourceChanged = !identical(widget.source, oldWidget.source);
    if (sourceChanged) _entries = null;
    if (widget.active && (sourceChanged || !oldWidget.active)) {
      _entries = _load();
    }
  }

  Future<List<String>>? _load() {
    final source = widget.source;
    return source == null
        ? null
        : Future.sync(source.readTerminalHistory)
              .timeout(const Duration(seconds: 5));
  }

  void _refresh() {
    final entries = _load();
    setState(() {
      _entries = entries;
    });
  }

  @override
  void dispose() {
    _scroll.dispose();
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ColoredBox(
    key: const ValueKey('terminal-history-panel'),
    color: AppTheme.terminalBackground,
    child: FutureBuilder<List<String>>(
      future: _entries,
      builder: (context, snapshot) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            height: 44,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 8, 0),
              child: Row(
                children: [
                  const AppIcon(AppIcons.history, size: 15),
                  const SizedBox(width: 8),
                  Expanded(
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
                  AppIconButton(
                    key: const ValueKey('terminal-history-refresh'),
                    semanticLabel: '刷新命令历史'.tr,
                    tooltip: '刷新命令历史'.tr,
                    icon: const AppIcon(AppIcons.statusRefresh, size: 15),
                    onPressed:
                        widget.active &&
                            widget.source != null &&
                            snapshot.connectionState != ConnectionState.waiting
                        ? _refresh
                        : null,
                  ),
                ],
              ),
            ),
          ),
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
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 0, 10, 8),
            child: Semantics(
              label: '搜索命令历史'.tr,
              child: AppTextFormField(
                key: const ValueKey('terminal-history-search'),
                controller: _search,
                focusNode: widget.searchFocusNode,
                compact: true,
                enableSuggestions: false,
                autocorrect: false,
                smartPunctuation: false,
                decoration: AppInputDecoration(
                  hintText: '搜索命令历史'.tr,
                  suffixIcon: const AppIcon(AppIcons.search, size: 14),
                ),
                onChanged: (value) {
                  if (_scroll.hasClients) _scroll.jumpTo(0);
                  setState(() => _query = value.trim().toLowerCase());
                },
              ),
            ),
          ),
          Expanded(child: _body(context, snapshot)),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
            child: Text(
              (widget.inputSyncEnabled
                      ? '同步输入已开启。点击填入本页签的所有窗格，按回车执行。'
                      : '仅显示已保存的命令。点击填入终端，按回车执行。')
                  .tr,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: _mutedStyle,
            ),
          ),
        ],
      ),
    ),
  );

  static const _mutedStyle = TextStyle(
    color: AppTheme.terminalMutedForeground,
    fontSize: 11,
  );

  Widget _body(BuildContext context, AsyncSnapshot<List<String>> snapshot) {
    if (widget.source == null) {
      return _message('当前终端未就绪，无法填入指令'.tr);
    }
    if (snapshot.connectionState != ConnectionState.done) {
      return _message('正在读取命令历史…'.tr);
    }
    if (snapshot.hasError) return _message('命令历史读取失败'.tr);
    final commands = snapshot.requireData;
    if (commands.isEmpty) return _message('暂无已保存的命令'.tr);
    final filtered = _query.isEmpty
        ? commands
        : commands.where((s) => s.toLowerCase().contains(_query)).toList();
    if (filtered.isEmpty) return _message('没有匹配的结果'.tr);
    final commandStyle = shadcn.Theme.of(context).typography.mono;
    return ListView.builder(
      controller: _scroll,
      padding: AppTheme.dialogScrollPadding(context),
      itemCount: filtered.length,
      itemBuilder: (context, index) {
        final command = filtered[index];
        return AppListRow(
          title: Text(
            command,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: commandStyle,
          ),
          onTap: () => widget.onSelectCommand(command),
        );
      },
    );
  }

  Widget _message(String text) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 12),
    child: Center(child: Text(text, textAlign: TextAlign.center)),
  );
}
