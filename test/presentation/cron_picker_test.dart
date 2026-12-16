import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/domain/cron/cron_schedule.dart';
import 'package:pagashell/presentation/components/app_select_field.dart';
import 'package:pagashell/presentation/components/app_text_form_field.dart';
import 'package:pagashell/presentation/components/cron_description.dart';
import 'package:pagashell/presentation/components/cron_picker.dart';

import '../support/shadcn_test_app.dart';

void main() {
  tearDown(() {
    Get.reset();
    Get.locale = null;
    Get.fallbackLocale = null;
    Get.clearTranslations();
  });

  Finder field(String id) => find.byKey(ValueKey('cron-$id'));
  String expression(WidgetTester tester) =>
      tester.widget<AppTextFormField>(field('expression')).controller.text;

  test('分时执行说明仅合并等间隔的连续时间段', () {
    expect(
      CronSchedule.parse('*/15 9-17 * * MON-FRI').description,
      '周一至周五 09:00–17:45 · 每隔 15 分钟',
    );
    expect(
      CronSchedule.parse('5,35 8-9 * * *').description,
      '每天 08:05–09:35 · 每隔 30 分钟',
    );
    for (final text in [
      '*/7 8-17 * * *',
      '*/10 8,17 * * *',
      '*/15 9-17 * JAN *',
    ]) {
      expect(CronSchedule.parse(text).description, '自定义周期');
    }
  });

  testWidgets('CronPicker 在独立 Form 中回填、手写校验、按小时点选及禁用', (tester) async {
    final form = GlobalKey<FormState>();
    final value = ValueNotifier('30 */2 * * *');
    final changes = <String>[];
    addTearDown(value.dispose);
    bool enabled = true;

    await tester.pumpWidget(
      ShadcnTestApp(
        home: Center(
          child: SizedBox(
            width: 480,
            child: Form(
              key: form,
              child: ValueListenableBuilder<String>(
                valueListenable: value,
                builder: (_, text, _) => CronPicker(
                  referenceTime: DateTime.utc(2026, 3, 20, 10, 45),
                  timeZoneLabel: 'UTC',
                  value: text,
                  onChanged: enabled
                      ? (v) {
                          changes.add(v);
                          value.value = v;
                        }
                      : null,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(changes, isEmpty);
    expect(expression(tester), '30 */2 * * *');
    expect(
      tester.widget<AppSelectField<int>>(field('hour-step')).initialValue,
      2,
    );
    expect(find.text('2026-03-20 12:30'), findsOneWidget);
    await tester.tap(field('hour-step'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('03').last);
    await tester.pumpAndSettle();
    expect(changes, ['30 */3 * * *']);
    expect(expression(tester), changes.single);
    expect(
      tester.state<FormFieldState<String>>(field('expression')).value,
      changes.single,
    );
    await tester.enterText(field('expression'), '0 1 31 FEB *');
    await tester.pumpAndSettle();
    expect(form.currentState!.validate(), isFalse);
    expect(field('preview'), findsNothing);
    await tester.enterText(field('expression'), '*/15 9-12 * * MON-FRI');
    await tester.pumpAndSettle();
    expect(form.currentState!.validate(), isTrue);
    expect(value.value, '*/15 9-12 * * MON-FRI');
    expect(find.text('2026-03-20 11:00'), findsOneWidget);
    await tester.enterText(field('expression'), '10 7 * * MON-FRI');
    await tester.pumpAndSettle();
    expect(field('weekday-6'), findsOneWidget);
    expect(expression(tester), '10 7 * * MON-FRI');
    await tester.tap(field('weekday-6'));
    await tester.pumpAndSettle();
    expect(value.value, '10 7 * * 1,2,3,4,5,6');
    final count = changes.length;
    value.value = '@weekly';
    await tester.pumpAndSettle();
    expect(expression(tester), '@weekly');
    expect(
      tester.state<FormFieldState<String>>(field('expression')).value,
      '@weekly',
    );
    expect(field('weekday-0'), findsOneWidget);
    expect(changes, hasLength(count));
    enabled = false;
    value.value = '@monthly';
    await tester.pumpAndSettle();
    expect(tester.widget<AppSelectField<int>>(field('day')).enabled, isFalse);
    expect(
      tester.widget<AppTextFormField>(field('expression')).enabled,
      isFalse,
    );
    expect(changes, hasLength(count));
    expect(tester.takeException(), isNull);
  });

  testWidgets('CronPicker 窄表单切换月末、分钟间隔和启动时任务，不猜测自定义时区', (tester) async {
    final value = ValueNotifier('45 23 31 * *');
    addTearDown(value.dispose);
    await tester.pumpWidget(
      ShadcnTestApp(
        home: Center(
          child: SizedBox(
            width: 320,
            child: SingleChildScrollView(
              child: ValueListenableBuilder<String>(
                valueListenable: value,
                builder: (_, text, _) => CronPicker(
                  referenceTime: DateTime.utc(2026, 4, 30),
                  value: text,
                  onChanged: (v) => value.value = v,
                  previewMessage: text == '@daily'
                      ? 'CRON_TZ=Europe/Paris'
                      : null,
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('2026-05-31 23:45'), findsOneWidget);
    expect(tester.widget<AppSelectField<int>>(field('day')).initialValue, 31);
    value.value = '45 23 31 JAN *';
    await tester.pumpAndSettle();
    expect(expression(tester), '45 23 31 JAN *');
    await tester.tap(field('month'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('02').last);
    await tester.pumpAndSettle();
    expect(value.value, '45 23 29 2 *');
    expect(find.text('2028-02-29 23:45'), findsOneWidget);
    value.value = '*/5 * * * *';
    await tester.pumpAndSettle();
    expect(
      tester.widget<AppSelectField<int>>(field('interval')).initialValue,
      5,
    );
    await tester.tap(field('interval'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('02').last);
    await tester.pumpAndSettle();
    expect(value.value, '*/2 * * * *');
    value.value = '@daily';
    await tester.pumpAndSettle();
    expect(find.text('CRON_TZ=Europe/Paris'), findsOneWidget);
    expect(find.text('2026-05-01 00:00'), findsNothing);
    value.value = '@reboot';
    await tester.pumpAndSettle();
    expect(field('hour'), findsNothing);
    expect(expression(tester), '@reboot');
    expect(tester.takeException(), isNull);
  });
}
