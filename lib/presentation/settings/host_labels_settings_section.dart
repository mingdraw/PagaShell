import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/hosts/host_controller.dart';
import '../../application/settings/settings_controller.dart';
import '../../domain/entities/host_label_catalog.dart';
import '../components/app_dialog.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_list_row.dart';
import '../components/app_text_form_field.dart';
import '../hosts/host_color_swatch_picker.dart';
import '../hosts/host_tag_pill.dart';
import '../navigation/app_navigation.dart';
import '../navigation/app_notice.dart';
import '../theme/app_theme.dart';
import 'settings_page_layout.dart';

/// 通用设置中的「标签与色标」统一管理卡片：
/// - 色标库：内置 5 色 + 通过 `ColorPicker` 自由增删改的自定义色标（用于服务图标标记，也供下方标签选用淡色）；
/// - 标签库：新建、重命名/合并、删除全库标签，以及为单个标签从色标库中选配淡色（绝不影响主机图标颜色）。
class HostLabelsSettingsSection extends StatefulWidget {
  const HostLabelsSettingsSection({super.key});

  @override
  State<HostLabelsSettingsSection> createState() =>
      _HostLabelsSettingsSectionState();
}

class _HostLabelsSettingsSectionState extends State<HostLabelsSettingsSection> {
  final _newTagController = TextEditingController();
  int? _newTagTintColor;
  bool _busy = false;

  @override
  void dispose() {
    _newTagController.dispose();
    super.dispose();
  }

  SettingsController get _settings => Get.find<SettingsController>();
  HostController? get _hosts =>
      Get.isRegistered<HostController>() ? Get.find<HostController>() : null;

