import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../domain/ssh/ssh_agent.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../components/app_dialog.dart';
import '../components/app_icon.dart';
import '../components/app_list_row.dart';
import '../components/app_text_form_field.dart';
import '../navigation/app_navigation.dart';
import '../navigation/app_notice.dart';

/// An empty fingerprint lets the Agent try the keys it makes available.
class SshAgentKeyField extends StatefulWidget {
  const SshAgentKeyField({
    required this.controller,
    this.enabled = true,
    super.key,
  });

  final TextEditingController controller;
  final bool enabled;

  @override
  State<SshAgentKeyField> createState() => _SshAgentKeyFieldState();
}

class _SshAgentKeyFieldState extends State<SshAgentKeyField> {
  bool _loading = false;

  Future<void> _chooseKey() async {
    if (_loading || !widget.enabled) return;
    setState(() => _loading = true);
    try {
      final keys = await Get.find<SshAgentKeyProvider>().listAgentKeys();
      if (!mounted || !widget.enabled) return;
      if (keys.isEmpty) {
        AppNotice.error('SSH Agent 中没有可用密钥');
        return;
      }
      final fingerprint = await AppNavigation.dialog<String>(
        AppDialog(
          title: Text('选择 SSH Agent 密钥'.tr),
          content: SizedBox(
            width: 420,
            height: keys.length.clamp(1, 5) * 54.0,
            child: ListView.builder(
              itemCount: keys.length,
              itemBuilder: (_, index) {
                final key = keys[index];
                return AppListRow(
                  minHeight: 52,
                  leading: const AppIcon(AppIcons.fileKey, size: 16),
                  title: Text(
                    key.comment.isEmpty ? key.algorithm : key.comment,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(
                    key.fingerprint,
                    style: const TextStyle(fontSize: 11),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  selected: key.fingerprint == widget.controller.text.trim(),
                  onTap: () =>
                      AppNavigation.closeDialog(result: key.fingerprint),
                );
              },
            ),
          ),
          actions: [
            shadcn.OutlineButton(
              onPressed: () => AppNavigation.closeDialog<String>(),
              child: Text('取消'.tr),
            ),
          ],
        ),
      );
      if (mounted && widget.enabled && fingerprint != null) {
        widget.controller.text = fingerprint;
      }
    } on SshEngineException catch (error) {
      if (mounted) AppNotice.error(error.message);
    } on Object {
      if (mounted) AppNotice.error('无法读取 SSH Agent 密钥');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    spacing: 8,
    children: [
      AppTextFormField(
        key: const ValueKey('ssh-agent-fingerprint'),
        controller: widget.controller,
        enabled: widget.enabled && !_loading,
        enableSuggestions: false,
        autocorrect: false,
        validator: (value) {
          final fingerprint = value?.trim() ?? '';
          return fingerprint.isEmpty || isSshAgentFingerprint(fingerprint)
              ? null
              : '请输入有效的 SHA256 公钥指纹'.tr;
        },
        decoration: AppInputDecoration(
          labelText: '公钥指纹（可选）'.tr,
          hintText: '留空则自动尝试 Agent 密钥'.tr,
        ),
      ),
      if (Get.isRegistered<SshAgentKeyProvider>())
        shadcn.OutlineButton(
          key: const ValueKey('choose-ssh-agent-key'),
          size: shadcn.ButtonSize.small,
          onPressed: !widget.enabled || _loading
              ? null
              : () => unawaited(_chooseKey()),
          child: Text((_loading ? '读取中…' : '选择 SSH Agent 密钥').tr),
        ),
    ],
  );
}
