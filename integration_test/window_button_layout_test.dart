import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pagashell/app.dart';
import 'package:pagashell/presentation/theme/app_theme.dart';
import 'package:window_manager/window_manager.dart';

import '../test/support/in_memory_binding.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('macOS 左侧工具栏贴顶，原生窗口按钮在调整尺寸后仍与其对齐', (tester) async {
    await tester.pumpWidget(PagaShellApp(binding: InMemoryBinding()));
    final window = WindowManager.instance.getCurrent()!;
    const channel = MethodChannel('pagashell/window');
    window.titleBarStyle = TitleBarStyle.hidden;
    await channel.invokeMethod<void>('setTitleBarHeight', {
      'height': AppTheme.windowHeaderHeight,
      'buttonCenterFromTop': AppTheme.defaultWindowToolbarHeight / 2,
    });

    final originalSize = window.size.toSize();
    try {
      for (final size in [const Size(1200, 760), const Size(1000, 640)]) {
        window.setSize(size.toNative(), false);
        await tester.pumpAndSettle();
        final centers = await channel.invokeListMethod<double>(
          'getWindowButtonCenters',
        );
        final toolbarButton = tester.getRect(
          find.byKey(const ValueKey('sidebar-toggle')),
        );
        expect(toolbarButton.top, 0);
        expect(toolbarButton.center.dy, 16);
        expect(centers, hasLength(3));
        expect(
          centers,
          everyElement(closeTo(toolbarButton.center.dy, 0.5)),
          reason: '窗口大小 $size 下三个按钮的中心应与左侧工具栏对齐',
        );
      }
    } finally {
      window.setSize(originalSize.toNative(), false);
    }
  }, skip: !Platform.isMacOS);
}
