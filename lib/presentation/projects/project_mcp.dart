part of 'project_center.dart';

class _ProjectMcp extends StatelessWidget {
  const _ProjectMcp(this.workspace, this.project, {required this.onBack});
  final CodeProjectsController workspace;
  final CodeProject project;
  final VoidCallback onBack;

  Future<void> _copyToken() => _guard(() async {
    final value = await workspace.token(project);
    if (await copyAppText(value)) AppNotice.success('已复制');
  });

  Future<void> _reset() async {
    if (!await _confirm(
      '重置令牌',
      '将停止此项目的 MCP 服务并作废旧令牌。请更新外部客户端配置。'.tr,
      '重置令牌',
    )) {
      return;
    }
    await _guard(() async {
      await workspace.resetToken(project);
      AppNotice.success('项目令牌已重置');
    });
  }

  @override
  Widget build(BuildContext context) => Obx(() {
    final serving = workspace.serving.contains(project.id);
    final busy = workspace.busy.value;
    final ready = workspace.clients.containsKey(project.id);
    final endpoint = workspace.endpointUrl;
    final variable = project.tokenEnvironment;
    final snippet =
        '[mcp_servers.${project.clientName}]\nurl = "$endpoint"\nbearer_token_env_var = "$variable"';
    return _ProjectPage(
      title: '${'项目 MCP'.tr}  ·  ${project.name}',
      onBack: onBack,
      maxWidth: 760,
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        spacing: 14,
        children: [
          SettingsSwitch(
            id: 'project-mcp-toggle',
            label: (serving ? '项目 MCP 已启动' : '项目 MCP 已停止').tr,
            description: ready ? '仅授权当前项目。SSH 断开或关闭实验功能时自动停止。'.tr : '请先连接项目'.tr,
            value: serving,
            onChanged: busy || !ready
                ? null
                : (v) => _guard(
                    () => v
                        ? workspace.startMcp(project)
                        : workspace.stopMcp(project),
                  ),
          ),
          Text(
            '${project.access.label.tr}  ·  ${project.address}  ·  ${project.selector}',
          ),
          _Hint('持有令牌的本机客户端可读取授权范围内的数据。请只将令牌交给可信客户端。写入和程序执行仍需在此批准。'.tr),
          _Hint('所有项目共用「设置 → AI」中的 MCP 端口。项目令牌仅授权当前项目，无需启动运维 MCP。'.tr),
          Row(
            children: [
              Expanded(
                child: Text(
                  endpoint,
                  style: const TextStyle(
                    fontFamily: 'Cascadia Mono',
                    fontSize: 13,
                  ),
                ),
              ),
              AppCopyButton(text: endpoint),
            ],
          ),
          _Hint('在客户端环境中设置下方变量并粘贴配置，其他客户端可使用同一地址和 Bearer 令牌。'.tr),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Text(
                  snippet,
                  style: const TextStyle(
                    fontFamily: 'Cascadia Mono',
                    fontSize: 12,
                    height: 1.6,
                  ),
                ),
              ),
              AppCopyButton(text: snippet, semanticLabel: '复制 Codex 配置'.tr),
            ],
          ),
        ],
      ),
      actions: [
        shadcn.GhostButton(
          onPressed: busy ? null : _reset,
          child: Text('重置令牌'.tr),
        ),
        shadcn.PrimaryButton(
          onPressed: busy ? null : _copyToken,
          child: Text('复制令牌'.tr),
        ),
      ],
    );
  });
}
