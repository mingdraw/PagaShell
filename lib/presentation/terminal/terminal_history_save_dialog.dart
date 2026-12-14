import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/settings/settings_controller.dart';
import '../../domain/terminal/quick_command.dart';
import '../components/app_dialog.dart';
import '../components/app_select_field.dart';
import '../components/app_text_form_field.dart';
import '../navigation/app_navigation.dart';
import '../navigation/app_notice.dart';

/// 将命令历史条目保存为自定义常用指令的弹框。
class SaveHistoryQuickCommandDialog extends StatefulWidget {
  const SaveHistoryQuickCommandDialog({
    required this.initialCommand,
    super.key,
  });

  final String initialCommand;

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
    return AppDialog(
      maxWidth: 460,
      title: Text('添加到常用指令'.tr),
      scrollable: true,
      content: Form(
        key: _form,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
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
              AppTextFormField(
                key: const ValueKey('history-save-group-name-input'),
                controller: _groupTitle,
                enabled: !_saving,
                decoration: AppInputDecoration(
                  labelText: '分组名称'.tr,
                  hintText: '例如：Kubernetes、项目发布'.tr,
                ),
                validator: (value) => QuickCommandCategory.validateTitle(
                  value,
                  existingTitles: groups.map((group) => group.title),
                )?.tr,
              ),
              const SizedBox(height: 14),
            ],
            AppTextFormField(
              key: const ValueKey('history-save-command-input'),
              controller: _command,
              enabled: !_saving,
              smartPunctuation: false,
              autocorrect: false,
              enableSuggestions: false,
              decoration: AppInputDecoration(
                labelText: '指令内容'.tr,
                hintText: '例如：kubectl get pods -A'.tr,
                helperText: '支持保留末尾空格，点击后将填入当前聚焦终端且不会自动执行'.tr,
              ),
              validator: (value) => QuickCommand.validateCommand(value)?.tr,
            ),
            const SizedBox(height: 14),
            AppTextFormField(
              key: const ValueKey('history-save-summary-input'),
              controller: _summary,
              autofocus: true,
              enabled: !_saving,
              decoration: AppInputDecoration(
                labelText: '用途说明'.tr,
                hintText: '悬停时显示的功能介绍（选填）'.tr,
              ),
              validator: (value) => QuickCommand.validateSummary(value)?.tr,
              onFieldSubmitted: (_) => _submit(),
            ),
          ],
        ),
      ),
      actions: [
        shadcn.OutlineButton(
          enabled: !_saving,
          onPressed: () => AppNavigation.closeDialog<void>(),
          child: Text('取消'.tr),
        ),
        shadcn.PrimaryButton(
          key: const ValueKey('history-save-confirm'),
          enabled: !_saving,
          onPressed: _submit,
          child: Text('保存'.tr),
        ),
      ],
    );
  }
}
