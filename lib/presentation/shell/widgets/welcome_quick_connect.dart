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
import '../../settings/shortcut_bindings.dart';
import '../../theme/app_theme.dart';
import '../../workbench/workbench_icon_well.dart';
import '../command_palette.dart';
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
          offset: const Offset(0, AppTheme.workbenchSuggestionGap),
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
    AppTheme.workbenchSuggestionHeight,
    (MediaQuery.textScalerOf(context).scale(25) * 1.4 + 10).ceilToDouble(),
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
    final accent = AppTheme.workbenchAccent(context);
    final secondary = AppTheme.workbenchSecondary(context);
    final border = AppTheme.workbenchBorder(context);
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
              color: AppTheme.isGlass(context)
                  ? null
                  : AppTheme.workbenchCommandSurface(context),
              gradient: AppTheme.glassHighlight(context, panel: true),
              border: Border.all(
                color: _focus.hasFocus
                    ? accent
                    : _hovered
                    ? Color.lerp(border, accent, 0.4)!
                    : border,
              ),
              borderRadius: BorderRadius.circular(
                AppTheme.workbenchPanelRadius,
              ),
              boxShadow: AppTheme.workbenchCommandShadow(
                context,
                focused: _focus.hasFocus,
              ),
            ),
            child: LayoutBuilder(
              builder: (context, size) {
                // LinkedAnchor 跟踪位置，anchorFixedSize 只在打开时读取宽度。
                if (_anchorWidth.value != size.maxWidth) {
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    if (mounted) _anchorWidth.value = size.maxWidth;
                  });
                }
                final scale = MediaQuery.textScalerOf(context).scale(13) / 13;
                final narrow = size.maxWidth < 560 * scale;
                final compactBar = size.maxWidth < 480;
                return Container(
                  constraints: BoxConstraints(minHeight: compactBar ? 42 : 44),
                  padding: const EdgeInsets.fromLTRB(14, 5, 5, 5),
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
                                color: _focus.hasFocus ? accent : secondary,
                              ),
                              const SizedBox(width: 10),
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
                      const SizedBox(width: 6),
                      _paletteButton(context, narrow),
                      const SizedBox(width: 8),
                      ConstrainedBox(
                        constraints: BoxConstraints(
                          maxWidth: size.maxWidth * 0.45,
                        ),
                        child: _connectButton(context),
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

  Widget _connectButton(BuildContext context) {
    final bg = AppTheme.workbenchAccent(context);
    final fg = AppTheme.workbenchPrimaryFg(context);
    return shadcn.ButtonStyleOverride(
      decoration: (_, states, _) => BoxDecoration(
        color: Color.lerp(
          bg,
          fg,
          states.contains(WidgetState.pressed)
              ? 0.14
              : states.contains(WidgetState.hovered)
              ? 0.08
              : 0,
        ),
        borderRadius: BorderRadius.circular(8),
      ),
      padding: (_, _, _) =>
          const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
      textStyle: (_, _, style) => style.copyWith(
        color: fg,
        fontSize: 12.5,
        fontWeight: FontWeight.w600,
      ),
      child: shadcn.PrimaryButton(
        key: const ValueKey('welcome-search-connect'),
        size: shadcn.ButtonSize.small,
        onPressed: () {
          if (_popover.hasOpenOverlay) {
            _confirm();
          } else {
            _open();
          }
        },
        child: Text('快速连接'.tr, maxLines: 1, overflow: TextOverflow.ellipsis),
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
          padding: const EdgeInsets.symmetric(vertical: 4),
          style: const TextStyle(fontSize: 13.5),
          cursorColor: AppTheme.workbenchAccent(context),
          hintText: hint,
          placeholder: Text(
            hint,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 13.5,
              color: AppTheme.workbenchSecondary(context),
            ),
          ),
        ),
      ),
    );
  }

  Widget _paletteButton(BuildContext context, bool narrow) {
    final theme = shadcn.Theme.of(context);
    final colors = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    return ShortcutBindingBuilder(
      builder: (bindings) {
        final shortcut = bindings.label(AppShortcut.palette);
        final label = '命令面板'.tr;
        return shadcn.Tooltip(
          tooltip: (context) => AppTheme.tooltip(
            context,
            child: Text(shortcut.isEmpty ? label : '$label  ·  $shortcut'),
          ),
          child: Semantics(
            button: true,
            label: label,
            child: AppSurfaceAction(
              key: const ValueKey('welcome-action-command-palette'),
              borderRadius: BorderRadius.circular(6),
              hoverColor: colors.foreground.withValues(
                alpha: dark ? 0.08 : 0.06,
              ),
              onTap: () {
                _focus.unfocus();
                unawaited(showCommandPalette(context));
              },
              child: narrow || shortcut.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.all(6),
                      child: AppIcon(
                        AppIcons.keyboard,
                        size: 16,
                        color: colors.mutedForeground,
                      ),
                    )
                  : Container(
                      constraints: const BoxConstraints(maxWidth: 160),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: AppTheme.workbenchSurfaceMuted(context),
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                          color: AppTheme.workbenchBorder(context),
                        ),
                        boxShadow: dark
                            ? null
                            : const [
                                BoxShadow(
                                  color: Color(0x0D000000),
                                  offset: Offset(0, 1),
                                ),
                              ],
                      ),
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text(
                          shortcut,
                          maxLines: 1,
                          style: theme.typography.mono.copyWith(
                            fontSize: 11,
                            height: 1.2,
                            fontWeight: FontWeight.w500,
                            color: colors.mutedForeground,
                          ),
                        ),
                      ),
                    ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildResults(BuildContext context, _Suggestions results) {
    final theme = shadcn.Theme.of(context);
    final colors = theme.colorScheme;
    final height = _rowHeight(context);
    final rows = ((MediaQuery.sizeOf(context).height * 0.5 - 46) / height)
        .floor()
        .clamp(1, AppTheme.workbenchSuggestionVisibleRows);
    final popover = Container(
      key: const ValueKey('welcome-search-popover'),
      width: _anchorWidth.value,
      decoration: BoxDecoration(
        color: AppTheme.isGlass(context)
            ? colors.card.withValues(alpha: AppTheme.overlayOpacity(context))
            : AppTheme.workbenchSurface(context),
        border: Border.all(color: AppTheme.workbenchBorder(context)),
        borderRadius: BorderRadius.circular(AppTheme.workbenchPanelRadius),
        boxShadow: AppTheme.workbenchPopoverShadow(context),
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
                        accent: () =>
                            AppTheme.workbenchTint(context, selected: true),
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
    return AppTheme.glassOverlay(
      context,
      popover,
      radius: AppTheme.workbenchPanelRadius,
    );
  }

  Widget _resultRow(BuildContext context, _Suggestions results, int index) {
    final theme = shadcn.Theme.of(context);
    final host = results.entries.elementAtOrNull(index)?.host;
    final muted = AppTheme.workbenchSecondary(context);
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
          borderRadius: BorderRadius.circular(6),
          contentPadding: const EdgeInsets.symmetric(horizontal: 8),
          leading: host == null
              ? WorkbenchIconWell(
                  icon: AppIcons.terminal,
                  color: AppTheme.workbenchAccent(context),
                  tinted: true,
                  size: 28,
                )
              : WorkbenchIconWell.service(
                  context,
                  icon: AppIcons.forHost(host),
                  host: host,
                  size: 28,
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
              : connectionMatchText(
                  hostSearchDetail(host, _search.pattern),
                  _search.pattern,
                  theme.typography.mono.copyWith(
                    fontSize: 11.5,
                    height: 1.4,
                    color: muted,
                  ),
                  matchColor: theme.colorScheme.foreground,
                ),
          trailing: host == null
              ? null
              : Text(
                  host.connectionLabel,
                  style: TextStyle(fontSize: 11, color: muted),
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
