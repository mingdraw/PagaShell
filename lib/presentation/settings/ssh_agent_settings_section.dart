import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/settings/settings_controller.dart';
import '../components/app_text_form_field.dart';
import '../navigation/app_notice.dart';
import 'settings_page_layout.dart';

class SshAgentSettingsSection extends StatefulWidget {
  const SshAgentSettingsSection({required this.settings, super.key});

  final SettingsController settings;

  @override
  State<SshAgentSettingsSection> createState() =>
      _SshAgentSettingsSectionState();
}

class _SshAgentSettingsSectionState extends State<SshAgentSettingsSection> {
  final _endpoint = TextEditingController();
  final _form = GlobalKey<FormState>();
  bool _loading = true;
  bool _saving = false;
  bool _loadFailed = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _endpoint.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final value = await widget.settings.readSshAgentEndpoint();
      if (!mounted) return;
      _endpoint.text = value ?? '';
      setState(() => _loadFailed = false);
    } on Object {
      if (mounted) setState(() => _loadFailed = true);
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _save() async {
    if (_loading || _loadFailed || _saving || !_form.currentState!.validate()) {
      return;
    }
    setState(() => _saving = true);
    try {
      await widget.settings.saveSshAgentEndpoint(_endpoint.text);
      if (mounted) AppNotice.success('SSH Agent 设置已保存');
    } on Object {
      if (mounted) AppNotice.error('SSH Agent 设置保存失败，请重试');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final windows = defaultTargetPlatform == TargetPlatform.windows;
    final colors = shadcn.Theme.of(context).colorScheme;
    return SettingsSectionCard(
      title: 'SSH Agent',
      child: Form(
        key: _form,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 10,
          children: [
            Text(
              (windows
                      ? '留空自动查找 Windows OpenSSH 或 Pageant，也可填写 Pageant 或本机命名管道。'
                      : '留空使用 SSH_AUTH_SOCK，也可填写本机套接字路径，例如 1Password 的 Agent 套接字。')
                  .tr,
              style: TextStyle(fontSize: 12, color: colors.mutedForeground),
            ),
            AppTextFormField(
              key: const ValueKey('settings-ssh-agent-endpoint'),
              controller: _endpoint,
              enabled: !_loading && !_loadFailed && !_saving,
              enableSuggestions: false,
              autocorrect: false,
              decoration: AppInputDecoration(labelText: 'SSH Agent 端点'.tr),
              validator: (value) {
                final endpoint = value?.trim() ?? '';
                if (endpoint.isEmpty) return null;
                if (!windows) {
                  return endpoint.startsWith('/') || endpoint.startsWith('~/')
                      ? null
                      : 'SSH Agent 套接字必须是本机绝对路径'.tr;
                }
                final lower = endpoint.toLowerCase();
                return lower == 'pageant' ||
                        (lower.startsWith(r'\\.\pipe\') && lower.length > 9)
                    ? null
                    : 'SSH Agent 端点必须是本机 Windows 命名管道'.tr;
              },
            ),
            if (_loadFailed)
              Text(
                '无法读取 SSH Agent 设置'.tr,
                style: TextStyle(color: colors.destructive),
              ),
            shadcn.OutlineButton(
              size: shadcn.ButtonSize.small,
              onPressed: _loading || _saving
                  ? null
                  : _loadFailed
                  ? () {
                      setState(() => _loading = true);
                      unawaited(_load());
                    }
                  : () => unawaited(_save()),
              child: Text(
                (_loadFailed
                        ? '重试'
                        : _saving
                        ? '保存中…'
                        : '保存 SSH Agent 设置')
                    .tr,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
