part of 'desktop_tools.dart';

enum DesktopGrant {
  observe,
  ask,
  control;

  bool get controlsInput => this != observe;
}

class const DesktopPrompt({
  required final DesktopCaller caller,
  required final String target,
  required final DesktopTool tool,
  required final String purpose,
  required final String? preview,
  required final bool canControl,
});

class _Access(final DesktopCaller caller, final Session target) {
  DesktopGrant? mode;
  bool busy = false;
  _Snapshot? frame;
  int frameGeneration = 0;
  int? callbackId;
}

/// Owned by a live viewer. No frame subscriptions, background captures or
/// periodic timers are started when the feature is enabled.
class DesktopView({
  required final DesktopCheck visible,
  final DesktopCheck? backgroundReady,
  final DesktopCheck? preparing,
  required final DesktopSize? Function() size,
  required final int Function() revision,
  required final Future<DesktopPixels> Function(DesktopArea, int) capture,
  required final Future<Uint8List> Function(DesktopArea, int) sample,
  required final Future<bool> Function(DesktopInput, DesktopCheck) send,
  final void Function(DesktopView?)? onAccessChanged,
  final void Function()? onGranted,
}) {
  final prompt = Rxn<DesktopPrompt>();
  final grant = Rxn<DesktopGrant>();
  // Hiding a fullscreen view may synchronously revoke access while Flutter
  // is building that view. Notify the separate tab tree after this build.
  late final tabChanges = Stream<void>.multi((listener) {
    final worker = everAll([prompt, grant], (_) => listener.add(null));
    listener.onCancel = worker.dispose;
  });

  DesktopCaller? get caller => _access?.caller;
  _Access? _access;
  Completer<DesktopGrant?>? _decision;
  bool get active => _access != null;
  bool get authorized => _access?.mode != null;
  bool get continuous => _access?.mode == DesktopGrant.control;
  bool get blocksLocalInput => _access?.mode?.controlsInput == true;
  bool _tabVisible = false;
  Session? get target => _access?.target;

  // Only a grant made on the visible target can keep the same session alive
  // when it moves offstage. A new caller cannot start a hidden screen share.
  bool get available =>
      visible() || (authorized && backgroundReady?.call() == true);

  Future<bool> _ask(_Access access, DesktopPrompt request) async {
    final decision = _decision = Completer<DesktopGrant?>();
    prompt.value = request;
    final result = await decision.future.timeout(
      const Duration(seconds: 60),
      onTimeout: () => null,
    );
    if (!identical(_decision, decision) || !identical(_access, access)) {
      return false;
    }
    // An unanswered input review expires only that action. Explicit denial
    // still stops the grant, and an unanswered first prompt grants nothing.
    if (!decision.isCompleted) {
      cancelPendingApproval();
      return false;
    }
    _decision = null;
    prompt.value = null;
    if (result == null ||
        (request.tool.input && result == DesktopGrant.observe) ||
        (!request.canControl && result != DesktopGrant.observe)) {
      stop();
      return false;
    }
    final first = access.mode == null;
    access.mode = result;
    grant.value = result;
    if (first) onGranted?.call();
    return true;
  }

  void decide(DesktopPrompt request, DesktopGrant? permission) {
    final decision = _decision;
    if (decision == null ||
        decision.isCompleted ||
        !identical(prompt.value, request)) {
      return;
    }
    decision.complete(permission);
  }

  void cancelPendingApproval() {
    if (_decision != null) resetObservation();
  }

  /// The same live connection can outlast a resolution change or an updated
  /// task instruction. Never reuse an observation from before that boundary.
  void resetObservation() {
    final access = _access;
    if (access == null) return;
    if (!authorized) {
      stop();
      return;
    }
    access.frame = null;
    access.frameGeneration++;
    _cancelPrompt();
  }

  void stop() {
    if (_access == null) return;
    _access = null;
    onAccessChanged?.call(null);
    _cancelPrompt();
    grant.value = null;
  }

  void _cancelPrompt() {
    final decision = _decision;
    _decision = null;
    if (decision != null && !decision.isCompleted) decision.complete(null);
    prompt.value = null;
  }
}

