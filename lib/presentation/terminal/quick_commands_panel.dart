import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/settings/settings_controller.dart';
import '../../domain/entities/settings_tab.dart';
import '../../domain/terminal/quick_command.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../settings/settings_page.dart';
import '../theme/app_theme.dart';
import 'terminal_search_field.dart';

const _commandMonoStyle = TextStyle(
  fontFamily: 'Cascadia Mono',
  fontFamilyFallback: ['Menlo', 'PingFang SC', 'Microsoft YaHei', 'monospace'],
  fontSize: 12,
  height: 1.25,
);

/// 终端底部常用运维指令面板：左侧分类 Tab，右侧 Badge 列表与悬停功能说明。
class QuickCommandsPanel extends StatefulWidget {
  const QuickCommandsPanel({
    required this.onSelectCommand,
    required this.onClose,
    this.targetLabel,
    super.key,
  });

  final ValueChanged<QuickCommand> onSelectCommand;
  final VoidCallback onClose;
  final String? targetLabel;

  @override
  State<QuickCommandsPanel> createState() => _QuickCommandsPanelState();
}

class _QuickCommandsPanelState extends State<QuickCommandsPanel> {
  final _search = TextEditingController();
  final _commandsScroll = ScrollController();
  String? _selectedCategoryId;
  String _query = '';

  @override
  void initState() {
    super.initState();
    _search.addListener(_onSearchChanged);
  }

  @override
  void dispose() {
    _search.removeListener(_onSearchChanged);
    _search.dispose();
    _commandsScroll.dispose();
    super.dispose();
  }

  void _onSearchChanged() {
    final query = _search.text.trim().toLowerCase();
    if (_query != query) setState(() => _query = query);
  }

  void _selectCategory(List<QuickCommandCategory> categories, int index) {
    if (index < 0 || index >= categories.length) return;
    if (_search.text.isNotEmpty) {
      _search.clear();
    }
    setState(() => _selectedCategoryId = categories[index].id);
    if (_commandsScroll.hasClients) {
      _commandsScroll.jumpTo(0);
    }
  }

  static AppIcons _iconFor(QuickCommandCategory category) =>
      switch (category.builtInId) {
        QuickCommandCategoryId.system => AppIcons.statusServer,
        QuickCommandCategoryId.files => AppIcons.fileText,
        QuickCommandCategoryId.process => AppIcons.processes,
        QuickCommandCategoryId.network => AppIcons.networkPorts,
        QuickCommandCategoryId.docker => AppIcons.container,
        QuickCommandCategoryId.kubernetes => AppIcons.kubernetes,
        QuickCommandCategoryId.database => AppIcons.database,
        QuickCommandCategoryId.nginx => AppIcons.proxy,
        QuickCommandCategoryId.packages => AppIcons.packageBox,
        QuickCommandCategoryId.git => AppIcons.code,
        null => AppIcons.folder,
      };

  static String _categoryLabel(QuickCommandCategory category) =>
      category.isBuiltIn ? category.title.tr : category.title;

  @override
  Widget build(BuildContext context) {
    if (Get.isRegistered<SettingsController>()) {
      final settings = Get.find<SettingsController>();
      return Obx(() => _buildContent(settings.customQuickCommandGroups));
    }
    return _buildContent(const []);
  }

