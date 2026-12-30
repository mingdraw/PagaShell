import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/services.dart' show PhysicalKeyboardKey;
import 'package:get/get.dart';

import '../../domain/rdp/desktop_text_recognizer.dart';
import '../../domain/rdp/desktop_tool.dart';
import '../../domain/rdp/rdp_engine.dart';
import '../../domain/vnc/vnc_engine.dart';
import '../ai/ssh_ops_tools.dart';
import '../session/session.dart';
import '../session/session_controller.dart';
import 'desktop_text.dart';
import 'rdp_scan_codes.dart';

export '../../domain/rdp/desktop_tool.dart';

part 'desktop_input.dart';
part 'desktop_view.dart';

typedef DesktopArea = ({int x, int y, int width, int height});
typedef DesktopSize = ({int width, int height});
typedef DesktopCaller = ({bool mcp, Object identity});
typedef DesktopCheck = bool Function();
// Keep fine detail at the pointer even on a 4K desktop. Only explicit
// captures with input permission need this local comparison image.
const _overviewSampleEdge = 128;
int desktopSampleEdgeFor(DesktopArea area) =>
    switch (max(area.width, area.height)) {
      <= 1280 => _overviewSampleEdge,
      <= 2560 => _overviewSampleEdge * 2,
      _ => _overviewSampleEdge * 4,
    };

/// Only the compressed image goes to the current request. The small comparison
/// sample stays local and is discarded when the last frame handle expires.
class const DesktopPixels({
  required final int width,
  required final int height,
  required final String pngBase64,
  required final Uint8List sample,
  // Alias of the encoder buffer for the duration of this capture only.
  final Uint8List? pngBytes,
  final String? digest,
});

class const DesktopResult(
  final Map<String, Object?> data, {
  final String? image,
  // Keep readings out of the ordinary, persisted tool receipt.
  final DesktopText text = const DesktopText(),
}) {
  bool get isError => data.containsKey('error');
  bool get denied => data['denied'] == true;
  bool get needsNewFrame => switch (data['error']) {
    'stale_frame_take_screenshot' || 'screen_changed_take_screenshot' => true,
    _ => false,
  };
  static DesktopResult error(String reason, {bool denied = false}) =>
      DesktopResult({'error': reason, if (denied) 'denied': true});
}

class const _Denied(final String reason) implements Exception;

