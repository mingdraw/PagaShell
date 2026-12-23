import 'package:file_drop/file_drop.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void mockNativeFileDrop(Future<Object?> Function(MethodCall) handler) {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(DesktopDrop.channel, handler);
  addTearDown(
    () => messenger.setMockMethodCallHandler(DesktopDrop.channel, null),
  );
}

/// 通过 file_drop 的原生通道发送逻辑坐标，覆盖实际的拖放区域命中判断。
Future<void> nativeFileDrop(
  WidgetTester tester,
  Offset position,
  List<Map<String, Object>> items, {
  Future<void> Function()? beforeDrop,
}) async {
  const channel = DesktopDrop.channel;
  void send(String method, Map<String, Object> data) {
    tester.binding.channelBuffers.push(
      channel.name,
      channel.codec.encodeMethodCall(
        MethodCall(method, {'x': position.dx, 'y': position.dy, ...data}),
      ),
      (_) {},
    );
  }

  send('onDragEntered', {
    'offer': {
      'items': items.where((item) => item['kind'] != 'string').toList(),
      'strings': items.where((item) => item['kind'] == 'string').toList(),
      'isComplete': false,
    },
  });
  await tester.pumpAndSettle();
  await beforeDrop?.call();
  send('onDragDone', {'items': items});
  await tester.runAsync(() => Future<void>.delayed(Duration.zero));
  await tester.pumpAndSettle();
}
