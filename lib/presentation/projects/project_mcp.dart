part of 'project_center.dart';

class const _ProjectMcp(
  final CodeProject project, {
  required final VoidCallback onBack,
}) extends StatelessWidget {
  @override
  Widget build(BuildContext context) => _ProjectPage(
    title: '${'项目 MCP'.tr}  ·  ${project.name}',
    onBack: onBack,
    maxWidth: 760,
    content: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      spacing: 14,
      children: [
        Text(
          '${project.access.label.tr}  ·  ${project.address}  ·  ${project.selector}',
        ),
        _Hint(
          project.usesNode
              ? '请先在项目卡片点击「连接项目」并核验节点指纹。外部工具只能连接已信任的节点。'.tr
              : '首次调用工具时独立连接 SSH。首次信任主机指纹请在项目卡片点击「连接项目」。'.tr,
        ),
        _Hint('同一系统账号下的程序可按项目权限读取数据。写入和程序执行仍需在此批准。'.tr),
        McpCommandConfig(project: project),
      ],
    ),
  );
}