  Widget _buildContent(List<QuickCommandCategory> customGroups) {
    final categories = QuickCommandCatalog.combined(customGroups);
    final selectedIndex = math.max(
      0,
      categories.indexWhere((item) => item.id == _selectedCategoryId),
    );
    final selectedCategory = categories[selectedIndex];
    final searchMatches = QuickCommandCatalog.search(
      _query,
      translate: (key) => key.tr,
      sourceCategories: categories,
    );

    return ColoredBox(
      key: const ValueKey('quick-commands-panel'),
      color: AppTheme.terminalBackground,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final width = constraints.maxWidth;
          final tabRailWidth = width < 360 ? 100.0 : 136.0;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _header(width),
              Expanded(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _tabRail(
                      categories: categories,
                      customCount: customGroups.length,
                      selectedIndex: selectedIndex,
                      width: tabRailWidth,
                    ),
                    Expanded(
                      child: _commandsArea(
                        selectedCategory: selectedCategory,
                        searchMatches: searchMatches,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _header(double width) {
    final targetLabel = widget.targetLabel;
    final showTarget = targetLabel != null && width >= 440;
    return Container(
      key: const ValueKey('quick-commands-header'),
      height: 40,
      padding: const EdgeInsets.fromLTRB(12, 0, 8, 0),
      decoration: const BoxDecoration(
        color: AppTheme.terminalBackground,
        border: Border(bottom: BorderSide(color: AppTheme.terminalBorder)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          const AppIcon(
            AppIcons.quickCommands,
            size: 14,
            color: AppTheme.serverStatusCpuColor,
          ),
          const SizedBox(width: 7),
          Expanded(
            child: Row(
              children: [
                Flexible(
                  child: Text(
                    '常用指令'.tr,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: AppTheme.terminalForeground,
                    ),
                  ),
                ),
                if (showTarget || width >= 520) ...[
                  const SizedBox(width: 8),
                  Flexible(
                    child: Text(
                      showTarget ? '· $targetLabel' : '点击填入聚焦终端，悬停查看说明'.tr,
                      key: showTarget
                          ? const ValueKey('quick-commands-target')
                          : null,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 11,
                        color: AppTheme.terminalMutedForeground,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (width >= 300) ...[
            const SizedBox(width: 8),
            SizedBox(
              width: math.min(200, width * 0.34),
              child: TerminalSearchField(
                fieldKey: const ValueKey('quick-commands-search'),
                clearKey: const ValueKey('quick-commands-search-clear'),
                controller: _search,
                semanticLabel: '搜索常用指令'.tr,
                hintText: '搜索指令或用途'.tr,
              ),
            ),
          ],
          if (Get.isRegistered<SettingsController>()) ...[
            const SizedBox(width: 4),
            AppIconButton(
              key: const ValueKey('quick-commands-manage'),
              semanticLabel: '管理常用指令'.tr,
              tooltip: '管理常用指令'.tr,
              density: shadcn.ButtonDensity.compact,
              onPressed: () => openSettingsPage(tab: SettingsTab.quickCommands),
              icon: const AppIcon(AppIcons.settings, size: 14),
            ),
          ],
          const SizedBox(width: 2),
          AppIconButton(
            key: const ValueKey('quick-commands-close'),
            semanticLabel: '收起常用指令'.tr,
            tooltip: '收起常用指令'.tr,
            density: shadcn.ButtonDensity.compact,
            onPressed: widget.onClose,
            icon: const AppIcon(AppIcons.x, size: 14),
          ),
        ],
      ),
    );
  }

  Widget _tabRail({
    required List<QuickCommandCategory> categories,
    required int customCount,
    required int selectedIndex,
    required double width,
  }) => Container(
    key: const ValueKey('quick-commands-tabs'),
    width: width,
    decoration: const BoxDecoration(
      border: Border(right: BorderSide(color: AppTheme.terminalBorder)),
    ),
    child: ListView.builder(
      primary: false,
      padding: const EdgeInsets.all(6),
      itemCount: categories.length + (customCount > 0 ? 1 : 0),
      itemBuilder: (context, i) {
        if (customCount > 0 && i == customCount) {
          return const Padding(
            padding: EdgeInsets.symmetric(horizontal: 6, vertical: 4),
            child: SizedBox(
              height: 1,
              child: ColoredBox(color: AppTheme.terminalBorder),
            ),
          );
        }
        final index = customCount > 0 && i > customCount ? i - 1 : i;
        final category = categories[index];
        final label = _categoryLabel(category);
        final active = _query.isEmpty && index == selectedIndex;
        return ExcludeFocus(
          child: Padding(
            padding: const EdgeInsets.only(bottom: 2),
            child: Semantics(
              button: true,
              selected: active,
              label: label,
              child: MouseRegion(
                cursor: SystemMouseCursors.click,
                child: GestureDetector(
                  key: ValueKey('quick-commands-tab-${category.id}'),
                  behavior: HitTestBehavior.opaque,
                  onTap: () => _selectCategory(categories, index),
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 90),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 6,
                    ),
                    decoration: BoxDecoration(
                      color: active ? AppTheme.terminalControlBackground : null,
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Row(
                      children: [
                        Container(
                          width: 2.5,
                          height: 12,
                          decoration: BoxDecoration(
                            color: active
                                ? AppTheme.serverStatusCpuColor
                                : const Color(0x00000000),
                            borderRadius: BorderRadius.circular(2),
                          ),
                        ),
                        const SizedBox(width: 6),
                        AppIcon(
                          _iconFor(category),
                          size: 13,
                          color: active
                              ? AppTheme.terminalForeground
                              : AppTheme.terminalMutedForeground,
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            label,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: active
                                  ? FontWeight.w600
                                  : FontWeight.w400,
                              color: active
                                  ? AppTheme.terminalForeground
                                  : AppTheme.terminalMutedForeground,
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
        );
      },
    ),
  );

  Widget _commandsArea({
    required QuickCommandCategory selectedCategory,
    required List<QuickCommandMatch> searchMatches,
  }) => LayoutBuilder(
    builder: (context, constraints) {
      final maxTextWidth = math.max(0.0, constraints.maxWidth - 46);
      final searching = _query.isNotEmpty;
      if (searching && searchMatches.isEmpty) {
        return Center(
          child: Text(
            '没有匹配的常用指令'.tr,
            key: const ValueKey('quick-commands-empty'),
            style: const TextStyle(
              fontSize: 12,
              color: AppTheme.terminalMutedForeground,
            ),
          ),
        );
      }
      if (!searching && selectedCategory.commands.isEmpty) {
        return Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '当前分组暂无指令'.tr,
                style: const TextStyle(
                  fontSize: 12,
                  color: AppTheme.terminalMutedForeground,
                ),
              ),
              if (Get.isRegistered<SettingsController>()) ...[
                const SizedBox(height: 8),
                shadcn.OutlineButton(
                  size: shadcn.ButtonSize.small,
                  onPressed: () =>
                      openSettingsPage(tab: SettingsTab.quickCommands),
                  child: Text('前往管理添加'.tr),
                ),
              ],
            ],
          ),
        );
      }
      final commands = selectedCategory.commands;
      final count = searching ? searchMatches.length : commands.length;
      Widget badge(int index) {
        final match = searching ? searchMatches[index] : null;
        final command = match?.command ?? commands[index];
        return _QuickCommandBadge(
          command: command,
          categoryTitle: match == null ? null : _categoryLabel(match.category),
          maxTextWidth: maxTextWidth,
          onPressed: () => widget.onSelectCommand(command),
        );
      }

      // 每块保留按内容宽度换行，长列表仅创建视口附近的按钮和提示。
      const blockSize = 24;
      return ListView.separated(
        key: const ValueKey('quick-commands-list'),
        controller: _commandsScroll,
        padding: const EdgeInsets.all(12),
        itemCount: (count + blockSize - 1) ~/ blockSize,
        separatorBuilder: (_, _) => const SizedBox(height: 8),
        itemBuilder: (_, block) {
          final start = block * blockSize;
          final end = math.min(count, start + blockSize);
          return Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [for (var i = start; i < end; i++) badge(i)],
          );
        },
      );
    },
  );
}

class _QuickCommandBadge extends StatelessWidget {
  const _QuickCommandBadge({
    required this.command,
    required this.maxTextWidth,
    required this.onPressed,
    this.categoryTitle,
  });

  final QuickCommand command;
  final String? categoryTitle;
  final double maxTextWidth;
  final VoidCallback onPressed;

  static final shadcn.AbstractButtonStyle _badgeStyle =
      const shadcn.ButtonStyle.outline(
        size: shadcn.ButtonSize.small,
        density: shadcn.ButtonDensity.dense,
        shape: shadcn.ButtonShape.rectangle,
      ).copyWith(
        padding: (context, states, value) =>
            const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: (context, states, value) {
          final hovered = states.contains(WidgetState.hovered);
          final pressed = states.contains(WidgetState.pressed);
          return BoxDecoration(
            color: pressed
                ? const Color(0xFF272E39)
                : hovered
                ? const Color(0xFF1F242D)
                : AppTheme.terminalControlBackground,
            border: Border.all(
              color: hovered || pressed
                  ? AppTheme.terminalSelectedBorder
                  : AppTheme.terminalBorder,
            ),
            borderRadius: BorderRadius.circular(6),
          );
        },
        textStyle: (context, states, value) =>
            _commandMonoStyle.copyWith(color: AppTheme.terminalForeground),
      );

  @override
  Widget build(BuildContext context) {
    final summary = command.isBuiltIn ? command.summary.tr : command.summary;
    final category = categoryTitle;
    final semanticSummary = summary.isEmpty ? '' : ' · $summary';
    final title = summary.isEmpty
        ? category
        : category == null
        ? summary
        : '[$category] $summary';
    return shadcn.Tooltip(
      alignment: Alignment.bottomCenter,
      anchorAlignment: Alignment.topCenter,
      waitDuration: const Duration(milliseconds: 220),
      tooltip: (context) => shadcn.TooltipContainer(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 340),
          child: Builder(
            builder: (context) {
              final baseColor = DefaultTextStyle.of(context).style.color;
              final mutedColor = baseColor?.withValues(alpha: 0.72);
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (title != null) ...[
                    Text(
                      title,
                      style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        height: 1.35,
                      ),
                    ),
                    const SizedBox(height: 4),
                  ],
                  Text(
                    command.displayCommand,
                    style: _commandMonoStyle.copyWith(
                      fontSize: 11,
                      color: summary.isNotEmpty ? mutedColor : baseColor,
                    ),
                  ),
                ],
              );
            },
          ),
        ),
      ),
      child: Semantics(
        button: true,
        label: '${command.displayCommand}$semanticSummary',
        child: shadcn.OutlineBadge(
          key: ValueKey('quick-command-${command.id}'),
          style: _badgeStyle,
          onPressed: onPressed,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: maxTextWidth),
            child: Text(
              command.displayCommand,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              softWrap: false,
            ),
          ),
        ),
      ),
    );
  }
}
