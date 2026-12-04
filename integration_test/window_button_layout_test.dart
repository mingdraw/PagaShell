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

  testWidgets('macOS 调整窗口尺寸后，红黄绿灯仍与两侧工具栏同轴', (tester) async {
    await tester.pumpWidget(PagaShellApp(binding: InMemoryBinding()));
    final window = WindowManager.instance.getCurrent()!;
    const channel = MethodChannel('pagashell/window');
    window.titleBarStyle = TitleBarStyle.hidden;
    await channel.invokeMethod<void>('setTitleBarHeight', {
      'height': AppTheme.windowHeaderHeight,
      'buttonCenterFromTop': AppTheme.windowHeaderHeight / 2,
    });

    final originalSize = window.size.toSize();
    try {
      for (final size in [const Size(1200, 760), const Size(1000, 640)]) {
        window.setSize(size.toNative(), false);
        await tester.pumpAndSettle();
        final centers = await channel.invokeListMethod<double>(
          'getWindowButtonCenters',
        );
        for (final key in [
          'sidebar-toggle',
          'global-forward-header-button',
          'global-proxy-header-button',
          'agent-toggle',
          'app-settings-button',
        ]) {
          final bounds = tester.getRect(find.byKey(ValueKey(key)));
          expect(bounds.size, const Size.square(28));
          expect(bounds.center.dy, 18);
        }
        expect(centers, hasLength(3));
        expect(
          centers,
          everyElement(closeTo(18, 0.5)),
          reason: '窗口大小 $size 下三个按钮的中心应与两侧工具栏对齐',
        );
      }
    } finally {
      window.setSize(originalSize.toNative(), false);
    }
  }, skip: !Platform.isMacOS);
}
