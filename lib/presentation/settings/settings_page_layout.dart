import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../domain/entities/settings_tab.dart';
import '../components/app_icon.dart';
import '../components/app_list_row.dart';
import '../theme/app_theme.dart';

class SettingsPageLayout extends StatefulWidget {
  const SettingsPageLayout({
    required this.tab,
    required this.onSelected,
    required this.mcpRunning,
    required this.sliver,
    this.trailingSliver,
    super.key,
  });

  final SettingsTab tab;
  final ValueChanged<SettingsTab>? onSelected;
  final bool mcpRunning;
  final Widget sliver;
  final Widget? trailingSliver;

  @override
  State<SettingsPageLayout> createState() => _SettingsPageLayoutState();
}

class _SettingsPageLayoutState extends State<SettingsPageLayout> {
  final _scrollPositions = PageStorageBucket();
  final _navKeys = {for (final tab in SettingsTab.values) tab: GlobalKey()};
  SettingsTab? _revealedTab;

  void _revealCompactSelection(bool compact) {
    if (!compact) {
      _revealedTab = null;
      return;
    }
    final tab = widget.tab;
    if (_revealedTab == tab) return;
    _revealedTab = tab;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _revealedTab != tab) return;
      if (_navKeys[tab]?.currentContext case final item?) {
        unawaited(Scrollable.ensureVisible(item, alignment: 0.5));
      }
    });
  }

  static AppIcons _icon(SettingsTab tab) => switch (tab) {
    SettingsTab.general => AppIcons.settings2,
    SettingsTab.terminal => AppIcons.terminal,
    SettingsTab.shortcuts => AppIcons.keyboard,
    SettingsTab.rdp => AppIcons.rdp,
    SettingsTab.quickCommands => AppIcons.quickCommands,
    SettingsTab.proxy => AppIcons.proxy,
    SettingsTab.ai => AppIcons.bot,
    SettingsTab.dataMigration => AppIcons.fileImport,
    SettingsTab.security => AppIcons.shieldCheck,
    SettingsTab.experimental => AppIcons.flask,
    SettingsTab.about => AppIcons.info,
  };

  Widget _navItem(
    BuildContext context,
    SettingsTab tab, {
    required bool compact,
  }) {
    final theme = shadcn.Theme.of(context);
    final colors = theme.colorScheme;
    final selected = widget.tab == tab;
    final foreground = selected ? colors.foreground : colors.mutedForeground;
    return KeyedSubtree(
      key: _navKeys[tab],
      child: Semantics(
        selected: selected,
        button: true,
        child: AppSurfaceAction(
          key: ValueKey('settings-nav-${tab.name}'),
          onTap: widget.onSelected == null
              ? null
              : () => widget.onSelected?.call(tab),
          borderRadius: theme.borderRadiusMd,
          child: Stack(
            children: [
              Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(12, 8, 10, 8),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 8,
                  children: [
                    AppIcon(_icon(tab), size: 16, color: foreground),
                    Flexible(
                      child: Text(
                        tab.label.tr,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: foreground,
                          fontSize: 13,
                          fontWeight: selected
                              ? FontWeight.w600
                              : FontWeight.w400,
                        ),
                      ),
                    ),
                    if (tab == SettingsTab.ai && widget.mcpRunning)
                      Semantics(
                        label: '运行中'.tr,
                        child: const DecoratedBox(
                          decoration: BoxDecoration(
                            color: StatusColors.ready,
                            shape: BoxShape.circle,
                          ),
                          child: SizedBox.square(dimension: 6),
                        ),
                      ),
                  ],
                ),
              ),
              if (selected)
                PositionedDirectional(
                  start: compact ? 10 : 0,
                  end: compact ? 10 : null,
                  top: compact ? null : 8,
                  bottom: compact ? 0 : 8,
                  width: compact ? null : 2,
                  height: compact ? 2 : null,
                  child: IgnorePointer(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: colors.foreground,
                        borderRadius: BorderRadius.circular(1),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _navigation(BuildContext context, {required bool compact}) {
    final muted = shadcn.Theme.of(context).colorScheme.mutedForeground;
    final items = [
      for (final tab in SettingsTab.values)
        _navItem(context, tab, compact: compact),
    ];
    return SingleChildScrollView(
      key: const ValueKey('settings-tabs'),
      primary: false,
      scrollDirection: compact ? Axis.horizontal : Axis.vertical,
      padding: compact
          ? const EdgeInsetsDirectional.fromSTEB(12, 4, 12, 0)
          : const EdgeInsetsDirectional.fromSTEB(16, 24, 8, 12),
      child: compact
          ? Row(spacing: 4, children: items)
          : Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 2,
              children: [
                Padding(
                  padding: const EdgeInsetsDirectional.fromSTEB(12, 0, 0, 8),
                  child: Text(
                    '设置分类'.tr,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      color: muted,
                    ),
                  ),
                ),
                ...items,
              ],
            ),
    );
  }

  Widget _content(BuildContext context, BoxConstraints constraints) {
    final theme = shadcn.Theme.of(context);
    final maxWidth = widget.tab == SettingsTab.quickCommands
        ? AppTheme.settingsWideContentMaxWidth
        : AppTheme.settingsContentMaxWidth;
    final inset = ((constraints.maxWidth - maxWidth) / 2).clamp(
      24.0,
      double.infinity,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(inset, 18, inset, 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 4,
            children: [
              Text(
                widget.tab.label.tr,
                key: const ValueKey('settings-page-title'),
                style: const TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w600,
                ),
              ),
              Text(
                widget.tab.description.tr,
                style: TextStyle(
                  fontSize: 12,
                  color: theme.colorScheme.mutedForeground,
                ),
              ),
            ],
          ),
        ),
        SizedBox(height: 1, child: ColoredBox(color: AppTheme.border(context))),
        Expanded(
          child: PageStorage(
            bucket: _scrollPositions,
            child: CustomScrollView(
              key: PageStorageKey(widget.tab),
              primary: false,
              slivers: [
                SliverPadding(
                  padding: EdgeInsets.fromLTRB(
                    inset,
                    20,
                    inset,
                    widget.trailingSliver == null ? 24 : 16,
                  ),
                  sliver: widget.sliver,
                ),
                if (widget.trailingSliver case final section?)
                  SliverPadding(
                    padding: EdgeInsets.fromLTRB(inset, 0, inset, 24),
                    sliver: section,
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final compact = constraints.maxWidth < AppTheme.settingsCompactBreakpoint;
      _revealCompactSelection(compact);
      return Flex(
        direction: compact ? Axis.vertical : Axis.horizontal,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            width: compact ? null : AppTheme.settingsNavWidth,
            child: _navigation(context, compact: compact),
          ),
          if (compact)
            SizedBox(
              height: 1,
              child: ColoredBox(color: AppTheme.border(context)),
            ),
          Expanded(child: LayoutBuilder(builder: _content)),
        ],
      );
    },
  );
}

class SettingsSectionCard extends StatelessWidget {
  const SettingsSectionCard({required this.child, this.title, super.key});

  final Widget child;
  final String? title;

  static List<Widget> heading(String title) => [
    Text(
      title.tr,
      style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
    ),
    const SizedBox(height: 16),
  ];

  static Widget sliver(
    BuildContext context, {
    Key? key,
    double padding = 16,
    required List<Widget> slivers,
  }) {
    final theme = shadcn.Theme.of(context);
    return DecoratedSliver(
      key: key,
      decoration: BoxDecoration(
        color: theme.colorScheme.card,
        border: Border.all(
          color: theme.colorScheme.muted,
          width: theme.scaling,
        ),
        borderRadius: theme.borderRadiusXl,
      ),
      sliver: SliverPadding(
        padding: EdgeInsets.all(padding + theme.scaling),
        sliver: SliverMainAxisGroup(slivers: slivers),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => shadcn.Card(
    theme: const shadcn.CardTheme(padding: EdgeInsets.all(16)),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [if (title case final label?) ...heading(label), child],
    ),
  );
}
