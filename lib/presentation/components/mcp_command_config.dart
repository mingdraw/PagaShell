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

enum _McpClient {
  codex('Codex', '已复制 Codex 配置，可粘贴到 ~/.codex/config.toml', [
    '~/.codex/config.toml',
  ]),
  antigravity('Antigravity', '已复制 Antigravity 配置，可粘贴到 mcp_config.json', [
    '~/.gemini/config/mcp_config.json',
  ]),
  claude('Claude', '已复制 Claude 配置，可用于 Claude Code 和 Claude Desktop', [
    'Claude Code  ·  .mcp.json',
    'Claude Desktop  ·  claude_desktop_config.json',
  ]),
  json('MCP JSON', '已复制通用 MCP JSON 配置', ['mcpServers']);

  const _McpClient(this.label, this.success, this.destinations);

  final String label;
  final String success;
  final List<String> destinations;

  String config(McpCommand command) => switch (this) {
    codex => command.codexToml,
    antigravity || claude => command.stdioJson,
    json => command.clientJson,
  };
}

class McpCommandConfig extends StatefulWidget {
  const McpCommandConfig({this.project, super.key});

  final CodeProject? project;

  @override
  State<McpCommandConfig> createState() => _McpCommandConfigState();
}

class _McpCommandConfigState extends State<McpCommandConfig> {
  _McpClient _client = _McpClient.codex;

  Future<void> _copy(String config) async {
    final client = _client;
    if (await copyAppText(config) && mounted && _client == client) {
      AppNotice.success(client.success);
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
    final config = _client.config(command);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8,
      children: [
        AppRadioCardField<_McpClient>(
          label: '外部工具接入配置'.tr,
          compact: true,
          initialValue: _client,
          onChanged: (client) => setState(() => _client = client),
          items: [
            for (final client in _McpClient.values)
              AppRadioCardOption(
                value: client,
                child: Text(
                  client.label,
                  key: ValueKey('mcp-client-${client.name}'),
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
                    child: Wrap(
                      spacing: 20,
                      runSpacing: 4,
                      children: [
                        for (final target in _client.destinations)
                          Text(
                            target,
                            style: TextStyle(
                              fontSize: 11,
                              color: theme.colorScheme.mutedForeground,
                            ),
                          ),
                      ],
                    ),
                  ),
                  shadcn.GhostButton(
                    key: const ValueKey('mcp-copy-config'),
                    size: shadcn.ButtonSize.small,
                    onPressed: () => _copy(config),
                    leading: const AppIcon(AppIcons.copy, size: 13),
                    child: Text('复制配置'.tr),
                  ),
                ],
              ),
              AppSelectableRegion(
                child: Text(
                  config.trimRight(),
                  key: ValueKey('mcp-${_client.name}-preview'),
                  style: theme.typography.mono.copyWith(
                    fontSize: 11,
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
