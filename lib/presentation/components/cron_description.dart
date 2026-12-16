import 'package:get/get.dart';

import '../../domain/cron/cron_schedule.dart';

String cronWeekday(int day) =>
    const ['周日', '周一', '周二', '周三', '周四', '周五', '周六'][day].tr;

String twoDigits(int value) => value.toString().padLeft(2, '0');

extension CronDescription on CronSchedule {
  String get description {
    if (onReboot) return '系统启动时'.tr;
    final time = '${twoDigits(hours.first)}:${twoDigits(minutes.first)}';
    switch (frequency) {
      case CronFrequency.minutes:
        if (minuteStep == 1) return '每分钟'.tr;
        if (60 % minuteStep != 0) {
          return '每小时的第 @minutes 分钟'.trParams({'minutes': minutes.join(', ')});
        }
        return '每隔 @n 分钟'.trParams({'n': '$minuteStep'});
      case CronFrequency.hourly:
        if (hourStep > 1) {
          if (24 % hourStep != 0) {
            return '每天 @time'.trParams({
              'time': hours
                  .map(
                    (hour) => '${twoDigits(hour)}:${twoDigits(minutes.first)}',
                  )
                  .join(', '),
            });
          }
          return '每隔 @n 小时，从 @time 开始'.trParams({
            'n': '$hourStep',
            'time': time,
          });
        }
        if (minutes.first == 0) return '每小时整点'.tr;
        return '每小时的第 @minutes 分钟'.trParams({
          'minutes': twoDigits(minutes.first),
        });
      case CronFrequency.daily:
        return '每天 @time'.trParams({'time': time});
      case CronFrequency.weekly:
        return _withWeekdays(time);
      case CronFrequency.monthly:
        return '每月 @day 日 @time'.trParams({
          'day': '${monthDays.first}',
          'time': time,
        });
      case CronFrequency.yearly:
        return '每年 @month 月 @day 日 @time'.trParams({
          'month': '${months.first}',
          'day': '${monthDays.first}',
          'time': time,
        });
      case CronFrequency.reboot:
        return '系统启动时'.tr;
      case CronFrequency.custom:
        if (eitherDay) return '日期或星期满足其一即执行'.tr;
        return _regularWindow(time) ?? '自定义周期'.tr;
    }
  }

  String _withWeekdays(String time) {
    if (weekDays.length == 7) return '每天 @time'.trParams({'time': time});
    if (weekDays.join() == '12345') {
      return '周一至周五 @time'.trParams({'time': time});
    }
    final days = [
      for (var i = 1; i <= 7; i++)
        if (weekDays.contains(i % 7)) cronWeekday(i % 7),
    ];
    final separator = Get.locale?.languageCode == 'en' ? ', ' : '、';
    return '${days.join(separator)}  $time';
  }

  // Only call it a fixed interval if it also holds across hour boundaries.
  String? _regularWindow(String start) {
    if (months.length != 12 ||
        monthDays.length != 31 ||
        hours.last - hours.first + 1 != hours.length ||
        60 % minutes.length != 0) {
      return null;
    }
    final step = 60 ~/ minutes.length;
    for (var i = 1; i < minutes.length; i++) {
      if (minutes[i] - minutes[i - 1] != step) return null;
    }
    final end = '${twoDigits(hours.last)}:${twoDigits(minutes.last)}';
    if (start == end) return _withWeekdays(start);
    final interval = switch (step) {
      1 => '每分钟'.tr,
      60 => '每小时一次'.tr,
      _ => '每隔 @n 分钟'.trParams({'n': '$step'}),
    };
    final window = _withWeekdays('$start–$end');
    return '$window · $interval';
  }
}
