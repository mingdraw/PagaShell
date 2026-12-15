import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../domain/entities/proxy_config.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_select_field.dart';
import '../components/app_text_form_field.dart';
import '../navigation/app_navigation.dart';
import '../theme/app_theme.dart';
import 'proxy_rule_preview_dialog.dart';
import 'proxy_rules_batch_dialog.dart';

class ProxyRuleEditor {
  ProxyRuleEditor([ProxyRule? rule])
    : type = rule?.type ?? ProxyRuleType.domainSuffix,
      _initial = rule?.value ?? '';

  final key = UniqueKey();
  ProxyRuleType type;
  final String _initial;
  TextEditingValue? _edit;
  FocusNode? _focus;
  FocusNode get focusNode => _focus ??= FocusNode();
  String get text => (_edit?.text ?? _initial).trim();

  static List<AppSelectOption<ProxyRuleType>> options() => [
    for (final type in ProxyRuleType.values)
      AppSelectOption(value: type, child: Text(proxyRuleTypeLabel(type).tr)),
  ];

  Widget typeField(
    List<AppSelectOption<ProxyRuleType>> items,
    ValueChanged<ProxyRuleType>? onChanged,
  ) => AppSelectField<ProxyRuleType>(
    initialValue: type,
    label: '匹配方式'.tr,
    showLabel: false,
    compact: true,
    items: items,
    onChanged: onChanged == null
        ? null
        : (value) {
            if (value != null) onChanged(value);
          },
  );

  void dispose() => _focus?.dispose();
}

/// 滚出视口时释放输入框及其监听，草稿只保留编辑值和选择范围。
class ProxyRuleValue extends StatefulWidget {
  const ProxyRuleValue(
    this.row, {
    this.enabled = true,
    this.onSubmit,
    this.onChanged,
    super.key,
  });

  final ProxyRuleEditor row;
  final bool enabled;
  final VoidCallback? onSubmit;
  final VoidCallback? onChanged;

  @override
  State<ProxyRuleValue> createState() => _ProxyRuleValueState();
}

class _ProxyRuleValueState extends State<ProxyRuleValue> {
  late final _controller = TextEditingController.fromValue(
    widget.row._edit ?? TextEditingValue(text: widget.row._initial),
  )..addListener(_remember);

  void _remember() => widget.row._edit = _controller.value;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final row = widget.row;
    final gateway = widget.onChanged != null;
    final ipHint = gateway ? '10.0.0.0/16' : '10.0.0.0/16 / 2001:db8::/32';
    return AppTextFormField(
      key: gateway ? null : const ValueKey('proxy-rule-value'),
      controller: _controller,
      focusNode: gateway ? null : row.focusNode,
      enabled: widget.enabled,
      smartPunctuation: !gateway,
      compact: true,
      decoration: AppInputDecoration(
        hintText: row.type == ProxyRuleType.ip ? ipHint : 'example.com',
      ),
      onChanged: gateway ? (_) => widget.onChanged!() : null,
      onFieldSubmitted: widget.onSubmit == null
          ? null
          : (_) {
              if (row.text.isNotEmpty) widget.onSubmit!();
            },
      validator: gateway
          ? null
          : (value) {
              if (value == null || value.trim().isEmpty) return null;
              try {
                ProxyRule(type: row.type, value: value).validate();
              } on StateError catch (e) {
                return e.message.toString().tr;
              }
              return null;
            },
    );
  }
}

extension ProxyRuleEditors on List<ProxyRuleEditor> {
  List<ProxyRule> get draft => [
    for (final row in this)
      if (row.text.isNotEmpty) ProxyRule(type: row.type, value: row.text),
  ];

  Future<List<ProxyRule>?> editBatch({List<ProxyRule> active = const []}) =>
      AppNavigation.dialog<List<ProxyRule>>(
        ProxyRulesBatchDialog(rules: draft, active: active),
      );

  List<(int, ProxyRuleEditor)> filtered(
    String filter, {
    bool keepFocused = false,
  }) {
    final query = filter.trim().toLowerCase();
    late final matchingTypes = {
      for (final type in ProxyRuleType.values)
        if (proxyRuleTypeLabel(type).tr.toLowerCase().contains(query) ||
            (keepFocused && type.name.toLowerCase().contains(query)))
          type,
    };
    return [
      for (final (i, row) in indexed)
        if (query.isEmpty ||
            row.text.toLowerCase().contains(query) ||
            matchingTypes.contains(row.type) ||
            (keepFocused && row._focus?.hasFocus == true))
          (i, row),
    ];
  }

  // A removed field can still own its focus node until the next rebuild.
  void retire() {
    if (isEmpty) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      for (final row in this) {
        row.dispose();
      }
    });
  }
}

int? Function(Key) proxyRowLookup(
  List<(int, ProxyRuleEditor)> visible, {
  int offset = 0,
}) {
  late final indices = {
    for (final (i, entry) in visible.indexed) entry.$2.key: i + offset,
  };
  return (key) => indices[key];
}

List<Widget> proxyRuleActions({
  required TextEditingController filter,
  required Color iconColor,
  required VoidCallback? onAdd,
  required VoidCallback? onBatch,
  String? gatewayId,
  bool showFilter = true,
}) {
  final gateway = gatewayId != null;
  const style = TextStyle(fontSize: AppTheme.inputCompactFontSize);
  return [
    if (showFilter)
      SizedBox(
        width: gateway ? 156 : 136,
        height: AppTheme.inputCompactMinHeight,
        child: shadcn.TextField(
          key: ValueKey(
            gateway
                ? 'global-proxy-filter-rule-$gatewayId'
                : 'proxy-rule-search',
          ),
          controller: filter,
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
          placeholder: Text('筛选规则'.tr, style: style),
          style: style,
          features: [
            shadcn.InputFeature.leading(
              AppIcon(AppIcons.search, size: 13, color: iconColor),
            ),
            if (filter.text.isNotEmpty)
              shadcn.InputFeature.trailing(
                shadcn.WidgetStatesProvider.boundary(
                  child: AppIconButton(
                    key: gateway
                        ? null
                        : const ValueKey('proxy-rule-search-clear'),
                    semanticLabel: '清除筛选'.tr,
                    density: gateway
                        ? shadcn.ButtonDensity.compact
                        : shadcn.ButtonDensity.icon,
                    icon: const AppIcon(AppIcons.x, size: 12),
                    onPressed: filter.clear,
                  ),
                ),
              ),
          ],
        ),
      ),
    shadcn.OutlineButton(
      key: gateway ? ValueKey('global-proxy-add-rule-$gatewayId') : null,
      onPressed: onAdd,
      size: shadcn.ButtonSize.small,
      leading: AppIcon(AppIcons.plus, size: gateway ? 13 : 14),
      child: Text('添加规则'.tr),
    ),
    shadcn.OutlineButton(
      key: ValueKey(
        gateway ? 'global-proxy-batch-rule-$gatewayId' : 'proxy-batch-rules',
      ),
      onPressed: onBatch,
      size: shadcn.ButtonSize.small,
      leading: const AppIcon(AppIcons.squarePen, size: 13),
      child: Text('批量编辑'.tr),
    ),
  ];
}
