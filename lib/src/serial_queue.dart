/// 每个独立的写入目标使用自己的队列。单次调用保留返回值和异常，
/// 已排队的后续操作不因前一次失败而跳过。
final class SerialQueue {
  SerialQueue([Future<void>? ready]) : _tail = ready ?? Future<void>.value();

  Future<void> _tail;
  Future<void> get done => _tail;

  Future<T> run<T>(Future<T> Function() action) {
    final result = _tail.then<T>((_) => action());
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }
}
