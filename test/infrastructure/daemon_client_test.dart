import 'dart:async';
import 'dart:convert';
import 'dart:io' show pid;
import 'dart:isolate';

import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/domain/daemon/daemon_client.dart';
import 'package:pagashell/infrastructure/daemon/rust_daemon_client.dart';

import '../support/in_memory_daemon_client.dart';

void main() {
  test(
    'a revoked or disconnected callback cannot send a serialized image',
    () async {
      final replies = <(String?, String?)>[];
      final client = RustDaemonClient(
        replyCallbackFn:
            ({required id, resultJson, errorCode, errorMessage}) async {
              replies.add((resultJson, errorCode));
            },
        disconnectFn: () async {},
      );
      addTearDown(client.dispose);
      const payload = {'imagePng': 'sample'};
      var allowed = true;
      final pending = client.replyCallback(
        1,
        result: payload,
        authorizeResult: () => allowed,
      );
      allowed = false;
      await pending;
      expect(replies.single, (null, 'cancelled'));
      final interrupted = client.replyCallback(2, result: payload);
      final failure = expectLater(interrupted, throwsA(isA<DaemonException>()));
      await client.disconnect();
      await failure;
      expect(replies, hasLength(1));
    },
  );

  test(
    'DaemonException parses structured IPC error codes and fallback text',
    () {
      final coded = DaemonException.fromErrorMessage(
        'ui_unavailable: UI 已退入托盘\nstack',
      );
      expect(coded.code, 'ui_unavailable');
      expect(coded.message, 'UI 已退入托盘');

      final generic = DaemonException.fromErrorMessage('unexpected failure');
      expect(generic.code, 'daemon_error');
      expect(generic.message, 'unexpected failure');
    },
  );

  test('RustDaemonClient parses hello_ok, event, and callback frames', () {
    final hello = RustDaemonClient.parseIncomingFrame(
      jsonEncode({
        'type': 'hello_ok',
        'pid': 1024,
        'version': 1,
        'ui_already_attached': true,
      }),
    );
    expect(hello, isA<DaemonHelloFrame>());
    final helloInfo = (hello! as DaemonHelloFrame).info;
    expect(helloInfo.pid, 1024);
    expect(helloInfo.protocolVersion, 1);
    expect(helloInfo.uiAlreadyAttached, isTrue);

    final event = RustDaemonClient.parseIncomingFrame(
      jsonEncode({
        'type': 'event',
        'event': 'ui.command',
        'data': {'action': 'window.show'},
      }),
    );
    expect(event, isA<DaemonEventFrame>());
    final eventFrame = event! as DaemonEventFrame;
    expect(eventFrame.event.event, 'ui.command');
    expect(eventFrame.event.data['action'], 'window.show');

    final callback = RustDaemonClient.parseIncomingFrame(
      jsonEncode({
        'type': 'callback',
        'id': 77,
        'method': 'project.review',
        'params': {'tool': 'apply'},
      }),
    );
    expect(callback, isA<DaemonCallbackFrame>());
    final callbackFrame = callback! as DaemonCallbackFrame;
    expect(callbackFrame.callback.id, 77);
    expect(callbackFrame.callback.method, 'project.review');
    expect(callbackFrame.callback.params['tool'], 'apply');
  });

  test(
    'InMemoryDaemonClient records requests, events, and callback replies',
    () async {
      final client = InMemoryDaemonClient(
        onRequest: (method, params) async => {
          'method': method,
          'echo': params['v'],
        },
      );
      addTearDown(client.dispose);

      expect(await client.ensureStarted(), 4242);
      final info = await client.connect();
      expect(info.pid, 4242);

      final reply = await client.request('daemon.ping', {'v': 'ok'});
      expect(reply, {'method': 'daemon.ping', 'echo': 'ok'});

      final events = <DaemonEvent>[];
      final sub = client.events.listen(events.add);
      addTearDown(sub.cancel);
      client.emitEvent('ui.focus');
      await Future<void>.delayed(Duration.zero);
      expect(events.single.event, 'ui.focus');

      await client.replyCallback(9, result: {'approved': true});
      expect(client.callbackReplies.single.id, 9);
      expect(client.callbackReplies.single.result, {'approved': true});
    },
  );

  group('RustDaemonClient.disconnect', () {
    Stream<String> buildFrbLikeStream(
      ReceivePort receivePort,
      Object closeSentinel, {
      void Function()? onClosed,
    }) {
      final rawStream = () async* {
        try {
          await for (final raw in receivePort) {
            if (identical(raw, closeSentinel)) break;
            yield raw as String;
          }
        } finally {
          receivePort.close();
          onClosed?.call();
        }
      }();
      final controller = StreamController<String>(sync: true);
      final inner = rawStream.listen(
        controller.add,
        onError: controller.addError,
        onDone: controller.close,
      );
      controller
        ..onPause = inner.pause
        ..onResume = inner.resume
        ..onCancel = inner.cancel;
      return controller.stream;
    }

    test(
      'calls daemonDisconnect before cancelling blocked ReceivePort stream',
      () async {
        const closeSentinel = Object();
        final receivePort = ReceivePort();
        addTearDown(receivePort.close);
        final streamClosed = Completer<void>();
        var disconnectCalls = 0;

        final client = RustDaemonClient(
          connectStreamFn: () => buildFrbLikeStream(
            receivePort,
            closeSentinel,
            onClosed: () {
              if (!streamClosed.isCompleted) streamClosed.complete();
            },
          ),
          disconnectFn: () async {
            disconnectCalls++;
            if (disconnectCalls >= 1) {
              // Simulate fixed Rust daemon_disconnect() dropping StreamSink<String>.
              receivePort.sendPort.send(closeSentinel);
            }
          },
          cancelTimeout: const Duration(seconds: 2),
        );
        addTearDown(client.dispose);

        final connectFuture = client.connect();
        receivePort.sendPort.send(
          jsonEncode({
            'type': 'hello_ok',
            'pid': 7788,
            'version': 1,
            'ui_already_attached': false,
          }),
        );
        final info = await connectFuture;
        expect(info.pid, 7788);

        await client.disconnect().timeout(const Duration(milliseconds: 500));
        expect(disconnectCalls, 1);
        await streamClosed.future.timeout(const Duration(milliseconds: 200));
      },
    );

    test(
      'completes within cancelTimeout even if underlying stream never closes',
      () async {
        const closeSentinel = Object();
        final receivePort = ReceivePort();
        addTearDown(receivePort.close);
        var disconnectCalls = 0;

        final client = RustDaemonClient(
          connectStreamFn: () => buildFrbLikeStream(receivePort, closeSentinel),
          disconnectFn: () async {
            disconnectCalls++;
          },
          cancelTimeout: const Duration(milliseconds: 50),
        );
        addTearDown(client.dispose);

        final connectFuture = client.connect();
        receivePort.sendPort.send(
          jsonEncode({
            'type': 'hello_ok',
            'pid': 8899,
            'version': 1,
            'ui_already_attached': false,
          }),
        );
        await connectFuture;

        await client.disconnect().timeout(const Duration(milliseconds: 300));
        expect(disconnectCalls, 1);
      },
    );

    test(
      'tryConnectExisting returns null on failure and info when reachable',
      () async {
        final missing = RustDaemonClient(
          connectStreamFn: () => Stream<String>.error(StateError('no socket')),
          disconnectFn: () async {},
        );
        addTearDown(missing.dispose);
        expect(await missing.tryConnectExisting(), isNull);

        const closeSentinel = Object();
        final receivePort = ReceivePort();
        addTearDown(receivePort.close);
        final client = RustDaemonClient(
          connectStreamFn: () => buildFrbLikeStream(receivePort, closeSentinel),
          disconnectFn: () async {
            receivePort.sendPort.send(closeSentinel);
          },
        );
        addTearDown(client.dispose);

        final infoFuture = client.tryConnectExisting();
        receivePort.sendPort.send(
          jsonEncode({
            'type': 'hello_ok',
            'pid': 9001,
            'version': 1,
            'ui_already_attached': false,
          }),
        );
        final info = await infoFuture;
        expect(info?.pid, 9001);
        expect(info?.uiAlreadyAttached, isFalse);
      },
    );

    test(
      'launch waits for in-process services before attaching the window',
      () async {
        const closeSentinel = Object();
        final receivePort = ReceivePort();
        addTearDown(receivePort.close);
        final startedGate = Completer<void>();
        var connectCalls = 0;

        final client = RustDaemonClient(
          ensureStartedFn: () async {
            await startedGate.future;
            return pid;
          },
          connectStreamFn: () {
            connectCalls++;
            receivePort.sendPort.send(
              jsonEncode({
                'type': 'hello_ok',
                'pid': pid,
                'version': 1,
                'ui_already_attached': false,
              }),
            );
            return buildFrbLikeStream(receivePort, closeSentinel);
          },
          disconnectFn: () async {
            receivePort.sendPort.send(closeSentinel);
          },
        );
        addTearDown(client.dispose);

        final launch = client.connectForLaunch();
        await Future<void>.delayed(Duration.zero);
        expect(connectCalls, 0);

        startedGate.complete();
        expect(await launch, isTrue);
        expect(connectCalls, 1);
      },
    );

    test('disconnect during launch aborts before connecting', () async {
      final startedGate = Completer<void>();
      var connectCalls = 0;
      final client = RustDaemonClient(
        ensureStartedFn: () async {
          await startedGate.future;
          return pid;
        },
        connectStreamFn: () {
          connectCalls++;
          return const Stream<String>.empty();
        },
        disconnectFn: () async {},
      );
      addTearDown(client.dispose);

      final launch = expectLater(
        client.connectForLaunch(),
        throwsA(isA<DaemonException>()),
      );
      await client.disconnect();
      startedGate.complete();
      await launch;
      expect(connectCalls, 0);
    });

    test('concurrent connect shares a handshake and waits for the previous disconnect', () async {
      final streams = <StreamController<String>>[];
      final closing = Completer<void>();
      final client = RustDaemonClient(
        connectStreamFn: () {
          final frames = StreamController<String>();
          streams.add(frames);
          return frames.stream;
        },
        disconnectFn: () => closing.future,
      );
      addTearDown(() async {
        if (!closing.isCompleted) closing.complete();
        await client.dispose();
        for (final frames in streams) {
          await frames.close();
        }
      });
      const hello =
          '{"type":"hello_ok","pid":123,"version":1,"ui_already_attached":false}';
      final first = client.connect();
      final second = client.connect();
      streams.single.add(hello);
      final infos = await Future.wait([first, second])
          .timeout(const Duration(seconds: 1));
      expect(infos.map((h) => h.pid), [123, 123]);
      final disconnect = client.disconnect();
      final next = client.connect();
      await Future<void>.delayed(Duration.zero);
      expect(streams, hasLength(1));
      closing.complete();
      await disconnect;
      await Future<void>.delayed(Duration.zero);
      expect(streams, hasLength(2));
      streams.last.add(hello);
      expect((await next).pid, 123);
    });

    test(
      'a failed synchronous stream open leaves no orphan handshake',
      () async {
        var attempts = 0;
        final client = RustDaemonClient(
          connectStreamFn: () {
            attempts++;
            throw StateError('stream open failed');
          },
          disconnectFn: () async {},
        );
        expect(await client.tryConnectExisting(), isNull);
        expect(await client.tryConnectExisting(), isNull);
        expect(attempts, 2);
        await client.dispose();
      },
    );

    test(
      'disconnect during in-flight connect aborts handshake immediately',
      () async {
        const closeSentinel = Object();
        final receivePort = ReceivePort();
        addTearDown(receivePort.close);
        final client = RustDaemonClient(
          connectStreamFn: () => buildFrbLikeStream(receivePort, closeSentinel),
          disconnectFn: () async {
            receivePort.sendPort.send(closeSentinel);
          },
        );
        addTearDown(client.dispose);

        final connectFuture = expectLater(
          client.connect().timeout(const Duration(milliseconds: 500)),
          throwsA(
            isA<DaemonException>().having(
              (e) => e.code,
              'code',
              'daemon_disconnected',
            ),
          ),
        );
        await Future<void>.delayed(Duration.zero);
        await client.disconnect().timeout(const Duration(milliseconds: 500));

        await connectFuture;
      },
    );

    test(
      'a second launch only activates the owner and never attaches to it',
      () async {
        final client = RustDaemonClient(
          ensureStartedFn: () async => pid + 1,
          connectStreamFn: () => fail('must not open a service connection'),
          disconnectFn: () async {},
        );
        expect(await client.connectForLaunch(), isFalse);
        await client.dispose().timeout(const Duration(milliseconds: 500));

        expect(await client.tryConnectExisting(), isNull);
        await expectLater(
          client.connect(),
          throwsA(
            isA<DaemonException>().having(
              (e) => e.code,
              'code',
              'daemon_disconnected',
            ),
          ),
        );
        await expectLater(
          client.request('ui.attach'),
          throwsA(
            isA<DaemonException>().having(
              (e) => e.code,
              'code',
              'daemon_disconnected',
            ),
          ),
        );
        await expectLater(
          client.replyCallback(1, result: const {'ok': true}),
          throwsA(
            isA<DaemonException>().having(
              (e) => e.code,
              'code',
              'daemon_disconnected',
            ),
          ),
        );
      },
    );
  });
}
