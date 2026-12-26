import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/ai/agent_controller.dart';
import '../../application/ai/ai_settings_controller.dart';
import '../../application/projects/code_projects_controller.dart';
import '../../application/projects/project_client.dart';
import '../../application/projects/project_tools.dart';
import '../../application/session/session_controller.dart';
import '../../domain/entities/host.dart';
import '../../domain/projects/code_project.dart';
import '../ai/agent_action_cards.dart';
import '../components/app_copy_button.dart';
import '../components/app_dialog.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_select_field.dart';
import '../components/app_selectable_region.dart';
import '../components/app_text_form_field.dart';
import '../components/mcp_command_config.dart';
import '../hosts/host_edit_dialog.dart';
import '../navigation/app_navigation.dart';
import '../navigation/app_notice.dart';
import '../settings/settings_switch.dart';
import '../shell/agent_sidebar_scope.dart';
import '../ssh/host_key_confirmation.dart';
import '../theme/app_theme.dart';

part 'project_editor.dart';
part 'project_inspector.dart';
part 'project_mcp.dart';
part 'project_page.dart';

void openProjectCenter() {
  if (!Get.isRegistered<CodeProjectsController>() ||
      !Get.find<CodeProjectsController>().enabled.value) {
    return;
  }
  Get.find<SessionController>().openRemoteCode();
}

/// 项目中心、Agent 的「+」和 @ 搜索共用临时对话切换逻辑。
Future<void> referenceProjectInAgent(
  BuildContext context,
  CodeProjectsController workspace,
  CodeProject target, {
  VoidCallback? restoreDraft,
}) => _guard(() async {
  final agent = Get.find<AgentController>();
  if (agent.busy.value) {
    AppNotice.error('请先结束当前 Agent 请求');
    return;
  }
  final detail = restoreDraft == null
      ? '将新建临时对话并清空当前草稿。获准返回的内容会发送至配置的模型服务。退出项目或断开连接会清空临时对话。'.tr
      : '将新建临时对话并保留已输入的文字。获准返回的内容会发送至配置的模型服务。退出项目或断开连接会清空临时对话。'.tr;
  final approved = await _confirm(
    '引用远端项目',
    '${target.name} · ${target.address}\n${target.selector}\n\n$detail',
    '在 Agent 中引用',
  );
  if (!approved || !context.mounted) return;
  final client = await workspace.forAgent(target);
  if (!context.mounted || !client.active) return;
  if (!agent.selectProject(client)) {
    AppNotice.error('请先结束当前 Agent 请求');
    return;
  }
  restoreDraft?.call();
  if (AgentSidebarScope.read(context)?.showAgent case final showAgent?) {
    showAgent();
    return;
  }
  try {
    await Get.find<AiSettingsController>().setPanel(visible: true);
  } on Object {
    AppNotice.error('AI 设置保存失败，请重试');
  }
});

String _error(Object error) {
  if (error is! ProjectException) return '项目操作失败，请检查连接和凭据保险库'.tr;
  return switch (error.code) {
    'access_denied' => '远端项目未授权此操作，请核对权限'.tr,
    'project_not_registered' ||
    'project_config_missing' => '远端尚未登记该项目，请核对项目 ID 或目录'.tr,
    'invalid_config' ||
    'unsafe_config' ||
    'unsafe_state' ||
    'unsafe_root' => '请在远端检查 PagaCode 配置和目录权限'.tr,
    'disconnected' => '项目连接已断开'.tr,
    'ssh_service_unavailable' ||
    'ssh_service_changed' => 'SSH 服务已移除或登录地址有变，请编辑项目并重新选择服务。'.tr,
    'ssh_credentials_unavailable' => '请为 SSH 服务保存登录凭据或绑定凭证。'.tr,
    'ssh_gateway_unavailable' => 'SSH 网关不可用，请检查跳板配置和登录凭据。'.tr,
    'ssh_host_key_untrusted' => '尚未信任 SSH 主机指纹，请在此连接项目并核验指纹。'.tr,
    'ssh_host_key_changed' => 'SSH 主机指纹已变更，已拒绝连接。'.tr,
    'ssh_timeout' ||
    'ssh_connect_failed' => '独立 SSH 连接失败，请检查网络、登录凭据和 SSH 服务。'.tr,
    'helper_unavailable' => '无法启动 PagaCode，请确认远端已安装且 SSH 能执行 pagacode serve'.tr,
    'protocol_mismatch' => 'PagaCode 协议不兼容，请核对助手版本'.tr,
    'approval_denied' => '本次操作未获批准'.tr,
    'connection_lost' => '连接中断，操作结果未知。请重新连接并核对状态，避免重复执行。'.tr,
    _ => '项目操作失败（@code）'.trParams({'code': error.code}),
  };
}

