import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/proxy/global_dynamic_proxy_controller.dart';
import '../../domain/entities/proxy_config.dart';
import '../../domain/proxy/proxy_rule_preview.dart';
import '../components/app_dialog.dart';
import '../components/app_text_form_field.dart';
import '../navigation/app_navigation.dart';

String proxyRuleTypeLabel(ProxyRuleType type) => switch (type) {
  ProxyRuleType.ip => 'IP / CIDR',
  ProxyRuleType.domainExact => '域名全匹配',
  ProxyRuleType.domainPrefix => '域名前缀',
  ProxyRuleType.domainSuffix => '域名后缀',
};

class const ProxyRulePreviewDialog({
  required final ProxyConfig config,
  super.key,
}) extends StatefulWidget {
  @override
  State<ProxyRulePreviewDialog> createState() => _ProxyRulePreviewDialogState();
}

class _ProxyRulePreviewDialogState
    extends _PreviewState<ProxyRulePreviewDialog, ProxyRulePreview> {
  @override
  ProxyRulePreview preview(String target, Iterable<String> dns) =>
      previewProxyRules(widget.config, target, dnsAddresses: dns);

  @override
  Widget build(BuildContext context) => dialog(420, (result) {
    final rule = result.rule;
    return Text(switch (result.route) {
      ProxyPreviewRoute.gateway =>
        rule == null
            ? '通过网关（全局模式）'.tr
            : '通过网关 · 命中 @rule'.trParams({'rule': _ruleLabel(rule)}),
      ProxyPreviewRoute.direct => '直接连接（未命中规则）'.tr,
      ProxyPreviewRoute.needsDns => _needsDns.tr,
    }, key: const ValueKey('proxy-preview-result'));
  });
}

/// 全局多网关动态代理路由测试弹窗：按当前优先级模拟命中的网关与规则。
class const GlobalProxyRulePreviewDialog({
  required final GlobalDynamicProxyController controller,
  super.key,
}) extends StatefulWidget {
  @override
  State<GlobalProxyRulePreviewDialog> createState() =>
      _GlobalProxyRulePreviewDialogState();
}

class _GlobalProxyRulePreviewDialogState
    extends
        _PreviewState<GlobalProxyRulePreviewDialog, GlobalProxyRulePreview> {
  @override
  GlobalProxyRulePreview preview(String target, Iterable<String> dns) =>
      widget.controller.previewTarget(target, dnsAddresses: dns);

  @override
  Widget build(BuildContext context) => dialog(440, (result) {
    final gatewayName = result.gatewayName ?? result.gatewayId ?? '';
    final rule = result.rule;
    final summary = switch (result.route) {
      ProxyPreviewRoute.gateway =>
        rule == null
            ? '通过网关「@gateway」（全局模式）'.trParams({'gateway': gatewayName})
            : '通过网关「@gateway」· 命中 @rule'.trParams({
                'gateway': gatewayName,
                'rule': _ruleLabel(rule),
              }),
      ProxyPreviewRoute.direct =>
        widget.controller.chainedUpstream.value != null
            ? '未命中网关规则（将按原绕过列表直连或转交原系统代理）'.tr
            : '直接连接（未命中任何网关规则）'.tr,
      ProxyPreviewRoute.needsDns => _needsDns.tr,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(summary, key: const ValueKey('proxy-preview-result')),
        if (result.route == ProxyPreviewRoute.gateway &&
            result.gatewayUnavailable)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(
              '该网关当前未连接，命中请求将被拒绝（不会回退直连）'.tr,
              style: TextStyle(
                fontSize: 12,
                color: shadcn.Theme.of(context).colorScheme.destructive,
              ),
            ),
          ),
      ],
    );
  });
}

const _needsDns = '没有命中域名规则。请填写 DNS 解析 IP，以判断是否命中 IP 规则。';
String _ruleLabel(ProxyRule rule) =>
    '${proxyRuleTypeLabel(rule.type).tr} · ${rule.value}';

abstract class _PreviewState<W extends StatefulWidget, R extends Object>
    extends State<W> {
  late final _target = TextEditingController()..addListener(_clearFeedback);
  late final _dns = TextEditingController()..addListener(_clearFeedback);
  R? _result;
  String? _error;

  R preview(String target, Iterable<String> dns);

  @override
  void dispose() {
    _target.dispose();
    _dns.dispose();
    super.dispose();
  }

  void _evaluate() {
    setState(() {
      _result = null;
      _error = null;
      try {
        _result = preview(
          _target.text,
          _dns.text.split(RegExp(r'[,，\s]+')).where((ip) => ip.isNotEmpty),
        );
      } on StateError catch (error) {
        _error = error.message;
      }
    });
  }

  void _clearFeedback() {
    if (_result != null || _error != null) {
      setState(() {
        _result = null;
        _error = null;
      });
    }
  }

  Widget dialog(double width, Widget Function(R) resultView) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final result = _result;
    return AppDialog(
      title: Text('测试代理规则'.tr),
      scrollable: true,
      content: SizedBox(
        width: width,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            AppTextFormField(
              key: const ValueKey('proxy-preview-target'),
              controller: _target,
              autofocus: true,
              smartPunctuation: false,
              decoration: AppInputDecoration(labelText: '目标域名或 IP'.tr),
              onFieldSubmitted: (_) => _evaluate(),
            ),
            const SizedBox(height: 12),
            AppTextFormField(
              controller: _dns,
              smartPunctuation: false,
              decoration: AppInputDecoration(
                labelText: 'DNS 解析 IP（可选）'.tr,
                hintText: '192.0.2.10, 2001:db8::1',
              ),
              onFieldSubmitted: (_) => _evaluate(),
            ),
          ],
        ),
      ),
      feedback: _error != null
          ? Text(_error!.tr, style: TextStyle(color: colors.destructive))
          : result == null
          ? null
          : resultView(result),
      actions: [
        shadcn.OutlineButton(
          onPressed: AppNavigation.closeDialog<void>,
          child: Text('关闭'.tr),
        ),
        shadcn.PrimaryButton(
          key: const ValueKey('proxy-preview-evaluate'),
          onPressed: _evaluate,
          child: Text('测试'.tr),
        ),
      ],
    );
  }
}
