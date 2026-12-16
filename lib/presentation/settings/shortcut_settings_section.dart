import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/settings/settings_controller.dart';
import '../../domain/entities/shortcut_chord.dart';
import '../components/app_dialog.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_text_form_field.dart';
import '../navigation/app_navigation.dart';
import '../navigation/app_notice.dart';
import '../theme/app_theme.dart';
import 'settings_page_layout.dart';
import 'shortcut_bindings.dart';

String _commandLabel(AppShortcut command) => command.tabIndex == null
    ? command.label.tr
    : command.label.trParams({'number': '${command.tabIndex! + 1}'});

String _bindingLabel(AppShortcutBindings bindings, AppShortcut command) {
  final label = bindings.label(command);
  return label.isEmpty ? '未绑定'.tr : label;
}

String _issueMessage(ShortcutIssue issue) => switch (issue.kind) {
  ShortcutIssueKind.unsupported => '请使用修饰键加一个按键，或使用 F1–F12。'.tr,
  ShortcutIssueKind.reserved => '此组合键已由系统或其他内置操作保留。'.tr,
  ShortcutIssueKind.conflict => '此组合键已分配给「@command」。'.trParams({
    'command': _commandLabel(issue.conflict!),
  }),
};

class ShortcutSettingsSection extends StatefulWidget {
  const ShortcutSettingsSection({required this.settings, super.key});

  final SettingsController settings;

  @override
  State<ShortcutSettingsSection> createState() =>
      _ShortcutSettingsSectionState();
}

class _ShortcutSettingsSectionState extends State<ShortcutSettingsSection> {
  final _search = TextEditingController();

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<void> _edit(AppShortcut command) => AppNavigation.dialog<void>(
    _ShortcutEditor(command: command, settings: widget.settings),
    barrierDismissible: false,
  );

  Future<void> _reset(AppShortcut command) async {
    try {
      await widget.settings.updateShortcut(command, null);
    } on ShortcutIssue catch (issue) {
      if (mounted) AppNotice.error(_issueMessage(issue));
    } on Object {
      if (mounted) AppNotice.error('保存失败，请重试');
    }
  }