  Future<void> _runMutation(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } on Object {
      if (mounted) AppNotice.error('保存失败，请重试');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _addCustomColor() async {
    final result = await showHostColorPickerDialog(
      context,
      initialColor: 0xFF14B8A6,
      title: '添加自定义色标',
    );
    if (result == null || !mounted) return;
    if (_settings.hostLabelCatalog.value.containsColor(result.colorValue)) {
      AppNotice.error('该颜色已在色标库中');
      return;
    }
    await _runMutation(() => _settings.addCustomHostColor(result.colorValue));
  }

  Future<void> _editCustomColor(int oldColor) async {
    final hosts = _hosts;
    final affectedCount = hosts == null
        ? 0
        : hosts.hosts
              .where(
                (h) =>
                    h.colorValue != null &&
                    normalizeOpaqueArgb(h.colorValue!) == oldColor,
              )
              .length;
    final result = await showHostColorPickerDialog(
      context,
      initialColor: oldColor,
      title: '编辑自定义色标',
      affectedHostsCount: affectedCount,
      initialSyncExistingHosts: true,
    );
    if (result == null || result.colorValue == oldColor || !mounted) return;
    await _runMutation(() async {
      await _settings.updateCustomHostColor(oldColor, result.colorValue);
      if (result.syncExistingHosts && hosts != null) {
        await hosts.replaceColorAcrossHosts(oldColor, result.colorValue);
      }
    });
  }

  Future<void> _confirmDeleteCustomColor(int colorValue) async {
    final catalog = _settings.hostLabelCatalog.value;
    final tagRefs = catalog.tags
        .where((tag) => tag.colorValue == colorValue)
        .length;
    final hosts = _hosts;
    final hostRefs = hosts == null
        ? 0
        : hosts.hosts
              .where(
                (h) =>
                    h.colorValue != null &&
                    normalizeOpaqueArgb(h.colorValue!) == colorValue,
              )
              .length;

    final outcome = await AppNavigation.dialog<({bool clearHostColors})>(
      _DeleteCustomColorDialog(
        colorValue: colorValue,
        tagRefs: tagRefs,
        hostRefs: hostRefs,
      ),
    );
    if (outcome == null || !mounted) return;
    await _runMutation(() async {
      await _settings.removeCustomHostColor(colorValue);
      if (_newTagTintColor == colorValue && mounted) {
        setState(() => _newTagTintColor = null);
      }
      if (outcome.clearHostColors && hosts != null) {
        await hosts.replaceColorAcrossHosts(colorValue, null);
      }
    });
  }

  Future<void> _addTag() async {
    final name = normalizeHostTagName(_newTagController.text);
    if (name.isEmpty) {
      AppNotice.error('请输入标签名称');
      return;
    }
    final tint = _newTagTintColor;
    await _runMutation(() async {
      await _settings.setHostTagColor(name, tint);
      if (mounted) {
        _newTagController.clear();
        setState(() => _newTagTintColor = null);
      }
    });
  }

  Future<void> _pickTagTint({
    required String tag,
    required int? currentTint,
    required List<int> palette,
  }) async {
    final picked = await AppNavigation.dialog<({int? colorValue})>(
      _TagTintPickerDialog(
        tagName: tag,
        currentTint: currentTint,
        palette: palette,
      ),
    );
    if (picked == null || !mounted) return;
    await _runMutation(() => _settings.setHostTagColor(tag, picked.colorValue));
  }

  Future<void> _pickNewTagTint(List<int> palette) async {
    final picked = await AppNavigation.dialog<({int? colorValue})>(
      _TagTintPickerDialog(
        tagName: normalizeHostTagName(_newTagController.text).isEmpty
            ? '新标签'.tr
            : normalizeHostTagName(_newTagController.text),
        currentTint: _newTagTintColor,
        palette: palette,
      ),
    );
    if (picked == null || !mounted) return;
    setState(() => _newTagTintColor = picked.colorValue);
  }

  Future<void> _renameTag({
    required String oldTag,
    required List<String> allTags,
    required int hostCount,
  }) async {
    final nextName = await AppNavigation.dialog<String>(
      _RenameTagDialog(
        oldTag: oldTag,
        existingTags: allTags,
        hostCount: hostCount,
      ),
    );
    if (nextName == null || nextName == oldTag || !mounted) return;
    await _runMutation(() async {
      await _settings.renameHostTagInCatalog(oldTag, nextName);
      if (_hosts case final hosts?) {
        await hosts.renameTagAcrossHosts(oldTag, nextName);
      }
    });
  }

  Future<void> _deleteTag({required String tag, required int hostCount}) async {
    final confirmed = await AppNavigation.dialog<bool>(
      AppDialog(
        title: Text('删除标签'.tr),
        content: Text(
          hostCount > 0
              ? '将从标签库及 @count 台服务中移除「@tag」，此操作不影响服务连接配置。'.trParams({
                  'count': '$hostCount',
                  'tag': tag,
                })
              : '确定从标签库移除「@tag」吗？'.trParams({'tag': tag}),
        ),
        actions: [
          shadcn.OutlineButton(
            onPressed: () => AppNavigation.closeDialog<bool>(result: false),
            child: Text('取消'.tr),
          ),
          shadcn.DestructiveButton(
            key: const ValueKey('settings-tag-delete-confirm'),
            onPressed: () => AppNavigation.closeDialog<bool>(result: true),
            child: Text('删除'.tr),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    await _runMutation(() async {
      await _settings.removeHostTagFromCatalog(tag);
      if (_hosts case final hosts?) {
        await hosts.removeTagAcrossHosts(tag);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final muted = colors.mutedForeground;
    return SettingsSectionCard(
      key: const ValueKey('settings-host-labels-section'),
      title: '标签与色标',
      child: Obx(() {
        final catalog = _settings.hostLabelCatalog.value;
        final hosts = _hosts;
        final tagCounts = hosts?.tagUsageCounts() ?? const <String, int>{};
        final allTags = hosts == null
            ? [for (final t in catalog.tags) t.name]
            : hosts.knownTags(catalog);
        final palette = catalog.allColors;

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '色标库'.tr,
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 4),
            Text(
              '色标仅用于标记服务图标颜色，也可供下方标签选用淡色；标签淡色不会影响服务图标颜色。'.tr,
              style: TextStyle(fontSize: 12, color: muted),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                for (final argb in defaultHostColorValues)
                  _PresetSwatchChip(
                    argb: argb,
                    label: (AppTheme.hostColorPresets[argb] ?? '').tr,
                  ),
                for (final argb in catalog.customColors)
                  _CustomSwatchChip(
                    key: ValueKey(
                      'settings-custom-color-${argb.toRadixString(16)}',
                    ),
                    argb: argb,
                    enabled: !_busy,
                    onEdit: () => unawaited(_editCustomColor(argb)),
                    onDelete: () => unawaited(_confirmDeleteCustomColor(argb)),
                  ),
                _AddColorSwatchChip(
                  key: const ValueKey('settings-add-custom-color'),
                  enabled: !_busy,
                  onTap: () => unawaited(_addCustomColor()),
                ),
              ],
            ),
            Container(
              height: 1,
              margin: const EdgeInsets.symmetric(vertical: 18),
              color: AppTheme.border(context),
            ),
            Text(
              '标签库'.tr,
              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 4),
            Text(
              '可在此预先维护常用标签，并从上方色标库为单个标签分配淡色胶囊样式。'.tr,
              style: TextStyle(fontSize: 12, color: muted),
            ),
            const SizedBox(height: 12),
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: AppTextFormField(
                    key: const ValueKey('settings-new-tag-input'),
                    controller: _newTagController,
                    enabled: !_busy,
                    decoration: AppInputDecoration(
                      hintText: '输入新标签名称，如 prod、gpu'.tr,
                    ),
                    onFieldSubmitted: (_) => unawaited(_addTag()),
                  ),
                ),
                const SizedBox(width: 8),
                shadcn.Tooltip(
                  tooltip: (_) =>
                      shadcn.TooltipContainer(child: Text('为新标签选择淡色'.tr)),
                  child: GestureDetector(
                    key: const ValueKey('settings-new-tag-tint-button'),
                    behavior: HitTestBehavior.opaque,
                    onTap: _busy
                        ? null
                        : () => unawaited(_pickNewTagTint(palette)),
                    child: Container(
                      width: 32,
                      height: 32,
                      decoration: BoxDecoration(
                        color: AppTheme.surface(context),
                        border: Border.all(color: AppTheme.border(context)),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Center(
                        child: _newTagTintColor == null
                            ? AppIcon(AppIcons.palette, size: 15, color: muted)
                            : DecoratedBox(
                                decoration: BoxDecoration(
                                  color: Color(_newTagTintColor!),
                                  shape: BoxShape.circle,
                                ),
                                child: const SizedBox.square(dimension: 14),
                              ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                shadcn.OutlineButton(
                  key: const ValueKey('settings-add-tag-button'),
                  onPressed: _busy ? null : () => unawaited(_addTag()),
                  leading: const AppIcon(AppIcons.plus, size: 14),
                  child: Text('添加'.tr),
                ),
              ],
            ),
            const SizedBox(height: 12),
            if (allTags.isEmpty)
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 16,
                ),
                decoration: BoxDecoration(
                  color: AppTheme.surface(context),
                  border: Border.all(color: AppTheme.border(context)),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  '暂无标签。可在上方添加常用标签，或在编辑服务时直接录入。'.tr,
                  style: TextStyle(fontSize: 12, color: muted),
                ),
              )
            else
              Container(
                decoration: BoxDecoration(
                  color: AppTheme.surface(context),
                  border: Border.all(color: AppTheme.border(context)),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (var i = 0; i < allTags.length; i++) ...[
                      if (i > 0)
                        Container(height: 1, color: AppTheme.border(context)),
                      _TagCatalogRow(
                        tag: allTags[i],
                        tintColor: catalog.tagColorOf(allTags[i]),
                        hostCount: tagCounts[allTags[i]] ?? 0,
                        enabled: !_busy,
                        onPickTint: () => unawaited(
                          _pickTagTint(
                            tag: allTags[i],
                            currentTint: catalog.tagColorOf(allTags[i]),
                            palette: palette,
                          ),
                        ),
                        onRename: () => unawaited(
                          _renameTag(
                            oldTag: allTags[i],
                            allTags: allTags,
                            hostCount: tagCounts[allTags[i]] ?? 0,
                          ),
                        ),
                        onDelete: () => unawaited(
                          _deleteTag(
                            tag: allTags[i],
                            hostCount: tagCounts[allTags[i]] ?? 0,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
          ],
        );
      }),
    );
  }
}

class _PresetSwatchChip extends StatelessWidget {
  const _PresetSwatchChip({required this.argb, required this.label});

  final int argb;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 28,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: AppTheme.surface(context),
        border: Border.all(color: AppTheme.border(context)),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          DecoratedBox(
            decoration: BoxDecoration(
              color: Color(argb),
              shape: BoxShape.circle,
            ),
            child: const SizedBox.square(dimension: 11),
          ),
          const SizedBox(width: 6),
          Text(label, style: const TextStyle(fontSize: 12)),
        ],
      ),
    );
  }
}

class _AddColorSwatchChip extends StatelessWidget {
  const _AddColorSwatchChip({
    required this.enabled,
    required this.onTap,
    super.key,
  });

  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final label = '添加颜色'.tr;
    return Semantics(
      button: true,
      enabled: enabled,
      label: label,
      child: Opacity(
        opacity: enabled ? 1 : 0.45,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: AppTheme.surface(context),
            borderRadius: BorderRadius.circular(6),
          ),
          child: AppSurfaceAction(
            onTap: enabled ? onTap : null,
            borderRadius: BorderRadius.circular(6),
            child: Container(
              height: 28,
              padding: const EdgeInsets.symmetric(horizontal: 10),
              decoration: BoxDecoration(
                border: Border.all(color: AppTheme.border(context)),
                borderRadius: BorderRadius.circular(6),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  AppIcon(AppIcons.palette, size: 12, color: colors.foreground),
                  const SizedBox(width: 6),
                  Text(label, style: const TextStyle(fontSize: 12)),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CustomSwatchChip extends StatelessWidget {
  const _CustomSwatchChip({
    required this.argb,
    required this.enabled,
    required this.onEdit,
    required this.onDelete,
    super.key,
  });

  final int argb;
  final bool enabled;
  final VoidCallback onEdit;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final hex = formatHexColor(argb);
    return Container(
      height: 28,
      padding: const EdgeInsets.only(left: 10, right: 4),
      decoration: BoxDecoration(
        color: AppTheme.surface(context),
        border: Border.all(color: AppTheme.border(context)),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: enabled ? onEdit : null,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: Color(argb),
                    shape: BoxShape.circle,
                  ),
                  child: const SizedBox.square(dimension: 11),
                ),
                const SizedBox(width: 6),
                Text(
                  hex,
                  style: const TextStyle(
                    fontFamily: 'Cascadia Mono',
                    fontSize: 11,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 2),
          AppIconButton.text(
            key: ValueKey('settings-delete-color-${argb.toRadixString(16)}'),
            semanticLabel: '删除色标'.tr,
            tooltip: '删除色标'.tr,
            density: shadcn.ButtonDensity.compact,
            onPressed: enabled ? onDelete : null,
            icon: const AppIcon(AppIcons.x, size: 12),
          ),
        ],
      ),
    );
  }
}

class _TagCatalogRow extends StatelessWidget {
  const _TagCatalogRow({
    required this.tag,
    required this.tintColor,
    required this.hostCount,
    required this.enabled,
    required this.onPickTint,
    required this.onRename,
    required this.onDelete,
  });

  final String tag;
  final int? tintColor;
  final int hostCount;
  final bool enabled;
  final VoidCallback onPickTint;
  final VoidCallback onRename;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: Row(
        children: [
          Expanded(
            child: Align(
              alignment: Alignment.centerLeft,
              child: HostTagPill(label: tag, colorValue: tintColor),
            ),
          ),
          Text(
            '@count 台服务'.trParams({'count': '$hostCount'}),
            style: TextStyle(fontSize: 11, color: colors.mutedForeground),
          ),
          const SizedBox(width: 8),
          AppIconButton(
            key: ValueKey('settings-tag-color-$tag'),
            semanticLabel: '设置标签淡色'.tr,
            tooltip: '设置标签淡色'.tr,
            density: shadcn.ButtonDensity.compact,
            onPressed: enabled ? onPickTint : null,
            icon: tintColor == null
                ? AppIcon(
                    AppIcons.palette,
                    size: 14,
                    color: colors.mutedForeground,
                  )
                : Container(
                    width: 14,
                    height: 14,
                    decoration: BoxDecoration(
                      color: Color(tintColor!),
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: colors.foreground.withValues(alpha: 0.2),
                      ),
                    ),
                  ),
          ),
          AppIconButton(
            key: ValueKey('settings-tag-rename-$tag'),
            semanticLabel: '重命名标签'.tr,
            tooltip: '重命名'.tr,
            density: shadcn.ButtonDensity.compact,
            onPressed: enabled ? onRename : null,
            icon: const AppIcon(AppIcons.pencil, size: 14),
          ),
          AppIconButton(
            key: ValueKey('settings-tag-delete-$tag'),
            semanticLabel: '删除标签'.tr,
            tooltip: '删除'.tr,
            density: shadcn.ButtonDensity.compact,
            onPressed: enabled ? onDelete : null,
            icon: const AppIcon(AppIcons.trash2, size: 14),
          ),
        ],
      ),
    );
  }
}

class _TagTintPickerDialog extends StatefulWidget {
  const _TagTintPickerDialog({
    required this.tagName,
    required this.currentTint,
    required this.palette,
  });

  final String tagName;
  final int? currentTint;
  final List<int> palette;

  @override
  State<_TagTintPickerDialog> createState() => _TagTintPickerDialogState();
}

class _TagTintPickerDialogState extends State<_TagTintPickerDialog> {
  late int? _selected = widget.currentTint;

  @override
  Widget build(BuildContext context) {
    final muted = shadcn.Theme.of(context).colorScheme.mutedForeground;
    return AppDialog(
      title: Text('设置标签淡色'.tr),
      content: SizedBox(
        width: 340,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Text('胶囊预览'.tr, style: TextStyle(fontSize: 12, color: muted)),
                const SizedBox(width: 10),
                HostTagPill(label: widget.tagName, colorValue: _selected),
              ],
            ),
            const SizedBox(height: 14),
            HostColorSwatchPicker(
              selectedColor: _selected,
              paletteColors: widget.palette,
              allowCustomPicker: false,
              onSelected: (value) => setState(() => _selected = value),
            ),
            const SizedBox(height: 10),
            Text(
              '标签淡色仅用于渲染胶囊样式，不会影响服务图标颜色；如需新色值，请先在上方色标库添加。'.tr,
              style: TextStyle(fontSize: 11, color: muted),
            ),
          ],
        ),
      ),
      actions: [
        shadcn.OutlineButton(
          onPressed: () => AppNavigation.closeDialog<({int? colorValue})>(),
          child: Text('取消'.tr),
        ),
        shadcn.PrimaryButton(
          key: const ValueKey('settings-tag-tint-confirm'),
          onPressed: () => AppNavigation.closeDialog<({int? colorValue})>(
            result: (colorValue: _selected),
          ),
          child: Text('确定'.tr),
        ),
      ],
    );
  }
}

class _RenameTagDialog extends StatefulWidget {
  const _RenameTagDialog({
    required this.oldTag,
    required this.existingTags,
    required this.hostCount,
  });

  final String oldTag;
  final List<String> existingTags;
  final int hostCount;

  @override
  State<_RenameTagDialog> createState() => _RenameTagDialogState();
}

class _RenameTagDialogState extends State<_RenameTagDialog> {
  late final _controller = TextEditingController(text: widget.oldTag);
  final _formKey = GlobalKey<FormState>();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    if (!(_formKey.currentState?.validate() ?? false)) return;
    AppNavigation.closeDialog<String>(
      result: normalizeHostTagName(_controller.text),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    return AppDialog(
      title: Text('重命名标签'.tr),
      content: SizedBox(
        width: 340,
        child: Form(
          key: _formKey,
          child: ValueListenableBuilder<TextEditingValue>(
            valueListenable: _controller,
            builder: (context, value, _) {
              final next = normalizeHostTagName(value.text);
              final willMerge =
                  next.isNotEmpty &&
                  next != widget.oldTag &&
                  widget.existingTags.contains(next);
              return Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  AppTextFormField(
                    key: const ValueKey('settings-tag-rename-input'),
                    controller: _controller,
                    autofocus: true,
                    decoration: AppInputDecoration(labelText: '标签名称'.tr),
                    validator: (raw) => normalizeHostTagName(raw ?? '').isEmpty
                        ? '请输入标签名称'.tr
                        : null,
                    onFieldSubmitted: (_) => _submit(),
                  ),
                  const SizedBox(height: 8),
                  if (willMerge)
                    Text(
                      '标签「@tag」已存在，确认后将自动合并并去重。'.trParams({'tag': next}),
                      style: TextStyle(fontSize: 12, color: colors.primary),
                    )
                  else if (widget.hostCount > 0)
                    Text(
                      '将同步更新 @count 台服务上的该标签。'.trParams({
                        'count': '${widget.hostCount}',
                      }),
                      style: TextStyle(
                        fontSize: 12,
                        color: colors.mutedForeground,
                      ),
                    ),
                ],
              );
            },
          ),
        ),
      ),
      actions: [
        shadcn.OutlineButton(
          onPressed: () => AppNavigation.closeDialog<String>(),
          child: Text('取消'.tr),
        ),
        shadcn.PrimaryButton(
          key: const ValueKey('settings-tag-rename-confirm'),
          onPressed: _submit,
          child: Text('确定'.tr),
        ),
      ],
    );
  }
}

