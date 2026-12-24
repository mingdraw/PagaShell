import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../domain/entities/host_label_catalog.dart';
import '../components/app_dialog.dart';
import '../components/app_icon.dart';
import '../navigation/app_navigation.dart';
import '../theme/app_theme.dart';

/// 弹出 `shadcn.ColorPicker` 选择任意不透明颜色；可选「同时保存到色标库」并支持更新宿主台数提示。
Future<({int colorValue, bool saveToCatalog, bool syncExistingHosts})?>
showHostColorPickerDialog(
  BuildContext context, {
  required int initialColor,
  String? title,
  bool showSaveToCatalogOption = false,
  bool initialSaveToCatalog = true,
  int affectedHostsCount = 0,
  bool initialSyncExistingHosts = true,
}) {
  return AppNavigation.dialog<
    ({int colorValue, bool saveToCatalog, bool syncExistingHosts})
  >(
    _HostColorPickerDialog(
      initialColor: normalizeOpaqueArgb(initialColor),
      title: title,
      showSaveToCatalogOption: showSaveToCatalogOption,
      initialSaveToCatalog: initialSaveToCatalog,
      affectedHostsCount: affectedHostsCount,
      initialSyncExistingHosts: initialSyncExistingHosts,
    ),
  );
}

class _HostColorPickerDialog extends StatefulWidget {
  const _HostColorPickerDialog({
    required this.initialColor,
    required this.showSaveToCatalogOption,
    required this.initialSaveToCatalog,
    required this.affectedHostsCount,
    required this.initialSyncExistingHosts,
    this.title,
  });

  final int initialColor;
  final String? title;
  final bool showSaveToCatalogOption;
  final bool initialSaveToCatalog;
  final int affectedHostsCount;
  final bool initialSyncExistingHosts;

  @override
  State<_HostColorPickerDialog> createState() => _HostColorPickerDialogState();
}

class _HostColorPickerDialogState extends State<_HostColorPickerDialog> {
  late shadcn.ColorDerivative _value = shadcn.ColorDerivative.fromColor(
    Color(widget.initialColor),
  );
  late bool _saveToCatalog = widget.initialSaveToCatalog;
  late bool _syncExistingHosts = widget.initialSyncExistingHosts;