  Future<void> _resetAll() async {
    final confirmed = await AppNavigation.dialog<bool>(
      AppDialog(
        title: Text('全部恢复默认'.tr),
        content: Text('将所有快捷键恢复为此平台的默认值？'.tr),
        actions: [
          shadcn.OutlineButton(
            onPressed: () => AppNavigation.closeDialog(result: false),
            child: Text('取消'.tr),
          ),
          shadcn.PrimaryButton(
            key: const ValueKey('shortcut-confirm-reset-all'),
            onPressed: () => AppNavigation.closeDialog(result: true),
            child: Text('恢复默认'.tr),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    try {
      await widget.settings.resetShortcuts();
    } on Object {
      if (mounted) AppNotice.error('保存失败，请重试');
    }
  }

  String _normalize(String value) =>
      value.toLowerCase().replaceAll(RegExp(r'\s+'), '');

  @override
  Widget build(BuildContext context) => Obx(() {
    final bindings = shortcutBindingsOf(context);
    final editable =
        widget.settings.isLoaded.value &&
        !widget.settings.savingShortcuts.value;
    final query = _normalize(_search.text);
    final rows = AppShortcut.values
        .where(
          (command) =>
              command.availableOn(bindings.platform) &&
              _normalize(
                [
                  _commandLabel(command),
                  command.group.label.tr,
                  _bindingLabel(bindings, command),
                  bindings.label(command, symbols: false),
                  command.id,
                ].join(' '),
              ).contains(query),
        )
        .toList(growable: false);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 16,
      children: [
        LayoutBuilder(
          builder: (context, constraints) {
            final search = AppTextFormField(
              key: const ValueKey('shortcut-reference-search'),
              controller: _search,
              decoration: AppInputDecoration(hintText: '搜索命令或快捷键'.tr),
              onChanged: (_) => setState(() {}),
            );
            final reset = shadcn.OutlineButton(
              key: const ValueKey('shortcut-reset-all'),
              enabled: editable && bindings.overrides.isNotEmpty,
              onPressed: _resetAll,
              size: shadcn.ButtonSize.small,
              child: Text('全部恢复默认'.tr),
            );
            return constraints.maxWidth < 360
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 8,
                    children: [
                      search,
                      Align(
                        alignment: AlignmentDirectional.centerEnd,
                        child: reset,
                      ),
                    ],
                  )
                : Row(
                    spacing: 8,
                    children: [
                      Expanded(child: search),
                      reset,
                    ],
                  );
          },
        ),
        if (rows.isEmpty) SettingsSectionCard(child: Text('无匹配快捷键'.tr)),
        for (final group in ShortcutGroup.values)
          if (rows.any((row) => row.group == group))
            SettingsSectionCard(
              title: group.label,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: 4,
                children: [
                  for (final command in rows.where((row) => row.group == group))
                    _row(context, bindings, command, editable: editable),
                ],
              ),
            ),
      ],
    );
  });

  Widget _row(
    BuildContext context,
    AppShortcutBindings bindings,
    AppShortcut command, {
    required bool editable,
  }) {
    final label = _commandLabel(command);
    final keys = _bindingLabel(bindings, command);
    final changed = bindings.overrides.containsKey(command.id);
    final changeLabel = '修改「@command」的快捷键'.trParams({'command': label});
    final resetLabel = '恢复「@command」的默认快捷键'.trParams({'command': label});
    return LayoutBuilder(
      builder: (context, constraints) {
        final compact = constraints.maxWidth < 355;
        final actions = ConstrainedBox(
          constraints: BoxConstraints(
            maxWidth: constraints.maxWidth * (compact ? 1 : .6),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 4,
            children: [
              Flexible(
                child: Semantics(
                  label: changeLabel,
                  child: shadcn.OutlineButton(
                    key: ValueKey('shortcut-edit-${command.id}'),
                    enabled: editable,
                    onPressed: () => _edit(command),
                    size: shadcn.ButtonSize.small,
                    trailing: const AppIcon(AppIcons.pencil, size: 13),
                    child: Text(keys, overflow: TextOverflow.ellipsis),
                  ),
                ),
              ),
              SizedBox.square(
                dimension: 28,
                child: changed
                    ? AppIconButton(
                        key: ValueKey('shortcut-reset-${command.id}'),
                        semanticLabel: resetLabel,
                        tooltip: resetLabel,
                        onPressed: editable ? () => _reset(command) : null,
                        icon: const AppIcon(AppIcons.rotateCw, size: 14),
                      )
                    : null,
              ),
            ],
          ),
        );
        return compact
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: 4,
                children: [
                  Text(label),
                  Align(
                    alignment: AlignmentDirectional.centerEnd,
                    child: actions,
                  ),
                ],
              )
            : Row(
                spacing: 12,
                children: [
                  Expanded(child: Text(label)),
                  actions,
                ],
              );
      },
    );
  }
}

class _ShortcutEditor extends StatefulWidget {
  const _ShortcutEditor({required this.command, required this.settings});

  final AppShortcut command;
  final SettingsController settings;

  @override
  State<_ShortcutEditor> createState() => _ShortcutEditorState();
}

class _ShortcutEditorState extends State<_ShortcutEditor> {
  final _captureFocus = FocusNode(debugLabel: 'shortcut capture');
  ShortcutChord? _chord;
  ShortcutIssue? _issue;
  bool _saving = false;
  bool _saveFailed = false;

  @override
  void dispose() {
    _captureFocus.dispose();
    super.dispose();
  }

