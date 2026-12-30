import 'dart:async';
import 'dart:collection';

/// 限制同一 SSH 会话中同时打开的文件传输流，等待中的流可立即取消。
class TransferLimiter {
  TransferLimiter(this.limit) : assert(limit > 0);

  final int limit;
  final _waiting = LinkedList<_Ticket>();
  int _active = 0;
  int _outstanding = 0;
  int _recovering = 0;
  bool _serial = false;
  bool _paused = false;
  bool _draining = false;

  int get _capacity => _paused || _recovering > 0 ? 0 : (_serial ? 1 : limit);

  /// 同一连接可能同时中断多个文件。等所有恢复操作结束后，串行排空这一批，
  /// 不能由一次重连提前放行其他任务，也不能解除用户或会话的暂停。
  void Function() beginRecovery() {
    _recovering++;
    var released = false;
    return () {
      if (released) return;
      released = true;
      _recovering--;
      _serial = _outstanding > 0;
      _drain();
    };
  }

  void pause() => _paused = true;

  void resume() {
    _paused = false;
    _drain();
  }

  /// 目录传输按流消费，单文件直接注册回调，未轮到的文件不分配中转流。
  Stream<T> schedule<T>(
    Stream<T> Function() open, {
    List<TransferLimiter> services = const [],
    void Function()? onQueued,
    void Function()? onStarted,
  }) {
    final output = StreamController<T>(sync: true);
    output.onListen = () {
      listen(
        open,
        services: services,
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
    List<TransferLimiter> services = const [],
    required void Function(Future<void>? Function()) registerCancel,
    required void Function(T) onData,
    required void Function(Object, StackTrace) onError,
    required void Function() onDone,
    void Function()? onQueued,
    void Function()? onStarted,
  }) {
    final limits = [this, ...services];
    assert(limits.toSet().length == limits.length);
    StreamSubscription<T>? source;
    late final _Ticket ticket;
    var cancelled = false;
    var opening = false;

    void release() {
      if (ticket.released) return;
      ticket.released = true;
      final started = ticket.list == null;
      if (!started) ticket.unlink();
      for (final limiter in limits) {
        if (started) limiter._active--;
        if (--limiter._outstanding == 0) limiter._serial = false;
      }
      if (started) {
        for (final limiter in limits) {
          limiter._drain();
        }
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
      // 一张票只在一个队列等待。标签和两端都有空位才同时占用，
      // 防止 A → B 与 B → A 各占一个名额互相等待。
      for (final limiter in limits) {
        if (limiter._active >= limiter._capacity) {
          limiter._waiting.add(ticket);
          return;
        }
      }
      for (final limiter in limits) {
        limiter._active++;
      }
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
    for (final limiter in limits) {
      limiter._outstanding++;
    }
    _waiting.add(ticket);
    registerCancel(() {
      cancelled = true;
      // 订阅建立过程中取消，等 listen 返回后才能关闭源流。
      return opening ? Future<void>.microtask(stop) : stop();
    });
    if (limits.any((limiter) => limiter._active >= limiter._capacity)) {
      onQueued?.call();
    }
    _drain();
  }

  void _drain() {
    if (_draining) return;
    _draining = true;
    try {
      while (_active < _capacity && _waiting.isNotEmpty) {
        final ticket = _waiting.first..unlink();
        ticket.start();
      }
    } finally {
      _draining = false;
    }
  }
}

final class _Ticket(final void Function() start)
    extends LinkedListEntry<_Ticket> {
  bool released = false;
}