Future<void> _guard(Future<void> Function() action) async {
  try {
    await action();
  } on Object catch (e) {
    AppNotice.error(_error(e));
  }
}

Future<bool> _confirm(String title, String detail, String action) async =>
    await AppNavigation.dialog<bool>(
      AppDialog(
        title: Text(title.tr),
        content: Text(detail),
        scrollable: true,
        actions: [
          shadcn.GhostButton(
            onPressed: () => AppNavigation.closeDialog(result: false),
            child: Text('取消'.tr),
          ),
          shadcn.PrimaryButton(
            onPressed: () => AppNavigation.closeDialog(result: true),
            child: Text(action.tr),
          ),
        ],
      ),
    ) ??
    false;

class _Hint extends StatelessWidget {
  const _Hint(this.text);
  final String text;
  @override
  Widget build(BuildContext context) => Text(
    text,
    style: TextStyle(
      fontSize: 12,
      height: 1.45,
      color: shadcn.Theme.of(context).colorScheme.mutedForeground,
    ),
  );
}

enum _ProjectView { projects, inspect, mcp }

String _helperSummary(ProjectCapabilities caps, {bool includeId = false}) {
  final system = switch (caps.os) {
    'windows' => 'Windows',
    'linux' => 'Linux',
    'macos' => 'macOS',
    _ => caps.os,
  };
  final cpu = switch (caps.arch) {
    'x86_64' => 'x64',
    'aarch64' => 'ARM64',
    _ => caps.arch,
  };
  return [
    '$system $cpu',
    'PagaCode ${caps.version}',
    if (includeId) caps.remoteId,
    if (caps.view)
      switch (caps.index) {
        'sqlite' => 'SQLite',
        'fts' => 'SQLite FTS5',
        _ => '内存索引'.tr,
      },
  ].join('  ·  ');
}

class ProjectCenter extends StatefulWidget {
  const ProjectCenter(this.workspace, {super.key});
  final CodeProjectsController workspace;

  @override
  State<ProjectCenter> createState() => _ProjectCenterState();
}

class _ProjectCenterState extends State<ProjectCenter> {
  CodeProjectsController get workspace => widget.workspace;
  _ProjectView _view = _ProjectView.projects;
  CodeProject? _target;
  bool _showGuide = false;
  final _listScroll = ScrollController();

  @override
  void dispose() {
    _listScroll.dispose();
    super.dispose();
  }

  void _open(_ProjectView view, [CodeProject? project]) {
    setState(() {
      _view = view;
      _target = project;
    });
  }

  void _back() => _open(_ProjectView.projects);

  Future<void> _edit([CodeProject? project]) async {
    await AppNavigation.dialog<void>(
      _ProjectEditor(workspace, project: project),
    );
  }

  Future<void> _connect(CodeProject p) => _guard(
    () => workspace.connect(
      p,
      trust: (review) async {
        if (!mounted) return false;
        return await AppNavigation.dialog<bool>(
              HostKeyConfirmation(
                review: review,
                onDecision: (ok) => AppNavigation.closeDialog(result: ok),
              ),
            ) ??
            false;
      },
    ),
  );

  Future<void> _remove(CodeProject p) async {
    if (await _confirm('移除远端项目', '将断开项目并移除本地配置。远端文件、索引和后台任务保持不变。'.tr, '移除')) {
      await _guard(() => workspace.remove(p));
    }
  }

