import 'dart:io' show Platform;
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:pagashell/presentation/rdp/rdp_window_platform.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('desktop views preserve the main window and each other', (
    tester,
  ) async {
    final platform = RdpWindowPlatform();
    final dispatcher = ui.PlatformDispatcher.instance;
    final windows = <ui.FlutterView>[];
    final events = <(String, int)>[];
    platform.listen((id, event) => events.add((event, id)));
    Future<void> paint() => tester.pumpWidget(
      ViewAnchor(
        view: ViewCollection(
          views: [
            for (final window in windows)
              View(
                key: ValueKey(window.viewId),
                view: window,
                child: ColoredBox(
                  key: ValueKey('side-${window.viewId}'),
                  color: const Color(0xff29618a),
                ),
              ),
          ],
        ),
        child: const ColoredBox(
          key: ValueKey('main'),
          color: Color(0xff172346),
        ),
      ),
    );
    Future<bool> action(int id, String method) async {
      var done = false;
      final result = platform
          .action(id, method)
          .whenComplete(() => done = true);
      for (var i = 0; i < 140 && !done; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      return result.timeout(const Duration(seconds: 1));
    }

    await paint();
    final main = dispatcher.implicitView!;
    try {
      for (final protocol in ['RDP', 'VNC']) {
        final window = await platform.create('$protocol test');
        final id = window.viewId;
        debugPrint(
          'created $id views ${dispatcher.views.map((v) => v.viewId)}',
        );
        expect(id, isNot(main.viewId));
        windows.add(window);
        await paint();
        expect(await action(id, 'show'), isTrue);
        expect(await action(id, 'isFullscreen'), isTrue);
        if (Platform.isMacOS) {
          debugPrint(
            'native fullscreen ${await action(id, 'isNativeFullscreen')}',
          );
        }
        await tester.pump();
        expect(find.byKey(ValueKey('side-$id')), findsOneWidget);
      }
      expect(dispatcher.views, hasLength(3));
      expect(await action(windows.first.viewId, 'activate'), isTrue);
      expect(await action(windows.first.viewId, 'requestClose'), isTrue);
      await tester.pump();
      expect(events, contains(('close', windows.first.viewId)));
      debugPrint('desktop view events $events');
    } finally {
      while (windows.isNotEmpty) {
        final id = windows.last.viewId;
        expect(await action(id, 'leave'), isTrue);
        windows.removeLast();
        await paint();
        expect(await action(id, 'destroy'), isTrue);
        for (var i = 0; i < 80 && dispatcher.view(id: id) != null; i++) {
          await tester.pump(const Duration(milliseconds: 25));
        }
        expect(dispatcher.view(id: id), isNull);
        expect(dispatcher.view(id: main.viewId), same(main));
        expect(find.byKey(const ValueKey('main')), findsOneWidget);
      }
      platform.listen(null);
    }
  });
}