class _DeleteCustomColorDialog extends StatefulWidget {
  const _DeleteCustomColorDialog({
    required this.colorValue,
    required this.tagRefs,
    required this.hostRefs,
  });

  final int colorValue;
  final int tagRefs;
  final int hostRefs;

  @override
  State<_DeleteCustomColorDialog> createState() =>
      _DeleteCustomColorDialogState();
}

class _DeleteCustomColorDialogState extends State<_DeleteCustomColorDialog> {
  bool _clearHostColors = false;

  @override
  Widget build(BuildContext context) {
    final hex = formatHexColor(widget.colorValue);
    return AppDialog(
      title: Text('删除自定义色标'.tr),
      content: SizedBox(
        width: 340,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: Color(widget.colorValue),
                    shape: BoxShape.circle,
                  ),
                  child: const SizedBox.square(dimension: 14),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text('确定从色标库移除 @hex 吗？'.trParams({'hex': hex})),
                ),
              ],
            ),
            if (widget.tagRefs > 0) ...[
              const SizedBox(height: 8),
              Text(
                '当前有 @count 个标签引用此淡色，移除后将自动恢复默认中性灰。'.trParams({
                  'count': '${widget.tagRefs}',
                }),
                style: TextStyle(
                  fontSize: 12,
                  color: shadcn.Theme.of(context).colorScheme.mutedForeground,
                ),
              ),
            ],
            if (widget.hostRefs > 0) ...[
              const SizedBox(height: 12),
              shadcn.Checkbox(
                key: const ValueKey('settings-delete-color-clear-hosts'),
                state: _clearHostColors
                    ? shadcn.CheckboxState.checked
                    : shadcn.CheckboxState.unchecked,
                onChanged: (state) => setState(
                  () =>
                      _clearHostColors = state == shadcn.CheckboxState.checked,
                ),
                trailing: Flexible(
                  child: Text(
                    '同步清除 @count 台服务的图标色标（不勾选则保留现有服务图标颜色）'.trParams({
                      'count': '${widget.hostRefs}',
                    }),
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
      actions: [
        shadcn.OutlineButton(
          onPressed: () =>
              AppNavigation.closeDialog<({bool clearHostColors})>(),
          child: Text('取消'.tr),
        ),
        shadcn.DestructiveButton(
          key: const ValueKey('settings-delete-color-confirm'),
          onPressed: () => AppNavigation.closeDialog<({bool clearHostColors})>(
            result: (clearHostColors: _clearHostColors),
          ),
          child: Text('删除'.tr),
        ),
      ],
    );
  }
}