  int get _selectedArgb => normalizeOpaqueArgb(_value.toColor().toARGB32());

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final argb = _selectedArgb;
    return AppDialog(
      scrollable: true,
      title: Text((widget.title ?? '选择自定义色标').tr),
      content: SizedBox(
        width: 300,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            shadcn.ColorPicker(
              value: _value,
              showAlpha: false,
              showHistoryButton: false,
              enableEyeDropper: false,
              initialMode: shadcn.ColorPickerMode.hex,
              onChanging: (next) => setState(() => _value = next),
              onChanged: (next) => setState(() => _value = next),
            ),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              decoration: BoxDecoration(
                color: AppTheme.surface(context),
                border: Border.all(color: AppTheme.border(context)),
                borderRadius: BorderRadius.circular(8),
              ),
              child: Row(
                children: [
                  Container(
                    width: 18,
                    height: 18,
                    decoration: BoxDecoration(
                      color: Color(argb),
                      shape: BoxShape.circle,
                      border: Border.all(
                        color: colors.foreground.withValues(alpha: 0.2),
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      formatHexColor(argb),
                      key: const ValueKey('host-color-picker-hex-preview'),
                      style: const TextStyle(
                        fontFamily: 'Cascadia Mono',
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            if (widget.showSaveToCatalogOption) ...[
              const SizedBox(height: 10),
              shadcn.Checkbox(
                state: _saveToCatalog
                    ? shadcn.CheckboxState.checked
                    : shadcn.CheckboxState.unchecked,
                onChanged: (state) => setState(
                  () => _saveToCatalog = state == shadcn.CheckboxState.checked,
                ),
                trailing: Text(
                  '同时保存到色标库'.tr,
                  style: const TextStyle(fontSize: 12),
                ),
              ),
            ],
            if (widget.affectedHostsCount > 0) ...[
              const SizedBox(height: 10),
              shadcn.Checkbox(
                state: _syncExistingHosts
                    ? shadcn.CheckboxState.checked
                    : shadcn.CheckboxState.unchecked,
                onChanged: (state) => setState(
                  () => _syncExistingHosts =
                      state == shadcn.CheckboxState.checked,
                ),
                trailing: Flexible(
                  child: Text(
                    '同步更新 @count 台使用该色标的服务'.trParams({
                      'count': '${widget.affectedHostsCount}',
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
          onPressed: () => AppNavigation.closeDialog<void>(),
          child: Text('取消'.tr),
        ),
        shadcn.PrimaryButton(
          key: const ValueKey('host-color-picker-confirm'),
          onPressed: () =>
              AppNavigation.closeDialog<
                ({int colorValue, bool saveToCatalog, bool syncExistingHosts})
              >(
                result: (
                  colorValue: argb,
                  saveToCatalog: _saveToCatalog,
                  syncExistingHosts: _syncExistingHosts,
                ),
              ),
          child: Text('确定'.tr),
        ),
      ],
    );
  }
}

/// 横向圆点色标选择器。
///
/// 当 [allowCustomPicker] 为 true（如服务色标编辑与右键快改）时，末尾显示调色盘按钮
/// 以通过 `ColorPicker` 选择任意自定义颜色；当为 false（如通用设置中为单个标签选淡色）
/// 时，严格限定仅从「无色」与当前色标库中选择。
class HostColorSwatchPicker extends StatelessWidget {
  const HostColorSwatchPicker({
    required this.selectedColor,
    required this.paletteColors,
    required this.onSelected,
    this.label,
    this.enabled = true,
    this.allowCustomPicker = false,
    this.onSaveCustomColor,
    super.key,
  });

  final int? selectedColor;
  final List<int> paletteColors;
  final ValueChanged<int?> onSelected;
  final String? label;
  final bool enabled;
  final bool allowCustomPicker;
  final Future<void> Function(int colorValue)? onSaveCustomColor;

  String _tooltipForColor(int argb) {
    final preset = AppTheme.hostColorPresets[argb];
    if (preset != null) return preset.tr;
    return formatHexColor(argb);
  }

  Future<void> _openPicker(BuildContext context) async {
    final result = await showHostColorPickerDialog(
      context,
      initialColor: selectedColor ?? defaultHostColorValues.first,
      showSaveToCatalogOption: onSaveCustomColor != null,
      initialSaveToCatalog: true,
    );
    if (result == null) return;
    if (result.saveToCatalog && onSaveCustomColor != null) {
      await onSaveCustomColor!(result.colorValue);
    }
    onSelected(result.colorValue);
  }

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final normalizedSelected = selectedColor == null
        ? null
        : normalizeOpaqueArgb(selectedColor!);
    final displayColors = <int>[
      for (final c in paletteColors) normalizeOpaqueArgb(c),
    ];
    final deduplicated = <int>[];
    final seen = <int>{};
    for (final c in displayColors) {
      if (seen.add(c)) deduplicated.add(c);
    }
    if (normalizedSelected != null && seen.add(normalizedSelected)) {
      deduplicated.add(normalizedSelected);
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (label != null) ...[
          Text(
            label!,
            style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
          ),
          const SizedBox(height: 8),
        ],
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            _SwatchCircle(
              key: const ValueKey('host-color-swatch-none'),
              tooltip: '无色标'.tr,
              selected: normalizedSelected == null,
              enabled: enabled,
              fillColor: null,
              onTap: () => onSelected(null),
            ),
            for (final argb in deduplicated)
              _SwatchCircle(
                key: ValueKey('host-color-swatch-${argb.toRadixString(16)}'),
                tooltip: _tooltipForColor(argb),
                selected: normalizedSelected == argb,
                enabled: enabled,
                fillColor: Color(argb),
                onTap: () => onSelected(argb),
              ),
            if (allowCustomPicker)
              shadcn.Tooltip(
                tooltip: (context) =>
                    AppTheme.tooltip(context, child: Text('自定义颜色'.tr)),
                child: GestureDetector(
                  key: const ValueKey('host-color-picker-open'),
                  behavior: HitTestBehavior.opaque,
                  onTap: enabled ? () => _openPicker(context) : null,
                  child: MouseRegion(
                    cursor: enabled
                        ? SystemMouseCursors.click
                        : SystemMouseCursors.basic,
                    child: Container(
                      width: 24,
                      height: 24,
                      decoration: BoxDecoration(
                        color: AppTheme.surface(context),
                        shape: BoxShape.circle,
                        border: Border.all(color: AppTheme.border(context)),
                      ),
                      child: Center(
                        child: AppIcon(
                          AppIcons.palette,
                          size: 13,
                          color: enabled
                              ? colors.foreground
                              : colors.mutedForeground.withValues(alpha: 0.45),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),
      ],
    );
  }
}

class _SwatchCircle extends StatelessWidget {
  const _SwatchCircle({
    required this.tooltip,
    required this.selected,
    required this.enabled,
    required this.fillColor,
    required this.onTap,
    super.key,
  });

  final String tooltip;
  final bool selected;
  final bool enabled;
  final Color? fillColor;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final fill = fillColor;
    final contrastCheck = fill == null
        ? colors.foreground
        : fill.computeLuminance() > 0.55
        ? const Color(0xFF111827)
        : const Color(0xFFFFFFFF);
    return shadcn.Tooltip(
      tooltip: (context) => AppTheme.tooltip(context, child: Text(tooltip)),
      child: Semantics(
        button: true,
        selected: selected,
        label: tooltip,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: enabled ? onTap : null,
          child: MouseRegion(
            cursor: enabled
                ? SystemMouseCursors.click
                : SystemMouseCursors.basic,
            child: Opacity(
              opacity: enabled ? 1 : 0.45,
              child: Container(
                width: 24,
                height: 24,
                padding: const EdgeInsets.all(2),
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: selected
                        ? (fill ?? colors.primary)
                        : const Color(0x00000000),
                    width: 1.5,
                  ),
                ),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: fill ?? AppTheme.surface(context),
                    shape: BoxShape.circle,
                    border: fill == null
                        ? Border.all(color: AppTheme.border(context))
                        : null,
                  ),
                  child: Center(
                    child: selected
                        ? AppIcon(
                            AppIcons.check,
                            size: 11,
                            color: contrastCheck,
                          )
                        : fill == null
                        ? AppIcon(
                            AppIcons.minus,
                            size: 11,
                            color: colors.mutedForeground,
                          )
                        : null,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
