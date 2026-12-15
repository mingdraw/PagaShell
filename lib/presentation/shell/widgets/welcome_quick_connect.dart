import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../../application/hosts/host_controller.dart';
import '../../../application/session/session.dart';
import '../../../application/session/session_controller.dart';
import '../../../application/settings/settings_controller.dart';
import '../../components/app_icon.dart';
import '../../components/app_icon_button.dart';
import '../../components/app_indexed_selection.dart';
import '../../components/app_list_row.dart';
import '../../hosts/host_edit_dialog.dart';
import '../../theme/app_theme.dart';
import '../connect_flow.dart';
import '../connection_search.dart';

class WelcomeQuickConnect extends StatefulWidget {
  const WelcomeQuickConnect({required this.focusNode, super.key});

  final FocusNode focusNode;

  @override
  State<WelcomeQuickConnect> createState() => _WelcomeQuickConnectState();
}

class _Suggestions {
  const _Suggestions(this.entries, this.temporary);

  final List<HostSearchEntry> entries;
  final TemporarySshTarget? temporary;
  int get length => entries.length + (temporary == null ? 0 : 1);
}

class _WelcomeQuickConnectState extends State<WelcomeQuickConnect> {
  final _input = TextEditingController();
  FocusNode get _focus => widget.focusNode;
  final _popover = shadcn.OverlayController();
  final _scroll = ScrollController(keepScrollOffset: false);
  final _search = HostSearchIndex(HostSearchEntry.new);
  final _keys = ConnectionSearchKeys();
  final _selected = ValueNotifier(0);
  final _query = ''.obs;
  final _anchorWidth = 0.0.obs;
  bool _hovered = false;

  @override
  void initState() {
    super.initState();
    _focus.addListener(_focusChanged);
  }

