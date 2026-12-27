import 'dart:async';

enum RefreshRequest { automatic, manual }

/// 一个面板只允许一次采样在途。失效只阻止旧结果发布，不提前释放在途名额。
class RefreshCycle {
  bool? _visible = false; // null 表示已关闭，不允许再次启用。
  bool get disposed => _visible == null;
  bool get enabled => _visible == true;
  int generation = 0;
  bool running = false;
  Timer? timer;
  RefreshRequest? next;

  bool get manual => next == RefreshRequest.manual;
  bool current(int request) => enabled && request == generation;

  bool setEnabled(bool value) {
    if (disposed || value == enabled) return false;
    _visible = value;
    invalidate();
    return true;
  }

  void invalidate() {
    generation++;
    timer?.cancel();
  }

  int? begin(RefreshRequest? ifBusy) {
    if (!enabled) return null;
    if (running) {
      if (!manual && ifBusy != null) next = ifBusy;
      return null;
    }
    timer?.cancel();
    running = true;
    next = null;
    return generation;
  }

  void dispose() {
    _visible = null;
    invalidate();
  }
}
