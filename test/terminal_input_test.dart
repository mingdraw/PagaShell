import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/application/session/session.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/domain/entities/host.dart';

import 'support/fixture_terminal.dart';

import 'support/in_memory_binding.dart';
import 'support/native_terminal_frames.dart';

void main() {
  tearDown(Get.reset);

  testWidgets('Windows 终端支持 Ctrl 滚轮缩放、Insert 快捷键和中键粘贴', (tester) async {
    String? clipboard;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        switch (call.method) {
          case 'Clipboard.getData':
            return {'text': clipboard};
          case 'Clipboard.setData':
            clipboard =
                (call.arguments as Map<Object?, Object?>)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );
    await tester.pumpWidget(
      PagaShellApp(
        binding: InMemoryBinding(),
        platform: TargetPlatform.windows,
      ),
    );
    await tester.pumpAndSettle();
    final output = <String>[];
    final terminal = Terminal()..onOutput = output.add;
    final sessions = Get.find<SessionController>();
    sessions.sessions.add(
      Session(
        id: 'mouse-input',
        host: const Host(id: 'mouse-input', name: 'Input', hostname: 'local'),
        phase: SessionPhase.ready,
        terminal: terminal,
      ),
    );
    sessions.activate('mouse-input');
    await tester.pumpAndSettle();
    terminal.writeText('selection');
    await tester.pump();
    final view = find.byType(TerminalView);
    final state = tester.state<TerminalViewState>(view);
    final controller = tester.widget<TerminalView>(view).controller!;
    final row = terminal.buffer.lines[0];
    controller.setSelection(row.createAnchor(0), row.createAnchor(9));
    final settings = Get.find<SettingsController>();
    final initialSize = settings.terminalFontSize.value;
    const ctrl = LogicalKeyboardKey.controlLeft;
    const shift = LogicalKeyboardKey.shiftLeft;
    await tester.sendKeyDownEvent(ctrl);
    await tester.sendKeyEvent(LogicalKeyboardKey.insert);
    expect(clipboard, 'selection');
    await tester.sendEventToBinding(
      PointerScrollEvent(
        position: state.renderTerminal.localToGlobal(const Offset(20, 20)),
        kind: PointerDeviceKind.mouse,
        scrollDelta: const Offset(0, -90),
      ),
    );
    await tester.sendKeyUpEvent(ctrl);
    await tester.pumpAndSettle();
    expect(settings.terminalFontSize.value, initialSize + 1);
    await tester.sendKeyDownEvent(shift);
    await tester.sendKeyEvent(LogicalKeyboardKey.insert);
    await tester.sendKeyUpEvent(shift);
    await tester.pump();
    expect(output.join(), 'selection');

    await tester.tapAt(
      tester.getCenter(view),
      kind: PointerDeviceKind.mouse,
      buttons: kMiddleMouseButton,
    );
    await tester.pump();
    expect(output.join(), 'selectionselection');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final native in [false, true]) {
    testWidgets('Windows ${native ? '首帧之后' : '首帧之前'} 新终端接管焦点并接收文本、输入法和 Enter', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1280, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(
        PagaShellApp(
          binding: InMemoryBinding(),
          platform: TargetPlatform.windows,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byType(EditableText).first);
      await tester.pumpAndSettle();

      final output = <String>[];
      final terminal = native
          ? (Terminal()..applyFrame(nativeTerminalFrames()[0]))
          : Terminal();
      terminal.onOutput = output.add;
      final sessions = Get.find<SessionController>();
      sessions.sessions.add(
        Session(
          id: 'input',
          host: const Host(
            id: 'input',
            name: 'input',
            hostname: 'fixture.invalid',
          ),
          phase: SessionPhase.ready,
          terminal: terminal,
        ),
      );
      sessions.activate('input');
      await tester.pumpAndSettle();

      final view = tester.widget<TerminalView>(find.byType(TerminalView));
      expect(view.focusNode!.hasPrimaryFocus, isTrue);
      expect(tester.testTextInput.hasAnyClients, isTrue);
      // Windows 原生输入插件拒绝缺少 viewId 的客户端；测试键盘默认不会检查。
      expect(tester.testTextInput.setClientArgs!['viewId'], tester.view.viewId);
      expect(
        (tester.testTextInput.setClientArgs!['inputType']
            as Map<String, Object?>)['name'],
        'TextInputType.text',
      );
      expect(
        tester.testTextInput.log.any(
          (call) => call.method == 'TextInput.setEditableSizeAndTransform',
        ),
        isTrue,
      );
      expect(
        tester.testTextInput.log.any(
          (call) => call.method == 'TextInput.setMarkedTextRect',
        ),
        isTrue,
      );
      expect(
        tester.testTextInput.log.any(
          (call) => call.method == 'TextInput.setCaretRect',
        ),
        isTrue,
      );
      tester.testTextInput.enterText('echo ');
      tester.testTextInput.updateEditingValue(TextEditingValue.empty);
      expect(output.join(), 'echo ');
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'zhong',
          selection: TextSelection.collapsed(offset: 5),
          composing: TextRange(start: 0, end: 5),
        ),
      );
      expect(output.join(), 'echo ');
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: '中文',
          selection: TextSelection.collapsed(offset: 2),
        ),
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(output.join(), 'echo 中文\r');

      // 组词过程中失焦后重新聚焦，必须清空残留组词状态，后续按键才能正常发送。
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'nihao',
          selection: TextSelection.collapsed(offset: 5),
          composing: TextRange(start: 0, end: 5),
        ),
      );
      await tester.pump();
      await tester.tap(find.byType(EditableText).first);
      await tester.pump();
      view.focusNode!.requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(output.join(), 'echo 中文\r\r');
      expect(tester.takeException(), isNull);
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
  }
}
