import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../../application/folders/folder_controller.dart';
import '../../../application/forward/global_port_forward_controller.dart';
import '../../../application/gateways/gateway_controller.dart';
import '../../../application/hosts/host_controller.dart';
import '../../../application/hosts/host_tree_controller.dart';
import '../../../application/identities/identity_controller.dart';
import '../../../application/identities/identity_folder_controller.dart';
import '../../../application/identities/identity_tree_controller.dart';
import '../../../application/identities/public_key_deploy_controller.dart';
import '../../../application/proxy/global_dynamic_proxy_controller.dart';
import '../../../application/session/session.dart' show SessionKind;
import '../../../application/session/session_controller.dart';
import '../../../application/settings/settings_controller.dart';
import '../../../domain/entities/connection_configuration.dart';
import '../../../domain/entities/folder.dart';
import '../../../domain/entities/host.dart';
import '../../../domain/entities/host_label_catalog.dart';
import '../../../domain/entities/host_tree_item.dart';
import '../../../domain/entities/identity.dart';
import '../../../domain/entities/identity_tree_item.dart';
import '../../../domain/entities/settings_tab.dart';
import '../../../domain/entities/sidebar_state.dart';
import '../../components/app_icon.dart';
import '../../components/app_icon_button.dart';
import '../../components/app_indexed_selection.dart';
import '../../components/app_list_row.dart';
import '../../components/app_menu.dart';
import '../../components/app_tree_drag.dart';
import '../../components/app_tree_expansion.dart';
import '../../configuration/configuration_transfer_dialog.dart';
import '../../folders/folder_dialogs.dart';
import '../../hosts/host_edit_dialog.dart';
import '../../hosts/host_labels_quick_dialog.dart';
import '../../hosts/host_tag_pill.dart';
import '../../identities/identity_edit_dialog.dart';
import '../../identities/public_key_deploy_dialog.dart';
import '../../navigation/app_notice.dart';
import '../../theme/app_theme.dart';
import '../connect_flow.dart';
import 'host_tree_drag.dart';
import 'identity_tree_drag.dart';

part 'sidebar_search.dart';
part 'sidebar_tree.dart';

class Sidebar extends StatefulWidget {
  const Sidebar({super.key});

  @override
  SidebarStateView createState() => SidebarStateView();
}

class SidebarStateView extends State<Sidebar> {
  late final _settings = Get.find<SettingsController>();
  late final _hostController = Get.find<HostController>();
  late final TextEditingController _searchController = TextEditingController(
    text: _hostController.searchQuery.value,
  );
  final _searchFocus = FocusNode();
  final _searchScroll = ScrollController();
  final _treeScroll = ScrollController();
  final _treeViewport = GlobalKey();
  final _serviceRows = GlobalKey<_SidebarTreeSliverState>();
  final _gatewayRows = GlobalKey<_SidebarTreeSliverState>();
  final _locatedHost = ValueNotifier<({String id, bool gateway, int request})?>(
    null,
  );
  int _locateRequest = 0;
  Timer? _highlightTimer;
  final _searchIndex = ValueNotifier(0);
  List<_SidebarSearchHit> _searchHits = const [];
  _SidebarSearchCatalog? _searchCatalog;
  late final _dragAnchor = TreeDragAnchor(onPointer: _treeDragMoved);
  late final _identityDragAnchor = TreeDragAnchor(onPointer: _treeDragMoved);
  late final _gatewayDragAnchor = TreeDragAnchor(onPointer: _treeDragMoved);
  Timer? _dragScrollTimer;
  Offset? _dragPoint;
  TreeDragAnchor? _activeDrag;
  final _filterPopover = shadcn.OverlayController();
  final _selectedFilterTags = <String>{};
  final _selectedFilterColors = <int>{};

  bool get _hasActiveFilters =>
      _selectedFilterTags.isNotEmpty || _selectedFilterColors.isNotEmpty;

  int get _activeFilterCount =>
      _selectedFilterTags.length + _selectedFilterColors.length;

  @override
  void dispose() {
    _filterPopover.close();
    _searchController.dispose();
    _searchFocus.dispose();
    _searchIndex.dispose();
    _searchScroll.dispose();
    _dragScrollTimer?.cancel();
    _highlightTimer?.cancel();
    _locatedHost.dispose();
    _treeScroll.dispose();
    super.dispose();
  }

  void _clearSearch() {
    _searchController.clear();
    _updateSearch('');
    _searchFocus.requestFocus();
  }

  void focusSearch() => _searchFocus.requestFocus();

  Future<void> locateHost(String id, {required bool gateway}) async {
    final request = ++_locateRequest;
    final tree = gateway
        ? Get.find<GatewayTreeController>()
        : Get.find<HostTreeController>();
    final host = tree.hosts.hosts.firstWhereOrNull((host) => host.id == id);
    if (host == null) return;
    if (!gateway && _hasActiveFilters && !_hostMatchesFilters(host)) {
      setState(() {
        _selectedFilterTags.clear();
        _selectedFilterColors.clear();
      });
    }
    _searchFocus.unfocus();
    if (_searchController.text.isNotEmpty) {
      _searchController.clear();
      _updateSearch('');
    }
    final ancestors = <String>{};
    var parent = host.folderId;
    while (parent != null && ancestors.add(parent)) {
      parent = tree.folders.byId(parent)?.parentId;
    }
    tree.folders.expanded.addAll(ancestors);
    final section = gateway ? SidebarSection.gateways : SidebarSection.services;
    await _settings.setSidebarSectionExpanded(section, true);
    await WidgetsBinding.instance.endOfFrame;
    if (!mounted || request != _locateRequest || !_treeScroll.hasClients) {
      return;
    }
    final rows = (gateway ? _gatewayRows : _serviceRows).currentState;
    if (rows == null) return;
    final revealed = await rows.reveal(
      ValueKey(HostTreeItem.host(id)),
      _treeScroll.position,
      current: () =>
          mounted && request == _locateRequest && _treeScroll.hasClients,
    );
    if (!mounted || request != _locateRequest || !revealed) return;
    _highlightTimer?.cancel();
    _locatedHost.value = (id: id, gateway: gateway, request: request);
    _highlightTimer = Timer(
      const Duration(milliseconds: 1200),
      () => _locatedHost.value = null,
    );
  }

  double get _searchResultHeight {
    final scale = MediaQuery.textScalerOf(context);
    return AppTheme.sidebarSearchResultHeight +
        math.max(0.0, scale.scale(13) - 13) +
        math.max(0.0, scale.scale(11) - 11);
  }

  void _treeDragMoved(TreeDragAnchor anchor, Offset? point) {
    if (!mounted) return;
    if (point != null) {
      _activeDrag = anchor;
      _dragPoint = point;
      _dragScrollTimer ??= Timer.periodic(const Duration(milliseconds: 30), (
        _,
      ) {
        final viewport = _treeViewport.currentContext?.findRenderObject();
        final dragPoint = _dragPoint;
        if (viewport is! RenderBox ||
            !viewport.hasSize ||
            dragPoint == null ||
            !_treeScroll.hasClients) {
          return;
        }
        final local = viewport.globalToLocal(dragPoint);
        if (!(Offset.zero & viewport.size).contains(local)) return;
        const edge = 28.0;
        final direction = local.dy < edge
            ? -1
            : local.dy > viewport.size.height - edge
            ? 1
            : 0;
        if (direction == 0) return;
        final position = _treeScroll.position;
        final next = (position.pixels + direction * 10).clamp(
          position.minScrollExtent,
          position.maxScrollExtent,
        );
        if (position.pixels != next) {
          _activeDrag?.scrolledSinceMove = true;
          position.jumpTo(next);
        }
      });
    } else if (identical(_activeDrag, anchor)) {
      _activeDrag = null;
      _dragPoint = null;
      _dragScrollTimer?.cancel();
      _dragScrollTimer = null;
    }
  }

