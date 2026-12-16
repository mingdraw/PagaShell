import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../domain/ssh/crontab.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../components/app_dialog.dart';
import '../components/app_icon.dart';
import '../components/app_text_form_field.dart';
import '../components/cron_picker.dart';
import '../localization/app_translations.dart';
import '../navigation/app_navigation.dart';
import '../theme/app_theme.dart';

/// The modal keeps its original SSH target and table until it closes. The
/// server checks that baseline again immediately before installing a change.
class CrontabDialog extends StatefulWidget {
  const CrontabDialog({
    required this.table,
    required this.hostname,
    required this.serverTime,
    required this.onSave,
    this.job,
    this.deleting = false,
    super.key,
  }) : assert(!deleting || job != null);

  final CrontabSnapshot table;
  final String hostname;
  final DateTime serverTime;
  final CronJob? job;
  final bool deleting;
  final Future<void> Function(String) onSave;

  @override
  State<CrontabDialog> createState() => _CrontabDialogState();
}

class _CrontabDialogState extends State<CrontabDialog> {
  final _form = GlobalKey<FormState>();
  late final _command = TextEditingController(text: widget.job?.command);
  late String _expression = widget.job?.expression ?? '0 9 * * *';
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _command.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving || (!widget.deleting && !_form.currentState!.validate())) {
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final content = widget.deleting
          ? widget.table.remove(widget.job!)
          : widget.table.upsert(
              original: widget.job,
              expression: _expression,
              command: _command.text,
            );
      await widget.onSave(content);
      if (mounted) {
        setState(() => _saving = false);
        AppNavigation.closeDialog(result: true);
      }
    } on Object catch (failure) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = switch (failure) {
          SshEngineException e => e.message,
          FormatException e => e.message,
          _ => '定时任务保存结果未确认，请刷新后核对',
        };
      });
    }
  }

  Widget _editor() => Form(
    key: _form,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        AppTextFormField(
          key: const ValueKey('cron-command'),
          controller: _command,
          enabled: !_saving,
          autofocus: widget.job == null,
          autovalidateMode: AutovalidateMode.onUserInteraction,
          smartPunctuation: false,
          enableSuggestions: false,
          autocorrect: false,
          minLines: 2,
          maxLines: 4,
          validator: (value) => CronJob.commandError(value ?? '')?.tr,
          onChanged: (_) => setState(() {}),
          decoration: AppInputDecoration(
            labelText: '执行命令'.tr,
            hintText: '例如 /usr/local/bin/backup.sh'.tr,
            helperText: CronJob.sendsInput(_command.text)
                ? r'未转义的 % 会分隔标准输入。需要字面百分号时请写 \%'.tr
                : null,
          ),
        ),
        const SizedBox(height: 16),
        CronPicker(
          value: _expression,
          onChanged: _saving
              ? null
              : (value) => setState(() => _expression = value),
          referenceTime: widget.serverTime,
          timeZoneLabel: widget.table.zone,
          previewMessage: switch (widget.job == null
              ? widget.table.appendTimeZone
              : widget.job!.timeZone) {
            final zone? => '此任务指定了 CRON_TZ=@zone，请按该时区核对时间'.trParams({
              'zone': zone,
            }),
            null => null,
          },
        ),
      ],
    ),
  );

  Widget _confirmation(CronJob job) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        '确定删除第 @line 行的定时任务？保存后立即生效。'.trParams({'line': '${job.lineNumber}'}),
      ),
      const SizedBox(height: 14),
      Text(
        job.expression,
        style: const TextStyle(fontFamily: 'JetBrains Mono', fontSize: 13),
      ),
      const SizedBox(height: 6),
      Text(job.command, style: const TextStyle(fontSize: 13)),
    ],
  );

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final title = widget.deleting
        ? '删除定时任务'
        : widget.job == null
        ? '新增定时任务'
        : '编辑定时任务';
    return PopScope(
      canPop: !_saving,
      child: AppDialog(
        key: const ValueKey('crontab-dialog'),
        title: Text(title.tr),
        maxWidth: AppTheme.crontabDialogMaxWidth,
        scrollable: true,
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                AppIcon(
                  AppIcons.server,
                  size: 14,
                  color: colors.mutedForeground,
                ),
                const SizedBox(width: 7),
                Expanded(
                  child: Text(
                    '${widget.table.login}@${widget.hostname}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 12,
                      color: colors.mutedForeground,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            widget.deleting ? _confirmation(widget.job!) : _editor(),
          ],
        ),
        feedback: _error == null
            ? null
            : Text(
                AppTranslations.error(_error!),
                key: const ValueKey('cron-save-error'),
                style: TextStyle(color: colors.destructive, fontSize: 13),
              ),
        actions: [
          shadcn.OutlineButton(
            key: const ValueKey('cron-cancel'),
            onPressed: _saving
                ? null
                : () => AppNavigation.closeDialog(result: false),
            child: Text('取消'.tr),
          ),
          if (widget.deleting)
            shadcn.DestructiveButton(
              key: const ValueKey('cron-confirm-delete'),
              onPressed: _saving ? null : _save,
              child: Text((_saving ? '正在删除…' : '删除').tr),
            )
          else
            shadcn.PrimaryButton(
              key: const ValueKey('cron-save'),
              onPressed: _saving ? null : _save,
              child: Text((_saving ? '正在保存…' : '保存').tr),
            ),
        ],
      ),
    );
  }
}
