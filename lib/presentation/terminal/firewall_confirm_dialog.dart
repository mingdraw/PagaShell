import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../domain/ssh/firewall.dart';
import 'operation_dialog.dart';

/// 删除单条防火墙规则前的确认弹窗；涉及 SSH 或在用服务时提示风险。
class const FirewallDeleteRuleDialog({
  required final FirewallRule rule,
  required final Future<void> Function() onConfirm,
  super.key,
}) extends StatefulWidget {
  @override
  State<FirewallDeleteRuleDialog> createState() =>
      _FirewallDeleteRuleDialogState();
}

class _FirewallDeleteRuleDialogState
    extends OperationDialogState<FirewallDeleteRuleDialog> {
  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final rule = widget.rule;
    final actionText = (rule.action == FirewallAction.allow ? '允许' : '拒绝').tr;
    final sourceText = rule.isAnySource
        ? '${rule.source.isEmpty ? '0.0.0.0/0, ::/0' : rule.source} (${'任何位置'.tr})'
        : rule.source;
    return operationDialog(
      title: '删除防火墙规则',
      scrollable: false,
      progress: '正在删除防火墙规则…',
      confirmKey: const ValueKey('firewall-confirm-delete'),
      confirmLabel: '删除',
      onConfirm: () => runOperation(widget.onConfirm, '删除防火墙规则失败，请刷新列表检查'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('确认删除以下防火墙规则？此操作会立即生效。'.tr),
          const SizedBox(height: 12),
          shadcn.OutlineBadge(
            child: Text(
              '$actionText · ${rule.protocol.label} ${rule.port} · $sourceText',
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (rule.usedProcesses.isNotEmpty) ...[
            const SizedBox(height: 10),
            Text(
              '当前关联进程：@processes'.trParams({
                'processes': rule.usedProcesses.map((p) => p.label).join('、'),
              }),
              style: TextStyle(fontSize: 12, color: colors.mutedForeground),
            ),
          ],
          if (rule.coversSsh && rule.action == FirewallAction.allow) ...[
            const SizedBox(height: 12),
            Text(
              '注意：此规则涉及 SSH 端口或 sshd 服务，删除后可能导致无法新建 SSH 连接。'.tr,
              key: const ValueKey('firewall-delete-ssh-warning'),
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w500,
                color: colors.destructive,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// 防火墙服务启停或重载前的确认弹窗。
class const FirewallServiceActionDialog({
  required final FirewallBackend backend,
  required final FirewallServiceAction action,
  required final Future<void> Function() onConfirm,
  super.key,
}) extends StatefulWidget {
  @override
  State<FirewallServiceActionDialog> createState() =>
      _FirewallServiceActionDialogState();
}

class _FirewallServiceActionDialogState
    extends OperationDialogState<FirewallServiceActionDialog> {
  @override
  Widget build(BuildContext context) {
    final (title, label, warning) = switch (widget.action) {
      FirewallServiceAction.enable => (
        '开启防火墙',
        '开启',
        '开启 @backend 前请确认已放行 SSH 端口，避免断开后无法重新连接。',
      ),
      FirewallServiceAction.disable => (
        '关闭防火墙',
        '停用',
        '关闭 @backend 后将停止端口拦截规则，服务器监听端口可能直接暴露。',
      ),
      FirewallServiceAction.reload => (
        '重载防火墙',
        '重载',
        '将重新加载 @backend 配置并使已保存规则生效。',
      ),
    };
    return operationDialog(
      title: title,
      scrollable: false,
      content: Text(warning.trParams({'backend': widget.backend.displayName})),
      progress: '正在执行防火墙操作…',
      confirmKey: ValueKey('firewall-confirm-service-${widget.action.name}'),
      confirmLabel: label,
      destructive: widget.action == FirewallServiceAction.disable,
      onConfirm: () => runOperation(widget.onConfirm, '防火墙服务操作失败，请刷新状态后检查'),
    );
  }
}