  KeyEventResult _capture(FocusNode node, KeyEvent event) {
    final key = event.logicalKey;
    if (_saving || key == LogicalKeyboardKey.escape) {
      return KeyEventResult.ignored;
    }
    if (key == LogicalKeyboardKey.tab &&
        (keyboardShortcutModifiers(HardwareKeyboard.instance) &
                (ShortcutChord.control |
                    ShortcutChord.alt |
                    ShortcutChord.meta)) ==
            0) {
      return KeyEventResult.ignored;
    }
    if (event is KeyDownEvent &&
        !event.synthesized &&
        !isShortcutModifier(key)) {
      final bindings = shortcutBindingsOf(context);
      final chord = bindings.capture(widget.command, event);
      setState(() {
        _chord = chord;
        _issue = bindings.isAltGrText(event)
            ? const ShortcutIssue(ShortcutIssueKind.reserved)
            : bindings.issueFor(widget.command, chord);
        _saveFailed = false;
      });
    }
    return KeyEventResult.handled;
  }

  Future<void> _save() async {
    final chord = _chord;
    if (_saving || chord == null || _issue != null) return;
    setState(() {
      _saving = true;
      _saveFailed = false;
    });
    try {
      await widget.settings.updateShortcut(widget.command, chord);
      if (mounted) AppNavigation.closeDialog<void>();
    } on ShortcutIssue catch (issue) {
      if (mounted) setState(() => _issue = issue);
    } on Object {
      if (mounted) setState(() => _saveFailed = true);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final bindings = shortcutBindingsOf(context);
    final chord = _chord;
    final error = _issue != null
        ? _issueMessage(_issue!)
        : _saveFailed
        ? '保存失败，请重试'.tr
        : null;
    return Focus(
      onKeyEvent: (_, event) {
        if (event.logicalKey != LogicalKeyboardKey.escape) {
          return KeyEventResult.ignored;
        }
        if (!_saving && event is KeyDownEvent) {
          AppNavigation.closeDialog<void>();
        }
        return KeyEventResult.handled;
      },
      child: AppDialog(
        maxWidth: 440,
        title: Text('修改快捷键'.tr),
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 10,
          children: [
            Text(_commandLabel(widget.command)),
            Text(
              '当前：@keys'.trParams({
                'keys': _bindingLabel(bindings, widget.command),
              }),
              style: TextStyle(color: colors.mutedForeground, fontSize: 12),
            ),
            Focus(
              key: const ValueKey('shortcut-capture'),
              autofocus: true,
              focusNode: _captureFocus,
              onFocusChange: (_) => setState(() {}),
              onKeyEvent: _capture,
              child: Semantics(
                liveRegion: true,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: _captureFocus.requestFocus,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      border: Border.all(
                        color: _captureFocus.hasFocus
                            ? colors.ring
                            : AppTheme.border(context),
                      ),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.all(14),
                      child: Text(
                        chord == null
                            ? '按下新的组合键…'.tr
                            : chord.isUnbound
                            ? '未绑定'.tr
                            : bindings.format(chord),
                        textAlign: TextAlign.center,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
        feedback: error == null
            ? null
            : Semantics(
                liveRegion: true,
                child: Text(error, style: TextStyle(color: colors.destructive)),
              ),
        actions: [
          if (widget.command.isTool &&
              bindings.effective(widget.command).isNotEmpty)
            shadcn.GhostButton(
              key: const ValueKey('shortcut-unbind'),
              enabled: !_saving && chord?.isUnbound != true,
              onPressed: () => setState(() {
                _chord = ShortcutChord.unbound;
                _issue = null;
                _saveFailed = false;
              }),
              child: Text('清除绑定'.tr),
            ),
          shadcn.OutlineButton(
            enabled: !_saving,
            onPressed: () => AppNavigation.closeDialog<void>(),
            child: Text('取消'.tr),
          ),
          shadcn.PrimaryButton(
            key: const ValueKey('shortcut-save'),
            enabled: chord != null && _issue == null && !_saving,
            onPressed: _save,
            child: Text('保存'.tr),
          ),
        ],
      ),
    );
  }
}
