import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/cron/cron_schedule.dart';
import 'package:pagashell/domain/ssh/crontab.dart';

CrontabSnapshot _table(String content) => CrontabSnapshot(
  content: content,
  login: 'user',
  serverTime: DateTime.utc(2026, 1, 1),
  zone: 'UTC +0000',
);

void main() {
  test('保留原始行、环境设置、注释、命令和重复项，仅编辑所选任务', () {
    const prefix =
        '  # maintenance\r\n\nSHELL = /bin/sh\nMAILTO="user@example.org"\n'
        '  0\t3 * * *\techo same\r\nCRON_TZ = "Asia/Shanghai"\n';
    const suffix =
        'CRON_TZ=""\n@daily  echo "test # not a comment" \\%foo\n'
        'unrecognized\n';
    const text = '$prefix  0\t3 * * *\techo same\r\n$suffix';
    final table = _table(text);
    expect(table.unparsedLines, 1);
    expect(table.jobs.map((e) => e.lineNumber), [5, 7, 9]);
    expect(table.jobs.map((e) => e.timeZone), [null, 'Asia/Shanghai', null]);
    expect(table.appendTimeZone, isNull);
    expect(table.jobs.last.command, r'echo "test # not a comment" \%foo');
    expect(table.remove(table.jobs[1]), '$prefix$suffix');
    expect(
      table.upsert(
        original: table.jobs[1],
        expression: '0 3 * * *',
        command: 'echo changed',
      ),
      '$prefix  0\t3 * * *\techo changed\r\n$suffix',
    );
    expect(
      table.upsert(
        original: table.jobs.last,
        expression: '@daily',
        command: table.jobs.last.command,
      ),
      text,
    );
    expect(() => table.remove(_table(text).jobs.first), throwsStateError);
  });

  test('首次新增、追加、删除最后一项时保持合法尾换行', () {
    expect(
      _table('').upsert(expression: '0 0 * * *', command: 'echo ok'),
      '0 0 * * * echo ok\n',
    );
    final old = _table('# keep\n@hourly echo last');
    expect(old.remove(old.jobs.first), '# keep\n');
    expect(
      old.upsert(expression: '@reboot', command: 'echo ready'),
      '# keep\n@hourly echo last\n@reboot echo ready\n',
    );
    final only = _table('0 1 * * * test\n');
    expect(only.remove(only.jobs.single), isEmpty);
    expect(_table('CRON_TZ=UTC\n').appendTimeZone, 'UTC');
  });

  test('命令禁止空值、换行与控制字符，保留 shell 字符和百分号语义', () {
    for (final value in ['', '  ', 'a\nb', 'a\rb', 'a\x00', 'a\x1b[1m']) {
      expect(
        () => _table('').upsert(expression: '@daily', command: value),
        throwsFormatException,
      );
    }
    const shell = r'''echo "$HOME" '中文' | sed 's/a/b/g' > /tmp/report 2>&1''';
    expect(
      _table('').upsert(expression: '@daily', command: shell),
      '@daily $shell\n',
    );
    expect(CronJob.sendsInput(r'date +\%Y\%m\%d'), isFalse);
    expect(CronJob.sendsInput(r'date +%Y'), isTrue);
    expect(CronJob.sendsInput(r'echo \\%data'), isTrue);
  });

  test('五段式、英文名称、范围和列表按服务器日历计算', () {
    final rule = CronSchedule.parse('  5,35\t9-17/4  * Jan,Mar MON-fri ');
    expect(rule.frequency, CronFrequency.custom);
    expect(rule.minutes, [5, 35]);
    expect(rule.hours, [9, 13, 17]);
    expect(rule.nextRuns(DateTime.utc(2026, 1, 30, 17, 5)), [
      DateTime.utc(2026, 1, 30, 17, 35),
      DateTime.utc(2026, 3, 2, 9, 5),
      DateTime.utc(2026, 3, 2, 9, 35),
    ]);
    expect(
      CronSchedule.parse('*/7 * * * *')
          .nextRuns(DateTime.utc(2026, 12, 31, 23, 54)),
      [
        DateTime.utc(2026, 12, 31, 23, 56),
        DateTime.utc(2027, 1, 1),
        DateTime.utc(2027, 1, 1, 0, 7),
      ],
    );
  });

  test('周日为 0 或 7，日月与星期条件遵循用户 crontab 的匹配规则', () {
    final sunday = CronSchedule.parse('0 0 * * 0,7,SUN');
    expect(sunday.weekDays, [0]);
    final rule = CronSchedule.parse('0 8 1 * MON');
    expect(rule.eitherDay, isTrue);
    expect(rule.nextRuns(DateTime.utc(2026, 12, 27)), [
      DateTime.utc(2026, 12, 28, 8),
      DateTime.utc(2027, 1, 1, 8),
      DateTime.utc(2027, 1, 4, 8),
    ]);
    expect(CronSchedule.parse('0 8 */2 * MON').eitherDay, isFalse);
  });

  test('闰日预览跨过 2100 年，月末日期不溢出到下月', () {
    final morning = CronSchedule.parse('15 9 * * *');
    expect(
      morning.nextRuns(DateTime.utc(2026, 2, 1, 9, 15, 40)).first,
      DateTime.utc(2026, 2, 2, 9, 15),
    );
    expect(CronSchedule.parse('0 0 29 2 *').nextRuns(DateTime.utc(2096, 3)), [
      DateTime.utc(2104, 2, 29),
      DateTime.utc(2108, 2, 29),
      DateTime.utc(2112, 2, 29),
    ]);
    expect(
      CronSchedule.parse('0 0 31 2 *').nextRuns(DateTime.utc(2026)),
      isEmpty,
    );
    expect(
      CronSchedule.parse('0 0 31 * *').nextRuns(DateTime.utc(2026, 2)).first,
      DateTime.utc(2026, 3, 31),
    );
  });

  test('常用宏和可视化周期识别，不将复杂日期规则简化', () {
    for (final item in {
      '@daily': CronFrequency.daily,
      '@midnight': CronFrequency.daily,
      '@hourly': CronFrequency.hourly,
      '@reboot': CronFrequency.reboot,
      '@weekly': CronFrequency.weekly,
      '@monthly': CronFrequency.monthly,
      '@yearly': CronFrequency.yearly,
      '@annually': CronFrequency.yearly,
      '30 12 29 FEB *': CronFrequency.yearly,
      '30 12 29 2,8 *': CronFrequency.custom,
      '* * * * *': CronFrequency.minutes,
      '*/15 * * * *': CronFrequency.minutes,
      '30 * * * *': CronFrequency.hourly,
      '30 */2 * * *': CronFrequency.hourly,
      '30 9 * * *': CronFrequency.daily,
      '0 10 * * 1,3,5': CronFrequency.weekly,
      '0 10 * * Mon-Fri': CronFrequency.weekly,
      '0 10 31 * *': CronFrequency.monthly,
      '30 9 1 * 1': CronFrequency.custom,
      '0 10 * 5 *': CronFrequency.custom,
    }.entries) {
      expect(
        CronSchedule.parse(item.key).frequency,
        item.value,
        reason: item.key,
      );
    }
    expect(CronSchedule.parse('@reboot').nextRuns(DateTime.utc(2026)), isEmpty);
  });

  test('拒绝 Quartz 字段数、越界值、无效名称、空列表和非法步长', () {
    for (final raw in [
      '',
      '0 1 * *',
      '0 0 10 * * ?',
      '@random',
      '60 * * * *',
      '* 24 * * *',
      '0 0 0 * *',
      '0 0 * 13 *',
      '0 0 * * 8',
      '0 0 * XYZ *',
      '*/0 * * * *',
      '1/2 0 * * *',
      '*/-3 * * * *',
      '*/70 * * * *',
      '3-1 * * * *',
      '1,,3 * * * *',
      '0 0 * * MON\n* * * * *',
      '0 0 * * ?',
    ]) {
      expect(CronSchedule.tryParse(raw), isNull, reason: raw);
    }
  });
}