  void _updateSearch(String value) {
    _searchIndex.value = 0;
    if (_searchScroll.hasClients) _searchScroll.jumpTo(0);
    _hostController.searchQuery.value = value;
  }

  void _moveSearchSelection(int direction) {
    final hits = _searchHits;
    if (hits.isEmpty) return;
    final index =
        (_searchIndex.value.clamp(0, hits.length - 1) + direction) %
        hits.length;
    _searchIndex.value = index;
    if (!_searchScroll.hasClients) return;
    final position = _searchScroll.position;
    final top = hits[index].slot * _searchResultHeight;
    final bottom = top + _searchResultHeight;
    final visibleBottom = position.pixels + position.viewportDimension;
    final offset = top < position.pixels
        ? top
        : bottom > visibleBottom
        ? bottom - position.viewportDimension
        : position.pixels;
    position.jumpTo(offset.clamp(0.0, position.maxScrollExtent));
  }

  void _toggleFilterTag(String tag) {
    final normalized = normalizeHostTagName(tag);
    if (normalized.isEmpty) return;
    setState(() {
      if (!_selectedFilterTags.remove(normalized)) {
        _selectedFilterTags.add(normalized);
      }
    });
  }

  void _toggleFilterColor(int argb) {
    final normalized = normalizeOpaqueArgb(argb);
    setState(() {
      if (!_selectedFilterColors.remove(normalized)) {
        _selectedFilterColors.add(normalized);
      }
    });
  }

  void _clearFilters() {
    if (!_hasActiveFilters) return;
    setState(() {
      _selectedFilterTags.clear();
      _selectedFilterColors.clear();
    });
  }

  bool _hostMatchesFilters(Host host) {
    if (_selectedFilterColors.isNotEmpty) {
      final color = host.colorValue == null
          ? null
          : normalizeOpaqueArgb(host.colorValue!);
      if (color == null || !_selectedFilterColors.contains(color)) {
        return false;
      }
    }
    if (_selectedFilterTags.isNotEmpty) {
      final hostTags = {
        for (final raw in host.tags)
          if (normalizeHostTagName(raw) case final tag when tag.isNotEmpty) tag,
      };
      if (!_selectedFilterTags.every(hostTags.contains)) return false;
    }
    return true;
  }

  List<String> _hashtagMatches(String prefix, HostLabelCatalog catalog) {
    final lower = prefix.toLowerCase();
    return [
      for (final tag in _hostController.knownTags(catalog))
        if (!_selectedFilterTags.contains(tag) &&
            (lower.isEmpty || tag.toLowerCase().contains(lower)))
          tag,
    ];
  }

  void _acceptHashtagSuggestion(String tag) {
    final normalized = normalizeHostTagName(tag);
    if (normalized.isEmpty) return;
    final nextText = _stripTrailingHashtagToken(_searchController.text);
    setState(() {
      _selectedFilterTags.add(normalized);
    });
    _searchController.value = TextEditingValue(
      text: nextText,
      selection: TextSelection.collapsed(offset: nextText.length),
    );
    _updateSearch(nextText);
    _searchFocus.requestFocus();
  }

