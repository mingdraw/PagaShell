import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/ai/ai_settings_controller.dart';
import '../../application/mcp/mcp_server_controller.dart';
import '../../domain/mcp/mcp_models.dart';
import '../components/app_icon.dart';
import '../components/app_select_field.dart';
import '../components/mcp_command_config.dart';
import '../navigation/app_notice.dart';
import '../theme/app_theme.dart';

class McpSettingsSection extends StatefulWidget {
  const McpSettingsSection({super.key});

  @override
  State<McpSettingsSection> createState() => _McpSettingsSectionState();
}

class _McpSettingsSectionState extends State<McpSettingsSection> {
  late final McpServerController _mcp = Get.find<McpServerController>();
  bool _auditExpanded = false;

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
    final surface = AppTheme.surface(context);
    final borderColor = AppTheme.border(context);

    return Obx(() {
      final config = _mcp.config;
      final busy = _mcp.busy.value;
      final logs = _mcp.auditLogs;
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
            '运维 MCP'.tr,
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
          const SizedBox(height: 14),
          Row(
            children: [
              GestureDetector(
                key: const ValueKey('mcp-audit-toggle'),
                onTap: () => setState(() => _auditExpanded = !_auditExpanded),
                child: MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      AppIcon(
                        _auditExpanded
                            ? AppIcons.chevronDown
                            : AppIcons.chevronRight,
                        size: 14,
                        color: muted,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        '最近调用记录'.tr,
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        '(${logs.length})',
                        style: TextStyle(fontSize: 12, color: muted),
                      ),
                    ],
                  ),
                ),
              ),
              const Spacer(),
              if (logs.isNotEmpty)
                shadcn.GhostButton(
                  key: const ValueKey('mcp-audit-clear'),
                  density: shadcn.ButtonDensity.compact,
                  onPressed: _mcp.clearAuditLogs,
                  child: Text('清空'.tr),
                ),
            ],
          ),
          if (_auditExpanded) ...[
            const SizedBox(height: 8),
            Container(
              key: const ValueKey('mcp-audit-list'),
              constraints: const BoxConstraints(maxHeight: 180),
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: surface,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: borderColor),
              ),
              child: logs.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: Text(
                        '暂无外部工具调用记录'.tr,
                        style: TextStyle(fontSize: 12, color: muted),
                      ),
                    )
                  : SingleChildScrollView(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          for (var i = 0; i < logs.length; i++) ...[
                            if (i > 0)
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 6,
                                ),
                                child: Container(height: 1, color: borderColor),
                              ),
                            _AuditEntryRow(entry: logs[i]),
                          ],
                        ],
                      ),
                    ),
            ),
          ],
        ],
      );
    });
  }
}

class _AuditEntryRow extends StatelessWidget {
  const _AuditEntryRow({required this.entry});

  final McpAuditEntry entry;

  @override
  Widget build(BuildContext context) {
    final theme = shadcn.Theme.of(context);
    final muted = theme.colorScheme.mutedForeground;
    final monoStyle = theme.typography.mono;
    final dotColor = switch (entry.status) {
      McpAuditStatus.success => StatusColors.ready,
      McpAuditStatus.denied => AppTheme.serverStatusWarningColor,
      McpAuditStatus.error => StatusColors.failed,
    };
    final t = entry.timestamp;
    final time =
        '${t.hour.toString().padLeft(2, '0')}:'
        '${t.minute.toString().padLeft(2, '0')}:'
        '${t.second.toString().padLeft(2, '0')}';

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(
                color: dotColor,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 6),
            Text(
              entry.toolName,
              style: monoStyle.copyWith(
                fontSize: 11,
                fontWeight: FontWeight.w600,
              ),
            ),
            if (entry.target != null) ...[
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  entry.target!,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 11, color: muted),
                ),
              ),
            ] else
              const Spacer(),
            const SizedBox(width: 6),
            Text(
              '$time · ${entry.durationMs}ms',
              style: monoStyle.copyWith(fontSize: 10, color: muted),
            ),
          ],
        ),
        if (entry.summary.isNotEmpty) ...[
          const SizedBox(height: 2),
          Padding(
            padding: const EdgeInsets.only(left: 12),
            child: Text(
              entry.summary,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11, color: muted),
            ),
          ),
        ],
      ],
    );
  }
}
