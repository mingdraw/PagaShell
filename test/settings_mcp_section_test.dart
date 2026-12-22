import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/mcp/mcp_server_controller.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/domain/mcp/mcp_models.dart';
import 'package:pagashell/presentation/localization/app_translations.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'support/in_memory_binding.dart';
import 'support/settings_page_driver.dart';
import 'support/shadcn_test_app.dart';

void main() {
  String? clipboardText;

  setUp(() {
    clipboardText = null;
    Get.locale = AppTranslations.defaultLocale;
    Get.fallbackLocale = AppTranslations.defaultLocale;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.setData') {
            clipboardText =
                (call.arguments as Map<dynamic, dynamic>)['text'] as String?;
            return null;
          }
          if (call.method == 'Clipboard.getData') {
            return <String, dynamic>{'text': clipboardText};
          }
          return null;
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
    Get.reset();
    Get.locale = null;
    Get.fallbackLocale = null;
    Get.clearTranslations();
  });

  Future<void> openAiSettingsTab(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      PagaShellApp(binding: InMemoryBinding(), platform: TargetPlatform.macOS),
    );
    await tester.pumpAndSettle();
    await tester.tap(findAppIconButton('设置'));
    await tester.pumpAndSettle();
    await tapSettingsNav(tester, SettingsTab.ai);
  }

  testWidgets('远端代码开发在 AI 设置中跟随开关和 MCP 实际权限，管理入口返回实验性设置', (tester) async {
    await openAiSettingsTab(tester);
    final settings = Get.find<SettingsController>();
    final mcp = Get.find<McpServerController>();
    final section = find.byKey(const ValueKey('ai-remote-code-section'));
    expect(settings.experimentalRemoteCode.value, isTrue);
    expect(section, findsOneWidget);
    expect(find.text('远端代码开发'), findsOneWidget);
    expect(find.textContaining('在 AI 助手中用 @ 引用 SSH 终端'), findsOneWidget);
    expect(mcp.config.accessMode, McpAccessMode.readOnly);
    expect(find.textContaining('MCP 处于只读模式'), findsOneWidget);
    expect(find.textContaining('运维 MCP 未运行'), findsNothing);
    await mcp.setAccessMode(McpAccessMode.fullAccess);
    await tester.pumpAndSettle();
    expect(find.textContaining('MCP 允许外部工具读写代码'), findsOneWidget);
    expect(find.textContaining('MCP 处于只读模式'), findsNothing);

    await tester.tap(find.byKey(const ValueKey('ai-remote-code-manage')));
    await tester.pumpAndSettle();
    final toggle = find.byKey(const ValueKey('experimental-remote-code'));
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    await tapSettingsNav(tester, SettingsTab.ai);
    expect(section, findsNothing);
    expect(mcp.config.accessMode, McpAccessMode.fullAccess);

    expect(tester.takeException(), isNull);
  });

  testWidgets('运维 MCP 复制本机命令，没有服务开关、端口或令牌', (tester) async {
    await openAiSettingsTab(tester);
    final section = find.byKey(const ValueKey('mcp-settings-section'));
    expect(section, findsOneWidget);
    expect(find.text('运维 MCP'), findsOneWidget);
    expect(find.textContaining('同一系统账号下的程序'), findsOneWidget);
    for (final id in [
      'mcp-enabled-switch',
      'mcp-port-input',
      'mcp-token-generate',
      'mcp-token-rotate',
    ]) {
      expect(find.byKey(ValueKey(id)), findsNothing);
    }
    for (final word in ['令牌', '端口', '运行中', '已停止', 'Bearer', 'http://']) {
      expect(
        find.descendant(of: section, matching: find.textContaining(word)),
        findsNothing,
      );
    }
    final command = McpCommand.operations(Platform.resolvedExecutable);
    final preview = tester.widget<Text>(
      find.byKey(const ValueKey('mcp-codex-preview')),
    );
    expect(preview.data, command.codexToml.trimRight());
    for (final format in ['codex', 'json']) {
      final button = find.byKey(ValueKey('mcp-copy-$format'));
      await tester.ensureVisible(button);
      await tester.pumpAndSettle();
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(
        clipboardText,
        format == 'codex' ? command.codexToml : command.clientJson,
      );
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
    }
  });

  testWidgets('访问权限和调用记录独立于命令生命周期', (tester) async {
    await openAiSettingsTab(tester);
    final mcp = Get.find<McpServerController>();
    await mcp.setAccessMode(McpAccessMode.fullAccess);
    await tester.pumpAndSettle();
    final selectFinder = find.byType(shadcn.Select<McpAccessMode>);
    await Scrollable.ensureVisible(
      tester.element(selectFinder),
      alignment: 0.3,
    );
    await tester.pumpAndSettle();
    await tester.tap(selectFinder);
    await tester.pumpAndSettle();
    await tester.tap(find.text('只读模式').last);
    await tester.pumpAndSettle();
    expect(mcp.config.accessMode, McpAccessMode.readOnly);

    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    mcp.auditLogs.add(
      McpAuditEntry(
        timestamp: DateTime(2026, 11, 24, 14, 0, 1),
        toolName: 'inspect_server_profile',
        target: 'prod-db · ops@10.0.0.10',
        status: McpAuditStatus.success,
        durationMs: 42,
        summary: 'ok',
      ),
    );
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(const ValueKey('mcp-audit-toggle')));
    await tester.tap(find.byKey(const ValueKey('mcp-audit-toggle')));
    await tester.pumpAndSettle();
    expect(find.text('inspect_server_profile'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('mcp-audit-clear')));
    await tester.pumpAndSettle();
    expect(mcp.auditLogs, isEmpty);
    expect(find.text('暂无外部工具调用记录'), findsOneWidget);

    await closeSettingsTab(tester);
    expect(Get.isDialogOpen, isFalse);

    // 推进时钟让提示条的自动关闭定时器自然结束。
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
  });

  testWidgets('英文界面下本地 MCP 设置文案完整翻译', (tester) async {
    Get.locale = AppTranslations.englishLocale;
    await tester.pumpWidget(
      PagaShellApp(binding: InMemoryBinding(), platform: TargetPlatform.macOS),
    );
    await tester.pumpAndSettle();
    await tester.tap(findAppIconButton('Settings'));
    await tester.pumpAndSettle();
    await tapSettingsNav(tester, SettingsTab.ai);

    expect(find.text('Operations MCP'), findsOneWidget);
    expect(
      find.textContaining('Any program running under your OS account'),
      findsOneWidget,
    );
    expect(find.text('Copy Codex Config'), findsOneWidget);
    expect(find.text('Copy MCP JSON'), findsOneWidget);
    expect(find.text('Recent Tool Calls'), findsOneWidget);
    expect(find.text('Remote code development'), findsOneWidget);
    expect(find.text('Experimental settings'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
