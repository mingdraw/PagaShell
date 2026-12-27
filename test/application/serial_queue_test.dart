import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/src/serial_queue.dart';

void main() {
  test('写入有序，失败只返回给原调用者，等待只覆盖已入队的操作', () async {
    final ready = Completer<void>();
    final queue = SerialQueue(ready.future);
    final last = Completer<int>();
    final events = <int>[];
    final failure = StateError('write failed');
    final first = queue.run<void>(() {
      events.add(1);
      throw failure;
    });
    final failed = expectLater(first, throwsA(same(failure)));
    final second = queue.run(() async {
      events.add(2);
      return 'ok';
    });
    final snapshot = queue.done;
    final third = queue.run(() {
      events.add(3);
      return last.future;
    });

    expect(await SerialQueue().run(() async => 42), 42);
    expect(events, isEmpty);
    ready.complete();
    await failed;
    await snapshot;
    expect(await second, 'ok');
    expect(last.isCompleted, isFalse);
    last.complete(3);
    await queue.done;
    expect(await third, 3);
    expect(events, [1, 2, 3]);
  });
}
