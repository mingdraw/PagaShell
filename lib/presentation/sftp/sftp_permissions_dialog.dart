import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../components/app_dialog.dart';
import '../components/app_text_form_field.dart';
import '../navigation/app_navigation.dart';

class SftpPermissionsDialog extends StatefulWidget {
  const SftpPermissionsDialog({
    required this.path,
    required this.mode,
    super.key,
  });

  final String path;
  final int mode;

  @override
  State<SftpPermissionsDialog> createState() => _SftpPermissionsState();
}

class _SftpPermissionsState extends State<SftpPermissionsDialog> {
  late final _text = TextEditingController(text: _octal(widget.mode));
  int? get _mode {
    final input = _text.text.trim();
    return RegExp(r'^[0-7]{3,4}$').hasMatch(input)
        ? int.tryParse(input, radix: 8)
        : null;
  }

  static String _octal(int mode) => mode.toRadixString(8).padLeft(4, '0');

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _toggle(int flag, bool selected) {
    final mode = _mode;
    if (mode == null) return;
    setState(() => _text.text = _octal(selected ? mode | flag : mode & ~flag));
  }

  void _submit() {
    if (_mode case final mode?) AppNavigation.closeDialog(result: mode);
  }

  @override
  Widget build(BuildContext context) => AppDialog(
    title: Text('权限设置'.tr),
    maxWidth: 420,
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 10,
      children: [
        Text(widget.path, maxLines: 2, overflow: TextOverflow.ellipsis),
        Text('只修改当前文件或目录的权限，不影响目录内容。'.tr),
        AppTextFormField(
          key: const ValueKey('sftp-mode-input'),
          controller: _text,
          smartPunctuation: false,
          decoration: AppInputDecoration(labelText: '八进制权限（如 0644）'.tr),
          onChanged: (_) => setState(() {}),
          onFieldSubmitted: (_) => _submit(),
        ),
        if (_mode == null)
          Text(
            '请输入 3 到 4 位八进制数字（0–7）'.tr,
            style: TextStyle(
              color: shadcn.Theme.of(context).colorScheme.destructive,
            ),
          ),
        for (final (label, shift) in const [
          ('所有者', 6),
          ('所属组', 3),
          ('其他用户', 0),
        ])
          Row(
            children: [
              Expanded(child: Text(label.tr)),
              for (final (bit, short, description) in const [
                (4, 'r', '读取权限'),
                (2, 'w', '写入权限'),
                (1, 'x', '执行权限'),
              ])
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: Semantics(
                    label: '${label.tr} · ${description.tr}',
                    child: shadcn.Checkbox(
                      key: ValueKey('sftp-permission-$shift-$short'),
                      state: ((_mode ?? 0) & (bit << shift)) != 0
                          ? shadcn.CheckboxState.checked
                          : shadcn.CheckboxState.unchecked,
                      onChanged: _mode == null
                          ? null
                          : (value) => _toggle(
                              bit << shift,
                              value == shadcn.CheckboxState.checked,
                            ),
                      trailing: Text(short),
                    ),
                  ),
                ),
            ],
          ),
      ],
    ),
    actions: [
      shadcn.OutlineButton(
        onPressed: () => AppNavigation.closeDialog<int>(),
        child: Text('取消'.tr),
      ),
      shadcn.PrimaryButton(
        key: const ValueKey('sftp-save-mode'),
        onPressed: _mode == null ? null : _submit,
        child: Text('保存'.tr),
      ),
    ],
  );
}