/// Shared by Agent and operations MCP. The caller supplies only a session
/// reference, never an engine id, texture id, clipboard or local window handle.
class DesktopTools(
  final RxBool enabled,
  final SessionController _sessions, {
  final DesktopTextRecognizer? textRecognizer,
}) extends GetxController {
  bool _reading = false;
  final _views = Map<RdpEngineSession, DesktopView>.identity();
  final _background = <DesktopView>{};
  final _backgroundChanges = StreamController<void>.broadcast();
  Stream<void> get backgroundChanges => _backgroundChanges.stream;
  Iterable<DesktopView> get background =>
      _background.where((v) => v.active && !v._tabVisible);

  // A standalone viewer without the main window's request panel cannot
  // direct the user to an offstage consent prompt.
  bool canLocateOffstage(DesktopView view) =>
      _backgroundChanges.hasListener && view.offstage?.call() == true;

  // A visible fullscreen placeholder already has its own stop button.
  void setTabVisible(DesktopView view, bool visible) {
    if (view._tabVisible == visible) return;
    view._tabVisible = visible;
    if (_background.contains(view) && !_backgroundChanges.isClosed) {
      _backgroundChanges.add(null);
    }
  }

  // Visibility updates can arrive while another FlutterView is building.
  // Send only transitions to the main window, never frame notifications.
  void setBackground(DesktopView view, bool hidden) {
    final changed = hidden && (view.authorized || view.pendingMcpShare)
        ? _background.add(view)
        : _background.remove(view);
    if (changed && !_backgroundChanges.isClosed) _backgroundChanges.add(null);
  }

  final _workers = <Worker>[];
  final _clock = Stopwatch()..start();
  static final _random = Random.secure();

  // A call already in flight (including another tool from one model response)
  // must not be able to guess the handle of a not-yet-delivered screenshot.
  static String _newFrame() =>
      'frame-${base64Url.encode(List<int>.generate(15, (_) => _random.nextInt(256)))}';

  @override
  void onInit() {
    super.onInit();
    _workers.add(ever(enabled, (_) => _revokeWhere((_) => true)));
    _workers.add(
      ever(_sessions.sessions, (_) {
        for (final view in _views.values) {
          if (view._access case final access?) {
            if (_sessions.boundSession(access.target) == null) view.stop();
          }
        }
      }),
    );
  }

  @override
  void onClose() {
    for (final worker in _workers) {
      worker.dispose();
    }
    _revokeWhere((_) => true);
    _views.clear();
    _background.clear();
    unawaited(_backgroundChanges.close());
    super.onClose();
  }

  void attach(RdpEngineSession engine, DesktopView view) {
    _views[engine]?.stop();
    _views[engine] = view;
  }

  /// The original tab can show and cancel sharing while its panel is fullscreen.
  DesktopView? attachedView(RdpEngineSession engine) => _views[engine];

  void detach(RdpEngineSession engine, DesktopView view) {
    view.stop();
    setBackground(view, false);
    if (identical(_views[engine], view)) _views.remove(engine);
  }

  void _revokeWhere(bool Function(DesktopCaller) matches) {
    for (final view in _views.values) {
      if (view._access case final access?) {
        if (matches(access.caller)) view.stop();
      }
    }
  }

  void revoke(DesktopCaller caller, {String? sessionId, int? callbackId}) {
    for (final view in _views.values) {
      final access = view._access;
      if (access != null &&
          access.caller == caller &&
          (sessionId == null || access.target.id == sessionId)) {
        if (callbackId == null) {
          view.stop();
        } else if (access.callbackId == callbackId) {
          // Cancellation of one MCP operation cannot end the transport's
          // grant or invalidate a later request using the same session.
          view.resetObservation();
        }
      }
    }
  }

  void revokeMcp() => _revokeWhere((c) => c.mcp);

  void resetObservations(DesktopCaller caller) {
    for (final view in _views.values) {
      if (view.caller == caller) view.resetObservation();
    }
  }

  /// Bind transient model context to this exact grant. A later approval,
  /// including one by the same caller, does not restore the old context.
  DesktopCheck? grantGuard(DesktopCaller caller, Session target) {
    final view = _views[_sessions.boundSession(target)?.desktopSession];
    final access = view?._access;
    if (view == null ||
        access == null ||
        access.caller != caller ||
        access.mode == null) {
      return null;
    }
    return () =>
        enabled.value &&
        !isClosed &&
        identical(view._access, access) &&
        view.available &&
        identical(_views[_sessions.boundSession(target)?.desktopSession], view);
  }

  bool mayShare(DesktopCaller caller, Session target, String token) {
    final view = _views[_sessions.boundSession(target)?.desktopSession];
    final frame = view?._access?.frame;
    return enabled.value &&
        !isClosed &&
        view != null &&
        view.available &&
        view._access?.caller == caller &&
        frame != null &&
        frame.token == token &&
        view.size() == frame.size &&
        _clock.elapsed - frame.at <= _frameLifetime;
  }

  Future<DesktopResult> call(
    DesktopTool tool,
    Map<String, dynamic> arguments, {
    required Session? target,
    required DesktopCaller caller,
    required bool canControl,
    required DesktopCheck valid,
    bool autoMouse = false,
    int overviewEdge = 1280,
    Future<bool> Function()? verifyRequest,
    int? callbackId,
  }) async {
    try {
      if (!enabled.value || isClosed || !valid() || tool.input && !canControl) {
        throw const _Denied('desktop_access_denied');
      }
      final args = _Arguments(tool, arguments);
      final id = args.string('session_id', maxLength: 256);
      final session = _sessions.boundSession(target);
      final engine = session?.desktopSession;
      if (session == null ||
          engine == null ||
          session.kind != SessionKind.remoteDesktop ||
          id != session.id ||
          !session.host.isDesktop) {
        throw const _Denied('desktop_session_unavailable');
      }
      var attached = _views[engine];
      // open_service can finish just before the viewer is mounted or its
      // initial resize settles. Wait only on an explicit first screenshot.
      if (tool == DesktopTool.screenshot &&
          _sessions.activeSessionId.value == id &&
          (attached == null || attached.preparing?.call() == true)) {
        final deadline = _clock.elapsed + const Duration(seconds: 4);
        while (_clock.elapsed < deadline &&
            (attached == null || attached.preparing?.call() == true)) {
          await Future<void>.delayed(const Duration(milliseconds: 40));
          if (isClosed ||
              !enabled.value ||
              !valid() ||
              _sessions.boundSession(session) == null ||
              _sessions.activeSessionId.value != id ||
              (attached != null && !identical(_views[engine], attached))) {
            throw const _Denied('desktop_cancelled');
          }
          attached = _views[engine];
        }
      }
      final view = attached;
      // An operations client can ask to see an inactive desktop. Only the
      // local user can reveal it and grant access in the target viewer.
      final canReveal =
          caller.mcp && view != null && !view.active && canLocateOffstage(view);
      if (tool == DesktopTool.status) {
        args.finish();
        final stats = engine is RdpNetworkSession
            ? engine.latestNetworkStats
            : null;
        final size = view?.size();
        final ownsGrant =
            view != null && view.caller == caller && view.authorized;
        final canRequest =
            canReveal ||
            (view != null &&
                view.available &&
                (!view.active || (ownsGrant && !view._access!.busy)));
        return DesktopResult({
          'session_id': id,
          'protocol': session.host.serviceType.name,
          'phase': session.phase.name,
          'via_gateway': session.host.gatewayId != null,
          'visible': view?.visible() == true,
          'background':
              ownsGrant &&
              view.available &&
              (_background.contains(view) || !view.visible()),
          'frame_ready': size != null,
          'can_request_screenshot': canRequest,
          'can_request_input':
              canControl &&
              canRequest &&
              view.grant.value != DesktopGrant.observe,
          if (ownsGrant) ...{
            'access': view.grant.value!.name,
            if (view.autoMouse) 'auto_mouse': true,
          },
          if (size != null) ...{'width': size.width, 'height': size.height},
          if (stats != null)
            'network': {
              'transport': stats.transport.name,
              'rtt_ms': stats.rttMs,
              'throughput_kbps': stats.throughputKbps,
              'bandwidth_kbps': stats.bandwidthKbps,
              'packet_loss_percent': stats.packetLossPercent,
              'fps': stats.fps,
              'quality': stats.qualityTier.name,
              'quality_mode': stats.qualityMode.name,
            },
        });
      }
      if (tool == DesktopTool.release) {
        args.finish();
        if (view?._access?.caller == caller) view!.stop();
        return DesktopResult({'session_id': id, 'released': true});
      }
      final revealFirst = tool == DesktopTool.screenshot && canReveal;
      if (view == null || !view.available && !revealFirst) {
        throw const _Denied('show_target_desktop_first');
      }
      final initialSize = view.size();
      if (initialSize == null && !revealFirst) {
        throw const _Denied('wait_for_desktop_frame');
      }
      final purpose = args.string('purpose');
      if (containsSensitiveOutput(purpose) || _unsafeLabel.hasMatch(purpose)) {
        throw const FormatException();
      }
      final existing = view._access;
      if (existing != null && (existing.caller != caller || existing.busy)) {
        throw const _Denied('desktop_busy');
      }
      final access =
          existing ??
          _Access(
            caller,
            session,
            autoMouse: autoMouse && !caller.mcp && canControl,
          );
      final frame = access.frame;
      if (tool.needsFrame) {
        final token = args.string('frame_id', maxLength: 128);
        if (frame == null ||
            frame.token != token ||
            frame.size != initialSize ||
            tool.input && frame.used ||
            _clock.elapsed - frame.at > _frameLifetime) {
          throw const _Denied('stale_frame_take_screenshot');
        }
      }
      final input = tool.input
          ? DesktopInput._parse(tool, args, frame!, engine is VncEngineSession)
          : null;
      final observation = _Observation.parse(tool, args, frame, overviewEdge);
      args.finish();
      if (access.mode == DesktopGrant.observe && tool.input) {
        throw const _Denied('desktop_observation_only');
      }
      final frameGeneration = access.frameGeneration;
      late final DesktopSize size;
      bool connected() =>
          valid() &&
          !isClosed &&
          enabled.value &&
          identical(view._access, access) &&
          _sessions.boundSession(session) != null;
      bool sameFrameSpace() =>
          access.frameGeneration == frameGeneration && view.size() == size;
      bool current() => connected() && view.available && sameFrameSpace();
      void check() {
        if (!connected() || !view.available) {
          throw const _Denied('desktop_cancelled');
        }
        if (!sameFrameSpace()) {
          throw const _Denied('screen_changed_take_screenshot');
        }
      }

      Future<void> checkTransport() async {
        check();
        if (verifyRequest != null && !await verifyRequest()) {
          if (identical(view._access, access) &&
              access.frameGeneration == frameGeneration) {
            if (existing == null) {
              view.stop();
            } else {
              view.resetObservation();
            }
          }
          throw const _Denied('desktop_cancelled');
        }
        check();
      }

      if (existing == null) {
        view._access = access;
        view.onAccessChanged?.call(view);
      }
      access.callbackId = callbackId;
      access.busy = true;
      Map<String, Object?>? receipt;
      try {
        if (view.needsApproval(
          tool,
          modified: input?.events.firstOrNull is RdpKeyInput,
        )) {
          final allowed = await view._ask(
            access,
            DesktopPrompt(
              caller: caller,
              target: session.title,
              tool: tool,
              purpose: purpose,
              preview: input?.preview,
              canControl: canControl,
              autoMouse: access.autoMouse && access.mode == null,
            ),
          );
          if (!allowed) throw const _Denied('desktop_permission_denied');
        }
        // A hidden tab may have suspended its texture or changed resolution
        // before the user opened the request. Never capture the old surface.
        size =
            (existing == null && caller.mcp ? view.size() : initialSize) ??
            (throw const _Denied('wait_for_desktop_frame'));
        check();
        var baseline = frame?.revision;
        if (input != null) {
          bool fresh() => _clock.elapsed - frame!.at <= _frameLifetime;
          // A queue barrier may encounter a newer revision than the one we
          // sampled. Revalidate once only if the barrier explicitly refused
          // entry. Never retry a write, a timeout or an ambiguous failure.
          var sent = false;
          for (var attempt = 0; attempt < 2; attempt++) {
            await checkTransport();
            if (!fresh()) throw const _Denied('stale_frame_take_screenshot');
            final checkedRevision = view.revision();
            baseline = checkedRevision;
            frame!.used = true;
            if (checkedRevision != frame.revision) {
              final latest = await view
                  .sample(frame.area, max(frame.width, frame.height))
                  .timeout(_captureTimeout);
              check();
              if (frame.changed(latest, input)) break;
              if (view.revision() != checkedRevision) continue;
            }
            var moved = false;
            var admitted = false;
            sent = await view
                .send(input, () {
                  if (!current() || !fresh()) return false;
                  if (view.revision() != checkedRevision) {
                    moved = true;
                    return false;
                  }
                  admitted = true;
                  return true;
                }, verifyRequest == null ? null : checkTransport)
                .timeout(const Duration(seconds: 4));
            if (sent) break;
            check();
            if (admitted || !moved) throw const _Denied('desktop_cancelled');
          }
          if (!sent) {
            // The Agent requested a follow-up image. Return the changed
            // scene with a fresh handle, never dispatch the blocked action.
            if (!caller.mcp && observation != null) {
              return await _capture(
                _Observation(observation.area, observation.edge, false, null),
                view,
                access,
                size,
                baseline: null,
                check: check,
                verify: checkTransport,
                receipt: const {
                  'input_sent': false,
                  'reason': 'screen_changed',
                  'next': 'Inspect the new image before choosing an action.',
                },
              );
            }
            throw const _Denied('screen_changed_take_screenshot');
          }
          receipt = {
            'input_sent': true,
            'action': tool == DesktopTool.mouse ? arguments['action'] : tool.id,
            'completion_known': false,
          };
          check();
          if (observation == null) {
            return DesktopResult({
              'session_id': id,
              ...receipt,
              'observe_again': true,
              'frame_id': frame!.token,
            });
          }
        }
        return await _capture(
          observation!,
          view,
          access,
          size,
          baseline: baseline,
          check: check,
          verify: checkTransport,
          receipt: receipt,
        );
      } on _Denied catch (error) {
        if (receipt == null) rethrow;
        // The click may have reached the server even if the user stopped
        // sharing while the follow-up frame was being captured.
        return DesktopResult({
          ...receipt,
          'error': error.reason,
          'denied': true,
        });
      } on Object {
        // A failed capture or an uncertain write invalidates the coordinates
        // and any unsent input. Disconnection is handled separately below.
        if (identical(view._access, access)) view.resetObservation();
        return DesktopResult({
          ...?receipt,
          'error': input == null || receipt != null
              ? 'desktop_capture_failed'
              : 'input_outcome_unknown_do_not_retry',
        });
      } finally {
        access.busy = false;
        if (identical(view._access, access) &&
            (access.mode == null || !connected() || !view.available)) {
          view.stop();
        }
      }
    } on _Denied catch (e) {
      final result = DesktopResult.error(e.reason, denied: true);
      if (!result.needsNewFrame) return result;
      return DesktopResult({
        ...result.data,
        if (tool.input) 'input_sent': false,
        'next': 'Get a new screenshot. The frame check is not a user refusal.',
      });
    } on FormatException {
      final required = tool.schema()['required']! as List<String>;
      final missing = [
        for (final key in required)
          if (!arguments.containsKey(key) || arguments[key] == null) key,
      ];
      return DesktopResult({
        'error': 'invalid_desktop_arguments',
        if (tool.input) 'input_sent': false,
        if (missing.isNotEmpty) 'missing': missing,
        if (tool == DesktopTool.mouse) 'next': 'Use action, x, y from the latest image. Scroll needs ticks. Drag needs end_x and end_y.',
      });
    }
  }

  Future<DesktopResult> _capture(
    _Observation observation,
    DesktopView view,
    _Access access,
    DesktopSize size, {
    required int? baseline,
    required void Function() check,
    required Future<void> Function() verify,
    required Map<String, Object?>? receipt,
  }) async {
    final crop =
        observation.area ??
        (x: 0, y: 0, width: size.width, height: size.height);
    final previous = observation.changesOnly ? access.frame : null;
    final sameArea = previous != null && previous.area == crop;
    int? compared =
        sameArea && observation.edge == max(previous.width, previous.height)
        ? previous.revision
        : null;
    late int revision;
    DesktopPixels? image;
    Future<bool> read() async {
      await verify();
      check();
      revision = view.revision();
      if (revision == compared) return false;
      final pixels = await view
          .capture(crop, observation.edge)
          .timeout(_captureTimeout);
      check();
      if (sameArea &&
          previous.digest != null &&
          previous.digest == pixels.digest &&
          previous.width == pixels.width &&
          previous.height == pixels.height) {
        compared = revision;
        return false;
      }
      image = pixels;
      return true;
    }

    final wait = observation.wait;
    final watch = wait != null && !wait.stable && sameArea;
    final timedOut =
        wait != null &&
        !await wait.until(
          view,
          baseline!,
          check,
          pixelsChanged: watch ? read : null,
        );
    if (!watch || timedOut) await read();
    check();
    final pixels = image;
    final capturedAt = _clock.elapsed;
    var text = const DesktopText();
    final reader = textRecognizer;
    // No OCR on an idle viewer, unchanged observation, or input without a
    // picture. Never queue captures behind a previous native OCR job.
    if (reader != null &&
        !_reading &&
        pixels != null &&
        pixels.pngBytes != null &&
        receipt?['action'] != 'move' &&
        receipt?['action'] != DesktopTool.type.id) {
      _reading = true;
      var active = true;
      try {
        text =
            await DesktopText.read(
                  reader,
                  pixels.pngBytes!,
                  width: pixels.width,
                  height: pixels.height,
                  detail:
                      crop.width != size.width || crop.height != size.height,
                  active: () {
                    if (!active) return false;
                    check();
                    return true;
                  },
                )
                .whenComplete(() => _reading = false)
                .timeout(const Duration(milliseconds: 1100));
      } on _Denied {
        rethrow;
      } on Object {
        // Missing engine, timeout or recognition failure: the image still
        // works. This is never a reason to repeat a gesture.
      } finally {
        active = false;
      }
      await verify();
      check();
    }
    final token = _newFrame();
    // Monitoring renews the observation, never a spent input permission.
    final next = pixels == null
        ? previous!.renew(token, revision, _clock.elapsed)
        : _Snapshot(
            token,
            size,
            crop,
            pixels.width,
            pixels.height,
            revision,
            pixels.sample,
            capturedAt,
            pixels.digest,
          );
    access.frame = next;
    return DesktopResult(
      {
        'session_id': access.target.id,
        ...?receipt,
        if (wait != null) 'timed_out': timedOut,
        'frame_id': token,
        'width': next.width,
        'height': next.height,
        if (pixels == null) ...{
          'unchanged': true,
          if (next.used) 'observe_again': true,
        } else ...{
          'desktop_width': size.width,
          'desktop_height': size.height,
          'source': {
            'x': crop.x,
            'y': crop.y,
            'width': crop.width,
            'height': crop.height,
          },
          'coordinates': 'image_pixels',
        },
        'expires_in_ms': _frameLifetime.inMilliseconds,
        'access': access.mode!.name,
        if (view.autoMouse) 'auto_mouse': true,
      },
      image: pixels?.pngBase64,
      text: text,
    );
  }

  static final _unsafeLabel = RegExp(
    r'[\x00-\x1f\x7f-\x9f\u2028-\u202e\u2066-\u2069]',
  );
  static const _frameLifetime = Duration(seconds: 90);
  static const _captureTimeout = Duration(seconds: 5);
}

