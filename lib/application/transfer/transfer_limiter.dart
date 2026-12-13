import 'dart:async';
import 'dart:collection';

/// 限制同一 SSH 会话中同时打开的文件传输流，等待中的流可立即取消。
class TransferLimiter {
  TransferLimiter(this.limit) : assert(limit > 0);

  final int limit;
  final _waiting = LinkedList<_Ticket>();
  int _active = 0;
  bool _paused = false;
  bool _draining = false;

  void pause() => _paused = true;

  void resume() {
    _paused = false;
    _drain();
  }

  /// 目录传输按流消费，单文件直接注册回调，未轮到的文件不分配中转流。
  Stream<T> schedule<T>(
    Stream<T> Function() open, {
    void Function()? onQueued,
    void Function()? onStarted,
  }) {
    final output = StreamController<T>(sync: true);
    output.onListen = () {
      listen(
        open,
        registerCancel: (cancel) => output.onCancel = cancel,
        onData: output.add,
        onError: output.addError,
        onDone: () => unawaited(output.close()),
        onQueued: onQueued,
        onStarted: onStarted,
      );
    };
    return output.stream;
  }

  /// 先登记取消函数，再触发排队或启动回调，允许状态监听器同步取消。
  void listen<T>(
    Stream<T> Function() open, {
    required void Function(Future<void>? Function()) registerCancel,
    required void Function(T) onData,
    required void Function(Object, StackTrace) onError,
    required void Function() onDone,
    void Function()? onQueued,
    void Function()? onStarted,
  }) {
    StreamSubscription<T>? source;
    late final _Ticket ticket;
    var cancelled = false;
    var opening = false;

    void release() {
      if (ticket.released) return;
      ticket.released = true;
      // 已出队的票占有一个并发名额。排队中的票可直接摘除，不用扫描队列。
      if (ticket.list == null) {
        _active--;
        _drain();
      } else {
        ticket.unlink();
      }
    }

    Future<void>? stop() {
      final active = source;
      if (active == null) {
        release();
        return null;
      }
      return Future<void>.sync(active.cancel).whenComplete(release);
    }

    void start() {
      try {
        onStarted?.call();
        if (cancelled) return;
        opening = true;
        // stop 负责关闭此订阅并等待源流收尾。
        // ignore: cancel_subscriptions
        final subscription = open().listen(
          (event) {
            if (!cancelled) onData(event);
          },
          onError: (Object error, StackTrace stack) {
            if (!cancelled) onError(error, stack);
          },
          onDone: () {
            if (cancelled) return;
            source = null;
            release();
            if (!cancelled) onDone();
          },
        );
        if (!ticket.released) source = subscription;
      } on Object catch (error, stack) {
        // 同步抛错按流错误交付。先让断线处理暂停队列，再交出并发名额。
        scheduleMicrotask(() {
          if (cancelled) return;
          try {
            onError(error, stack);
          } finally {
            release();
          }
          if (!cancelled) onDone();
        });
      } finally {
        opening = false;
      }
    }

    ticket = _Ticket(start);
    _waiting.add(ticket);
    registerCancel(() {
      cancelled = true;
      // 订阅建立过程中取消，等 listen 返回后才能关闭源流。
      return opening ? Future<void>.microtask(stop) : stop();
    });
    if (_paused || _active >= limit) onQueued?.call();
    _drain();
  }

  void _drain() {
    if (_draining) return;
    _draining = true;
    try {
      while (!_paused && _active < limit && _waiting.isNotEmpty) {
        final ticket = _waiting.first..unlink();
        _active++;
        ticket.start();
      }
    } finally {
      _draining = false;
    }
  }
}

final class _Ticket extends LinkedListEntry<_Ticket> {
  _Ticket(this.start);

  final void Function() start;
  bool released = false;
}