  void _toggleFilterMenu(BuildContext anchorContext) {
    if (_filterPopover.hasOpenOverlay) {
      _filterPopover.close();
      return;
    }
    unawaited(
      _filterPopover.show<void>(
        anchorContext,
        const shadcn.PopoverConfiguration(
          widthConstraint: shadcn.PopoverConstraint.flexible,
          anchorAlignment: Alignment.bottomRight,
          alignment: Alignment.topRight,
          offset: Offset(0, 6),
        ),
        adaptive: false,
        builder: (popoverContext) => Obx(() {
          final catalog = _settings.hostLabelCatalog.value;
          final allTags = _hostController.knownTags(catalog);
          final counts = _hostController.tagUsageCounts();
          final usedColors = _hostController.usedColorValues().toList()
            ..sort((a, b) {
              final ai = catalog.allColors.indexOf(a);
              final bi = catalog.allColors.indexOf(b);
              if (ai >= 0 && bi >= 0) return ai.compareTo(bi);
              if (ai >= 0) return -1;
              if (bi >= 0) return 1;
              return a.compareTo(b);
            });
          final colors = shadcn.Theme.of(popoverContext).colorScheme;
          return StatefulBuilder(
            builder: (context, setPopoverState) {
              return shadcn.SurfaceCard(
                key: const ValueKey('sidebar-filter-popover'),
                padding: const EdgeInsets.all(12),
                child: SizedBox(
                  width: 264,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              '筛选服务'.tr,
                              style: const TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          shadcn.TextButton(
                            key: const ValueKey('sidebar-filter-manage'),
                            density: shadcn.ButtonDensity.compact,
                            onPressed: () {
                              _filterPopover.close();
                              if (Get.isRegistered<SessionController>()) {
                                Get.find<SessionController>().openSettings(
                                  tab: SettingsTab.general,
                                );
                              }
                            },
                            child: Text(
                              '管理'.tr,
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                        ],
                      ),
                      if (usedColors.isNotEmpty) ...[
                        const SizedBox(height: 10),
                        Text(
                          '按色标'.tr,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w500,
                            color: colors.mutedForeground,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: [
                            for (final argb in usedColors)
                              _FilterColorDot(
                                key: ValueKey(
                                  'sidebar-filter-color-${argb.toRadixString(16)}',
                                ),
                                argb: argb,
                                selected: _selectedFilterColors.contains(argb),
                                tooltip:
                                    AppTheme.hostColorPresets[argb]?.tr ??
                                    formatHexColor(argb),
                                onTap: () {
                                  _toggleFilterColor(argb);
                                  setPopoverState(() {});
                                },
                              ),
                          ],
                        ),
                      ],
                      if (allTags.isNotEmpty) ...[
                        const SizedBox(height: 12),
                        Text(
                          '按标签'.tr,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w500,
                            color: colors.mutedForeground,
                          ),
                        ),
                        const SizedBox(height: 6),
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxHeight: 180),
                          child: SingleChildScrollView(
                            child: Wrap(
                              spacing: 6,
                              runSpacing: 6,
                              children: [
                                for (final tag in allTags)
                                  HostTagPill(
                                    key: ValueKey('sidebar-filter-tag-$tag'),
                                    label: tag,
                                    colorValue: catalog.tagColorOf(tag),
                                    count: counts[tag],
                                    selected: _selectedFilterTags.contains(tag),
                                    onTap: () {
                                      _toggleFilterTag(tag);
                                      setPopoverState(() {});
                                    },
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ],
                      if (_hasActiveFilters) ...[
                        const SizedBox(height: 10),
                        Align(
                          alignment: Alignment.centerRight,
                          child: shadcn.GhostButton(
                            density: shadcn.ButtonDensity.compact,
                            onPressed: () {
                              _clearFilters();
                              setPopoverState(() {});
                            },
                            child: Text(
                              '清空筛选'.tr,
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              );
            },
          );
        }),
      ),
    );
  }

  void _openSearchSelection() {
    final query = _searchController.text;
    final hashtag = _trailingHashtagToken(query);
    if (hashtag != null) {
      final matches = _hashtagMatches(
        hashtag,
        _settings.hostLabelCatalog.value,
      );
      if (matches.isNotEmpty) {
        _acceptHashtagSuggestion(matches.first);
        return;
      }
    }
    final terms = _effectiveSearchTerms(query);
    if (terms.isEmpty) return;
    // A key event can arrive before a query or data change rebuilds the list.
    final hits = _lookupSearch(terms);
    if (hits.isEmpty) return;
    final hit = hits[_searchIndex.value.clamp(0, hits.length - 1)];
    if (hit.identity case final identity?) {
      unawaited(showIdentityEditDialog(context, identity: identity));
    } else if (hit.host case final host?) {
      if (hit.section == SidebarSection.gateways) {
        unawaited(showHostEditDialog(context, host: host, gateway: true));
      } else {
        unawaited(connectToHost(context, host));
      }
    }
  }

  List<_SidebarSearchHit> _lookupSearch(List<String> terms) {
    final gateways = Get.isRegistered<GatewayController>()
        ? Get.find<GatewayController>().hosts()
        : const <Host>[];
    final sources = (
      hosts: _hostController.hosts(),
      folders: Get.find<FolderController>().folders(),
      identities: Get.find<IdentityController>().identities(),
      identityFolders: Get.find<IdentityFolderController>().folders(),
      gateways: gateways,
      gatewayFolders: gateways.isEmpty
          ? const <Folder>[]
          : Get.find<GatewayFolderController>().folders(),
      locale: Localizations.maybeLocaleOf(context) ?? Get.locale,
    );
    var catalog = _searchCatalog;
    if (catalog == null || !catalog.isCurrent(sources)) {
      _searchCatalog = catalog = _SidebarSearchCatalog(sources);
    }
    return catalog.search(
      terms,
      _hasActiveFilters ? _hostMatchesFilters : null,
    );
  }

  Widget _searchResults(List<String> terms) {
    final hits = _searchHits = _lookupSearch(terms);
    if (hits.isEmpty) return _EmptyHint(text: '没有匹配的结果'.tr);
    final pattern = _searchPattern(terms);
    final headingBySlot = <int, SidebarSection>{};
    final rowBySlot = <int, int>{};
    SidebarSection? section;
    for (var i = 0; i < hits.length; i++) {
      final hit = hits[i];
      if (hit.section != section) {
        section = hit.section;
        headingBySlot[hit.slot - 1] = section;
      }
      rowBySlot[hit.slot] = i;
    }
    return ListView.builder(
      key: const ValueKey('sidebar-search-results'),
      controller: _searchScroll,
      padding: EdgeInsets.zero,
      itemCount: hits.last.slot + 1,
      itemExtent: _searchResultHeight,
      itemBuilder: (_, slot) {
        final heading = headingBySlot[slot];
        if (heading != null) {
          final label = switch (heading) {
            SidebarSection.services => '服务',
            SidebarSection.identities => '凭证',
            SidebarSection.gateways => '网关',
          };
          return Padding(
            key: ValueKey('sidebar-search-${heading.name}'),
            padding: const EdgeInsets.fromLTRB(14, 0, 4, 5),
            child: Align(
              alignment: Alignment.bottomLeft,
              child: Text(
                label.tr,
                style: TextStyle(
                  fontSize: AppTheme.sidebarDetailFontSize(context),
                  fontWeight: FontWeight.w600,
                  color: shadcn.Theme.of(context).colorScheme.mutedForeground,
                ),
              ),
            ),
          );
        }
        final index = rowBySlot[slot]!;
        final hit = hits[index];
        final key = ValueKey((hit.section, hit.identity?.id ?? hit.host!.id));
        return AppIndexedSelection(
          key: key,
          selection: _searchIndex,
          index: index,
          itemCount: hits.length,
          builder: (_, selected) {
            final display = (
              pattern: pattern,
              detail: hit.detail,
              selected: selected,
            );
            if (hit.identity case final identity?) {
              return _IdentityTile(
                identity: identity,
                depth: 0,
                dragAnchor: _identityDragAnchor,
                search: display,
              );
            }
            final gateway = hit.section == SidebarSection.gateways;
            return _HostTile(
              host: hit.host!,
              depth: 0,
              dragAnchor: gateway ? _gatewayDragAnchor : _dragAnchor,
              reorderable: false,
              gateway: gateway,
              search: display,
              activeFilterTags: _selectedFilterTags,
            );
          },
        );
      },
    );
  }

  void _handleSearchEscape() {
    if (_searchController.text.isNotEmpty) {
      _clearSearch();
    } else {
      _searchFocus.unfocus();
    }
  }

  void _setGroupExpanded(SidebarSection section, bool expanded) {
    unawaited(
      _settings.setSidebarSectionExpanded(section, expanded).catchError((
        Object _,
      ) {
        if (mounted) AppNotice.error('保存失败，请重试'.tr);
      }),
    );
  }

  void _onHostsGroupAction(String action) {
    switch (action) {
      case 'new-host':
        showHostEditDialog(context);
      case 'new-folder':
        showFolderDialog(context);
    }
  }

  void _onIdentitiesGroupAction(String action) {
    switch (action) {
      case 'new-identity':
        showIdentityEditDialog(context);
      case 'new-folder':
        showFolderDialog(
          context,
          folderController: Get.find<IdentityFolderController>(),
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    return ColoredBox(
      color: AppTheme.sidebar(context),
      child: SizedBox(
        width: double.infinity,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(10, 8, 10, 4),
              child: Row(
                children: [
                  Expanded(
                    child: ValueListenableBuilder<TextEditingValue>(
                      valueListenable: _searchController,
                      builder: (context, value, _) => CallbackShortcuts(
                        bindings: {
                          if (value.composing.isCollapsed)
                            const SingleActivator(LogicalKeyboardKey.escape):
                                _handleSearchEscape,
                          if (value.composing.isCollapsed &&
                              value.text.trim().isNotEmpty) ...{
                            const SingleActivator(
                              LogicalKeyboardKey.arrowDown,
                            ): () =>
                                _moveSearchSelection(1),
                            const SingleActivator(
                              LogicalKeyboardKey.arrowUp,
                            ): () =>
                                _moveSearchSelection(-1),
                            const SingleActivator(LogicalKeyboardKey.enter):
                                _openSearchSelection,
                            const SingleActivator(
                              LogicalKeyboardKey.numpadEnter,
                            ): _openSearchSelection,
                          },
                        },
                        child: shadcn.TextField(
                          key: const ValueKey('sidebar-search'),
                          controller: _searchController,
                          focusNode: _searchFocus,
                          onChanged: _updateSearch,
                          borderRadius: AppTheme.sidebarSearchRadius,
                          filled: true,
                          padding: AppTheme.sidebarSearchPadding,
                          style: const TextStyle(
                            fontSize: AppTheme.sidebarSearchFontSize,
                          ),
                          hintText: '搜索服务、凭证或网关'.tr,
                          placeholder: Text('搜索服务、凭证或网关'.tr),
                          features: [
                            const shadcn.InputFeature.leading(
                              AppIcon(
                                AppIcons.search,
                                size: AppTheme.sidebarSearchIconSize,
                              ),
                            ),
                            if (value.text.isNotEmpty)
                              shadcn.InputFeature.trailing(
                                SizedBox.square(
                                  dimension: 18,
                                  child: AppIconButton.text(
                                    key: const ValueKey('sidebar-search-clear'),
                                    semanticLabel: '清空搜索'.tr,
                                    tooltip: '清空搜索'.tr,
                                    density: shadcn.ButtonDensity.compact,
                                    onPressed: _clearSearch,
                                    icon: const AppIcon(AppIcons.x, size: 12),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  Obx(() {
                    final catalog = _settings.hostLabelCatalog.value;
                    final hasLabels =
                        _hostController.knownTags(catalog).isNotEmpty ||
                        _hostController.usedColorValues().isNotEmpty ||
                        _hasActiveFilters;
                    if (!hasLabels) return const SizedBox.shrink();
                    final colors = shadcn.Theme.of(context).colorScheme;
                    return Padding(
                      padding: const EdgeInsets.only(left: 6),
                      child: Builder(
                        builder: (anchorContext) => Stack(
                          clipBehavior: Clip.none,
                          children: [
                            SizedBox.square(
                              dimension: AppTheme.windowToolbarButtonSize,
                              child: AppIconButton(
                                key: const ValueKey('sidebar-filter-button'),
                                semanticLabel: '筛选服务'.tr,
                                tooltip: '筛选服务'.tr,
                                onPressed: () =>
                                    _toggleFilterMenu(anchorContext),
                                icon: AppIcon(
                                  AppIcons.filter,
                                  size: 16,
                                  color: _hasActiveFilters
                                      ? colors.primary
                                      : colors.mutedForeground,
                                ),
                              ),
                            ),
                            if (_hasActiveFilters)
                              Positioned(
                                right: -2,
                                top: -2,
                                child: IgnorePointer(
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 4,
                                      vertical: 1,
                                    ),
                                    decoration: BoxDecoration(
                                      color: colors.primary,
                                      borderRadius: BorderRadius.circular(8),
                                    ),
                                    child: Text(
                                      '$_activeFilterCount',
                                      style: TextStyle(
                                        fontSize: 9,
                                        fontWeight: FontWeight.w700,
                                        color: colors.primaryForeground,
                                        height: 1.1,
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    );
                  }),
                ],
              ),
            ),
            Obx(() {
              final rawQuery = _hostController.searchQuery.value;
              final hashtag = _trailingHashtagToken(rawQuery);
              final catalog = _settings.hostLabelCatalog.value;
              final hashtagMatches = hashtag == null
                  ? const <String>[]
                  : _hashtagMatches(hashtag, catalog).take(6).toList();
              if (hashtagMatches.isEmpty && !_hasActiveFilters) {
                return const SizedBox.shrink();
              }
              final counts = hashtagMatches.isEmpty
                  ? const <String, int>{}
                  : _hostController.tagUsageCounts();
              final colors = shadcn.Theme.of(context).colorScheme;
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (hashtagMatches.isNotEmpty)
                    Container(
                      key: const ValueKey('sidebar-hashtag-suggestions'),
                      margin: const EdgeInsets.fromLTRB(10, 2, 10, 4),
                      padding: const EdgeInsets.all(6),
                      decoration: BoxDecoration(
                        color: AppTheme.surface(context),
                        border: Border.all(color: AppTheme.border(context)),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Padding(
                            padding: const EdgeInsets.fromLTRB(4, 0, 4, 4),
                            child: Text(
                              '按标签筛选（回车选择）'.tr,
                              style: TextStyle(
                                fontSize: 10,
                                color: colors.mutedForeground,
                              ),
                            ),
                          ),
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            children: [
                              for (final tag in hashtagMatches)
                                HostTagPill(
                                  key: ValueKey('sidebar-hashtag-option-$tag'),
                                  label: '#$tag',
                                  colorValue: catalog.tagColorOf(tag),
                                  count: counts[tag],
                                  onTap: () => _acceptHashtagSuggestion(tag),
                                ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  if (_hasActiveFilters)
                    Container(
                      key: const ValueKey('sidebar-active-filters'),
                      padding: const EdgeInsets.fromLTRB(10, 2, 10, 6),
                      child: Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          for (final argb in _selectedFilterColors)
                            _ActiveColorFilterChip(
                              key: ValueKey(
                                'sidebar-active-color-${argb.toRadixString(16)}',
                              ),
                              argb: argb,
                              onRemove: () => _toggleFilterColor(argb),
                            ),
                          for (final tag in _selectedFilterTags)
                            HostTagPill(
                              key: ValueKey('sidebar-active-tag-$tag'),
                              label: tag,
                              colorValue: catalog.tagColorOf(tag),
                              compact: true,
                              selected: true,
                              onRemove: () => _toggleFilterTag(tag),
                            ),
                          GestureDetector(
                            key: const ValueKey('sidebar-clear-filters'),
                            behavior: HitTestBehavior.opaque,
                            onTap: _clearFilters,
                            child: MouseRegion(
                              cursor: SystemMouseCursors.click,
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 4,
                                  vertical: 2,
                                ),
                                child: Text(
                                  '清空'.tr,
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: colors.mutedForeground,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              );
            }),
            Expanded(
              child: Obx(() {
                final query = _hostController.searchQuery.value;
                final terms = _effectiveSearchTerms(query);
                if (terms.isNotEmpty) return _searchResults(terms);
                _searchHits = const [];
                _searchCatalog = null;
                return _tree();
              }),
            ),
          ],
        ),
      ),
    );
  }
}

/// 内置根组的组头：仅支持折叠与「新建」类操作，不提供重命名/删除。
class _SectionHeader extends StatelessWidget {
  const _SectionHeader({
    required this.icon,
    required this.title,
    required this.count,
    required this.expanded,
    required this.onToggle,
    required this.menuSemanticLabel,
    required this.actions,
    required this.onAction,
  });

  final AppIcons icon;
  final String title;
  final int count;
  final bool expanded;
  final VoidCallback onToggle;
  final String menuSemanticLabel;

  /// (action 值, 菜单文案) 列表，按钮菜单与右键菜单共用。
  final List<(String, String)> actions;
  final ValueChanged<String> onAction;

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    return shadcn.ContextMenu(
      items: appMenuItems(actions, onAction),
      child: AppSurfaceAction(
        onTap: onToggle,
        child: Padding(
          padding: const EdgeInsets.only(left: 8, right: 4),
          child: SizedBox(
            height: 32,
            child: Row(
              children: [
                AppTreeChevron(expanded: expanded),
                const SizedBox(width: 2),
                AppIcon(
                  icon,
                  size: AppTheme.sidebarIconSize,
                  color: colors.primary,
                ),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    title,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                shadcn.OutlineBadge(
                  child: Text('$count', style: const TextStyle(fontSize: 10)),
                ),
                AppMenuButton<String>(
                  icon: const AppIcon(AppIcons.plus, size: 16),
                  semanticLabel: menuSemanticLabel,
                  onSelected: onAction,
                  items: actions,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _FolderTile extends StatelessWidget {
  const _FolderTile({
    required this.folder,
    required this.depth,
    required this.expanded,
    required this.childCount,
    required this.dragAnchor,
    this.containsIdentities = false,
    this.containsGateways = false,
  });

  final Folder folder;
  final int depth;
  final bool expanded;
  final int childCount;
  final TreeDragAnchor dragAnchor;
  final bool containsIdentities;
  final bool containsGateways;

  Future<void> _onAction(BuildContext context, String action) async {
    final controller = containsIdentities
        ? Get.find<IdentityFolderController>()
        : containsGateways
        ? Get.find<GatewayFolderController>()
        : Get.find<FolderController>();
    if (!context.mounted) return;
    int children() => containsIdentities
        ? Get.find<IdentityTreeController>().snapshot.childCount(folder.id)
        : (containsGateways
                  ? Get.find<GatewayTreeController>()
                  : Get.find<HostTreeController>())
              .snapshot
              .childCount(folder.id);
    final before = children();
    switch (action) {
      case 'new-host':
      case 'new-gateway':
        await showHostEditDialog(
          context,
          initialFolderId: folder.id,
          gateway: containsGateways,
        );
      case 'new-identity':
        await showIdentityEditDialog(context, initialFolderId: folder.id);
      case 'new-subfolder':
        await showFolderDialog(
          context,
          parentId: folder.id,
          folderController: controller,
        );
      case 'rename':
        await showFolderDialog(
          context,
          folderId: folder.id,
          folderController: controller,
        );
      case 'export':
        await showConfigurationExportDialog(
          scope: containsIdentities
              ? ConfigurationExportScope.identityFolder(folder.id)
              : containsGateways
              ? ConfigurationExportScope.gatewayFolder(folder.id)
              : ConfigurationExportScope.serviceFolder(folder.id),
          targetName: folder.name,
        );
      case 'delete':
        if (context.mounted) {
          await confirmDeleteFolder(
            context,
            folder.id,
            folderController: controller,
            containsIdentities: containsIdentities,
            containsGateways: containsGateways,
          );
        }
    }
    if ((action == 'new-host' ||
            action == 'new-gateway' ||
            action == 'new-identity') &&
        context.mounted &&
        children() > before) {
      controller.expanded.add(folder.id);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final controller = containsIdentities
        ? Get.find<IdentityFolderController>()
        : containsGateways
        ? Get.find<GatewayFolderController>()
        : Get.find<FolderController>();
    final actions = containsIdentities
        ? _identityFolderActions
        : containsGateways
        ? [
            ('new-gateway', '在此新建网关'.tr),
            ('new-subfolder', '新建文件夹'.tr),
            ('rename', '重命名'.tr),
            ('export', '导出配置'.tr),
            ('delete', '删除'.tr),
          ]
        : _folderActions;
    final item = HostTreeItem.folder(folder.id);
    final row = AppSurfaceAction(
      onTap: () => controller.toggleExpanded(folder.id),
      child: Padding(
        padding: EdgeInsets.only(left: 8.0 + depth * 14, right: 4),
        child: SizedBox(
          height: AppTheme.sidebarItemHeight,
          child: Row(
            children: [
              AppTreeChevron(expanded: expanded),
              const SizedBox(width: 2),
              AppIcon(
                expanded ? AppIcons.folderOpen : AppIcons.folder,
                size: AppTheme.sidebarIconSize,
                color: colors.primary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  folder.name,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 13),
                ),
              ),
              Text(
                '$childCount',
                style: TextStyle(fontSize: 11, color: colors.mutedForeground),
              ),
              AppMenuButton<String>(
                onSelected: (action) => _onAction(context, action),
                items: actions,
              ),
            ],
          ),
        ),
      ),
    );
    final tile = shadcn.ContextMenu(
      items: appMenuItems(actions, (action) => _onAction(context, action)),
      child: row,
    );
    if (containsIdentities) {
      final identityItem = IdentityTreeItem.folder(folder.id);
      return IdentityTreeDropTarget(
        item: identityItem,
        parentId: folder.parentId,
        depth: depth,
        tree: Get.find<IdentityTreeController>(),
        onHoverInside: expanded
            ? null
            : () => controller.expanded.add(folder.id),
        dragAnchor: dragAnchor,
        child: IdentityTreeDraggable(
          item: identityItem,
          dragAnchor: dragAnchor,
          preview: (_) => row,
          child: tile,
        ),
      );
    }
    return HostTreeDropTarget(
      item: item,
      parentId: folder.parentId,
      depth: depth,
      tree: containsGateways
          ? Get.find<GatewayTreeController>()
          : Get.find<HostTreeController>(),
      onHoverInside: expanded ? null : () => controller.expanded.add(folder.id),
      dragAnchor: dragAnchor,
      child: HostTreeDraggable(
        item: item,
        dragAnchor: dragAnchor,
        preview: (_) => row,
        child: tile,
      ),
    );
  }
}

List<(String, String)> get _folderActions => [
  ('new-host', '在此新建服务'.tr),
  ('new-subfolder', '新建文件夹'.tr),
  ('rename', '重命名'.tr),
  ('export', '导出配置'.tr),
  ('delete', '删除'.tr),
];

List<(String, String)> get _identityFolderActions => [
  ('new-identity', '在此新建凭证'.tr),
  ('new-subfolder', '新建文件夹'.tr),
  ('rename', '重命名'.tr),
  ('export', '导出配置'.tr),
  ('delete', '删除'.tr),
];

class _EmptyHint extends StatelessWidget {
  const _EmptyHint({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    return Center(
      child: Text(
        text,
        style: TextStyle(fontSize: 13, color: colors.mutedForeground),
      ),
    );
  }
}

class _SidebarQuickActionButton extends StatelessWidget {
  const _SidebarQuickActionButton({
    required this.icon,
    required this.label,
    required this.onPressed,
    super.key,
  });

  final AppIcons icon;
  final String label;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: 22,
    child: AppIconButton.text(
      semanticLabel: label,
      tooltip: label,
      density: shadcn.ButtonDensity.compact,
      onPressed: onPressed,
      icon: AppIcon(icon, size: 13),
    ),
  );
}

Widget _titleWithLabel(
  BuildContext context,
  Widget title, {
  required String? label,
  required Key labelKey,
}) {
  if (label == null || label.isEmpty) return title;
  final colors = shadcn.Theme.of(context).colorScheme;
  const gap = 6.0;
  return LayoutBuilder(
    builder: (_, constraints) {
      if (constraints.maxWidth <= gap) return title;
      return Row(
        children: [
          Flexible(child: title),
          const SizedBox(width: gap),
          ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: (constraints.maxWidth - gap) / 2,
            ),
            child: Text(
              label,
              key: labelKey,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: AppTheme.sidebarDetailFontSize(context),
                color: colors.mutedForeground,
              ),
            ),
          ),
        ],
      );
    },
  );
}

/// 凭证项：双击编辑；悬停显示类型与编辑按钮；右键菜单：编辑、复制、导出配置、删除。
class _IdentityTile extends StatefulWidget {
  const _IdentityTile({
    required this.identity,
    required this.depth,
    required this.dragAnchor,
    this.search,
  });

  final Identity identity;
  final int depth;
  final TreeDragAnchor dragAnchor;
  final _SearchDisplay? search;

  @override
  State<_IdentityTile> createState() => _IdentityTileState();
}

/// 手动判定双击：不用 GestureDetector.onDoubleTap，避免手势仲裁给单击及行内快捷按钮加 ~300ms 延迟。
class _DoubleTapTracker {
  Timer? _timer;
  bool _pending = false;

  bool hit() {
    if (_pending) {
      _pending = false;
      _timer?.cancel();
      _timer = null;
      return true;
    }
    _pending = true;
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 300), () {
      _pending = false;
    });
    return false;
  }

  void dispose() {
    _timer?.cancel();
    _timer = null;
    _pending = false;
  }
}

class _IdentityTileState extends State<_IdentityTile> {
  final _doubleTap = _DoubleTapTracker();
  bool _hovered = false;

  @override
  void dispose() {
    _doubleTap.dispose();
    super.dispose();
  }

  void _handleTap() {
    if (_doubleTap.hit()) {
      unawaited(showIdentityEditDialog(context, identity: widget.identity));
    }
  }

  Future<void> _onAction(String action) async {
    switch (action) {
      case 'deploy-public-key':
        if (Get.isRegistered<PublicKeyDeployController>() &&
            Get.isRegistered<SessionController>()) {
          Get.find<PublicKeyDeployController>().openDeployCenter(
            initialIdentity: widget.identity,
          );
        } else {
          await showPublicKeyDeployDialog(
            context,
            initialIdentity: widget.identity,
          );
        }
      case 'edit':
        await showIdentityEditDialog(context, identity: widget.identity);
      case 'copy':
        await showIdentityEditDialog(context, copyFrom: widget.identity);
      case 'export':
        await showConfigurationExportDialog(
          scope: ConfigurationExportScope.identity(widget.identity.id),
          targetName: widget.identity.name,
        );
      case 'delete':
        await confirmDeleteIdentity(context, widget.identity);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final identity = widget.identity;
    final actions = [
      if (identity.serviceType == ServiceType.ssh &&
          identity.authType == AuthType.privateKey)
        ('deploy-public-key', '部署公钥'.tr),
      ('edit', '编辑'.tr),
      ('copy', '复制'.tr),
      ('export', '导出配置'.tr),
      ('delete', '删除'.tr),
    ];

    final search = widget.search;
    final titleText = _sidebarMatchText(
      identity.name,
      search?.pattern,
      const TextStyle(fontSize: 13),
    );

    Widget buildRow({required bool showQuickActions}) => AppListRow(
      selected: search?.selected ?? false,
      subtitle: _searchSubtitle(context, search),
      minHeight: AppTheme.sidebarItemHeight,
      contentPadding: EdgeInsets.only(left: 14.0 + widget.depth * 14, right: 4),
      leading: AppIcon(
        AppIcons.fileKey,
        size: AppTheme.sidebarIconSize,
        color: colors.primary,
      ),
      title: _titleWithLabel(
        context,
        titleText,
        label: showQuickActions ? identity.serviceType.label : null,
        labelKey: ValueKey('identity-type-${identity.id}'),
      ),
      trailing: showQuickActions
          ? _SidebarQuickActionButton(
              key: ValueKey('identity-quick-edit-${identity.id}'),
              icon: AppIcons.pencil,
              label: '编辑'.tr,
              onPressed: () => unawaited(
                showIdentityEditDialog(context, identity: identity),
              ),
            )
          : null,
      onTap: _handleTap,
    );

    final row = buildRow(showQuickActions: _hovered);
    final item = IdentityTreeItem.identity(identity.id);
    final draggable = IdentityTreeDraggable(
      item: item,
      dragAnchor: widget.dragAnchor,
      preview: (_) => buildRow(showQuickActions: false),
      child: MouseRegion(
        onEnter: (_) {
          if (!_hovered) setState(() => _hovered = true);
        },
        onExit: (_) {
          if (_hovered) setState(() => _hovered = false);
        },
        child: shadcn.ContextMenu(
          items: appMenuItems(actions, _onAction),
          child: row,
        ),
      ),
    );
    if (search != null) return draggable;
    return IdentityTreeDropTarget(
      item: item,
      parentId: identity.folderId,
      depth: widget.depth,
      tree: Get.find<IdentityTreeController>(),
      dragAnchor: widget.dragAnchor,
      child: draggable,
    );
  }
}

/// 服务项交互：
/// - 单击：聚焦该服务已有的会话标签（若有），不新建；
/// - 双击：打开该服务的标签——已有则聚焦，没有则发起连接（默认一机一标签）；
/// - 右键菜单：新建会话（同一服务多开）、文件传输、编辑、标签与色标、复制、导出配置、删除。
class _HostTile extends StatefulWidget {
  const _HostTile({
    required this.host,
    required this.depth,
    required this.dragAnchor,
    this.reorderable = true,
    this.gateway = false,
    this.search,
    this.activeFilterTags = const {},
  });

  final Host host;
  final int depth;
  final TreeDragAnchor dragAnchor;
  final bool reorderable;
  final bool gateway;
  final _SearchDisplay? search;
  final Set<String> activeFilterTags;

  @override
  State<_HostTile> createState() => _HostTileState();
}

class _FilterColorDot extends StatelessWidget {
  const _FilterColorDot({
    required this.argb,
    required this.selected,
    required this.tooltip,
    required this.onTap,
    super.key,
  });

  final int argb;
  final bool selected;
  final String tooltip;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final fill = Color(argb);
    final checkColor = fill.computeLuminance() > 0.55
        ? const Color(0xFF111827)
        : const Color(0xFFFFFFFF);
    return shadcn.Tooltip(
      tooltip: (_) => shadcn.TooltipContainer(child: Text(tooltip)),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: Container(
            width: 22,
            height: 22,
            padding: const EdgeInsets.all(2),
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: Border.all(
                color: selected ? fill : const Color(0x00000000),
                width: 1.5,
              ),
            ),
            child: DecoratedBox(
              decoration: BoxDecoration(color: fill, shape: BoxShape.circle),
              child: selected
                  ? Center(
                      child: AppIcon(
                        AppIcons.check,
                        size: 10,
                        color: checkColor,
                      ),
                    )
                  : null,
            ),
          ),
        ),
      ),
    );
  }
}

class _ActiveColorFilterChip extends StatelessWidget {
  const _ActiveColorFilterChip({
    required this.argb,
    required this.onRemove,
    super.key,
  });

  final int argb;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final style = AppTheme.hostTagStyle(context, argb);
    final label = AppTheme.hostColorPresets[argb]?.tr ?? formatHexColor(argb);
    return Container(
      height: 18,
      padding: const EdgeInsets.symmetric(horizontal: 6),
      decoration: BoxDecoration(
        color: style.background,
        border: Border.all(color: style.border, width: 1.2),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          DecoratedBox(
            decoration: BoxDecoration(
              color: Color(argb),
              shape: BoxShape.circle,
            ),
            child: const SizedBox.square(dimension: 6),
          ),
          const SizedBox(width: 4),
          Text(
            label,
            style: TextStyle(
              fontSize: 10,
              fontWeight: FontWeight.w600,
              height: 1.1,
              color: style.foreground,
            ),
          ),
          const SizedBox(width: 3),
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onRemove,
            child: Padding(
              padding: const EdgeInsets.all(1),
              child: AppIcon(AppIcons.x, size: 10, color: style.foreground),
            ),
          ),
        ],
      ),
    );
  }
}

class _HostTileState extends State<_HostTile> {
  final _doubleTap = _DoubleTapTracker();
  bool _hovered = false;
  bool _focused = false;

  @override
  void dispose() {
    _doubleTap.dispose();
    super.dispose();
  }

  void _handleTap() {
    if (_doubleTap.hit()) {
      if (widget.gateway) {
        unawaited(
          showHostEditDialog(context, host: widget.host, gateway: true),
        );
      } else {
        unawaited(connectToHost(context, widget.host));
      }
    } else if (!widget.gateway) {
      Get.find<SessionController>().focusExisting(
        widget.host.id,
        kind: widget.host.isDesktop
            ? SessionKind.remoteDesktop
            : SessionKind.terminal,
      );
    }
  }

  Future<void> _onMenuAction(String action) async {
    switch (action) {
      case 'new-session':
        await connectToHost(context, widget.host, forceNew: true);
      case 'open-transfer':
        await connectToHost(
          context,
          widget.host,
          kind: SessionKind.fileTransfer,
        );
      case 'port-forward':
        if (Get.isRegistered<GlobalPortForwardController>()) {
          unawaited(
            Get.find<GlobalPortForwardController>().openForwardCenter(
              hostId: widget.host.id,
            ),
          );
        }
      case 'deploy-public-key':
        if (Get.isRegistered<PublicKeyDeployController>() &&
            Get.isRegistered<SessionController>()) {
          Get.find<PublicKeyDeployController>().openDeployCenter(
            initialSourceHost: widget.host,
          );
        } else {
          await showPublicKeyDeployDialog(
            context,
            initialSourceHost: widget.host,
          );
        }
      case 'edit':
        await showHostEditDialog(
          context,
          host: widget.host,
          gateway: widget.gateway,
        );
      case 'edit-labels':
        await showHostLabelsQuickDialog(context, widget.host);
      case 'copy':
        await showHostEditDialog(
          context,
          copyFrom: widget.host,
          gateway: widget.gateway,
        );
      case 'export':
        await showConfigurationExportDialog(
          scope: widget.gateway
              ? ConfigurationExportScope.gateway(widget.host.id)
              : ConfigurationExportScope.service(widget.host.id),
          targetName: widget.host.name,
        );
      case 'delete':
        await confirmDeleteHost(context, widget.host, gateway: widget.gateway);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final host = widget.host;
    final actions = [
      if (!widget.gateway) ('new-session', '新建会话'.tr),
      if (!widget.gateway && !host.isDesktop) ('open-transfer', '文件传输'.tr),
      if (!widget.gateway && !host.isDesktop) ('port-forward', '端口转发'.tr),
      if (!widget.gateway && !host.isDesktop) ('deploy-public-key', '公钥部署'.tr),
      if (!widget.gateway) ('edit-labels', '标签与色标'.tr),
      ('edit', '编辑'.tr),
      ('copy', '复制'.tr),
      ('export', '导出配置'.tr),
      ('delete', '删除'.tr),
    ];
    final baseIcon = AppIcon(
      widget.gateway
          ? AppIcons.network
          : AppIcons.forServiceType(host.serviceType),
      size: AppTheme.sidebarIconSize,
      color: host.colorValue != null ? Color(host.colorValue!) : colors.primary,
    );
    final search = widget.search;
    final titleText = _sidebarMatchText(
      host.name,
      search?.pattern,
      const TextStyle(fontSize: 13),
    );

    Widget buildHostTitle({
      required bool showQuickActions,
      required bool showTags,
    }) {
      if (widget.gateway) {
        return _titleWithLabel(
          context,
          titleText,
          label: showQuickActions ? host.gatewayType.label : null,
          labelKey: ValueKey('gateway-type-${host.id}'),
        );
      }
      if (!showTags || host.tags.isEmpty) return titleText;

      final cleanTags = [
        for (final raw in host.tags)
          if (normalizeHostTagName(raw) case final tag when tag.isNotEmpty) tag,
      ];
      if (cleanTags.isEmpty) return titleText;
      final orderedTags =
          widget.activeFilterTags.isEmpty || cleanTags.length <= 1
          ? cleanTags
          : [
              for (final tag in cleanTags)
                if (widget.activeFilterTags.contains(tag)) tag,
              for (final tag in cleanTags)
                if (!widget.activeFilterTags.contains(tag)) tag,
            ];
      const pillGap = 4.0;

      Widget buildPills(
        HostLabelCatalog catalog, {
        required int maxVisible,
        required double pillMaxWidth,
      }) {
        final overflow = orderedTags.length - maxVisible;
        return KeyedSubtree(
          key: ValueKey('sidebar-host-tags-${host.id}'),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: pillGap,
            children: [
              for (final tag in orderedTags.take(maxVisible))
                HostTagPill(
                  label: tag,
                  colorValue: catalog.tagColorOf(tag),
                  compact: true,
                  selected: widget.activeFilterTags.contains(tag),
                  maxWidth: pillMaxWidth,
                ),
              if (overflow > 0)
                HostTagOverflowPill(
                  overflowCount: overflow,
                  allTags: orderedTags,
                ),
            ],
          ),
        );
      }

      final hasSettings = Get.isRegistered<SettingsController>();
      const gap = 6.0;
      const preferredTitleWidth = 44.0;
      const compactTitleWidth = 16.0;
      const minPillWidth = 36.0;
      return LayoutBuilder(
        builder: (context, constraints) {
          final compactBudget = constraints.maxWidth - gap - compactTitleWidth;
          final tagsBudget = (constraints.maxWidth - gap - preferredTitleWidth)
              .clamp(0.0, constraints.maxWidth * 0.62);
          final count = orderedTags.length;
          double overflowWithGap(int hidden) => hidden > 0
              ? pillGap + HostTagOverflowPill.widthFor(context, hidden)
              : 0;
          final twoTagExtras = pillGap + overflowWithGap(count - 2);
          final oneTagExtras = overflowWithGap(count - 1);
          final oneTagMinBudget = minPillWidth + oneTagExtras;
          // 标题空间紧张时，先省略服务名，给首个标签和 +N 腾出空间。
          final oneTagBudget = math.max(
            tagsBudget,
            math.min(compactBudget, oneTagMinBudget),
          );

          final int maxVisible;
          final double pillMaxWidth;
          if (count >= 2 && tagsBudget >= 2 * minPillWidth + twoTagExtras) {
            maxVisible = 2;
            pillMaxWidth = math.min((tagsBudget - twoTagExtras) / 2, 72.0);
          } else if (oneTagBudget >= oneTagMinBudget) {
            maxVisible = 1;
            pillMaxWidth = math.min(oneTagBudget - oneTagExtras, 76.0);
          } else {
            if (compactBudget < HostTagOverflowPill.widthFor(context, count)) {
              return titleText;
            }
            maxVisible = 0;
            pillMaxWidth = 0.0;
          }

          final pillsWidget = hasSettings
              ? Obx(
                  () => buildPills(
                    Get.find<SettingsController>().hostLabelCatalog.value,
                    maxVisible: maxVisible,
                    pillMaxWidth: pillMaxWidth,
                  ),
                )
              : buildPills(
                  const HostLabelCatalog.empty(),
                  maxVisible: maxVisible,
                  pillMaxWidth: pillMaxWidth,
                );

          return Row(
            children: [
              Flexible(child: titleText),
              const SizedBox(width: gap),
              pillsWidget,
            ],
          );
        },
      );
    }

    Widget buildRow({
      required bool showQuickActions,
      required bool showStatus,
      bool active = false,
      Color? statusColor,
      int sessionCount = 0,
    }) => AppListRow(
      key: showStatus ? ValueKey('sidebar-host-row-${host.id}') : null,
      selected: search?.selected ?? active,
      subtitle: _searchSubtitle(context, search),
      minHeight: AppTheme.sidebarItemHeight,
      contentPadding: EdgeInsets.only(left: 14.0 + widget.depth * 14, right: 4),
      leading: showStatus && statusColor != null
          ? Stack(
              clipBehavior: Clip.none,
              children: [
                baseIcon,
                Positioned(
                  right: -2,
                  bottom: -2,
                  child: Container(
                    key: ValueKey('host-status-dot-${host.id}'),
                    width: 7,
                    height: 7,
                    decoration: BoxDecoration(
                      color: statusColor,
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: AppTheme.sidebar(context),
                        width: 1.5,
                      ),
                    ),
                  ),
                ),
              ],
            )
          : baseIcon,
      title: buildHostTitle(
        showQuickActions: showQuickActions,
        showTags:
            showStatus && search == null && (_hovered || active || _focused),
      ),
      trailing: showQuickActions
          ? Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (!widget.gateway && !host.isDesktop) ...[
                  _SidebarQuickActionButton(
                    key: ValueKey('host-quick-sftp-${host.id}'),
                    icon: AppIcons.folderOpen,
                    label: '文件传输'.tr,
                    onPressed: () => unawaited(
                      connectToHost(
                        context,
                        host,
                        kind: SessionKind.fileTransfer,
                      ),
                    ),
                  ),
                  _SidebarQuickActionButton(
                    key: ValueKey('host-quick-forward-${host.id}'),
                    icon: AppIcons.arrowLeftRight,
                    label: '端口转发'.tr,
                    onPressed: () {
                      if (Get.isRegistered<GlobalPortForwardController>()) {
                        unawaited(
                          Get.find<GlobalPortForwardController>()
                              .openForwardCenter(hostId: host.id),
                        );
                      }
                    },
                  ),
                ],
                _SidebarQuickActionButton(
                  key: ValueKey('host-quick-edit-${host.id}'),
                  icon: AppIcons.pencil,
                  label: '编辑'.tr,
                  onPressed: () => unawaited(
                    showHostEditDialog(
                      context,
                      host: host,
                      gateway: widget.gateway,
                    ),
                  ),
                ),
              ],
            )
          : showStatus && sessionCount > 1
          ? Padding(
              padding: const EdgeInsets.only(right: 4),
              child: Text(
                '$sessionCount',
                key: ValueKey('host-session-count-${host.id}'),
                style: TextStyle(fontSize: 11, color: colors.mutedForeground),
              ),
            )
          : null,
      onTap: _handleTap,
    );
    final Widget row = Get.isRegistered<SessionController>()
        ? GetBuilder<SessionController>(
            id: SessionController.hostActivityUpdateId(
              host.id,
              gateway: widget.gateway,
            ),
            autoRemove: false,
            builder: (controller) {
              final summary = controller.hostActivity(
                host.id,
                gateway: widget.gateway,
              );
              if (widget.gateway &&
                  Get.isRegistered<GlobalDynamicProxyController>()) {
                final globalProxy = Get.find<GlobalDynamicProxyController>();
                return Obx(() {
                  final proxyActive =
                      globalProxy.isRunning &&
                      globalProxy.activeRuleGateways.any(
                        (g) => g.id == host.id,
                      );
                  final proxyRuntime = proxyActive
                      ? globalProxy.runtimeOf(host.id)
                      : null;
                  final hasActivity = summary.count > 0 || proxyRuntime != null;
                  final ready =
                      summary.ready ||
                      proxyRuntime?.phase == ProxyGatewayPhase.connected;
                  final connecting =
                      summary.connecting || (proxyRuntime?.isBusy ?? false);
                  return buildRow(
                    showQuickActions: _hovered,
                    showStatus: true,
                    active: summary.active,
                    sessionCount: summary.count,
                    statusColor: !hasActivity
                        ? null
                        : ready
                        ? StatusColors.ready
                        : connecting
                        ? StatusColors.connecting
                        : StatusColors.failed,
                  );
                });
              }
              if (!widget.gateway &&
                  !host.isDesktop &&
                  Get.isRegistered<GlobalPortForwardController>()) {
                final globalForward = Get.find<GlobalPortForwardController>();
                return Obx(() {
                  final forwardRuntime = globalForward.runtimeOf(host.id);
                  final forwardActive =
                      forwardRuntime.phase.isAlive ||
                      forwardRuntime.phase == PortForwardServicePhase.failed;
                  final hasActivity = summary.count > 0 || forwardActive;
                  final ready =
                      summary.ready ||
                      forwardRuntime.phase == PortForwardServicePhase.ready;
                  final connecting =
                      summary.connecting || forwardRuntime.isBusy;
                  final forwardFocused =
                      controller.activeSessionId.value ==
                          SessionController.globalPortForwardSessionId &&
                      globalForward.focusedHostId.value == host.id;
                  return buildRow(
                    showQuickActions: _hovered,
                    showStatus: true,
                    active: summary.active || forwardFocused,
                    sessionCount: summary.count,
                    statusColor: !hasActivity
                        ? null
                        : ready
                        ? StatusColors.ready
                        : connecting
                        ? StatusColors.connecting
                        : StatusColors.failed,
                  );
                });
              }
              return buildRow(
                showQuickActions: _hovered,
                showStatus: true,
                active: summary.active,
                sessionCount: summary.count,
                statusColor: summary.count == 0
                    ? null
                    : summary.ready
                    ? StatusColors.ready
                    : summary.connecting
                    ? StatusColors.connecting
                    : StatusColors.failed,
              );
            },
          )
        : buildRow(showQuickActions: _hovered, showStatus: true);
    final tile = MouseRegion(
      onEnter: (_) {
        if (!_hovered) setState(() => _hovered = true);
      },
      onExit: (_) {
        if (_hovered) setState(() => _hovered = false);
      },
      child: shadcn.ContextMenu(
        items: appMenuItems(actions, _onMenuAction),
        child: widget.gateway || search != null
            ? row
            : Focus(
                canRequestFocus: false,
                includeSemantics: false,
                onFocusChange: (focused) {
                  if (_focused != focused) setState(() => _focused = focused);
                },
                child: row,
              ),
      ),
    );

    final item = widget.gateway
        ? GatewayProxyDrag(host.id)
        : ServiceTerminalDrag(host.id);
    final draggable = HostTreeDraggable(
      item: item,
      dragAnchor: widget.dragAnchor,
      preview: (_) => buildRow(showQuickActions: false, showStatus: false),
      child: tile,
    );
    if (!widget.reorderable) return draggable;
    return HostTreeDropTarget(
      item: item,
      parentId: host.folderId,
      depth: widget.depth,
      tree: widget.gateway
          ? Get.find<GatewayTreeController>()
          : Get.find<HostTreeController>(),
      dragAnchor: widget.dragAnchor,
      child: draggable,
    );
  }
}
