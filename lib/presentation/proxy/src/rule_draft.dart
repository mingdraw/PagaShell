import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../domain/entities/proxy_config.dart';
import '../proxy_rule_editor.dart';

/// 一份面板草稿。折叠的网关在首次展开前不为每条规则创建编辑器。
mixin RuleDraft<W extends StatefulWidget> on State<W> {
  late final ruleSearch = TextEditingController()..addListener(_filterChanged);
  List<ProxyRuleEditor>? _draft;
  List<ProxyRule> get sourceRules;
  List<ProxyRule> get activeRules;
  bool get hasDraft => _draft != null;
  List<ProxyRuleEditor> get rows =>
      _draft ??= sourceRules.map(ProxyRuleEditor.new).toList();

  Object? pendingEdit;
  Timer? saveTimer;
  String? saveError;

  void _filterChanged() {
    if (mounted) setState(() {});
  }

  void resetRows([List<ProxyRule>? rules]) {
    _draft?.retire();
    _draft = rules?.map(ProxyRuleEditor.new).toList();
  }

  void saveLater(int milliseconds, VoidCallback save) {
    saveTimer?.cancel();
    pendingEdit = Object();
    saveTimer = Timer(Duration(milliseconds: milliseconds), save);
  }

  Future<void> editBatch() async {
    final edited = await rows.editBatch(active: activeRules);
    if (edited == null || !mounted) return;
    saveTimer?.cancel();
    setState(() {
      resetRows(edited);
      saveError = null;
    });
    await onBatchChanged();
  }

  FutureOr<void> onBatchChanged();

  @override
  void dispose() {
    saveTimer?.cancel();
    ruleSearch.dispose();
    for (final row in _draft ?? const <ProxyRuleEditor>[]) {
      row.dispose();
    }
    super.dispose();
  }
}
