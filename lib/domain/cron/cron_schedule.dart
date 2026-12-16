/// Five-field cron rules and common aliases. Previews use the supplied
/// calendar fields without converting them to the desktop's local timezone.
class CronSchedule {
  CronSchedule._(this.expression, this._parts, this._values);

  static const _aliases = {
    '@yearly': '0 0 1 1 *',
    '@annually': '0 0 1 1 *',
    '@monthly': '0 0 1 * *',
    '@weekly': '0 0 * * 0',
    '@daily': '0 0 * * *',
    '@midnight': '0 0 * * *',
    '@hourly': '0 * * * *',
  };
  static const _months = [
    'JAN',
    'FEB',
    'MAR',
    'APR',
    'MAY',
    'JUN',
    'JUL',
    'AUG',
    'SEP',
    'OCT',
    'NOV',
    'DEC',
  ];
  static const _days = ['SUN', 'MON', 'TUE', 'WED', 'THU', 'FRI', 'SAT'];
  static const _limits = [(0, 59), (0, 23), (1, 31), (1, 12), (0, 7)];
  static const _errors = [
    '分钟范围为 0–59',
    '小时范围为 0–23',
    '日期范围为 1–31',
    '月份范围为 1–12 或 JAN–DEC',
    '星期范围为 0–7 或 SUN–SAT',
  ];
  static final _space = RegExp(r'[ \t]+');
  static final _digits = RegExp(r'^[0-9]+$');
  static final _step = RegExp(r'^\*/[0-9]+$');

  final String expression;
  final List<String> _parts;
  final List<List<int>> _values;

  bool get onReboot => expression == '@reboot';
  List<int> get minutes => _values[0];
  List<int> get hours => _values[1];
  List<int> get monthDays => _values[2];
  List<int> get months => _values[3];
  List<int> get weekDays => _values[4];
  bool get eitherDay =>
      !onReboot && !_parts[2].startsWith('*') && !_parts[4].startsWith('*');

  factory CronSchedule.parse(String raw) {
    if (raw.length > 512 || raw.contains(RegExp(r'[\r\n\x00]'))) {
      throw const FormatException('请输入单行 cron 表达式');
    }
    final expression = raw.trim().replaceAll(_space, ' ');
    if (expression == '@reboot') {
      return CronSchedule._(expression, const [], const [[], [], [], [], []]);
    }
    final parts = (_aliases[expression] ?? expression).split(' ');
    if (parts.length != 5) {
      throw const FormatException('需要五段表达式，顺序为分、时、日、月、星期');
    }
    final values = [for (var i = 0; i < 5; i++) _field(parts[i], i)];
    return CronSchedule._(expression, parts, values);
  }

  static CronSchedule? tryParse(String raw) {
    try {
      return CronSchedule.parse(raw);
    } on FormatException {
      return null;
    }
  }

  static List<int> _field(String input, int index) {
    final (min, max) = _limits[index];
    Never invalid() => throw FormatException(_errors[index]);
    int number(String text) {
      if (_digits.hasMatch(text)) {
        final value = int.tryParse(text);
        return value != null && value >= min && value <= max
            ? value
            : invalid();
      }
      final names = switch (index) {
        3 => _months,
        4 => _days,
        _ => const <String>[],
      };
      final pos = names.indexOf(text.toUpperCase());
      return pos < 0 ? invalid() : pos + min;
    }

    final values = <int>{};
    for (final piece in input.split(',')) {
      final pair = piece.split('/');
      final range = pair.first.split('-');
      if (pair.length > 2 || range.length > 2) invalid();
      final wildcard = pair.first == '*';
      final first = wildcard ? min : number(range.first);
      final last = wildcard ? max : number(range.last);
      if (last < first) invalid();
      var step = 1;
      if (pair.length == 2) {
        if (!wildcard && range.length == 1) invalid();
        step = _digits.hasMatch(pair.last) ? int.tryParse(pair.last) ?? 0 : 0;
        if (step < 1 || step > max - min + 1) {
          throw const FormatException('步长必须是字段范围内的正整数');
        }
      }
      for (var value = first; value <= last; value += step) {
        values.add(index == 4 && value == 7 ? 0 : value);
      }
    }
    return List.unmodifiable(values.toList()..sort());
  }

  /// Presets only match forms that can be edited without losing restrictions.
  CronFrequency get frequency {
    if (onReboot) return CronFrequency.reboot;
    final [minute, hour, day, month, week] = _parts;
    if (month != '*') {
      if (week == '*' &&
          _digits.hasMatch(minute) &&
          _digits.hasMatch(hour) &&
          _digits.hasMatch(day) &&
          (_digits.hasMatch(month) || _months.contains(month.toUpperCase()))) {
        return CronFrequency.yearly;
      }
      return CronFrequency.custom;
    }
    if (week == '*' && day == '*') {
      if (hour == '*' && (minute == '*' || _step.hasMatch(minute))) {
        return CronFrequency.minutes;
      }
      if (_digits.hasMatch(minute) && (hour == '*' || _step.hasMatch(hour))) {
        return CronFrequency.hourly;
      }
    }
    if (!_digits.hasMatch(minute) || !_digits.hasMatch(hour)) {
      return CronFrequency.custom;
    }
    if (day == '*') {
      return week == '*' ? CronFrequency.daily : CronFrequency.weekly;
    }
    if (week == '*' && _digits.hasMatch(day)) return CronFrequency.monthly;
    return CronFrequency.custom;
  }

  int get minuteStep => _interval(0);
  int get hourStep => _interval(1);

  int _interval(int index) => !onReboot && _step.hasMatch(_parts[index])
      ? int.parse(_parts[index].substring(2))
      : 1;

  /// Strictly after [now]. Walk dates and allowed times rather than every
  /// minute. A leap day can be eight years away across a century boundary.
  List<DateTime> nextRuns(DateTime now, {int count = 3}) {
    if (onReboot || count <= 0) return const [];
    final runs = <DateTime>[];
    final start = DateTime.utc(
      now.year,
      now.month,
      now.day,
      now.hour,
      now.minute,
    );
    final endYear = now.year + 8 * count;
    for (var year = now.year; year <= endYear; year++) {
      for (final month in months) {
        if (year == now.year && month < now.month) continue;
        final lastDay = DateTime.utc(year, month + 1, 0).day;
        final today = year == now.year && month == now.month;
        for (var day = today ? now.day : 1; day <= lastDay; day++) {
          final date = DateTime.utc(year, month, day);
          final dom = monthDays.contains(day);
          final dow = weekDays.contains(date.weekday % 7);
          if (!(eitherDay ? dom || dow : dom && dow)) continue;
          for (final hour in hours) {
            if (today && day == now.day && hour < now.hour) continue;
            for (final minute in minutes) {
              final run = DateTime.utc(year, month, day, hour, minute);
              if (run.isAfter(start)) runs.add(run);
              if (runs.length == count) return runs;
            }
          }
        }
      }
    }
    return runs;
  }
}

enum CronFrequency {
  minutes,
  hourly,
  daily,
  weekly,
  monthly,
  yearly,
  reboot,
  custom,
}
