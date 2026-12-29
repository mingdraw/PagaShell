import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/services.dart' show PhysicalKeyboardKey;
import 'package:get/get.dart';

import '../../domain/rdp/desktop_tool.dart';
import '../../domain/rdp/rdp_engine.dart';
import '../../domain/vnc/vnc_engine.dart';
import '../ai/ssh_ops_tools.dart';
import '../session/session.dart';
import '../session/session_controller.dart';
import 'rdp_scan_codes.dart';

export '../../domain/rdp/desktop_tool.dart';

part 'desktop_input.dart';
part 'desktop_view.dart';

typedef DesktopArea = ({int x, int y, int width, int height});
typedef DesktopSize = ({int width, int height});
typedef DesktopCaller = ({bool mcp, Object identity});
typedef DesktopCheck = bool Function();
const desktopSampleEdge = 128;

/// Only the compressed image goes to the current request. The small comparison
/// sample stays local and is discarded when the last frame handle expires.
class const DesktopPixels({
  required final int width,
  required final int height,
  required final String pngBase64,
  required final Uint8List sample,
});

class const DesktopResult(
  final Map<String, Object?> data, {
  final String? image,
}) {
  bool get isError => data.containsKey('error');
  bool get denied => data['denied'] == true;
  static DesktopResult error(String reason, {bool denied = false}) =>
      DesktopResult({'error': reason, if (denied) 'denied': true});
}

class const _Denied(final String reason) implements Exception;

