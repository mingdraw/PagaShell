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
  final bool autoMouse = false,
});

class _Access(
  final DesktopCaller caller,
  final Session target, {
  required final bool autoMouse,
}) {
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
  final DesktopCheck? offstage,
  required final DesktopSize? Function() size,
  required final int Function() revision,
  required final Future<DesktopPixels> Function(DesktopArea, int) capture,
  required final Future<Uint8List> Function(DesktopArea, int) sample,
  required final Future<bool> Function(
    DesktopInput,
    DesktopCheck,
    Future<void> Function()? verify,
  )
  send,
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
  bool get pendingMcpShare => !authorized && caller?.mcp == true;
  // Bind the Agent mode to the first local approval. Later tool calls cannot
  // upgrade a grant made with ordinary per-input review.
  bool get autoMouse =>
      _access?.mode == DesktopGrant.ask && _access?.autoMouse == true;
  bool needsApproval(DesktopTool tool, {bool modified = false}) =>
      tool.needsVision &&
      (!authorized ||
          (_access?.mode == DesktopGrant.ask &&
              tool.input &&
              !(tool == DesktopTool.mouse && autoMouse && !modified)));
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
    final first = access.mode == null;
    if (result == null ||
        (first && (!visible() || size() == null)) ||
        (request.tool.input && result == DesktopGrant.observe) ||
        (!request.canControl && result != DesktopGrant.observe)) {
      stop();
      return false;
    }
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
    _access!.frame = null;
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
  final String? digest,
) {
  bool used = false;

  _Snapshot renew(String token, int revision, Duration now) =>
      _Snapshot(token, size, area, width, height, revision, sample, now, digest)
        ..used = used;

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
    int difference(int i) =>
        (sample[i] - latest[i]).abs() +
        (sample[i + 1] - latest[i + 1]).abs() +
        (sample[i + 2] - latest[i + 2]).abs();
    final longest = max(width, height);
    final edge = min(longest, desktopSampleEdgeFor(area));
    final w = max(1, (width * edge / longest).round());
    final h = max(1, (height * edge / longest).round());
    if (w * h * 4 != latest.length) return true;
    final points = input.events.whereType<RdpPointerInput>();
    final pointer = points.isNotEmpty;
    if (pointer) {
      for (final point in [points.first, points.last]) {
        final cx = (point.x - area.x) * w ~/ area.width;
        final cy = (point.y - area.y) * h ~/ area.height;
        var nearby = 0;
        for (var y = max(0, cy - 2); y <= min(h - 1, cy + 2); y++) {
          for (var x = max(0, cx - 2); x <= min(w - 1, cx + 2); x++) {
            final delta = difference((y * w + x) * 4);
            // A high-contrast obstruction can occupy just one sample when
            // aligned with the grid. Ignore low-level noise and distant motion.
            if (delta > 300 && (x - cx).abs() <= 1 && (y - cy).abs() <= 1) {
              return true;
            }
            if (delta > 75 && ++nearby >= 3) return true;
          }
        }
      }
    }
    // Only the target needs fine detail. Bound the global comparison to
    // 128 x 128 points even for the largest sample, and stop on a mismatch.
    final step = (edge + _overviewSampleEdge - 1) ~/ _overviewSampleEdge;
    final count = ((w + step - 1) ~/ step) * ((h + step - 1) ~/ step);
    final sceneChange = count * 3 ~/ 100 + 1;
    // Sparse changes in counters or graph lines are common while navigating
    // a live monitor. Keep the strict whole-image budget for typing and
    // focus-sensitive keys. A compact new surface still blocks navigation.
    final navigation = input._navigation;
    final threshold = pointer || navigation ? sceneChange : min(6, sceneChange);
    var different = 0;
    for (var y = 0; y < h; y += step) {
      var run = 0;
      for (var x = 0; x < w; x += step) {
        final delta = difference((y * w + x) * 4);
        if (delta <= 75) {
          run = 0;
          continue;
        }
        if (++different >= threshold) return true;
        // Small high-contrast fields can redirect typing without moving six
        // samples. Reject compact changes, but not isolated blinking pixels.
        if (!pointer && delta > 300 && x >= step && y >= step) {
          final above = (y - step) * w + x;
          final dense =
              (difference((above - step) * 4) > 300 ? 1 : 0) +
              (difference(above * 4) > 300 ? 1 : 0) +
              (difference((y * w + x - step) * 4) > 300 ? 1 : 0);
          if (dense >= (navigation ? 3 : 2)) return true;
        }
        if (navigation) {
          if (++run >= 6) return true;
          if (y >= 5 * step) {
            var vertical = 1;
            while (vertical < 6 &&
                difference(((y - step * vertical) * w + x) * 4) > 75) {
              vertical++;
            }
            if (vertical == 6) return true;
          }
          var nearby = 0;
          for (var dy = -step; dy <= step; dy += step) {
            final row = y + dy;
            if (row < 0 || row >= h) continue;
            for (var dx = -step; dx <= step; dx += step) {
              final col = x + dx;
              if (col < 0 || col >= w) continue;
              if (difference((row * w + col) * 4) > 75 && ++nearby >= 6) {
                return true;
              }
            }
          }
        }
      }
    }
    return false;
  }
}

/// A follow-up can reuse a zoomed area without having to rediscover it on
/// the full screen. Omitting observe on an input keeps the receipt-only API.
class const _Observation(
  final DesktopArea? area,
  final int edge,
  final bool changesOnly,
  final _Wait? wait,
) {
  static _Observation? parse(
    DesktopTool tool,
    _Arguments args,
    _Snapshot? previous,
    int overviewEdge,
  ) {
    final mode = args.optional('observe', tool.input ? '' : 'screen');
    if (mode.isEmpty || mode == 'none') return null;
    final keep = mode == 'same' || mode == 'changes';
    final area = tool == DesktopTool.zoom
        ? previous!.crop(args)
        : keep
        ? previous!.area
        : null;
    final fallback = keep
        ? max(previous!.width, previous.height)
        : tool == DesktopTool.zoom
        ? 1600
        : overviewEdge;
    final edge = args.integer('max_edge', fallback: fallback);
    final wait = tool == DesktopTool.wait
        ? _Wait.parse(args)
        : tool.input
        ? _Wait.afterInput
        : null;
    return _Observation(area, edge, mode == 'changes', wait);
  }
}

class const _Wait(
  final bool stable,
  final int timeout,
  final int settle, {
  final bool requireChange = false,
}) {
  // Give a just-submitted gesture time to arrive before judging stability.
  static const afterInput = _Wait(true, 750, 125, requireChange: true);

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
    void Function() check, {
    Future<bool> Function()? pixelsChanged,
  }) async {
    final clock = Stopwatch()..start();
    var last = 0;
    var sampleAfter = 0;
    var ready = !requireChange;
    while (true) {
      check();
      final now = clock.elapsedMilliseconds;
      final current = view.revision();
      if (current != previous && now >= sampleAfter) {
        previous = current;
        if (!stable) {
          if (pixelsChanged == null || await pixelsChanged()) return true;
          // A clock or animation outside a watched crop can continually
          // produce new frames. Coalesce redraws locally until the deadline.
          if (clock.elapsedMilliseconds >= timeout) return false;
          sampleAfter = min(timeout, clock.elapsedMilliseconds + 1000);
          continue;
        }
        ready = true;
        last = now;
      }
      if (stable && ready && now - last >= settle) return true;
      if (now >= timeout) return false;
      // Only poll the local delivery counter during an explicit wait.
      await Future<void>.delayed(
        Duration(milliseconds: min(50, timeout - now)),
      );
    }
  }
}
