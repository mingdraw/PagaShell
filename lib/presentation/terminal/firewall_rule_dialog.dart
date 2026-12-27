import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../domain/ssh/firewall.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_radio_card_field.dart';
import '../components/app_select_field.dart';
import '../components/app_text_form_field.dart';
import '../theme/app_theme.dart';
import 'operation_dialog.dart';

/// 创建 Linux 防火墙 TCP/UDP 端口规则的表单弹窗。
class const FirewallRuleDialog({
  required final FirewallBackend backend,
  required final Future<void> Function(List<FirewallRuleInput> inputs) onSubmit,
  super.key,
}) extends StatefulWidget {
  @override
  State<FirewallRuleDialog> createState() => _FirewallRuleDialogState();
}

class _FirewallRuleDialogState
    extends OperationDialogState<FirewallRuleDialog> {
  final _form = GlobalKey<FormState>();
  FirewallAction _action = FirewallAction.allow;
  FirewallProtocol _protocol = FirewallProtocol.tcp;
  final _ipControllers = [TextEditingController()];
  final _portControllers = [TextEditingController()];
  final _priorityController = TextEditingController();
  final _commentController = TextEditingController();

  bool get _showPriority => widget.backend.supportsPriority;
  bool get _showComment => widget.backend.supportsComment;

  @override
  void dispose() {
    for (final field in [
      ..._ipControllers,
      ..._portControllers,
      _priorityController,
      _commentController,
    ]) {
      field.dispose();
    }
    super.dispose();
  }

  void _addRow(List<TextEditingController> rows) {
    if (busy || rows.length >= 16) return;
    setState(() => rows.add(TextEditingController()));
  }

  void _removeRow(List<TextEditingController> rows, int index) {
    if (busy) return;
    setState(() {
      if (rows.length == 1) {
        rows.first.clear();
      } else {
        rows.removeAt(index).dispose();
      }
    });
  }

  List<String>? _collectSources() {
    final normalized = <String>{};
    for (final controller in _ipControllers) {
      final raw = controller.text.trim();
      if (raw.isEmpty) continue;
      for (final part in raw.split(RegExp(r'[,，]'))) {
        final piece = part.trim();
        if (piece.isEmpty) continue;
        final value = FirewallRuleInput.normalizeSource(piece);
        if (value == null) return null;
        normalized.add(value);
      }
    }
    return normalized.isEmpty ? const [''] : normalized.toList();
  }

  List<String>? _collectPorts() {
    final specs = <String>{};
    for (final controller in _portControllers) {
      final raw = controller.text.trim();
      if (raw.isEmpty) continue;
      final parsed = FirewallRuleInput.parsePortSpecs(raw);
      if (parsed == null) return null;
      specs.addAll(parsed);
    }
    return specs.isEmpty ? null : specs.toList();
  }

  Future<void> _submit() async {
    if (busy || !_form.currentState!.validate()) return;
    final sources = _collectSources();
    final ports = _collectPorts();
    if (sources == null || ports == null) return;
    final priority = _showPriority && _priorityController.text.trim().isNotEmpty
        ? int.tryParse(_priorityController.text.trim())
        : null;
    final comment = _showComment ? _commentController.text.trim() : '';

    final inputs = <FirewallRuleInput>[
      for (final source in sources)
        for (final port in ports)
          FirewallRuleInput(
            action: _action,
            protocol: _protocol,
            port: port,
            source: source,
            priority: priority,
            comment: comment,
          ),
    ];
    if (inputs.length > 64) {
      setState(() => error = '单次最多创建 64 条防火墙规则');
      return;
    }

    await runOperation(() => widget.onSubmit(inputs), '防火墙规则操作失败，请刷新列表检查');
  }

  String? _validateIpField(String? value) {
    final raw = value?.trim() ?? '';
    if (raw.isEmpty) return null;
    for (final part in raw.split(RegExp(r'[,，]'))) {
      final piece = part.trim();
      if (piece.isEmpty || FirewallRuleInput.normalizeSource(piece) == null) {
        return 'IP 或网段格式无效，请检查后重试'.tr;
      }
    }
    return null;
  }

  String? _validatePortField(int index, String? value) {
    final raw = value?.trim() ?? '';
    if (raw.isEmpty) {
      final hasAny = _portControllers.any((c) => c.text.trim().isNotEmpty);
      if (!hasAny && index == 0) {
        return '请输入端口号或端口段'.tr;
      }
      return null;
    }
    if (FirewallRuleInput.parsePortSpecs(raw) == null) {
      return '端口格式无效，请输入 1-65535 的端口、逗号列表或端口段'.tr;
    }
    return null;
  }

  List<Widget> _rows({required bool ports}) {
    final rows = ports ? _portControllers : _ipControllers;
    final key = ports ? 'firewall-rule-port' : 'firewall-rule-ip';
    final remove = (ports ? '清空或移除端口' : '清空或移除 IP').tr;
    final hint = ports
        ? '例如：80、80,443 或 8080-8089'
        : '例如：172.16.10.11、172.16.0.0/24、2001:db8::1 或 2001:db8::/64';
    return [
      _sectionLabel((ports ? '端口' : 'IP').tr),
      const SizedBox(height: 6),
      for (var i = 0; i < rows.length; i++) ...[
        if (i > 0) const SizedBox(height: 8),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: AppTextFormField(
                key: ValueKey('$key-$i'),
                controller: rows[i],
                enabled: !busy,
                autofocus: ports && i == 0,
                enableSuggestions: false,
                autocorrect: false,
                smartPunctuation: false,
                validator: ports
                    ? (value) => _validatePortField(i, value)
                    : _validateIpField,
                onFieldSubmitted: ports ? (_) => unawaited(_submit()) : null,
                decoration: AppInputDecoration(hintText: hint.tr),
              ),
            ),
            const SizedBox(width: 6),
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: AppIconButton(
                key: ValueKey('$key-remove-$i'),
                semanticLabel: remove,
                tooltip: remove,
                onPressed: busy ? null : () => _removeRow(rows, i),
                icon: const AppIcon(AppIcons.trash2, size: 15),
              ),
            ),
          ],
        ),
      ],
      const SizedBox(height: 8),
      Align(
        alignment: Alignment.centerLeft,
        child: shadcn.OutlineButton(
          key: ValueKey('$key-add'),
          leading: const AppIcon(AppIcons.plus, size: 16),
          onPressed: busy || rows.length >= 16 ? null : () => _addRow(rows),
          child: Text('添加'.tr),
        ),
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    return operationDialog(
      title: '创建规则',
      progress: '正在创建防火墙规则…',
      confirmKey: const ValueKey('firewall-rule-submit'),
      confirmLabel: '创建',
      destructive: false,
      onConfirm: _submit,
      content: Form(
        key: _form,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AppRadioCardField<FirewallAction>(
              key: const ValueKey('firewall-rule-action'),
              label: '动作'.tr,
              initialValue: _action,
              items: [
                AppRadioCardOption(
                  value: FirewallAction.allow,
                  icon: AppIcons.circleCheck,
                  child: Text('允许'.tr),
                ),
                AppRadioCardOption(
                  value: FirewallAction.deny,
                  icon: AppIcons.circleX,
                  child: Text('拒绝'.tr),
                ),
              ],
              onChanged: busy
                  ? null
                  : (value) => setState(() => _action = value),
            ),
            const SizedBox(height: 16),
            AppSelectField<FirewallProtocol>(
              key: const ValueKey('firewall-rule-protocol'),
              label: '协议'.tr,
              initialValue: _protocol,
              items: [
                for (final protocol in FirewallProtocol.values)
                  AppSelectOption(value: protocol, child: Text(protocol.label)),
              ],
              onChanged: busy
                  ? null
                  : (value) {
                      if (value != null) setState(() => _protocol = value);
                    },
            ),
            const SizedBox(height: 16),
            ..._rows(ports: false),
            const SizedBox(height: 6),
            Text(
              '留空表示应用于任何位置（IPv4 与 IPv6）'.tr,
              style: TextStyle(fontSize: 12, color: colors.mutedForeground),
            ),
            const SizedBox(height: 16),
            ..._rows(ports: true),
            if (_showPriority) ...[
              const SizedBox(height: 16),
              AppTextFormField(
                key: const ValueKey('firewall-rule-priority'),
                controller: _priorityController,
                enabled: !busy,
                enableSuggestions: false,
                autocorrect: false,
                smartPunctuation: false,
                validator: (value) {
                  if (!FirewallRuleInput.isValidPriority(value ?? '')) {
                    return '优先级范围需在 -32768 到 32767 之间'.tr;
                  }
                  return null;
                },
                decoration: AppInputDecoration(
                  labelText: '优先级'.tr,
                  hintText: '-32768 ~ 32767',
                  helperText: '留空使用默认规则；填写优先级或限制 IP/拒绝时使用富规则'.tr,
                ),
              ),
            ],
            if (_showComment) ...[
              const SizedBox(height: 16),
              AppTextFormField(
                key: const ValueKey('firewall-rule-comment'),
                controller: _commentController,
                enabled: !busy,
                enableSuggestions: false,
                autocorrect: false,
                smartPunctuation: false,
                validator: (value) =>
                    FirewallRuleInput.validateComment(value ?? '')?.tr,
                decoration: AppInputDecoration(
                  labelText: '描述'.tr,
                  hintText: '可选，用于备注规则用途'.tr,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _sectionLabel(String label) => Text(
    label,
    style: const TextStyle(
      fontSize: AppTheme.inputFontSize,
      fontWeight: FontWeight.w500,
    ),
  );
}