  @override
  Widget build(BuildContext context) => Obx(() {
    if (!workspace.enabled.value ||
        !workspace.loaded.value ||
        workspace.loadFailed.value) {
      return _ProjectPage(
        title: '远端代码开发'.tr,
        content: Text(
          !workspace.enabled.value
              ? '请先启用远端代码开发实验功能'.tr
              : workspace.loadFailed.value
              ? '项目配置读取失败，请检查本地数据库'.tr
              : '正在加载…'.tr,
        ),
      );
    }
    final busy = workspace.busy.value;
    final list = workspace.projects.toList();
    final target = _target;
    if (target == null || list.contains(target)) {
      switch (_view) {
        case _ProjectView.inspect:
          final client = workspace.clients[target!.id];
          if (client != null && client.connected) {
            return _ProjectInspector(
              client,
              onBack: _back,
              key: ObjectKey(client),
            );
          }
          return _ProjectPage(
            title: target.name,
            onBack: _back,
            content: Text('项目连接已断开'.tr),
          );
        case _ProjectView.mcp:
          return _ProjectMcp(target!, onBack: _back);
        case _ProjectView.projects:
          break;
      }
    }
    return _ProjectPage(
      key: const ValueKey('project-center'),
      title: '远端代码开发'.tr,
      controller: _listScroll,
      toolbar: [
        if (list.isNotEmpty)
          AppIconButton(
            key: const ValueKey('project-guide-toggle'),
            icon: const AppIcon(AppIcons.circleHelp, size: 14),
            semanticLabel: '接入远端主机'.tr,
            tooltip: '接入远端主机'.tr,
            onPressed: () => setState(() => _showGuide = !_showGuide),
          ),
        shadcn.PrimaryButton(
          key: const ValueKey('project-add'),
          size: shadcn.ButtonSize.small,
          leading: const AppIcon(AppIcons.plus, size: 14),
          onPressed: busy ? null : () => _edit(),
          child: Text('添加项目'.tr),
        ),
      ],
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        spacing: 14,
        children: [
          _Hint('项目按需建立独立 SSH 连接。关闭此标签会保留连接。'.tr),
          if (list.isEmpty || _showGuide) const _SetupGuide(),
          for (final project in list) _card(context, project, busy),
        ],
      ),
    );
  });

  Widget _card(BuildContext context, CodeProject p, bool busy) {
    final client = workspace.clients[p.id];
    final caps = client != null && client.connected
        ? client.capabilities
        : null;
    final subtitle = [
      p.access.label.tr,
      if (p.writable) '补丁写入'.tr,
      if (p.run) '预设任务'.tr,
      if (caps != null) _helperSummary(caps),
    ].join('  /  ');
    return Container(
      key: ValueKey('project-${p.id}'),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        gradient: AppTheme.glassHighlight(context, panel: true),
        border: Border.all(color: AppTheme.border(context)),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 7,
        children: [
          Row(
            children: [
              if (caps != null) ...[
                const AppIcon(
                  AppIcons.check,
                  size: 16,
                  color: StatusColors.ready,
                ),
                const SizedBox(width: 6),
              ],
              Expanded(
                child: Text(
                  p.name,
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
              ),
              AppIconButton(
                tooltip: '编辑'.tr,
                semanticLabel: '编辑'.tr,
                icon: const AppIcon(AppIcons.pencil, size: 15),
                key: ValueKey('project-edit-${p.id}'),
                onPressed: busy ? null : () => _edit(p),
              ),
              AppIconButton(
                tooltip: '移除'.tr,
                semanticLabel: '移除'.tr,
                icon: const AppIcon(AppIcons.trash2, size: 15),
                onPressed: busy ? null : () => _remove(p),
              ),
            ],
          ),
          Text(
            '${p.address}  ·  ${p.selector}',
            style: const TextStyle(fontSize: 13),
          ),
          _Hint(subtitle),
          const SizedBox(height: 2),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              if (caps == null)
                shadcn.PrimaryButton(
                  key: ValueKey('project-connect-${p.id}'),
                  onPressed: busy ? null : () => _connect(p),
                  child: Text('连接项目'.tr),
                )
              else
                shadcn.PrimaryButton(
                  key: ValueKey('project-inspect-${p.id}'),
                  onPressed: () => _open(_ProjectView.inspect, p),
                  child: Text('查看项目'.tr),
                ),
              if (Get.isRegistered<AgentController>() &&
                  Get.isRegistered<AiSettingsController>())
                shadcn.OutlineButton(
                  key: ValueKey('project-agent-${p.id}'),
                  onPressed: busy
                      ? null
                      : () => referenceProjectInAgent(context, workspace, p),
                  child: Text('在 Agent 中引用'.tr),
                ),
              shadcn.OutlineButton(
                key: ValueKey('project-mcp-${p.id}'),
                onPressed: busy ? null : () => _open(_ProjectView.mcp, p),
                child: Text('项目 MCP'.tr),
              ),
              if (client != null)
                shadcn.GhostButton(
                  onPressed: busy
                      ? null
                      : () => _guard(() => workspace.disconnect(p.id)),
                  child: Text('断开'.tr),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
