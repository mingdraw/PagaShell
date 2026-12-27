import 'dart:async';
import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/ssh/docker_manager.dart';
import 'package:pagashell/presentation/components/app_icon_button.dart';
import 'package:pagashell/presentation/shell/workspace_visibility.dart';
import 'package:pagashell/presentation/terminal/docker_logs_panel.dart';
import 'package:pagashell/presentation/theme/app_theme.dart';

import 'support/shadcn_test_app.dart';

void main() {
  testWidgets('窄幅日志用应用配色，换行状态可辨，导出只包含当前匹配内容', (tester) async {
    final logs = StreamController<String>();
    addTearDown(logs.close);
    (String, String)? saved;
    await tester.pumpWidget(
      ShadcnTestApp(
        theme: AppTheme.shadcnLight,
        home: Center(
          child: SizedBox(
            width: 280,
            height: 300,
            child: DockerLogsPanel(
              session: const Session(
                id: 'log',
                host: Host(id: 'host', name: 'Host', hostname: 'host.test'),
                kind: SessionKind.containerLogs,
                phase: SessionPhase.ready,
                dockerTarget: DockerTerminalTarget(
                  id: '0123456789abcde',
                  name: 'worker',
                ),
              ),
              active: true,
              output: logs.stream,
              onEnded: (_, _) {},
              saveFile: (bytes, name) async {
                saved = (name, utf8.decode(bytes));
                return true;
              },
            ),
          ),
        ),
      ),
    );
    logs.add('INFO started\n\x1b[31mERROR failed\x1b[0m\n');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 150));
    final export = find.byKey(const ValueKey('docker-log-export'));
    expect(tester.widget<AppIconButton>(export).onPressed, isNotNull);
    expect(find.text('匹配 2 / 共 2 行'), findsOneWidget);
    final output = find.byKey(const ValueKey('docker-live-log-output'));
    expect(
      tester.widget<ColoredBox>(output).color,
      AppTheme.shadcnLight.colorScheme.card,
    );
    final wrap = find.byKey(const ValueKey('docker-log-wrap'));
    expect(
      find.descendant(of: wrap, matching: findAppIcon(AppIcons.wrapText)),
      findsOneWidget,
    );
    expect(tester.widget<AppIconButton>(wrap).tooltip, '关闭自动换行');
    expect(
      tester.getSize(wrap),
      tester.getSize(find.byKey(const ValueKey('docker-log-follow'))),
    );
    await tester.tap(wrap);
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: wrap, matching: findAppIcon(AppIcons.wrapTextOff)),
      findsOneWidget,
    );
    expect(tester.widget<AppIconButton>(wrap).tooltip, '开启自动换行');
    expect(tester.widget<Text>(find.text('ERROR failed')).softWrap, isFalse);
    await tester.enterText(
      find.byKey(const ValueKey('docker-log-filter')),
      'error',
    );
    await tester.pump();
    expect(find.text('匹配 1 / 共 2 行'), findsOneWidget);
    await tester.tap(export);
    await tester.pump();
    expect(saved, ('docker-0123456789ab.log', 'ERROR failed'));
    await tester.enterText(
      find.byKey(const ValueKey('docker-log-filter')),
      'later',
    );
    await tester.pump();
    expect(tester.widget<AppIconButton>(export).onPressed, isNull);
    logs.add('LATER match');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 110));
    expect(tester.widget<AppIconButton>(export).onPressed, isNotNull);
    expect(find.text('匹配 1 / 共 3 行'), findsOneWidget);
    logs.add(' continued\n${'unrelated\n' * 4100}');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 110));
    expect(find.text('仅显示最近的日志内容'), findsOneWidget);
    expect(find.text('匹配 0 / 共 4095 行'), findsOneWidget);
    expect(tester.widget<AppIconButton>(export).onPressed, isNull);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('DockerLogsPanel 非激活态跳过渲染刷新，激活后立即呈现缓冲日志', (tester) async {
    final logs = StreamController<String>();
    final stream = logs.stream;
    addTearDown(logs.close);
    final visible = ValueNotifier(true);
    addTearDown(visible.dispose);
    Widget buildPanel({required bool active}) => ShadcnTestApp(
      theme: AppTheme.shadcnLight,
      home: WorkspaceVisibility(
        notifier: visible,
        child: Center(
          child: SizedBox(
            width: 320,
            height: 300,
            child: DockerLogsPanel(
              session: const Session(
                id: 'log-inactive',
                host: Host(id: 'host', name: 'Host', hostname: 'host.test'),
                kind: SessionKind.containerLogs,
                phase: SessionPhase.ready,
                dockerTarget: DockerTerminalTarget(
                  id: '0123456789abcde',
                  name: 'worker',
                ),
              ),
              active: active,
              output: stream,
              onEnded: (_, _) {},
            ),
          ),
        ),
      ),
    );

    await tester.pumpWidget(buildPanel(active: false));
    logs.add('INFO buffered-while-hidden\n');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('INFO buffered-while-hidden'), findsNothing);

    await tester.pumpWidget(buildPanel(active: true));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('INFO buffered-while-hidden'), findsOneWidget);

    logs.add('last chunk before hide\n');
    await tester.pump();
    visible.value = false;
    await tester.pump(const Duration(milliseconds: 150));
    expect(find.text('last chunk before hide'), findsNothing);
    visible.value = true;
    await tester.pump();
    expect(find.text('last chunk before hide'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });
}
