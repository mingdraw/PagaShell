import 'package:flutter/widgets.dart';
import 'package:get/get.dart';

import '../../application/settings/settings_controller.dart';
import '../components/app_select_field.dart';
import '../components/quick_command_fields.dart';
import '../navigation/app_navigation.dart';
import '../navigation/app_notice.dart';

/// 将命令历史条目保存为自定义常用指令的弹框。
class const SaveHistoryQuickCommandDialog({
  required final String initialCommand,
  super.key,
}) extends StatefulWidget {
  @override
  State<SaveHistoryQuickCommandDialog> createState() =>
      _SaveHistoryQuickCommandDialogState();
}

class _SaveHistoryQuickCommandDialogState
    extends State<SaveHistoryQuickCommandDialog> {
  static const _newGroupValue = '__new_group__';

  final _form = GlobalKey<FormState>();
  late final _command = TextEditingController(text: widget.initialCommand);
  final _summary = TextEditingController();
  late final _groupTitle = TextEditingController(text: '常用历史'.tr);
  String? _selectedGroupId;
  bool _saving = false;

  SettingsController get _settings => Get.find<SettingsController>();

  @override
  void initState() {
    super.initState();
    final groups = _settings.customQuickCommandGroups;
    _selectedGroupId = groups.isNotEmpty ? groups.first.id : _newGroupValue;
  }

  @override
  void dispose() {
    _command.dispose();
    _summary.dispose();
    _groupTitle.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_saving || !(_form.currentState?.validate() ?? false)) return;
    setState(() => _saving = true);
    try {
      final groups = _settings.customQuickCommandGroups;
      final creatingGroup =
          groups.isEmpty || _selectedGroupId == _newGroupValue;
      final groupId = creatingGroup
          ? (await _settings.addQuickCommandGroup(_groupTitle.text)).id
          : _selectedGroupId!;
      await _settings.addQuickCommand(
        groupId,
        command: _command.text,
        summary: _summary.text,
      );
      if (!mounted) return;
      AppNavigation.closeDialog<void>();
      AppNotice.success('已添加到常用指令');
    } on QuickCommandsException catch (e) {
      if (mounted) AppNotice.error(e.message);
    } on Object {
      if (mounted) AppNotice.error('保存失败，请重试');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final groups = _settings.customQuickCommandGroups.toList(growable: false);
    final creatingGroup = groups.isEmpty || _selectedGroupId == _newGroupValue;
    return quickCommandDialog<void>(
      title: '添加到常用指令'.tr,
      form: _form,
      command: _command,
      summary: _summary,
      onSave: _submit,
      saving: _saving,
      groupFields: [
        if (groups.isNotEmpty) ...[
          AppSelectField<String>(
            key: const ValueKey('history-save-group-select'),
            label: '目标分组'.tr,
            initialValue: _selectedGroupId,
            items: [
              for (final group in groups)
                AppSelectOption<String>(
                  value: group.id,
                  child: Text(group.title),
                ),
              AppSelectOption<String>(
                value: _newGroupValue,
                child: Text('新建分组…'.tr),
              ),
            ],
            onChanged: _saving
                ? null
                : (value) {
                    if (value == null) return;
                    setState(() {
                      _selectedGroupId = value;
                      if (value == _newGroupValue &&
                          _groupTitle.text.trim().isEmpty) {
                        _groupTitle.text = '常用历史'.tr;
                      }
                    });
                  },
          ),
          if (creatingGroup) const SizedBox(height: 14),
        ],
        if (creatingGroup) ...[
          quickCommandGroupField(
            key: const ValueKey('history-save-group-name-input'),
            controller: _groupTitle,
            enabled: !_saving,
            existingTitles: groups.map((group) => group.title),
          ),
          const SizedBox(height: 14),
        ],
      ],
    );
  }
}