/// Shared by Agent and operations MCP. The caller supplies only a session
/// reference, never an engine id, texture id, clipboard or local window handle.
class DesktopTools(final RxBool enabled, final SessionController _sessions)
    extends GetxController {
  final _views = Map<RdpEngineSession, DesktopView>.identity();
  final _background = <DesktopView>{};
  final _backgroundChanges = StreamController<void>.broadcast();
  Stream<void> get backgroundChanges => _backgroundChanges.stream;
  Iterable<DesktopView> get background =>
      _background.where((v) => v.authorized && !v._tabVisible);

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
    final changed = hidden && view.authorized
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
      if (tool == DesktopTool.status) {
        args.finish();
        final stats = engine is RdpNetworkSession
            ? engine.latestNetworkStats
            : null;
        final size = view?.size();
        return DesktopResult({
          'session_id': id,
          'protocol': session.host.serviceType.name,
          'phase': session.phase.name,
          'via_gateway': session.host.gatewayId != null,
          'visible': view?.visible() == true,
          'background':
              view?.caller == caller &&
              view?.available == true &&
              (_background.contains(view) || !view!.visible()),
          'frame_ready': size != null,
          'can_request_input': canControl,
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
      if (view == null || !view.available) {
        throw const _Denied('show_target_desktop_first');
      }
      final size = view.size();
      if (size == null) throw const _Denied('wait_for_desktop_frame');
      final purpose = args.string('purpose');
      if (containsSensitiveOutput(purpose) || _unsafeLabel.hasMatch(purpose)) {
        throw const FormatException();
      }
      final existing = view._access;
      if (existing != null && (existing.caller != caller || existing.busy)) {
        throw const _Denied('desktop_busy');
      }
      final access = existing ?? _Access(caller, session);
      final frame = access.frame;
      if (tool.needsFrame) {
        final token = args.string('frame_id', maxLength: 128);
        if (frame == null ||
            frame.token != token ||
            frame.size != size ||
            tool.input && frame.used ||
            _clock.elapsed - frame.at > _frameLifetime) {
          throw const _Denied('stale_frame_take_screenshot');
        }
      }
      final input = tool.input
          ? DesktopInput._parse(tool, args, frame!, engine is VncEngineSession)
          : null;
      final crop = tool == DesktopTool.zoom
          ? frame!.crop(args)
          : (x: 0, y: 0, width: size.width, height: size.height);
      final edge = input == null
          ? args.integer(
              'max_edge',
              fallback: tool == DesktopTool.zoom ? 1600 : 1280,
            )
          : 0;
      final wait = tool == DesktopTool.wait ? _Wait.parse(args) : null;
      args.finish();
      if (access.mode == DesktopGrant.observe && tool.input) {
        throw const _Denied('desktop_observation_only');
      }
      final frameGeneration = access.frameGeneration;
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
          if (identical(view._access, access)) {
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
      try {
        if (access.mode == null ||
            tool.input && access.mode == DesktopGrant.ask) {
          final allowed = await view._ask(
            access,
            DesktopPrompt(
              caller: caller,
              target: session.title,
              tool: tool,
              purpose: purpose,
              preview: input?.preview,
              canControl: canControl,
            ),
          );
          if (!allowed) throw const _Denied('desktop_permission_denied');
        }
        check();
        if (input != null) {
          // Verify transport before sampling so a harmless animation during
          // the IPC round trip does not invalidate the sampled revision.
          await checkTransport();
          bool fresh() => _clock.elapsed - frame!.at <= _frameLifetime;
          if (!fresh()) throw const _Denied('stale_frame_take_screenshot');
          final checkedRevision = view.revision();
          if (checkedRevision != frame!.revision) {
            final latest = await view
                .sample(frame.area, max(frame.width, frame.height))
                .timeout(_captureTimeout);
            check();
            if (frame.changed(latest, input)) {
              frame.used = true;
              throw const _Denied('screen_changed_take_screenshot');
            }
          }
          // Consume the handle before enqueueing. Even an uncertain timeout
          // or a caller retry must not send the gesture a second time.
          frame.used = true;
          final sent = await view
              .send(
                input,
                () =>
                    current() && fresh() && view.revision() == checkedRevision,
              )
              .timeout(const Duration(seconds: 4));
          check();
          if (!sent && view.revision() != checkedRevision) {
            throw const _Denied('screen_changed_take_screenshot');
          }
          if (!sent) throw const _Denied('desktop_cancelled');
          return DesktopResult({
            'session_id': id,
            'input_sent': true,
            'action': tool == DesktopTool.mouse ? arguments['action'] : tool.id,
            'completion_known': false,
            'observe_again': true,
            'frame_id': frame.token,
          });
        }
        final timedOut =
            wait != null && !await wait.until(view, frame!.revision, check);
        await checkTransport();
        final revision = view.revision();
        final image = await view.capture(crop, edge).timeout(_captureTimeout);
        check();
        final token = _newFrame();
        access.frame = _Snapshot(
          token,
          size,
          crop,
          image.width,
          image.height,
          revision,
          image.sample,
          _clock.elapsed,
        );
        return DesktopResult({
          'session_id': id,
          'frame_id': token,
          'width': image.width,
          'height': image.height,
          'desktop_width': size.width,
          'desktop_height': size.height,
          'source': {
            'x': crop.x,
            'y': crop.y,
            'width': crop.width,
            'height': crop.height,
          },
          'coordinates': 'image_pixels',
          'expires_in_ms': _frameLifetime.inMilliseconds,
          'access': access.mode!.name,
          if (wait != null) 'timed_out': timedOut,
        }, image: image.pngBase64);
      } on _Denied {
        rethrow;
      } on Object {
        // A failed capture or an uncertain write invalidates the coordinates
        // and any unsent input. Disconnection is handled separately below.
        if (identical(view._access, access)) view.resetObservation();
        return DesktopResult.error(
          input == null
              ? 'desktop_capture_failed'
              : 'input_outcome_unknown_do_not_retry',
        );
      } finally {
        access.busy = false;
        if (identical(view._access, access) &&
            (access.mode == null || !connected() || !view.available)) {
          view.stop();
        }
      }
    } on _Denied catch (e) {
      return DesktopResult.error(e.reason, denied: true);
    } on FormatException {
      return DesktopResult.error('invalid_desktop_arguments');
    }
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
    if (!tool.spec.acceptsField(key, value)) throw const FormatException();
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
        !tool.spec.acceptsField(key, key == 'action' ? value.trim() : value)) {
      throw const FormatException();
    }
    return trim ? value.trim() : value;
  }

  void finish() {
    if (_rest.isNotEmpty) throw const FormatException();
  }
}
