import 'package:flutter/services.dart' show LogicalKeyboardKey, TextInputAction;
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../domain/entities/host_label_catalog.dart';
import '../components/app_icon.dart';
import '../components/app_list_row.dart';
import '../theme/app_theme.dart';
import 'host_tag_pill.dart';

/// 组合式标签录入组件：「下拉点选已有标签 + ChipInput 回车录入新标签」二合一。
class HostTagCombobox extends StatefulWidget {
  const HostTagCombobox({
    required this.controller,
    required this.availableTags,
    required this.colorOfTag,
    this.tagCounts = const {},
    this.enabled = true,
    this.label,
    this.placeholder,
    this.onChanged,
    this.inputKey,
    super.key,
  });

  final shadcn.ChipEditingController<String> controller;
  final List<String> availableTags;
  final int? Function(String tag) colorOfTag;
  final Map<String, int> tagCounts;
  final bool enabled;
  final String? label;
  final String? placeholder;
  final VoidCallback? onChanged;
  final Key? inputKey;

  @override
  State<HostTagCombobox> createState() => _HostTagComboboxState();
}

class _HostTagComboboxState extends State<HostTagCombobox> {
  final _inputFocusNode = FocusNode();
  final _tapRegionGroupId = Object();
  bool _dropdownOpen = false;
  late String _lastQuery = _plainTextQuery();
  late List<String> _lastChips = _activeChips();

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onControllerChanged);
    _inputFocusNode.addListener(_onInputFocusChanged);
  }

  @override
  void didUpdateWidget(covariant HostTagCombobox oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      oldWidget.controller.removeListener(_onControllerChanged);
      _lastQuery = _plainTextQuery();
      _lastChips = _activeChips();
      widget.controller.addListener(_onControllerChanged);
    }
    if (!widget.enabled && _dropdownOpen) {
      _dropdownOpen = false;
    }
  }

  @override
  void dispose() {
    _inputFocusNode.removeListener(_onInputFocusChanged);
    _inputFocusNode.dispose();
    widget.controller.removeListener(_onControllerChanged);
    super.dispose();
  }

  /// Authoritative list of active chips derived from selection spans rather than
  /// `ChipEditingController.chips`, which retains removed chips in `_chipMap`.
  List<String> _activeChips() => widget.controller
      .getSelectionSpans(
        TextSelection(
          baseOffset: 0,
          extentOffset: widget.controller.text.length,
        ),
      )
      .whereType<shadcn.ChipSpan<String>>()
      .map((span) => span.value)
      .toList(growable: false);

  String _plainTextRaw() {
    final raw = widget.controller.text;
    final buf = StringBuffer();
    for (final rune in raw.runes) {
      final ch = String.fromCharCode(rune);
      if (!shadcn.ChipInput.isChipCharacter(ch)) buf.write(ch);
    }
    return buf.toString();
  }

  String _plainTextQuery() => normalizeHostTagName(_plainTextRaw());

  static bool _listsEqual(List<String> a, List<String> b) {
    if (identical(a, b)) return true;
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  void _onControllerChanged() {
    final query = _plainTextQuery();
    final chips = _activeChips();
    if (query == _lastQuery && _listsEqual(chips, _lastChips)) return;
    _lastQuery = query;
    _lastChips = chips;
    if (!mounted) return;
    setState(() {
      if (query.isNotEmpty && _inputFocusNode.hasFocus) _dropdownOpen = true;
    });
    widget.onChanged?.call();
  }

  bool _canShowDropdown() =>
      widget.availableTags.isNotEmpty || _plainTextQuery().isNotEmpty;

  void _onInputFocusChanged() {
    if (!mounted) return;
    if (_inputFocusNode.hasFocus && widget.enabled && _canShowDropdown()) {
      if (!_dropdownOpen) setState(() => _dropdownOpen = true);
    }
  }

  void _replaceChips(List<String> nextChips, {bool clearPlainText = false}) {
    final trailingText = clearPlainText ? '' : _plainTextRaw();
    widget.controller.removeAllChips();
    widget.controller.value = TextEditingValue.empty;
    if (nextChips.isNotEmpty) {
      widget.controller.chips = nextChips;
    }
    if (trailingText.isNotEmpty) {
      final combined = '${widget.controller.text}$trailingText';
      widget.controller.value = TextEditingValue(
        text: combined,
        selection: TextSelection.collapsed(offset: combined.length),
      );
    }
    _lastChips = _activeChips();
    _lastQuery = _plainTextQuery();
    if (mounted) setState(() {});
    widget.onChanged?.call();
  }

  void _toggleTag(String tag) {
    if (!widget.enabled) return;
    final current = List<String>.of(_activeChips());
    if (current.contains(tag)) {
      current.remove(tag);
    } else {
      current.add(tag);
    }
    _replaceChips(current);
    _inputFocusNode.requestFocus();
  }

  void _createNewTag(String tag) {
    if (!widget.enabled) return;
    final normalized = normalizeHostTagName(tag);
    if (normalized.isEmpty) return;
    final current = List<String>.of(_activeChips());
    if (!current.contains(normalized)) {
      current.add(normalized);
    }
    _replaceChips(current, clearPlainText: true);
    _inputFocusNode.requestFocus();
  }

  void _closeDropdown({bool unfocus = false}) {
    if (_dropdownOpen && mounted) {
      setState(() => _dropdownOpen = false);
    }
    if (unfocus && _inputFocusNode.hasFocus) {
      _inputFocusNode.unfocus();
    }
  }

  Widget _buildSelectedChip(BuildContext context, String tag) {
    final colors = AppTheme.hostTagStyle(context, widget.colorOfTag(tag));
    final radius = shadcn.Theme.of(context).radiusMd;
    return shadcn.Chip(
      style: shadcn.ButtonVariance.secondary.copyWith(
        decoration: (_, _, _) => BoxDecoration(
          color: colors.background,
          border: Border.all(color: colors.border),
          borderRadius: BorderRadius.circular(radius),
        ),
      ),
      trailing: shadcn.ChipButton(
        onPressed: widget.enabled
            ? () => widget.controller.removeChip(tag)
            : null,
        child: AppIcon(
          AppIcons.x,
          color: colors.foreground,
          semanticLabel: '删除标签'.tr,
        ),
      ),
      child: Text(
        tag,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(color: colors.foreground),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final query = _plainTextQuery();
    final lowerQuery = query.toLowerCase();
    final known = [
      for (final tag in widget.availableTags)
        if (lowerQuery.isEmpty || tag.toLowerCase().contains(lowerQuery)) tag,
    ];
    final selected = _activeChips().toSet();
    final canCreateNew =
        query.isNotEmpty &&
        !selected.contains(query) &&
        !widget.availableTags.contains(query);
    final showPanel =
        widget.enabled &&
        _dropdownOpen &&
        (known.isNotEmpty || canCreateNew || query.isNotEmpty);

    return TapRegion(
      groupId: _tapRegionGroupId,
      onTapOutside: (_) => _closeDropdown(unfocus: true),
      child: Focus(
        skipTraversal: true,
        onFocusChange: (hasFocus) {
          if (!hasFocus) _closeDropdown();
        },
        child: CallbackShortcuts(
          bindings: {
            if (_dropdownOpen)
              const SingleActivator(LogicalKeyboardKey.escape): () =>
                  _closeDropdown(),
          },
          child: Semantics(
            key: widget.inputKey,
            label: widget.label,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (widget.label != null) ...[
                  Text(
                    widget.label!,
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                  const SizedBox(height: 6),
                ],
                Listener(
                  behavior: HitTestBehavior.translucent,
                  onPointerDown: (_) {
                    if (widget.enabled &&
                        !_dropdownOpen &&
                        _canShowDropdown()) {
                      setState(() => _dropdownOpen = true);
                    }
                  },
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(
                      minHeight: AppTheme.inputMinHeight,
                    ),
                    child: shadcn.ChipInput<String>(
                      theme: const shadcn.ChipInputTheme(useChips: false),
                      groupId: _tapRegionGroupId,
                      focusNode: _inputFocusNode,
                      controller: widget.controller,
                      enabled: widget.enabled,
                      autoInsertSuggestion: false,
                      autocorrect: false,
                      minLines: 1,
                      maxLines: 3,
                      textInputAction: TextInputAction.done,
                      style: const TextStyle(fontSize: AppTheme.inputFontSize),
                      // 给胶囊留足行高，并均分额外的上下间距。
                      strutStyle: selected.isEmpty
                          ? null
                          : const StrutStyle(
                              height:
                                  AppTheme.inputMinHeight /
                                  AppTheme.inputFontSize,
                              leadingDistribution: TextLeadingDistribution.even,
                              forceStrutHeight: false,
                            ),
                      placeholder: Text(
                        (widget.placeholder ?? '选择已有标签或输入新标签后按回车').tr,
                      ),
                      chipBuilder: _buildSelectedChip,
                      onChipSubmitted: (text) {
                        final tag = normalizeHostTagName(text);
                        return tag.isEmpty || _activeChips().contains(tag)
                            ? null
                            : tag;
                      },
                    ),
                  ),
                ),
                if (showPanel) ...[
                  const SizedBox(height: 6),
                  Container(
                    key: const ValueKey('host-tags-dropdown-panel'),
                    constraints: const BoxConstraints(maxHeight: 168),
                    padding: const EdgeInsets.all(6),
                    decoration: BoxDecoration(
                      color: AppTheme.surface(context),
                      border: Border.all(color: AppTheme.border(context)),
                      borderRadius: BorderRadius.circular(8),
                    ),
                    child: known.isEmpty && !canCreateNew
                        ? Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 6,
                            ),
                            child: Text(
                              '没有匹配的已有标签'.tr,
                              style: TextStyle(
                                fontSize: 12,
                                color: colors.mutedForeground,
                              ),
                            ),
                          )
                        : SingleChildScrollView(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                for (final tag in known)
                                  AppListRow(
                                    key: ValueKey('host-tags-option-$tag'),
                                    minHeight: 28,
                                    selected: selected.contains(tag),
                                    contentPadding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 3,
                                    ),
                                    onTap: () => _toggleTag(tag),
                                    leading: SizedBox.square(
                                      dimension: 14,
                                      child: selected.contains(tag)
                                          ? AppIcon(
                                              AppIcons.check,
                                              size: 13,
                                              color: colors.primary,
                                            )
                                          : null,
                                    ),
                                    title: Align(
                                      alignment: Alignment.centerLeft,
                                      child: HostTagPill(
                                        label: tag,
                                        colorValue: widget.colorOfTag(tag),
                                        showColorDot: false,
                                        count: widget.tagCounts[tag],
                                      ),
                                    ),
                                  ),
                                if (canCreateNew) ...[
                                  if (known.isNotEmpty)
                                    Container(
                                      height: 1,
                                      margin: const EdgeInsets.symmetric(
                                        vertical: 4,
                                      ),
                                      color: AppTheme.border(context),
                                    ),
                                  AppListRow(
                                    key: const ValueKey(
                                      'host-tags-create-option',
                                    ),
                                    minHeight: 28,
                                    contentPadding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 3,
                                    ),
                                    onTap: () => _createNewTag(query),
                                    leading: AppIcon(
                                      AppIcons.plus,
                                      size: 13,
                                      color: colors.primary,
                                    ),
                                    title: Text(
                                      '新建标签 "@tag"'.trParams({'tag': query}),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w500,
                                        color: colors.primary,
                                      ),
                                    ),
                                  ),
                                ],
                              ],
                            ),
                          ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
