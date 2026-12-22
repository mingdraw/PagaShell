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
import 'app_selectable_region.dart';

class McpCommandConfig extends StatelessWidget {
  const McpCommandConfig({this.project, super.key});

  final CodeProject? project;

  Future<void> _copy(
    BuildContext context,
    McpCommand command, {
    required bool codex,
  }) async {
    final text = codex ? command.codexToml : command.clientJson;
    if (await copyAppText(text) && context.mounted) {
      AppNotice.success(
        codex ? '已复制 Codex 配置，可粘贴到 ~/.codex/config.toml' : '已复制通用 MCP JSON 配置',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = shadcn.Theme.of(context);
    final executable = Platform.resolvedExecutable;
    final command = switch (project) {
      null => McpCommand.operations(executable),
      final p => McpCommand.project(executable, p),
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8,
      children: [
        Text(
          '外部工具接入配置'.tr,
          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
        ),
        Wrap(
          spacing: 4,
          runSpacing: 4,
          children: [
            shadcn.GhostButton(
              key: const ValueKey('mcp-copy-codex'),
              size: shadcn.ButtonSize.small,
              onPressed: () => _copy(context, command, codex: true),
              leading: const AppIcon(AppIcons.copy, size: 13),
              child: Text('复制 Codex 配置'.tr),
            ),
            shadcn.GhostButton(
              key: const ValueKey('mcp-copy-json'),
              size: shadcn.ButtonSize.small,
              onPressed: () => _copy(context, command, codex: false),
              leading: const AppIcon(AppIcons.code, size: 13),
              child: Text('复制 MCP JSON'.tr),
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
          child: AppSelectableRegion(
            child: Text(
              command.codexToml.trimRight(),
              key: const ValueKey('mcp-codex-preview'),
              style: theme.typography.mono.copyWith(
                fontSize: 11,
                height: 1.45,
                color: theme.colorScheme.mutedForeground,
              ),
            ),
          ),
        ),
      ],
    );
  }
}