class _Snapshot(
  final String token,
  final DesktopSize size,
  final DesktopArea area,
  final int width,
  final int height,
  final int revision,
  final Uint8List sample,
  final Duration at,
) {
  bool used = false;

  (int, int) point(int x, int y) {
    if (x >= width || y >= height) throw const FormatException();
    return (
      area.x + ((2 * x + 1) * area.width ~/ (2 * width)),
      area.y + ((2 * y + 1) * area.height ~/ (2 * height)),
    );
  }

  DesktopArea crop(_Arguments args) {
    final x = args.integer('x', upper: width - 1);
    final y = args.integer('y', upper: height - 1);
    final w = args.integer('width', upper: width - x);
    final h = args.integer('height', upper: height - y);
    final left = x * area.width ~/ width;
    final top = y * area.height ~/ height;
    return (
      x: area.x + left,
      y: area.y + top,
      width: ((x + w) * area.width + width - 1) ~/ width - left,
      height: ((y + h) * area.height + height - 1) ~/ height - top,
    );
  }

  // Check the pointer neighborhood separately. A dialog over the intended
  // button may affect far less than 3% of a high-resolution desktop.
  bool changed(Uint8List latest, DesktopInput input) {
    if (sample.length != latest.length ||
        sample.isEmpty ||
        sample.length % 4 != 0) {
      return true;
    }
    bool differs(int i) =>
        (sample[i] - latest[i]).abs() +
            (sample[i + 1] - latest[i + 1]).abs() +
            (sample[i + 2] - latest[i + 2]).abs() >
        75;
    final scale = min(1.0, desktopSampleEdge / max(width, height));
    final w = max(1, (width * scale).round());
    final h = max(1, (height * scale).round());
    final pointer = input.events.firstOrNull is RdpPointerInput;
    if (w * h * 4 == latest.length && pointer) {
      for (final point in [
        input.events.first,
        input.events.last,
      ].cast<RdpPointerInput>()) {
        final cx = (point.x - area.x) * w ~/ area.width;
        final cy = (point.y - area.y) * h ~/ area.height;
        var nearby = 0;
        for (var y = max(0, cy - 2); y <= min(h - 1, cy + 2); y++) {
          for (var x = max(0, cx - 2); x <= min(w - 1, cx + 2); x++) {
            if (differs((y * w + x) * 4) && ++nearby >= 3) return true;
          }
        }
      }
    }
    var different = 0;
    for (var i = 0; i < latest.length; i += 4) {
      if (differs(i)) {
        // A small prompt can redirect typing anywhere. Allow minor noise
        // such as a blinking caret but require a new observation for changes.
        if (++different >= 6 && !pointer) return true;
      }
    }
    return different * 4 * 100 > latest.length * 3;
  }
}

class const _Wait(final bool stable, final int timeout, final int settle) {
  factory _Wait.parse(_Arguments args) {
    final mode = args.optional('wait_for', 'change');
    if (mode != 'change' && mode != 'stable') throw const FormatException();
    final timeout = args.integer('timeout_ms', fallback: 2500);
    final settle = args.integer('settle_ms', fallback: min(350, timeout));
    if (settle > timeout) throw const FormatException();
    return _Wait(mode == 'stable', timeout, settle);
  }

  Future<bool> until(
    DesktopView view,
    int previous,
    void Function() check,
  ) async {
    final clock = Stopwatch()..start();
    var last = 0;
    while (true) {
      check();
      final now = clock.elapsedMilliseconds;
      final current = view.revision();
      if (current != previous) {
        if (!stable) return true;
        last = now;
        previous = current;
      }
      if (stable && now - last >= settle) return true;
      if (now >= timeout) return false;
      // Only poll the local delivery counter during an explicit wait.
      await Future<void>.delayed(
        Duration(milliseconds: min(50, timeout - now)),
      );
    }
  }
}
