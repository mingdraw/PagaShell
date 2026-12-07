import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/rdp/rdp_clipboard.dart';
import 'package:pagashell/infrastructure/files/system_clipboard.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('pagashell/clipboard');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    channel.setMethodCallHandler(null);
  });

  test('文件和 Unicode 保留，未变更复用快照，条件写入拒绝不覆盖缓存', () async {
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'read') {
        if (calls.length > 1) return null;
        return {
          'changeId': '42',
          'text': null,
          'files': ['/tmp/中文 😀.txt'],
        };
      }
      return null;
    });
    final clipboard = SystemClipboard();
    final first = await clipboard.read();
    expect(first.content.files.single, '/tmp/中文 😀.txt');
    expect(await clipboard.read(), same(first));
    expect((calls[1].arguments as Map)['afterChangeId'], '42');
    expect(
      await clipboard.write(
        const ClipboardContent(text: '新文字'),
        expectedChangeId: '42',
      ),
      isNull,
    );
    expect(await clipboard.read(), same(first));
  });
  test('成功写入沿用原生返回版本，避免下一次读取重复同步', () async {
    messenger.setMockMethodCallHandler(
      channel,
      (call) async => call.method == 'write' ? '43' : null,
    );
    final clipboard = SystemClipboard();
    final result = await clipboard.write(
      const ClipboardContent(text: '中文😀\ntext'),
      expectedChangeId: '42',
    );
    expect(result!.changeId, '43');
    expect((await clipboard.read()).content.text, '中文😀\ntext');
  });
  test('文件格式优先，不将路径的文字表示同时写为文本', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'write') {
        expect((call.arguments as Map)['text'], isNull);
        return '44';
      }
      return null;
    });
    final clipboard = SystemClipboard();
    final result = await clipboard.write(
      const ClipboardContent(text: '/tmp/file', files: ['/tmp/file']),
      expectedChangeId: '43',
    );
    expect(result!.content.text, isNull);
    expect((await clipboard.read()).content.files, ['/tmp/file']);
  });

  test('系统先收到格式声明，只有请求内容时才读取对应远端项', () async {
    String? id;
    final clipboard = SystemClipboard();
    var reads = 0;
    final copy = ClipboardOffer(
      fileCount: 2,
      read: () async {
        reads++;
        return const ClipboardContent(files: ['/tmp/file', '/tmp/目录']);
      },
    );
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'offer') {
        final args = call.arguments! as Map<Object?, Object?>;
        expect(args['expectedChangeId'], 'local-1');
        expect(args['fileCount'], 2);
        expect(args, isNot(contains('text')));
        id = args['id']! as String;
        return 'remote:$id';
      }
      return null;
    });

    final snapshot = await clipboard.offer(copy, expectedChangeId: 'local-1');
    expect(snapshot?.isRemoteOffer, isTrue);
    expect((await clipboard.read()).content.files, isEmpty);
    expect(reads, 0);

    Future<Object?> nativePaste() async {
      const codec = StandardMethodCodec();
      final reply = Completer<ByteData?>();
      await messenger.handlePlatformMessage(
        channel.name,
        codec.encodeMethodCall(MethodCall('materialize', id)),
        reply.complete,
      );
      return codec.decodeEnvelope((await reply.future)!);
    }

    expect(await nativePaste(), {
      'text': null,
      'files': ['/tmp/file', '/tmp/目录'],
    });
    clipboard.revoke(copy);
    expect(await nativePaste(), isNull);
    expect(reads, 1);
  });

  test('剪贴板被其他进程短暂占用时 write 与 offer 自动重试', () async {
    var writeAttempts = 0;
    var offerAttempts = 0;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'write') {
        writeAttempts++;
        if (writeAttempts < 3) {
          throw PlatformException(code: 'clipboard_busy', message: 'busy');
        }
        return '101';
      }
      if (call.method == 'offer') {
        offerAttempts++;
        if (offerAttempts < 2) {
          throw PlatformException(code: 'clipboard_busy', message: 'busy');
        }
        return 'remote:1';
      }
      return null;
    });

    final clipboard = SystemClipboard();
    final written = await clipboard.write(
      const ClipboardContent(text: 'hello'),
      expectedChangeId: '100',
    );
    expect(written?.changeId, '101');
    expect(writeAttempts, 3);

    final offered = await clipboard.offer(
      ClipboardOffer(fileCount: 0, read: () async => null),
      expectedChangeId: '101',
    );
    expect(offered?.changeId, 'remote:1');
    expect(offerAttempts, 2);
  });
}
