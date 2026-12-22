import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/ai/ai_settings_controller.dart';
import '../../application/mcp/mcp_server_controller.dart';
import '../../domain/mcp/mcp_models.dart';
import '../components/app_select_field.dart';
import '../components/mcp_command_config.dart';
import '../navigation/app_notice.dart';

class McpSettingsSection extends StatefulWidget {
  const McpSettingsSection({super.key});

  @override
  State<McpSettingsSection> createState() => _McpSettingsSectionState();
}

class _McpSettingsSectionState extends State<McpSettingsSection> {
  late final McpServerController _mcp = Get.find<McpServerController>();

  Future<void> _changeAccessMode(McpAccessMode? mode) async {
    if (mode == null) return;
    try {
      await _mcp.setAccessMode(mode);
    } on AiSettingsException catch (error) {
      if (mounted) AppNotice.error(error.message);
    } on Object {
      if (mounted) AppNotice.error('MCP 访问权限保存失败，请重试');
    }
  }

  @override
  Widget build(BuildContext context) {
    final muted = shadcn.Theme.of(context).colorScheme.mutedForeground;

    return Obx(() {
      final config = _mcp.config;
      final busy = _mcp.busy.value;
      final modeHint = switch (config.accessMode) {
        McpAccessMode.fullAccess =>
          '暴露巡检、按需连接、命令执行、配置编辑与回滚工具，操作审批交由外部工具处理；文件修改自动备份，始终拦截凭据文件与明文密码命令。',
        McpAccessMode.readOnly =>
          '仅暴露巡检、文件读取、按需连接与白名单只读命令，拒绝配置写入、回滚、交互终端发送与非只读命令。',
      };
      return Column(
        key: const ValueKey('mcp-settings-section'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'MCP'.tr,
            style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 6),
          Text(
            '打开并解锁 PagaShell 后，客户端通过本机命令接入。同一系统账号下的程序均可调用，请谨慎选择访问权限。'.tr,
            style: TextStyle(fontSize: 12, height: 1.5, color: muted),
          ),
          const SizedBox(height: 14),
          AppSelectField<McpAccessMode>(
            key: ValueKey('mcp-access-mode-${config.accessMode.name}'),
            label: '访问权限'.tr,
            initialValue: config.accessMode,
            items: [
              AppSelectOption(
                value: McpAccessMode.fullAccess,
                child: Text('完全放行（由外部工具审批）'.tr),
              ),
              AppSelectOption(
                value: McpAccessMode.readOnly,
                child: Text('只读模式'.tr),
              ),
            ],
            onChanged: busy ? null : _changeAccessMode,
          ),
          const SizedBox(height: 6),
          Text(
            modeHint.tr,
            style: TextStyle(fontSize: 12, height: 1.5, color: muted),
          ),
          const SizedBox(height: 14),
          const McpCommandConfig(),
        ],
      );
    });
  }
}
