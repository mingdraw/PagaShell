import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../domain/entities/proxy_config.dart';
import '../../domain/proxy/proxy_rule_batch.dart';
import '../components/app_dialog.dart';
import '../navigation/app_navigation.dart';
import '../theme/app_theme.dart';

class ProxyRulesBatchDialog extends StatefulWidget {
  const ProxyRulesBatchDialog({
    required this.rules,
    this.active = const [],
    super.key,
  });

  final List<ProxyRule> rules;
  final List<ProxyRule> active;

  @override
  State<ProxyRulesBatchDialog> createState() => _ProxyRulesBatchDialogState();
}

class _ProxyRulesBatchDialogState extends State<ProxyRulesBatchDialog> {
  late final TextEditingController _controller;
  String? _error;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(
      text: formatProxyRulesBatch(widget.rules),
    );
    _controller.addListener(_clearError);
  }

  void _clearError() {
    if (_error != null) setState(() => _error = null);
  }

  @override
  void dispose() {
    _controller.removeListener(_clearError);
    _controller.dispose();
    super.dispose();
  }

  void _apply() {
    try {
      final parsed = parseProxyRulesBatch(_controller.text);
      ProxyRule.checkRemoval(widget.active, parsed, batch: true);
      AppNavigation.closeDialog<List<ProxyRule>>(result: parsed);
    } on StateError catch (error) {
      setState(() => _error = error.message.tr);
    } on ProxyRuleBatchException catch (error) {
      setState(() {
        _error = '第 @line 行：@reason'.trParams({
          'line': '${error.line}',
          'reason': error.message.tr,
        });
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    return AppDialog(
      title: Text('批量编辑代理规则'.tr),
      maxWidth: 560,
      scrollable: true,
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            '每行一条规则：直接输入 IP / CIDR 或精确域名；域名后缀加 *. 或 * 前缀，域名前缀在末尾加 *，支持 # 注释，保存时自动去重。'
                .tr,
            style: TextStyle(fontSize: 12, color: colors.mutedForeground),
          ),
          const SizedBox(height: 10),
          SizedBox(
            height: 280,
            child: shadcn.TextField(
              key: const ValueKey('proxy-batch-editor'),
              controller: _controller,
              autofocus: true,
              maxLines: null,
              expands: true,
              textAlignVertical: TextAlignVertical.top,
              placeholder: Text(
                '10.0.0.0/16\napi.example.com\n*.example.com\ninternal.*',
                style: TextStyle(
                  fontFamily: 'Cascadia Mono',
                  fontSize: 12,
                  color: colors.mutedForeground,
                ),
              ),
              style: const TextStyle(
                fontFamily: 'Cascadia Mono',
                fontSize: 12,
                height: 1.5,
              ),
              padding: const EdgeInsets.all(10),
              border: _error != null
                  ? Border.all(color: colors.destructive)
                  : Border.all(color: AppTheme.border(context)),
            ),
          ),
        ],
      ),
      feedback: _error == null
          ? null
          : Text(
              _error!,
              key: const ValueKey('proxy-batch-error'),
              style: TextStyle(fontSize: 12, color: colors.destructive),
            ),
      actions: [
        shadcn.OutlineButton(
          onPressed: () => AppNavigation.closeDialog<List<ProxyRule>>(),
          child: Text('取消'.tr),
        ),
        shadcn.PrimaryButton(
          key: const ValueKey('proxy-batch-apply'),
          onPressed: _apply,
          child: Text('应用'.tr),
        ),
      ],
    );
  }
}
