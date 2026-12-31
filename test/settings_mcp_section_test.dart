import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/ai/ai_settings_controller.dart';
import 'package:pagashell/application/mcp/mcp_server_controller.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/domain/mcp/mcp_models.dart';
import 'package:pagashell/presentation/localization/app_translations.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'support/in_memory_binding.dart';
import 'support/settings_page_driver.dart';
import 'support/shadcn_test_app.dart';
import 'support/widget_capture.dart';

void main() {
  String? clipboardText;
  final captureKey = GlobalKey();

  setUpAll(
    () => loadCaptureFonts(
      fonts: [geistSans, geistMono, lucideIcons, cascadiaMono],
    ),
  );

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

  Future<void> openAiSettingsTab(
    WidgetTester tester, {
    Size size = const Size(1280, 800),
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      RepaintBoundary(
        key: captureKey,
        child: PagaShellApp(
          binding: InMemoryBinding(),
          platform: TargetPlatform.macOS,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(findAppIconButton('设置'.tr));
    await tester.pumpAndSettle();
    await tapSettingsNav(tester, SettingsTab.ai);
  }

  testWidgets('Agent 专用 SSH 开关默认开启，独立保存且保留模型草稿', (tester) async {
    await openAiSettingsTab(tester, size: const Size(960, 680));
    final ai = Get.find<AiSettingsController>();
    final toggle = find.byKey(const ValueKey('ai-use-ssh-terminal'));
    expect(tester.widget<shadcn.Switch>(toggle).value, isTrue);
    expect(find.text('Agent 在当前 SSH 会话中执行命令'), findsOneWidget);
    expect(
      find.text(
        '开启后，Agent 在目标会话中执行命令并读取终端输出，未连接时自动打开会话。关闭后，Agent 使用后台 SSH 通道。',
      ),
      findsOneWidget,
    );
    expect(
      tester.getBottomLeft(toggle).dy,
      lessThan(tester.getTopLeft(find.text('AI 模型配置')).dy),
    );
    final url = find.byKey(const ValueKey('ai-model-url'));
    await tester.ensureVisible(url);
    await tester.enterText(url, 'https://draft.example/v1');
    await Scrollable.ensureVisible(tester.element(toggle), alignment: 0.5);
    await tester.pumpAndSettle();
    await captureWidget(tester, captureKey, 'settings-ssh-terminal');
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(ai.state.value.useSshTerminal, isFalse);
    expect(ai.state.value.apiConfig, isNull);
    expect(find.text('https://draft.example/v1'), findsOneWidget);
    await Get.find<McpServerController>().setAccessMode(
      McpAccessMode.fullAccess,
    );
    await ai.reload();
    await tester.pumpAndSettle();
    expect(tester.widget<shadcn.Switch>(toggle).value, isFalse);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(ai.state.value.useSshTerminal, isTrue);
    expect(ai.state.value.mcp.accessMode, McpAccessMode.fullAccess);
    expect(tester.takeException(), isNull);
  });

  testWidgets('远端代码开发在 AI 设置中跟随开关和 MCP 实际权限，管理入口返回实验性设置', (tester) async {
    await openAiSettingsTab(tester);
    final settings = Get.find<SettingsController>();
    final mcp = Get.find<McpServerController>();
    final section = find.byKey(const ValueKey('ai-remote-code-section'));
    expect(settings.experimentalRemoteCode.value, isTrue);
    expect(section, findsOneWidget);
    expect(find.text('远端代码开发'), findsOneWidget);
    expect(find.textContaining('输入 @ 或点击「+」可选择会话或远端项目'), findsOneWidget);
    expect(mcp.config.accessMode, McpAccessMode.readOnly);
    expect(find.textContaining('MCP 处于只读模式'), findsOneWidget);
    expect(find.textContaining('运维 MCP'), findsNothing);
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

  testWidgets('MCP 设置只提供 JSON 和安装提示词，切换仅预览，点击复制才写入剪贴板', (tester) async {
    await openAiSettingsTab(tester);
    final section = find.byKey(const ValueKey('mcp-settings-section'));
    expect(section, findsOneWidget);
    expect(
      find.descendant(of: section, matching: find.text('MCP')),
      findsOneWidget,
    );
    final copy = find.byKey(const ValueKey('mcp-copy-config'));
    expect(copy, findsOneWidget);
    expect(find.text('复制配置'), findsOneWidget);
    expect(find.text('MCP JSON'), findsOneWidget);
    expect(find.text('安装提示词'), findsOneWidget);
    expect(
      find.descendant(
        of: section,
        matching: find.bySubtype<shadcn.RadioCard<Object>>(),
      ),
      findsNWidgets(2),
    );
    expect(find.textContaining('同一系统账号下的程序'), findsOneWidget);
    for (final id in [
      'mcp-enabled-switch',
      'mcp-port-input',
      'mcp-token-generate',
      'mcp-token-rotate',
      'mcp-client-codex',
      'mcp-client-antigravity',
      'mcp-client-claude',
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
    final jsonPreview = find.byKey(const ValueKey('mcp-json-preview'));
    expect(tester.widget<Text>(jsonPreview).data, command.clientJson);
    expect(clipboardText, isNull);
    for (final format in ['prompt', 'json']) {
      clipboardText = '已有剪贴板内容';
      final button = find.byKey(ValueKey('mcp-client-$format'));
      await tester.ensureVisible(button);
      await tester.pumpAndSettle();
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(clipboardText, '已有剪贴板内容', reason: format);
      expect(find.textContaining('已复制'), findsNothing);
      final preview = find.byKey(ValueKey('mcp-$format-preview'));
      final content = tester.widget<Text>(preview).data!;
      if (format == 'prompt') {
        expect(find.text('复制提示词'), findsOneWidget);
        expect(find.text('复制后粘贴到支持本机 MCP 的 AI 工具对话中。'), findsOneWidget);
        expect(content, contains('只添加或更新 pagashell，保留其他服务和设置'));
        expect(content, contains('不要更改 PagaShell 的访问权限'));
        expect(content, contains('pagashell 的工具列表是否包含 list_hosts，不调用远程工具'));
        expect(content, endsWith('\n\n${command.clientJson}'));
      } else {
        expect(find.text('复制配置'), findsOneWidget);
        expect(find.text('mcpServers'), findsOneWidget);
        expect(content, command.clientJson);
      }
      await tester.ensureVisible(copy);
      await tester.pumpAndSettle();
      await tester.tap(copy);
      await tester.pumpAndSettle();
      expect(clipboardText, content, reason: format);
      expect(
        find.text(format == 'prompt' ? '已复制 MCP 安装提示词' : '已复制通用 MCP JSON 配置'),
        findsOneWidget,
      );
      expect(
        Get.find<McpServerController>().config.accessMode,
        McpAccessMode.readOnly,
      );
      expect(preview, findsOneWidget);
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      if (widgetCaptureDir.isNotEmpty) {
        await Scrollable.ensureVisible(tester.element(section), alignment: 0.5);
        await tester.pumpAndSettle();
        await captureWidget(tester, captureKey, 'settings-mcp-$format');
      }
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('MCP 设置可修改访问权限，有调用时也不展示或清除调用记录', (tester) async {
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
    expect(mcp.auditLogs, hasLength(1));
    expect(find.text('最近调用记录'), findsNothing);
    expect(find.text('inspect_server_profile'), findsNothing);
    for (final suffix in ['toggle', 'list', 'clear']) {
      expect(find.byKey(ValueKey('mcp-audit-$suffix')), findsNothing);
    }

    await closeSettingsTab(tester);
    expect(Get.isDialogOpen, isFalse);
    expect(mcp.auditLogs, hasLength(1));

    // 推进时钟让提示条的自动关闭定时器自然结束。
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
  });

  testWidgets('深色窄窗口可切换和复制 MCP 安装提示词，繁体中文内容完整', (tester) async {
    tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
    addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
    Get.locale = AppTranslations.traditionalChineseLocale;
    await openAiSettingsTab(tester, size: const Size(800, 600));
    expect(find.text('MCP JSON'), findsOneWidget);
    final prompt = find.text('安裝提示詞');
    await tester.ensureVisible(prompt);
    await tester.pumpAndSettle();
    await tester.tap(prompt);
    await tester.pumpAndSettle();
    expect(clipboardText, isNull);
    final preview = find.byKey(const ValueKey('mcp-prompt-preview'));
    expect(preview, findsOneWidget);
    final copy = find.text('複製提示詞');
    await tester.ensureVisible(copy);
    await tester.pumpAndSettle();
    await tester.tap(copy);
    await tester.pumpAndSettle();
    expect(clipboardText, tester.widget<Text>(preview).data);
    expect(clipboardText, contains('只新增或更新 pagashell'));
    expect(clipboardText, contains('請勿變更 PagaShell 的存取權限'));
    expect(
      clipboardText,
      endsWith(McpCommand.operations(Platform.resolvedExecutable).clientJson),
    );
    expect(find.text('已複製 MCP 安裝提示詞'), findsOneWidget);
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    await Scrollable.ensureVisible(tester.element(preview), alignment: 1);
    await tester.pumpAndSettle();
    await captureWidget(tester, captureKey, 'settings-mcp-compact');
    expect(tester.takeException(), isNull);
  });

  testWidgets('英文界面下本地 MCP 设置文案完整翻译', (tester) async {
    Get.locale = AppTranslations.englishLocale;
    await openAiSettingsTab(tester, size: const Size(800, 600));

    expect(find.text('MCP'), findsOneWidget);
    expect(find.textContaining('Operations MCP'), findsNothing);
    expect(
      find.textContaining('Any program running under your OS account'),
      findsOneWidget,
    );
    expect(find.text('MCP JSON'), findsOneWidget);
    final prompt = find.text('Setup Prompt');
    expect(prompt, findsOneWidget);
    final copy = find.text('Copy Config');
    expect(copy, findsOneWidget);
    expect(find.text('Recent Tool Calls'), findsNothing);
    expect(find.text('Remote code development'), findsOneWidget);
    expect(find.text('Experimental settings'), findsOneWidget);
    await Scrollable.ensureVisible(tester.element(copy), alignment: 0.65);
    await tester.pumpAndSettle();
    await captureWidget(tester, captureKey, 'settings-mcp-en');
    expect(clipboardText, isNull);
    await tester.tap(copy);
    await tester.pumpAndSettle();
    final command = McpCommand.operations(Platform.resolvedExecutable);
    expect(clipboardText, command.clientJson);
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    await tester.ensureVisible(prompt);
    await tester.pumpAndSettle();
    await tester.tap(prompt);
    await tester.pumpAndSettle();
    expect(clipboardText, command.clientJson);
    final copyPrompt = find.text('Copy Prompt');
    await tester.ensureVisible(copyPrompt);
    await tester.pumpAndSettle();
    await tester.tap(copyPrompt);
    await tester.pumpAndSettle();
    expect(clipboardText, contains('Add or update only pagashell'));
    expect(clipboardText, contains('Do not call remote tools'));
    expect(clipboardText, endsWith(command.clientJson));
    expect(find.text('MCP setup prompt copied'), findsOneWidget);
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });
}
