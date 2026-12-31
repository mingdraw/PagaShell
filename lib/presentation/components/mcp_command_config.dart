import 'dart:io' show Platform;

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../domain/mcp/mcp_models.dart';
import '../../domain/projects/code_project.dart';
import '../navigation/app_notice.dart';
import '../theme/app_theme.dart';
import 'app_copy_button.dart';
import 'app_icon.dart';
import 'app_radio_card_field.dart';
import 'app_selectable_region.dart';

enum _McpFormat {
  json('MCP JSON', AppIcons.code, 'mcpServers', '已复制通用 MCP JSON 配置'),
  prompt('安装提示词', AppIcons.chat, '复制后粘贴到支持本机 MCP 的 AI 工具对话中。', '已复制 MCP 安装提示词');

  const _McpFormat(this.label, this.icon, this.hint, this.success);

  final String label;
  final AppIcons icon;
  final String hint;
  final String success;

  String config(McpCommand command) {
    if (this == json) return command.clientJson;
    final isProject = command.projectId != null;
    return [
      if (isProject)
        '请在当前客户端安装并配置 PagaShell 项目 MCP。PagaShell 已安装在本机，无需下载。'.tr
      else
        '请在当前客户端安装并配置 PagaShell MCP。PagaShell 已安装在本机，无需下载。'.tr,
      '1. 检查现有 MCP 配置，按客户端支持的格式合并下方 JSON。只添加或更新 @name，保留其他服务和设置。'.trParams({
        'name': command.name,
      }),
      if (isProject)
        '2. 使用本机 stdio，分别传递 command 和 args，保留原始路径和 --mcp-stdio 后的完整项目 ID。不要改用运维 MCP，也不要更改项目权限或审批设置。'
            .tr
      else
        '2. 使用本机 stdio，保留原始路径和参数，分别传递 command 和 args。不要更改 PagaShell 的访问权限。'.tr,
      '3. 重新加载配置，检查 @name 的工具列表是否包含 @tool，不调用远程工具。'.trParams({
        'name': command.name,
        'tool': isProject ? 'project_status' : 'list_hosts',
      }),
      '若需我打开并解锁 PagaShell、重启客户端或手动配置，请给出具体步骤。'.tr,
      '',
      command.clientJson,
    ].join('\n');
  }
}

class const McpCommandConfig({final CodeProject? project, super.key})
    extends StatefulWidget {
  @override
  State<McpCommandConfig> createState() => _McpCommandConfigState();
}

class _McpCommandConfigState extends State<McpCommandConfig> {
  _McpFormat _format = _McpFormat.json;

  Future<void> _copy(String config) async {
    final format = _format;
    if (await copyAppText(config) && mounted && _format == format) {
      AppNotice.success(format.success);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = shadcn.Theme.of(context);
    final executable = Platform.resolvedExecutable;
    final command = switch (widget.project) {
      null => McpCommand.operations(executable),
      final p => McpCommand.project(executable, p),
    };
    final config = _format.config(command);
    final isPrompt = _format == _McpFormat.prompt;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8,
      children: [
        AppRadioCardField<_McpFormat>(
          label: '外部工具接入配置'.tr,
          compact: true,
          initialValue: _format,
          onChanged: (format) => setState(() => _format = format),
          items: [
            for (final format in _McpFormat.values)
              AppRadioCardOption(
                value: format,
                icon: format.icon,
                child: Text(
                  format.label.tr,
                  key: ValueKey('mcp-client-${format.name}'),
                ),
              ),
          ],
        ),
        Container(
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: AppTheme.surface(context),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: AppTheme.border(context)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 8,
            children: [
              Row(
                spacing: 8,
                children: [
                  Expanded(
                    child: Text(
                      _format.hint.tr,
                      style: TextStyle(
                        fontSize: 11,
                        color: theme.colorScheme.mutedForeground,
                      ),
                    ),
                  ),
                  shadcn.GhostButton(
                    key: const ValueKey('mcp-copy-config'),
                    size: shadcn.ButtonSize.small,
                    onPressed: () => _copy(config),
                    leading: const AppIcon(AppIcons.copy, size: 13),
                    child: Text(isPrompt ? '复制提示词'.tr : '复制配置'.tr),
                  ),
                ],
              ),
              AppSelectableRegion(
                child: Text(
                  config,
                  key: ValueKey('mcp-${_format.name}-preview'),
                  style: (isPrompt ? const TextStyle() : theme.typography.mono)
                      .copyWith(
                        fontSize: isPrompt ? 12 : 11,
                        height: 1.45,
                        color: theme.colorScheme.foreground,
                      ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}
