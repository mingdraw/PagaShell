import 'dart:async';

import 'package:get/get.dart';

import '../../domain/ssh/firewall.dart';
import '../../domain/ssh/ssh_engine.dart';
import 'operations_controller.dart';
import 'src/refresh_cycle.dart';

enum FirewallActionFilter { all, allow, deny }

enum FirewallProtocolFilter { all, tcp, udp }

class FirewallController({
  required final FirewallSource source,
  final Duration queryTimeout = firewallQueryTimeout,
  final Duration mutateTimeout = firewallMutateTimeout,
}) extends OperationsController with OperationsListController {
  final snapshot = Rxn<FirewallSnapshot>();
  final _filter = PanelFilter<FirewallRule>();
  final actionFilter = FirewallActionFilter.all.obs;
  final protocolFilter = FirewallProtocolFilter.all.obs;
  @override
  final loading = false.obs;
  final mutating = false.obs;
  final busyRuleIds = <String>{}.obs;
  final error = RxnString();
  @override
  final updatedAt = Rxn<DateTime>();

  final _refresh = RefreshCycle();

  @override
  bool get busy => mutating.value || busyRuleIds.isNotEmpty;

  List<FirewallRule> get rules => snapshot.value?.rules ?? const [];

  List<FirewallRule> get visibleRules {
    final term = query.value.trim().toLowerCase();
    final action = switch (actionFilter.value) {
      FirewallActionFilter.all => null,
      FirewallActionFilter.allow => FirewallAction.allow,
      FirewallActionFilter.deny => FirewallAction.deny,
    };
    final protocol = switch (protocolFilter.value) {
      FirewallProtocolFilter.all => null,
      FirewallProtocolFilter.tcp => FirewallProtocol.tcp,
      FirewallProtocolFilter.udp => FirewallProtocol.udp,
    };
    return _filter.select(
      rules,
      term,
      action == null && protocol == null && term.isEmpty
          ? null
          : (rule) =>
                (action == null || rule.action == action) &&
                rule.matchesProtocolFilter(protocol) &&
                rule.matchesQuery(term),
      options: (action, protocol),
      // 关联进程的端口使用精确匹配，输入完整端口号时可能出现新结果。
      incremental: false,
    );
  }

  @override
  void setEnabled(bool enabled) {
    if (!_refresh.setEnabled(enabled)) return;
    loading.value = false;
    if (enabled) unawaited(refreshFirewall());
  }

  @override
  Future<void> refreshPanel() => refreshFirewall();

  Future<void> refreshFirewall() async {
    final request = _refresh.begin(RefreshRequest.manual);
    if (request == null) return;
    loading.value = true;
    try {
      final result = await source.readFirewall().timeout(queryTimeout);
      if (!_refresh.current(request)) return;
      snapshot.value = result;
      updatedAt.value = DateTime.now();
      error.value = null;
    } on Object catch (e) {
      if (!_refresh.current(request)) return;
      error.value = e is TimeoutException
          ? '防火墙查询超时，请重试'
          : e is SshEngineException
          ? e.message
          : '无法读取防火墙配置，请重试';
    } finally {
      _refresh.running = false;
      if (_refresh.enabled) {
        loading.value = false;
        if (_refresh.manual) unawaited(refreshFirewall());
      }
    }
  }

  Future<void> addRules(List<FirewallRuleInput> inputs) => _mutate(
    (backend) => source.addFirewallRules(backend, inputs),
    '防火墙规则已创建',
  );

  Future<void> deleteRule(FirewallRule rule) => _mutate(
    (_) => source.deleteFirewallRule(rule),
    '防火墙规则已删除',
    deleting: rule,
  );

  Future<void> runServiceAction(FirewallServiceAction action) => _mutate(
    (backend) => source.runFirewallServiceAction(backend, action),
    switch (action) {
      FirewallServiceAction.enable => '防火墙已开启',
      FirewallServiceAction.disable => '防火墙已关闭',
      FirewallServiceAction.reload => '防火墙规则已重载',
    },
  );

  Future<void> _mutate(
    Future<void> Function(FirewallBackend) action,
    String success, {
    FirewallRule? deleting,
  }) async {
    final backend = deleting?.backend ?? snapshot.value?.backend;
    if (!_refresh.enabled || backend == null || busy) {
      throw const SshEngineException('防火墙状态未就绪，请刷新后重试');
    }
    mutating.value = true;
    if (deleting != null) busyRuleIds.add(deleting.id);
    clearActionFeedback();
    try {
      await action(backend).timeout(mutateTimeout);
      if (_refresh.disposed) return;
      notice.value = success;
      expireActionFeedback();
      await refreshFirewall();
    } on TimeoutException {
      throw const SshEngineException('防火墙操作超时，请刷新规则列表确认状态');
    } finally {
      if (!_refresh.disposed) {
        mutating.value = false;
        if (deleting != null) busyRuleIds.remove(deleting.id);
      }
    }
  }

  @override
  void onClose() {
    _refresh.dispose();
    super.onClose();
  }
}
