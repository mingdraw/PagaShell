import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../domain/cron/cron_schedule.dart';
import 'app_icon.dart';
import 'app_select_field.dart';
import 'app_text_form_field.dart';
import 'cron_description.dart';

/// 可直接嵌入 Form 的 cron 选择器。支持预设点选、原文编辑和执行时间预览。
///
/// [onChanged] 包括手写过程中的草稿，提交前通过 FormState.validate 校验。
/// 传入新的 [value] 时重新识别周期，已有表达式在用户修改之前保持原样。
///
/// ```dart
/// CronPicker(
///   value: expression,
///   onChanged: (value) => setState(() => expression = value),
/// )
/// ```
class CronPicker extends StatefulWidget {
  const CronPicker({
    required this.value,
    required this.onChanged,
    this.referenceTime,
    this.timeZoneLabel,
    this.previewMessage,
    super.key,
  });

  final String value;
  final ValueChanged<String>? onChanged;

  /// 以调用方的日历时间推算，默认用本机当前时间。
  final DateTime? referenceTime;
  final String? timeZoneLabel;

  /// 无法确定调度时区时，可用此提示代替具体时间。
  final String? previewMessage;
  bool get enabled => onChanged != null;

  @override
  State<CronPicker> createState() => _CronPickerState();
}

class _CronPickerState extends State<CronPicker> {
  late TextEditingController _expression;
  late CronFrequency _frequency;
  int _minute = 0;
  int _hour = 9;
  int _day = 1;
  int _month = 1;
  int _interval = 5;
  int _hourStep = 1;
  Set<int> _week = {1};
  late String _lastText;

  // A leap year includes every date that a yearly schedule can select.
  int get _lastDay => DateTime.utc(2000, _month + 1, 0).day;

  @override
  void initState() {
    super.initState();
    _expression = TextEditingController(text: widget.value);
    _sync(widget.value);
  }