  @override
  void didUpdateWidget(WelcomeQuickConnect oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focusNode != _focus) {
      oldWidget.focusNode.removeListener(_focusChanged);
      _focus.addListener(_focusChanged);
    }
  }

  @override
  void dispose() {
    _popover.dispose();
    _focus.removeListener(_focusChanged);
    _input.dispose();
    _scroll.dispose();
    _selected.dispose();
    super.dispose();
  }

  void _focusChanged() {
    if (_focus.hasFocus) {
      _open();
    } else {
      _keys.cancel();
      _popover.close(true);
    }
    setState(() {});
  }

  void _open() {
    if (!_focus.hasFocus) {
      _focus.requestFocus();
      return;
    }
    if (_popover.hasOpenOverlay) return;
    _selected.value = 0;
    unawaited(
      _popover.show<void>(
        context,
        shadcn.PopoverConfiguration(
          anchor: shadcn.LinkedAnchor(this),
          widthConstraint: shadcn.PopoverConstraint.flexible,
          anchorAlignment: Alignment.bottomCenter,
          alignment: Alignment.topCenter,
          offset: const Offset(0, AppTheme.welcomeSuggestionGap),
          modal: false,
          dismissBackdropFocus: false,
          consumeOutsideTaps: false,
          regionGroupId: this,
        ),
        adaptive: false,
        builder: (context) => ExcludeFocus(
          child: Obx(() => _buildResults(context, _suggestions())),
        ),
      ),
    );
  }

  void _changed(String value) {
    _selected.value = 0;
    if (_scroll.hasClients) _scroll.jumpTo(0);
    _query.value = value;
    _open();
  }

  _Suggestions _suggestions() {
    final query = _query.value;
    final sessions = Get.isRegistered<SessionController>()
        ? Get.find<SessionController>()
        : null;
    final settings = Get.isRegistered<SettingsController>()
        ? Get.find<SettingsController>()
        : null;
    final entries = _search.search(
      Get.isRegistered<HostController>()
          ? Get.find<HostController>().sorted
          : const [],
      HostSearchIndex.tokens(query),
      recentIds: {
        ...?sessions?.recentHostIds,
        ...?settings?.sidebarRecentHostIds,
      },
    );
    return _Suggestions(
      entries,
      sessions == null ? null : TemporarySshTarget.parse(query),
    );
  }

  void _confirm({bool transfer = false, bool forceNew = false}) {
    if (!_input.value.composing.isCollapsed) return;
    final results = _suggestions();
    if (results.length == 0) {
      if (_query.value.trim().isEmpty) {
        _focus.unfocus();
        unawaited(showHostEditDialog(context));
      } else {
        _open();
      }
      return;
    }
    final index = _selected.value.clamp(0, results.length - 1);
    _focus.unfocus();
    if (index == results.entries.length) {
      results.temporary!.connect(context);
      return;
    }
    final host = results.entries[index].host;
    unawaited(
      connectToHost(
        context,
        host,
        forceNew: forceNew,
        kind: transfer && host.isSsh
            ? SessionKind.fileTransfer
            : SessionKind.terminal,
      ),
    );
  }

  double _rowHeight(BuildContext context) => math.max(
    AppTheme.welcomeSuggestionHeight,
    (MediaQuery.textScalerOf(context).scale(25) * 1.4 + 12).ceilToDouble(),
  );

  void _move(int step) {
    final count = _suggestions().length;
    if (count == 0) return;
    final next = (_selected.value.clamp(0, count - 1) + step) % count;
    _selected.value = next;
    if (!_scroll.hasClients || !_scroll.position.hasContentDimensions) return;
    final position = _scroll.position;
    final height = _rowHeight(context);
    final top = next * height;
    final bottom = top + height;
    if (top < position.pixels) {
      _scroll.jumpTo(top);
    } else if (bottom > position.pixels + position.viewportDimension) {
      _scroll.jumpTo(bottom - position.viewportDimension);
    }
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event.logicalKey == LogicalKeyboardKey.escape &&
        event is KeyDownEvent &&
        _input.value.composing.isCollapsed) {
      _focus.unfocus();
      return KeyEventResult.handled;
    }
    return _keys.handle(
      event,
      input: _input.value,
      onMove: _move,
      onConfirm: (transfer, forceNew) =>
          _confirm(transfer: transfer, forceNew: forceNew),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final accent = AppTheme.welcomeAccent(context);
    final active = _hovered || _focus.hasFocus;
    return shadcn.OverlayAnchor(
      anchor: this,
      child: TapRegion(
        groupId: this,
        onTapOutside: (_) => _focus.unfocus(),
        child: MouseRegion(
          onEnter: (_) => setState(() => _hovered = true),
          onExit: (_) => setState(() => _hovered = false),
          child: DecoratedBox(
            key: const ValueKey('welcome-command-bar'),
            decoration: BoxDecoration(
              color: AppTheme.welcomePanel(context),
              border: Border.all(
                color: active
                    ? accent.withValues(alpha: 0.75)
                    : Color.lerp(
                        AppTheme.welcomeBorder(context),
                        accent,
                        0.18,
                      )!,
              ),
              borderRadius: BorderRadius.circular(AppTheme.welcomePanelRadius),
              boxShadow: AppTheme.welcomePanelShadow(context),
            ),
            child: LayoutBuilder(
              builder: (context, size) {
                // LinkedAnchor 跟踪位置，anchorFixedSize 只在打开时读取宽度。
                if (_anchorWidth.value != size.maxWidth) {
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (mounted) _anchorWidth.value = size.maxWidth;
                  });
                }
                final narrow = size.maxWidth < 430;
                return Padding(
                  padding: EdgeInsets.fromLTRB(narrow ? 12 : 17, 7, 7, 7),
                  child: Row(
                    children: [
                      Expanded(
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onTap: _open,
                          child: Row(
                            children: [
                              AppIcon(
                                AppIcons.search,
                                size: 18,
                                color: _focus.hasFocus
                                    ? accent
                                    : colors.mutedForeground,
                              ),
                              const SizedBox(width: 11),
                              Expanded(child: _buildField(context, narrow)),
                            ],
                          ),
                        ),
                      ),
                      Obx(() {
                        if (_query.value.isEmpty) {
                          return const SizedBox.shrink();
                        }
                        return AppIconButton.text(
                          key: const ValueKey('welcome-search-clear'),
                          semanticLabel: '清空'.tr,
                          tooltip: '清空'.tr,
                          icon: const AppIcon(AppIcons.x, size: 14),
                          density: shadcn.ButtonDensity.compact,
                          onPressed: () {
                            _input.clear();
                            _changed('');
                          },
                        );
                      }),
                      const SizedBox(width: 10),
                      ConstrainedBox(
                        constraints: BoxConstraints(
                          maxWidth: size.maxWidth * 0.54,
                        ),
                        child: _connectButton(context, narrow),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildField(BuildContext context, bool narrow) {
    final theme = shadcn.Theme.of(context);
    final hint = narrow ? '搜索服务'.tr : '搜索服务、输入 user@host:port 临时连接…'.tr;
    // 整条搜索栏已经渲染了焦点边框。
    return shadcn.Theme(
      data: theme.copyWith(
        colorScheme: () =>
            theme.colorScheme.copyWith(ring: () => shadcn.Colors.transparent),
      ),
      child: Focus(
        canRequestFocus: false,
        onKeyEvent: _onKey,
        child: shadcn.TextField(
          key: const ValueKey('welcome-search-input'),
          groupId: this,
          controller: _input,
          focusNode: _focus,
          onChanged: _changed,
          autocorrect: false,
          enableSuggestions: false,
          decoration: const BoxDecoration(),
          padding: const EdgeInsets.symmetric(vertical: 8),
          style: const TextStyle(fontSize: 14),
          cursorColor: AppTheme.welcomeAccent(context),
          hintText: hint,
          placeholder: Text(
            hint,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 14,
              color: theme.colorScheme.mutedForeground,
            ),
          ),
        ),
      ),
    );
  }

  Widget _connectButton(BuildContext context, bool narrow) {
    final accent = AppTheme.welcomeAccent(context);
    final foreground = AppTheme.welcomeOnAccent(context);
    return shadcn.ButtonStyleOverride(
      decoration: (_, states, _) => BoxDecoration(
        color: Color.lerp(
          accent,
          foreground,
          states.contains(WidgetState.pressed)
              ? 0.16
              : states.contains(WidgetState.hovered)
              ? 0.08
              : 0,
        ),
        borderRadius: BorderRadius.circular(9),
      ),
      padding: (_, _, _) =>
          EdgeInsets.symmetric(horizontal: narrow ? 10 : 16, vertical: 10),
      textStyle: (_, _, style) => style.copyWith(
        color: foreground,
        fontSize: 13,
        fontWeight: FontWeight.w600,
      ),
      child: shadcn.PrimaryButton(
        key: const ValueKey('welcome-search-connect'),
        onPressed: () {
          if (!_popover.hasOpenOverlay) {
            _open();
          } else {
            _confirm();
          }
        },
        trailing: narrow
            ? null
            : AppIcon(AppIcons.arrowRight, size: 15, color: foreground),
        child: Text('快速连接'.tr, maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
    );
  }

  Widget _buildResults(BuildContext context, _Suggestions results) {
    final theme = shadcn.Theme.of(context);
    final colors = theme.colorScheme;
    final accent = AppTheme.welcomeAccent(context);
    final height = _rowHeight(context);
    final rows = ((MediaQuery.sizeOf(context).height * 0.4 - 42) / height)
        .floor()
        .clamp(1, AppTheme.welcomeVisibleRows);
    return Container(
      key: const ValueKey('welcome-search-popover'),
      width: _anchorWidth.value,
      decoration: BoxDecoration(
        color: AppTheme.welcomePanel(context),
        border: Border.all(
          color: Color.lerp(AppTheme.welcomeBorder(context), accent, 0.2)!,
        ),
        borderRadius: BorderRadius.circular(AppTheme.welcomePanelRadius),
        boxShadow: AppTheme.welcomePopoverShadow(context),
      ),
      padding: const EdgeInsets.all(6),
      child: results.length == 0
          ? Padding(
              padding: const EdgeInsets.all(12),
              child: Text(
                _query.value.trim().isEmpty ? '还没有服务，回车直接新建'.tr : '没有匹配的服务'.tr,
                style: TextStyle(fontSize: 13, color: colors.mutedForeground),
              ),
            )
          : Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  height: math.min(results.length, rows) * height,
                  child: shadcn.Theme(
                    data: theme.copyWith(
                      colorScheme: () => colors.copyWith(
                        accent: () => accent.withValues(alpha: 0.11),
                      ),
                    ),
                    child: ListView.builder(
                      controller: _scroll,
                      itemExtent: height,
                      padding: EdgeInsets.zero,
                      itemCount: results.length,
                      itemBuilder: (context, index) =>
                          _resultRow(context, results, index),
                    ),
                  ),
                ),
                const SizedBox(height: 5),
                const shadcn.Divider(),
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 7, 12, 2),
                  child: ValueListenableBuilder<int>(
                    valueListenable: _selected,
                    builder: (context, value, _) {
                      final index = value.clamp(0, results.length - 1);
                      final host = results.entries.elementAtOrNull(index)?.host;
                      final isMac = theme.platform == TargetPlatform.macOS;
                      final style = TextStyle(
                        fontSize: 11,
                        color: colors.mutedForeground,
                      );
                      return Row(
                        children: [
                          Expanded(
                            child: LayoutBuilder(
                              builder: (context, size) => Text(
                                size.maxWidth <
                                        MediaQuery.textScalerOf(context)
                                            .scale(280)
                                    ? '回车连接'.tr
                                    : connectionShortcutHint(host, isMac),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: style,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            '${index + 1} / ${results.length}',
                            style: style,
                          ),
                        ],
                      );
                    },
                  ),
                ),
              ],
            ),
    );
  }

  Widget _resultRow(BuildContext context, _Suggestions results, int index) {
    final theme = shadcn.Theme.of(context);
    final host = results.entries.elementAtOrNull(index)?.host;
    final accent = host == null
        ? AppTheme.welcomeAccent(context)
        : AppTheme.welcomeHostAccent(context, host);
    final muted = theme.colorScheme.mutedForeground;
    return MouseRegion(
      onHover: (_) => _selected.value = index,
      child: AppIndexedSelection(
        selection: _selected,
        index: index,
        itemCount: results.length,
        builder: (context, selected) => AppListRow(
          key: ValueKey(
            host == null
                ? 'welcome-search-temporary'
                : 'welcome-search-host-${host.id}',
          ),
          selected: selected,
          borderRadius: BorderRadius.circular(8),
          contentPadding: const EdgeInsets.symmetric(horizontal: 12),
          leading: AppIcon(
            host == null
                ? AppIcons.terminal
                : AppIcons.forServiceType(host.serviceType),
            size: 17,
            color: accent,
          ),
          title: Text(
            host?.name ?? results.temporary!.title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(
              fontSize: 13,
              height: 1.35,
              fontWeight: FontWeight.w600,
            ),
          ),
          subtitle: host == null
              ? null
              : Text(
                  host.address,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.typography.mono.copyWith(
                    fontSize: 11.5,
                    height: 1.4,
                    color: muted,
                  ),
                ),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (host != null)
                Text(
                  host.serviceType.label,
                  style: TextStyle(fontSize: 11, color: muted),
                ),
              const SizedBox(width: 12),
              SizedBox(
                width: 16,
                child: selected
                    ? AppIcon(AppIcons.arrowRight, color: accent, size: 15)
                    : null,
              ),
            ],
          ),
          onTap: () {
            _selected.value = index;
            _confirm();
          },
        ),
      ),
    );
  }
}
