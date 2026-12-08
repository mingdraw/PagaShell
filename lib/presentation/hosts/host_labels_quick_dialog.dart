import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/hosts/host_controller.dart';
import '../../application/settings/settings_controller.dart';
import '../../domain/entities/host.dart';
import '../../domain/entities/host_label_catalog.dart';
import '../components/app_dialog.dart';
import '../navigation/app_navigation.dart';
import '../navigation/app_notice.dart';
import 'host_color_swatch_picker.dart';
import 'host_tag_combobox.dart';

/// 左侧栏服务右键快捷编辑「标签与色标」弹层：仅更新标签与色标，不触碰连接凭据。
Future<void> showHostLabelsQuickDialog(BuildContext context, Host host) =>
    AppNavigation.dialog<void>(_HostLabelsQuickDialog(host: host));

class _HostLabelsQuickDialog extends StatefulWidget {
  const _HostLabelsQuickDialog({required this.host});

  final Host host;

  @override
  State<_HostLabelsQuickDialog> createState() => _HostLabelsQuickDialogState();
}

class _HostLabelsQuickDialogState extends State<_HostLabelsQuickDialog> {
  late final shadcn.ChipEditingController<String> _tags =
      shadcn.ChipEditingController<String>()
        ..chips = [
          for (final raw in widget.host.tags)
            if (normalizeHostTagName(raw) case final tag when tag.isNotEmpty)
              tag,
        ];
  late int? _colorValue = widget.host.colorValue == null
      ? null
      : normalizeOpaqueArgb(widget.host.colorValue!);
  bool _saving = false;

  @override
  void dispose() {
    _tags.dispose();
    super.dispose();
  }

  List<String> get _confirmedTags => _tags
      .getSelectionSpans(
        TextSelection(baseOffset: 0, extentOffset: _tags.text.length),
      )
      .whereType<shadcn.ChipSpan<String>>()
      .map((span) => span.value)
      .toList(growable: false);

  Future<void> _save() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final tags = _confirmedTags;
      final hosts = Get.find<HostController>();
      await hosts.updateHostLabels(
        widget.host.id,
        tags: tags,
        colorValue: _colorValue,
        updateColor: true,
      );
      if (tags.isNotEmpty && Get.isRegistered<SettingsController>()) {
        await Get.find<SettingsController>()
            .ensureHostTagsRegistered(tags)
            .catchError((Object _) {});
      }
      if (mounted) AppNavigation.closeDialog<void>();
    } on Object {
      if (mounted) AppNotice.error('保存失败，请重试');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final hasSettings = Get.isRegistered<SettingsController>();
    final hasHosts = Get.isRegistered<HostController>();

    Widget buildBody(HostLabelCatalog catalog) {
      final hosts = hasHosts ? Get.find<HostController>() : null;
      final availableTags = hosts == null
          ? [for (final entry in catalog.tags) entry.name]
          : hosts.knownTags(catalog);
      final counts = hosts?.tagUsageCounts() ?? const <String, int>{};
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            '${widget.host.name} · ${widget.host.address}',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 12, color: colors.mutedForeground),
          ),
          const SizedBox(height: 14),
          HostColorSwatchPicker(
            key: const ValueKey('quick-host-color'),
            label: '色标'.tr,
            selectedColor: _colorValue,
            paletteColors: catalog.allColors,
            enabled: !_saving,
            allowCustomPicker: true,
            onSaveCustomColor: hasSettings
                ? (color) =>
                      Get.find<SettingsController>().addCustomHostColor(color)
                : null,
            onSelected: (value) => setState(() => _colorValue = value),
          ),
          const SizedBox(height: 14),
          HostTagCombobox(
            inputKey: const ValueKey('quick-host-tags'),
            label: '标签'.tr,
            controller: _tags,
            enabled: !_saving,
            availableTags: availableTags,
            tagCounts: counts,
            colorOfTag: catalog.tagColorOf,
          ),
        ],
      );
    }

    return PopScope<void>(
      canPop: !_saving,
      child: AppDialog(
        scrollable: true,
        title: Text('标签与色标'.tr),
        content: SizedBox(
          width: 380,
          child: hasSettings
              ? Obx(
                  () => buildBody(
                    Get.find<SettingsController>().hostLabelCatalog.value,
                  ),
                )
              : buildBody(const HostLabelCatalog.empty()),
        ),
        actions: [
          shadcn.OutlineButton(
            onPressed: _saving ? null : () => AppNavigation.closeDialog<void>(),
            child: Text('取消'.tr),
          ),
          shadcn.PrimaryButton(
            key: const ValueKey('quick-labels-save'),
            onPressed: _saving ? null : () => unawaited(_save()),
            child: Text(_saving ? '保存中…'.tr : '保存'.tr),
          ),
        ],
      ),
    );
  }
}