  @override
  void didUpdateWidget(CronPicker oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.value != oldWidget.value && widget.value != _expression.text) {
      // 外部回填不能通过输入框的监听器在构建期间触发 Form.didChange。
      final previous = _expression;
      _expression = TextEditingController(text: widget.value);
      _sync(widget.value);
      WidgetsBinding.instance.addPostFrameCallback((_) => previous.dispose());
    }
  }

  @override
  void dispose() {
    _expression.dispose();
    super.dispose();
  }

  void _sync(String text) {
    _lastText = text;
    final schedule = CronSchedule.tryParse(text);
    _frequency = schedule?.frequency ?? CronFrequency.custom;
    _readValues(schedule);
  }

  void _readValues(CronSchedule? schedule) {
    if (schedule == null || schedule.onReboot) return;
    if (schedule.minutes.length == 1) _minute = schedule.minutes.first;
    if (schedule.hours.length == 1) _hour = schedule.hours.first;
    if (schedule.monthDays.length == 1) _day = schedule.monthDays.first;
    if (schedule.months.length == 1) _month = schedule.months.first;
    if (schedule.frequency == CronFrequency.minutes) {
      _interval = schedule.minuteStep;
    }
    if (schedule.frequency == CronFrequency.hourly) {
      _hourStep = schedule.hourStep;
    }
    if (schedule.frequency == CronFrequency.weekly) {
      _week = schedule.weekDays.toSet();
    }
  }

  void _change(VoidCallback change) {
    final previous = _expression.text;
    setState(() {
      change();
      if (_frequency == CronFrequency.yearly && _day > _lastDay) {
        _day = _lastDay;
      }
      final weekdays = _week.toList()..sort();
      final expression = switch (_frequency) {
        CronFrequency.minutes when _interval == 60 => '0 * * * *',
        CronFrequency.minutes =>
          _interval == 1 ? '* * * * *' : '*/$_interval * * * *',
        CronFrequency.hourly when _hourStep == 24 => '$_minute 0 * * *',
        CronFrequency.hourly =>
          _hourStep == 1 ? '$_minute * * * *' : '$_minute */$_hourStep * * *',
        CronFrequency.daily => '$_minute $_hour * * *',
        CronFrequency.weekly => '$_minute $_hour * * ${weekdays.join(',')}',
        CronFrequency.monthly => '$_minute $_hour $_day * *',
        CronFrequency.yearly => '$_minute $_hour $_day $_month *',
        CronFrequency.reboot => '@reboot',
        CronFrequency.custom => null,
      };
      if (expression != null) {
        _lastText = expression;
        _expression.text = expression;
      }
    });
    if (_expression.text != previous) widget.onChanged?.call(_expression.text);
  }

  String _label(CronFrequency value) => switch (value) {
    CronFrequency.minutes => '按分钟'.tr,
    CronFrequency.hourly => '按小时'.tr,
    CronFrequency.daily => '每天'.tr,
    CronFrequency.weekly => '每周'.tr,
    CronFrequency.monthly => '每月'.tr,
    CronFrequency.yearly => '每年'.tr,
    CronFrequency.reboot => '系统启动时'.tr,
    CronFrequency.custom => '自定义周期'.tr,
  };

  Widget _number(
    String id,
    String label,
    int value,
    int min,
    int max,
    ValueChanged<int> update,
  ) => AppSelectField<int>(
    key: ValueKey('cron-$id'),
    label: label,
    initialValue: value,
    items: [
      for (var n = min; n <= max; n++)
        AppSelectOption(value: n, child: Text(twoDigits(n))),
    ],
    onChanged: !widget.enabled
        ? null
        : (next) {
            if (next != null) _change(() => update(next));
          },
  );

  Widget _period() {
    final frequency = AppSelectField<CronFrequency>(
      key: const ValueKey('cron-frequency'),
      label: '执行周期'.tr,
      initialValue: _frequency,
      items: [
        for (final value in CronFrequency.values)
          AppSelectOption(value: value, child: Text(_label(value))),
      ],
      onChanged: !widget.enabled
          ? null
          : (value) {
              if (value == null || value == _frequency) return;
              _change(() => _frequency = value);
            },
    );
    final yearly = _frequency == CronFrequency.yearly;
    final atTime =
        _frequency == CronFrequency.daily ||
        _frequency == CronFrequency.weekly ||
        _frequency == CronFrequency.monthly ||
        yearly;
    final numbers = [
      if (_frequency == CronFrequency.minutes)
        _number('interval', '间隔分钟数'.tr, _interval, 1, 60, (n) => _interval = n),
      if (_frequency == CronFrequency.hourly)
        _number(
          'hour-step',
          '间隔小时数'.tr,
          _hourStep,
          1,
          24,
          (n) => _hourStep = n,
        ),
      if (yearly) _number('month', '月份'.tr, _month, 1, 12, (n) => _month = n),
      if (_frequency == CronFrequency.monthly || yearly)
        _number(
          'day',
          '日期'.tr,
          _day,
          1,
          yearly ? _lastDay : 31,
          (n) => _day = n,
        ),
      if (atTime) _number('hour', '小时'.tr, _hour, 0, 23, (n) => _hour = n),
      if (atTime || _frequency == CronFrequency.hourly)
        _number('minute', '分钟'.tr, _minute, 0, 59, (n) => _minute = n),
    ];
    if (numbers.isEmpty) return frequency;
    Widget row(List<Widget> fields) => Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final field in fields) ...[
          if (field != fields.first) const SizedBox(width: 8),
          Expanded(child: field),
        ],
      ],
    );
    return LayoutBuilder(
      builder: (context, bounds) {
        if (bounds.maxWidth < 420 || yearly) {
          return Column(
            children: [
              frequency,
              const SizedBox(height: 10),
              if (numbers.length > 2 &&
                  bounds.maxWidth < 90 * numbers.length) ...[
                row(numbers.sublist(0, numbers.length - 2)),
                const SizedBox(height: 10),
                row(numbers.sublist(numbers.length - 2)),
              ] else
                row(numbers),
            ],
          );
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(flex: 2, child: frequency),
            const SizedBox(width: 12),
            Expanded(flex: 3, child: row(numbers)),
          ],
        );
      },
    );
  }

  Widget _weekdays() => LayoutBuilder(
    builder: (context, constraints) {
      final columns = constraints.maxWidth >= 370 ? 7 : 4;
      return Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          for (final day in const [1, 2, 3, 4, 5, 6, 0])
            SizedBox(
              width: (constraints.maxWidth - (columns - 1) * 6) / columns,
              child: Semantics(
                selected: _week.contains(day),
                child: shadcn.Button(
                  key: ValueKey('cron-weekday-$day'),
                  alignment: Alignment.center,
                  style:
                      (_week.contains(day)
                              ? const shadcn.ButtonStyle.primary()
                              : const shadcn.ButtonStyle.outline())
                          .copyWith(
                            padding: (_, _, _) => const EdgeInsets.symmetric(
                              vertical: 7,
                              horizontal: 3,
                            ),
                          ),
                  onPressed: !widget.enabled
                      ? null
                      : () => _change(() {
                          if (!_week.contains(day)) {
                            _week.add(day);
                          } else if (_week.length > 1) {
                            _week.remove(day);
                          }
                        }),
                  child: Text(
                    cronWeekday(day),
                    style: const TextStyle(fontSize: 12),
                  ),
                ),
              ),
            ),
        ],
      );
    },
  );

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    CronSchedule? schedule;
    String? error;
    try {
      schedule = CronSchedule.parse(_expression.text);
    } on FormatException catch (e) {
      error = e.message.tr;
    }
    final now = widget.referenceTime ?? DateTime.now();
    final next = schedule?.nextRuns(now) ?? const <DateTime>[];
    if (schedule != null && !schedule.onReboot && next.isEmpty) {
      error = '此日期组合没有可执行的时间'.tr;
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _period(),
        if (_frequency == CronFrequency.weekly) ...[
          const SizedBox(height: 10),
          _weekdays(),
        ],
        if ((_frequency == CronFrequency.monthly && _day > 28) ||
            (_frequency == CronFrequency.yearly &&
                _month == 2 &&
                _day == 29)) ...[
          const SizedBox(height: 6),
          Text(
            _frequency == CronFrequency.monthly
                ? '没有该日期的月份将跳过'.tr
                : '仅在闰年执行'.tr,
            style: TextStyle(fontSize: 12, color: colors.mutedForeground),
          ),
        ],
        const SizedBox(height: 16),
        KeyedSubtree(
          key: ObjectKey(_expression),
          child: AppTextFormField(
            key: const ValueKey('cron-expression'),
            controller: _expression,
            enabled: widget.enabled,
            autocorrect: false,
            enableSuggestions: false,
            smartPunctuation: false,
            autovalidateMode: AutovalidateMode.always,
            validator: (_) => error,
            decoration: AppInputDecoration(
              labelText: 'Cron 表达式'.tr,
              labelTrailing: Text(
                '分  时  日  月  星期'.tr,
                style: TextStyle(fontSize: 11, color: colors.mutedForeground),
              ),
              hintText: '0 9 * * 1-5',
              helperText: _frequency == CronFrequency.custom
                  ? '支持 *、范围 1-5、列表 1,3,5 和步长 */10'.tr
                  : null,
            ),
            onChanged: (text) {
              if (_lastText == text) return;
              setState(() => _sync(text));
              widget.onChanged?.call(text);
            },
          ),
        ),
        if (schedule != null && error == null) ...[
          const SizedBox(height: 14),
          _preview(schedule, next, widget.timeZoneLabel ?? now.timeZoneName),
        ],
      ],
    );
  }

  Widget _preview(CronSchedule schedule, List<DateTime> next, String zone) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final muted = TextStyle(fontSize: 12, color: colors.mutedForeground);
    return DecoratedBox(
      key: const ValueKey('cron-preview'),
      decoration: BoxDecoration(
        color: colors.muted.withValues(alpha: .5),
        border: Border.all(color: colors.border),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const AppIcon(AppIcons.calendarClock, size: 16),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    schedule.description,
                    style: const TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            if (!schedule.onReboot) ...[
              const SizedBox(height: 8),
              if (widget.previewMessage case final message?)
                Text(message, style: muted)
              else ...[
                Text('预计执行时间 · @zone'.trParams({'zone': zone}), style: muted),
                const SizedBox(height: 5),
                Wrap(
                  spacing: 20,
                  runSpacing: 5,
                  children: [
                    for (final date in next)
                      Text(
                        date
                            .toIso8601String()
                            .substring(0, 16)
                            .replaceFirst('T', ' '),
                        style: const TextStyle(
                          fontSize: 12,
                          fontFeatures: [FontFeature.tabularFigures()],
                        ),
                      ),
                  ],
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}