// Static types and limits come from the shared desktop contract. Each
// gesture still consumes only its own fields and checks the live frame.
class _Arguments(final DesktopTool tool, Map<String, dynamic> source) {
  final _rest = Map<String, dynamic>.of(source);
  Object? take(String key) {
    final value = _rest.remove(key);
    if (!tool.spec.acceptsField(key, value, mcp: true)) {
      throw const FormatException();
    }
    return value;
  }

  T optional<T extends Object>(String key, T fallback) {
    if (!_rest.containsKey(key)) return fallback;
    final value = take(key);
    if (value is! T) throw const FormatException();
    return value;
  }

  int integer(String key, {int? upper, int? fallback}) {
    if (!_rest.containsKey(key) && fallback != null) return fallback;
    final value = take(key);
    if (value is! int || (upper != null && value > upper)) {
      throw const FormatException();
    }
    return value;
  }

  String string(String key, {int? maxLength, bool trim = true}) {
    final value = _rest.remove(key);
    if (value is! String ||
        maxLength != null && value.length > maxLength ||
        value.isEmpty ||
        trim && value.trim().isEmpty ||
        !tool.spec.acceptsField(
          key,
          key == 'action' ? value.trim() : value,
          mcp: true,
        )) {
      throw const FormatException();
    }
    return trim ? value.trim() : value;
  }

  void finish() {
    if (_rest.isNotEmpty) throw const FormatException();
  }
}
