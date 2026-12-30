import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/rdp/desktop_tools.dart';
import '../../application/rdp/rdp_clipboard_controller.dart';
import '../../application/rdp/rdp_scan_codes.dart';
import '../../domain/entities/shortcut_chord.dart';
import '../../domain/rdp/rdp_clipboard.dart';
import '../../domain/rdp/rdp_engine.dart';
import '../../domain/rdp/rdp_network_stats.dart';
import '../../domain/rdp/rdp_resolution.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../../domain/vnc/vnc_engine.dart';
import '../../src/serial_queue.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_menu.dart';
import '../navigation/app_notice.dart';
import '../settings/shortcut_bindings.dart';
import '../shell/workspace_visibility.dart';
import '../theme/app_theme.dart';
import '../vnc/vnc_keyboard.dart';
import 'desktop_access_overlay.dart';
import 'desktop_capture.dart';
import 'rdp_audio_menu.dart';
import 'rdp_fullscreen_toolbar.dart';
import 'rdp_input_queue.dart';
import 'rdp_local_text_input.dart';
import 'rdp_network_indicator.dart';
import 'rdp_surface.dart';
import 'rdp_windows_cursor.dart';
import 'rdp_windows_keyboard.dart';

export '../../application/rdp/rdp_scan_codes.dart';

/// Decodes one update at a time; native damage accumulates until requested.
class const RdpDesktopPanel({
  super.key,
  required final RdpEngineSession session,
  required final bool active,
  required final ValueChanged<String> onError,
  final bool fullscreen = false,
  final bool fullscreenBusy = false,
  final bool windowFocused = true,
  final RdpClipboardFocus? clipboardFocus,
  final VoidCallback? onShowMain,
  final VoidCallback? onToggleFullscreen,
  final VoidCallback? onCloseFullscreenTab,
  final Future<void> Function(bool enabled)? onReconnectAudio,
  final String protocolLabel = 'RDP',
  final bool dynamicResolution = true,
}) extends StatefulWidget {
  @override
  State<RdpDesktopPanel> createState() => _RdpDesktopPanelState();
}

enum _Presentation { visible, paused, suspended }

enum _ResolutionFallback { retain, restore }

class _RdpDesktopPanelState extends State<RdpDesktopPanel>
    with WidgetsBindingObserver, WorkspaceVisibilityObserver<RdpDesktopPanel> {
  final _focus = FocusNode();
  final _pressed = <int>{};
  final _vncPressed = <PhysicalKeyboardKey, int>{};
  final _buttons = <int>{};
  final _macMeta = <PhysicalKeyboardKey>{};
  final _clipboardShortcutKeys = <PhysicalKeyboardKey>{};
  RdpClipboardController? _clipboard;
  StreamSubscription<void>? _frames;
  int _frameBindingGeneration = 0;
  final _visibilityWork = SerialQueue();
  StreamSubscription<RdpNetworkStats>? _networkSub;
  final _networkStats = ValueNotifier<RdpNetworkStats?>(null);
  final _surface = RdpSurface();
  DesktopTools? _desktopTools;
  DesktopView? _desktopView;
  // Only set during a prompt or a grant. Idle input never calls the tools.
  DesktopView? _activeShare;
  final _toolCursor = ValueNotifier(false);
  final _toolPoint = ValueNotifier<Offset?>(null);
  int _localInputGeneration = 0;
  int _revision = 0;
  final _cursorPosition = ValueNotifier<Offset?>(null);
  bool _cursorInside = false;
  final _nativeCursors = RdpWindowsCursorCache();
  final _cursorState = ValueNotifier(const _CursorState());
  late final RdpInputQueue _inputs;
  Timer? _moveTimer;
  Offset? _move;
  Timer? _wheelTimer;
  Offset? _wheelPosition;
  double _wheelDeltaX = 0;
  double _wheelDeltaY = 0;
  Offset _position = Offset.zero;
  bool _failed = false;
  bool _disposed = false;
  AppLifecycleState _lifecycle =
      WidgetsBinding.instance.lifecycleState ?? AppLifecycleState.resumed;
  _Presentation _presentation = _Presentation.visible;
  bool get _framesPaused => _presentation != _Presentation.visible;
  bool _presentationReleased = false;
  RdpResolution? _resolution;
  RdpResolution? _initialResolution;
  ({RdpResolution size, bool tooSmall})? _viewport;
  RdpResolution? _awaitingResolution;
  RdpResolution? _deferredAutoResolution;
  _ResolutionFallback? _fallback;
  bool get _resizeBusy => _awaitingResolution != null;
  PhysicalKeyboardKey? _fullscreenShortcutKey;
  int _resizeSerial = 0;
  // Debouncing a viewport and awaiting a remote frame are mutually exclusive.
  Timer? _resizeTimer;
  bool _useLocalIme = false;
  late final RdpLocalTextInput _localTextInput;
  late final RdpWindowsKeyboard _windowsKeyboard;
  Offset? _imeAnchor;
  int _openMenus = 0;
  static const _imeTextChunk = 2048;
  static const _wheelUnit = 120;
  static const _wheelInterval = Duration(milliseconds: 16);

  bool get _alive => !_disposed && mounted;
  bool get _appResumed => _lifecycle == AppLifecycleState.resumed;
  // A desktop window can remain visible beside the app that has input focus.
  bool get _windowVisible =>
      workspaceVisible &&
      (_appResumed || _lifecycle == AppLifecycleState.inactive);
  // Updated synchronously on grant, tab, window and app visibility changes.
  // Avoid consulting the workspace notifier for every raw pointer event.
  bool _acceptsInput = false;
  bool get _desktopReady =>
      _alive &&
      _lifecycle != AppLifecycleState.detached &&
      (!widget.fullscreenBusy || _activeShare?.authorized == true) &&
      !_framesPaused &&
      !_failed &&
      !_resizeBusy &&
      (_openMenus == 0 || _activeShare?.authorized == true);
  bool get _isVnc => widget.session is VncEngineSession;
  RdpResolution get _currentResolution =>
      RdpResolution(_surface.width, _surface.height);
  bool get _clipboardAvailable =>
      workspaceVisible &&
      _lifecycle != AppLifecycleState.paused &&
      _lifecycle != AppLifecycleState.detached;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _localTextInput = RdpLocalTextInput(_commitLocalText);
    _windowsKeyboard = RdpWindowsKeyboard(
      onKey: _captureScan,
      onLost: _release,
    );
    _inputs = RdpInputQueue(onError: _fail, sendBatch: _writeInputs);
    if (Get.isRegistered<DesktopTools>()) {
      final tools = _desktopTools = Get.find<DesktopTools>();
      final capture = DesktopCapture(_surface);
      final view = _desktopView = DesktopView(
        visible: () => widget.active && _windowVisible && _desktopReady,
        backgroundReady: () => _desktopReady,
        offstage: () =>
            _alive &&
            _lifecycle != AppLifecycleState.detached &&
            !_failed &&
            !widget.fullscreenBusy &&
            (!widget.active || !_windowVisible),
        preparing: () =>
            _alive &&
            widget.active &&
            _windowVisible &&
            !_failed &&
            !widget.fullscreenBusy &&
            (_resizeBusy || !_surface.hasImage),
        size: () => _surface.hasImage
            ? (width: _surface.width, height: _surface.height)
            : null,
        revision: () => _revision,
        capture: (area, edge) => capture.capture(
          area,
          edge,
          forInput: _desktopView?.blocksLocalInput == true,
        ),
        sample: capture.sample,
        send: _sendDesktopInput,
        onAccessChanged: _shareChanged,
        onGranted: () {
          _syncFrames();
          _syncClipboard();
        },
      );
      tools.attach(widget.session, view);
    }
    _bindFrames();
    _focus.addListener(_focusChanged);
    final clipboardSession = widget.session;
    if (clipboardSession is RdpClipboardSession &&
        Get.isRegistered<LocalClipboard>()) {
      _clipboard = RdpClipboardController(
        session: clipboardSession,
        local: Get.find<LocalClipboard>(),
        onError: AppNotice.error,
      )..setForeground(_appResumed);
      _syncClipboard();
    }
    _syncNetworkStats();
    if (widget.active && widget.windowFocused) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.active && widget.windowFocused) {
          _focus.requestFocus();
        }
      });
    }
  }

  void _shareChanged(DesktopView? active) {
    final previous = _activeShare;
    _activeShare = active;
    if (active == null) {
      _inputs.cancelSubmissions();
      if (previous != null) _desktopTools?.setBackground(previous, false);
    }
    if (!_alive) return;
    _toolPoint.value = null;
    _toolCursor.value = active != null;
    if (active != null) {
      // Cancel local work already waiting behind slow I/O. Only release
      // keys/buttons that might still be held on the remote desktop.
      _localInputGeneration++;
      _inputs.discardLocalInput();
      _release();
      if (!_resizeBusy) _resizeTimer?.cancel();
      if (active.pendingMcpShare) _syncFrames();
    } else if (!_failed) {
      _syncFrames();
      _syncClipboard();
      _syncKeyboard();
      _scheduleAutomaticResize();
    }
    _syncLocalTextInput();
    _syncRemoteKeyboard();
  }

  void _bindFrames() {
    if (_failed || _frames != null || _framesPaused) return;
    final binding = ++_frameBindingGeneration;
    _frames = widget.session.frames
        .asyncMap((frame) => _decode(frame, binding))
        .listen(
          (_) {},
          onError: (Object error) => _fail(error),
          onDone: () {
            if (_acceptsFrame(binding)) {
              _fail(const SshEngineException('远程桌面已断开，请重新连接'));
            }
          },
        );
  }

  Future<void> _stopFrames() async {
    ++_frameBindingGeneration;
    final subscription = _frames;
    _frames = null;
    await subscription?.cancel();
  }

  bool _acceptsFrame(int binding) =>
      mounted && !_framesPaused && binding == _frameBindingGeneration;

  Future<void> _decode(RdpFrame frame, int binding) async {
    if (!_acceptsFrame(binding)) return;
    final previousWidth = _surface.width;
    final previousHeight = _surface.height;
    final previousTexture = _surface.textureId;
    ui.Image? cursorImage;
    RdpWindowsCursor? nativeCursor;
    try {
      await _surface.apply(frame);
      if (!_acceptsFrame(binding)) return;
      if (frame.textureId != null || frame.rgba.isNotEmpty) _revision++;
      final cursor = frame.cursor;
      if (cursor?.kind == RdpCursorKind.bitmap) {
        if (cursor!.width < 1 ||
            cursor.height < 1 ||
            cursor.rgba.length != cursor.width * cursor.height * 4) {
          throw const SshEngineException('远程桌面画面无效');
        }
        nativeCursor = await _nativeCursors.acquire(cursor);
        if (mounted && nativeCursor == null) {
          cursorImage = await decodeRdpPixels(
            cursor.rgba,
            cursor.width,
            cursor.height,
          );
        }
      }
      if (!_acceptsFrame(binding)) {
        cursorImage?.dispose();
        nativeCursor?.release();
        return;
      }
      final layoutChanged =
          previousWidth != _surface.width || previousHeight != _surface.height;
      final actual = _currentResolution;
      if (_surface.hasImage) _initialResolution ??= actual;
      final awaiting = _awaitingResolution;
      final resizeConfirmed =
          awaiting == actual ||
          (layoutChanged && awaiting?.matchesAligned(actual) == true);
      if (resizeConfirmed) _cancelResize();
      if (resizeConfirmed || layoutChanged) _deferredAutoResolution = null;
      if (layoutChanged && _awaitingResolution == null && _resolution != null) {
        _resolution = actual;
      }
      if (cursor != null) {
        final previous = _cursorState.value;
        // Native and system cursors follow the OS directly. Seed a newly
        // displayed software cursor from the most recent pointer position.
        if (cursorImage != null && previous.image == null) {
          _cursorPosition.value = _cursorInside && _acceptsInput
              ? _position
              : null;
        }
        _cursorState.value = _CursorState(cursor, cursorImage, nativeCursor);
        cursorImage = null;
        nativeCursor = null;
        previous.image?.dispose();
        if (previous.nativeCursor case final old?) {
          WidgetsBinding.instance.addPostFrameCallback((_) => old.release());
        }
      }
      // Surface notifications repaint pixels without rebuilding any widgets.
      if (layoutChanged ||
          resizeConfirmed ||
          previousTexture != _surface.textureId) {
        setState(() {});
      }
      if (layoutChanged || resizeConfirmed) {
        if (_activeShare case final share?) {
          // Reopening a suspended MCP target needs a new base frame before
          // approval. There is no previously granted frame to invalidate yet.
          if (!share.pendingMcpShare) share.resetObservation();
          _toolPoint.value = null;
        }
        _restoreDefaultIfNeeded();
        _scheduleAutomaticResize();
      }
    } on Object {
      cursorImage?.dispose();
      nativeCursor?.release();
      rethrow;
    }
  }

  void _fail(Object error) {
    if (!mounted || _failed) return;
    final message = error is SshEngineException
        ? error.message
        : '远程桌面已断开，请重新连接';
    _acceptsInput = false;
    setState(() => _failed = true);
    _activeShare?.stop();
    unawaited(_stopFrames());
    _inputs.cancel();
    _localTextInput.close();
    _windowsKeyboard.setEnabled(false);
    _cancelResize();
    _clipboard?.setActive(false);
    widget.onError(message);
  }

  // A barrier in the viewer queue preserves input ordering. Revalidate at
  // the queue head so stopping control cancels a not-yet-sent gesture.
  Future<bool> _sendDesktopInput(
    DesktopInput input,
    DesktopCheck valid,
    Future<void> Function()? verify,
  ) {
    return _inputs.submit(() async {
      // MCP cancellation can arrive while an earlier input is draining.
      // Check the transport first, then validate the local lease and pixels
      // synchronously just before issuing the write.
      if (verify != null) await verify();
      if (!valid() ||
          !_alive ||
          _failed ||
          _pressed.isNotEmpty ||
          _vncPressed.isNotEmpty ||
          _buttons.isNotEmpty ||
          _macMeta.isNotEmpty) {
        return false;
      }
      if (input.text case final text?) {
        await widget.session.text(text);
      } else {
        if (input.events.whereType<RdpPointerInput>().lastOrNull
            case final point?) {
          _toolPoint.value = Offset(point.x.toDouble(), point.y.toDouble());
        }
        await _writeInputs(input.events);
      }
      return true;
    });
  }

  Future<void> _writeInputs(List<RdpInputEvent> events) async {
    if (_failed) return;
    final session = widget.session;
    if (session is RdpBatchInputSession) {
      await session.inputBatch(events);
    } else {
      for (final event in events) {
        if (_failed) return;
        await switch (event) {
          RdpKeyInput() =>
            session is VncEngineSession
                ? session.keySymbol(event.scanCode, down: event.down)
                : session.key(
                    event.scanCode,
                    down: event.down,
                    extended: event.extended,
                  ),
          RdpPointerInput() => session.pointer(
            event.x,
            event.y,
            event.flags,
            wheel: event.wheel,
          ),
        };
      }
    }
  }

  void _sendScan(int scan, {required bool down}) => _inputs.addEvent(
    RdpKeyInput(scan & 0xff, down: down, extended: scan > 255),
  );

  void _syncFrames() {
    if (!_alive) return;
    final shared = _activeShare;
    // This flag gates physical input only. Tool events enter through
    // _sendDesktopInput after checking the caller and the observed frame.
    _acceptsInput =
        widget.active &&
        widget.windowFocused &&
        _appResumed &&
        workspaceVisible &&
        !_failed &&
        shared?.blocksLocalInput != true;
    final offstage =
        _lifecycle != AppLifecycleState.detached &&
        (!widget.active ||
            !_windowVisible ||
            (widget.fullscreen && !widget.windowFocused));
    // A pending MCP request can be located from the main window. It must not
    // resume the remote frame stream until the user reveals the desktop.
    if (shared != null) _desktopTools?.setBackground(shared, offstage);
    final mode = offstage && shared?.authorized == true
        ? _Presentation.visible
        : !_windowVisible
        ? _Presentation.suspended
        : widget.active
        ? _Presentation.visible
        : _Presentation.paused;
    if (mode != _Presentation.visible &&
        shared != null &&
        !(shared.pendingMcpShare && _desktopTools!.canLocateOffstage(shared))) {
      shared.stop();
      return;
    }
    if (mode == _presentation) return;
    _presentation = mode;
    unawaited(
      _visibilityWork.run(() async {
        try {
          await _applyFrameVisibility(mode);
        } on Object catch (error) {
          if (_alive) _fail(error);
        }
      }),
    );
  }

  Future<void> _applyFrameVisibility(_Presentation mode) async {
    if (!_alive) return;
    final session = widget.session;
    if (mode != _Presentation.visible) {
      if (session case final RdpFrameVisibilitySession visibleSession) {
        visibleSession.setFramesVisible(false);
      }
      if (mode == _Presentation.suspended && !_presentationReleased) {
        await _stopFrames();
        if (!_alive) return;
        _surface.suspend();
        final previous = _cursorState.value;
        _cursorState.value = const _CursorState();
        previous.image?.dispose();
        previous.nativeCursor?.release();
        if (session case final RdpPresentationSession presentation) {
          await presentation.suspendPresentation();
          if (!_alive) return;
        }
        _presentationReleased = true;
      } else if (!_presentationReleased) {
        _frames?.pause();
      }
    } else {
      if (_presentationReleased) {
        if (session case final RdpPresentationSession presentation) {
          await presentation.resumePresentation();
          if (!_alive) return;
        }
        _presentationReleased = false;
        _bindFrames();
      } else {
        _frames?.resume();
      }
      if (session case final RdpFrameVisibilitySession visibleSession) {
        visibleSession.setFramesVisible(true);
      }
    }
    if (!_alive) return;
    _syncNetworkStats();
    _syncClipboard();
  }

  @override
  void onWorkspaceVisibilityChanged() {
    _syncVisibility(releaseInput: !workspaceVisible);
  }

  void _syncVisibility({required bool releaseInput}) {
    if (releaseInput) _release();
    _syncFrames();
    _syncLocalTextInput();
    _syncRemoteKeyboard();
    _syncKeyboard();
    _syncClipboard();
    _syncNetworkStats();
  }

  void _focusChanged() {
    if (!_focus.hasFocus) _release();
    _syncLocalTextInput();
    _syncRemoteKeyboard();
    _syncKeyboard();
  }

  // Ignore incidental hover and local app-switching shortcuts during a share.
  // An intentional click or key can resume normal input while the tool watches.
  void _resumeManualInput() {
    final share = _activeShare;
    if (share == null || !_toolCursor.value || share.blocksLocalInput) return;
    if (!share.authorized) {
      share.stop();
      return;
    }
    _toolCursor.value = false;
    _syncLocalTextInput();
    _syncRemoteKeyboard();
    _syncKeyboard();
  }

  void _syncKeyboard() {
    final session = widget.session;
    if (session is! RdpKeyboardSyncSession ||
        _toolCursor.value ||
        !_acceptsInput ||
        !_focus.hasFocus) {
      return;
    }
    final locks = HardwareKeyboard.instance.lockModesEnabled;
    final flags =
        (locks.contains(KeyboardLockMode.scrollLock) ? 1 : 0) |
        (locks.contains(KeyboardLockMode.numLock) ? 2 : 0) |
        (locks.contains(KeyboardLockMode.capsLock) ? 4 : 0);
    _inputs.add(() => session.synchronizeKeyboard(flags));
  }

  void _syncLocalTextInput() {
    if (!_useLocalIme ||
        !_acceptsInput ||
        !_focus.hasFocus ||
        _toolCursor.value) {
      _localTextInput.close();
      return;
    }
    final view = View.of(context);
    _localTextInput
      ..setAnchor(
        _imeAnchor ?? const Offset(24, 96),
        view.physicalSize / view.devicePixelRatio,
      )
      ..open(view.viewId);
  }

  bool get _captureKeyboard =>
      !_useLocalIme &&
      !_toolCursor.value &&
      _acceptsInput &&
      widget.fullscreen &&
      !widget.fullscreenBusy &&
      _focus.hasFocus &&
      _openMenus == 0 &&
      widget.session is! VncEngineSession;

  void _syncRemoteKeyboard() {
    final capture = _captureKeyboard;
    _windowsKeyboard.setEnabled(
      capture,
      viewId: capture ? View.of(context).viewId : 0,
    );
  }

  void _captureScan(int scan, bool down) {
    if (!_captureKeyboard) return;
    final control = _pressed.contains(0x1d) || _pressed.contains(0x11d);
    final modifiers =
        (control ? ShortcutChord.control : 0) |
        (_pressed.contains(0x38) || _pressed.contains(0x138)
            ? ShortcutChord.alt
            : 0) |
        (_pressed.contains(0x2a) || _pressed.contains(0x36)
            ? ShortcutChord.shift
            : 0) |
        (_pressed.contains(0x15b) || _pressed.contains(0x15c)
            ? ShortcutChord.meta
            : 0);
    if (down &&
        widget.onToggleFullscreen != null &&
        shortcutBindingsOf(context)
            .acceptsWindowsFullscreenScan(scan, modifiers)) {
      _windowsKeyboard.setEnabled(false);
      _release();
      widget.onToggleFullscreen!();
      return;
    }
    _forwardScan(scan, down: down, paste: scan == 0x2f && control);
  }

  void _selectKeyboardMode(bool useLocalIme) {
    if (_useLocalIme != useLocalIme) {
      _release();
      setState(() => _useLocalIme = useLocalIme);
      _syncLocalTextInput();
      _syncRemoteKeyboard();
    }
    _focus.requestFocus();
  }

  void _commitLocalText(String text) {
    if (!_acceptsInput || !_focus.hasFocus || _toolCursor.value) return;
    final session = widget.session;
    for (var offset = 0; offset < text.length;) {
      var end = math.min(offset + _imeTextChunk, text.length);
      if (end < text.length && (text.codeUnitAt(end - 1) & 0xfc00) == 0xd800) {
        end--;
      }
      final chunk = text.substring(offset, end);
      _inputs.add(() => session.text(chunk));
      offset = end;
    }
  }

  void _syncNetworkStats({bool rebind = false}) {
    final listen =
        !_framesPaused && widget.active && _windowVisible && !_failed;
    final session = widget.session;
    if (rebind || !listen) {
      unawaited(_networkSub?.cancel());
      _networkSub = null;
      if (!rebind) return;
    }
    if (_networkSub != null) return;
    void update(RdpNetworkStats? stats) {
      if (!mounted) return;
      _surface.setLowQuality(stats?.qualityTier == RdpQualityTier.low);
      _networkStats.value = stats;
    }

    if (session is RdpNetworkSession) {
      update(session.latestNetworkStats);
      if (listen) _networkSub = session.networkStats.listen(update);
    } else if (rebind) {
      update(null);
    }
  }

  void _selectQualityMode(RdpQualityMode mode) {
    final session = widget.session;
    if (session is! RdpNetworkSession || _failed) return;
    unawaited(() async {
      try {
        await session.setQualityMode(mode);
      } on Object catch (error) {
        if (mounted && widget.active) {
          AppNotice.error(
            error is SshEngineException ? error.message : '无法切换画质模式，请重试',
          );
        }
      }
    }());
    _focus.requestFocus();
  }

  void _syncClipboard() {
    if (!widget.active ||
        !_clipboardAvailable ||
        _failed ||
        _activeShare?.blocksLocalInput == true) {
      widget.clipboardFocus?.release(_clipboard);
      _clipboard?.setActive(false);
    } else if (widget.windowFocused) {
      widget.clipboardFocus?.claim(_clipboard);
      _clipboard?.setActive(true);
    }
    _clipboard?.setForeground(_appResumed && widget.windowFocused);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _lifecycle = state;
    _syncVisibility(releaseInput: !_appResumed);
  }

  @override
  void didUpdateWidget(RdpDesktopPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.session, oldWidget.session) && _desktopView != null) {
      _desktopTools?.detach(oldWidget.session, _desktopView!);
      _desktopTools?.attach(widget.session, _desktopView!);
    }
    _syncFrames();
    _syncClipboard();
    _syncNetworkStats(rebind: !identical(widget.session, oldWidget.session));
    if (widget.active && !oldWidget.active) {
      if (widget.windowFocused) _focus.requestFocus();
      _restoreDefaultIfNeeded();
      _scheduleAutomaticResize();
    }
    if (!widget.active && oldWidget.active) {
      _release();
      _focus.unfocus();
      _cancelResize();
      _resizeSerial++;
    }
    if (widget.fullscreen != oldWidget.fullscreen ||
        widget.windowFocused != oldWidget.windowFocused) {
      if (widget.fullscreen != oldWidget.fullscreen) {
        _activeShare?.cancelPendingApproval();
        _localTextInput.close();
      }
      _release();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.active && widget.windowFocused) {
          _focus.requestFocus();
          _syncRemoteKeyboard();
        }
      });
    }
    _syncLocalTextInput();
    _syncRemoteKeyboard();
  }

  void _release() {
    _moveTimer?.cancel();
    _moveTimer = null;
    _move = null;
    _wheelTimer?.cancel();
    _wheelTimer = null;
    _wheelPosition = null;
    _wheelDeltaX = 0;
    _wheelDeltaY = 0;
    _cursorPosition.value = null;
    _macMeta.clear();
    _clipboardShortcutKeys.clear();
    final vncSession = widget.session;
    if (vncSession is VncEngineSession) {
      for (final symbol in _vncPressed.values) {
        _inputs.addEvent(RdpKeyInput(symbol, down: false));
      }
      _vncPressed.clear();
    }
    for (final scan in _pressed.toList()) {
      _sendScan(scan, down: false);
    }
    _pressed.clear();
    for (final button in _buttons.toList()) {
      _pointer(_position, button);
    }
    _buttons.clear();
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (!_acceptsInput) return KeyEventResult.ignored;
    if (_toolCursor.value) {
      // Alt/Command+Tab, workspace shortcuts and synthesized modifier releases
      // belong to this computer. Never forward part of a local chord.
      final keyboard = HardwareKeyboard.instance;
      if (event is! KeyDownEvent ||
          event.synthesized ||
          keyboard.isAltPressed ||
          keyboard.isMetaPressed ||
          keyboard.isControlPressed ||
          keyboard.isShiftPressed) {
        return KeyEventResult.ignored;
      }
      _resumeManualInput();
    }
    if (_fullscreenShortcutKey == event.physicalKey) {
      if (event is! KeyRepeatEvent) _fullscreenShortcutKey = null;
      if (event is! KeyDownEvent) return KeyEventResult.handled;
    }
    if (widget.onToggleFullscreen != null &&
        shortcutBindingsOf(context)
            .accepts(AppShortcut.desktopFullscreen, event, repeats: true)) {
      if (event is KeyDownEvent) {
        _release();
        _fullscreenShortcutKey = event.physicalKey;
        if (!widget.fullscreenBusy) widget.onToggleFullscreen!();
      }
      return KeyEventResult.handled;
    }
    // Defer macOS Command so Cmd+C/X/V does not send a Windows-key tap.
    // Other Command combinations retain the ordinary Windows scan-code path.
    // VNC preserves native Super/Command keysyms (important for remote macOS).
    if (widget.session is! VncEngineSession &&
        _clipboard != null &&
        defaultTargetPlatform == TargetPlatform.macOS) {
      final physical = event.physicalKey;
      if (physical == PhysicalKeyboardKey.metaLeft ||
          physical == PhysicalKeyboardKey.metaRight) {
        if (event is KeyUpEvent) {
          _macMeta.remove(physical);
          final scan = rdpScanCode(physical)!;
          if (_pressed.remove(scan)) {
            _sendScan(scan, down: false);
          }
        } else {
          _macMeta.add(physical);
        }
        return KeyEventResult.handled;
      }
      if (_clipboardShortcutKeys.contains(physical)) {
        if (event is KeyUpEvent) _clipboardShortcutKeys.remove(physical);
        return KeyEventResult.handled;
      }
      if (_macMeta.isNotEmpty &&
          !HardwareKeyboard.instance.isAltPressed &&
          !HardwareKeyboard.instance.isControlPressed &&
          !HardwareKeyboard.instance.isShiftPressed &&
          [
            PhysicalKeyboardKey.keyC,
            PhysicalKeyboardKey.keyX,
            PhysicalKeyboardKey.keyV,
          ].contains(physical) &&
          event is KeyDownEvent) {
        _clipboardShortcutKeys.add(physical);
        final scan = rdpScanCode(physical)!;
        final generation = _localInputGeneration;
        _inputs.add(() async {
          if (physical == PhysicalKeyboardKey.keyV) {
            if (!await _clipboard!.syncBeforePaste()) return;
          }
          if (generation != _localInputGeneration) return;
          await _writeInputs([
            const RdpKeyInput(0x1d, down: true),
            RdpKeyInput(scan, down: true),
            RdpKeyInput(scan, down: false),
            const RdpKeyInput(0x1d, down: false),
          ]);
        });
        return KeyEventResult.handled;
      }
      for (final meta in _macMeta) {
        final scan = rdpScanCode(meta)!;
        if (_pressed.add(scan)) {
          _sendScan(scan, down: true);
        }
      }
    }
    final down = event is! KeyUpEvent;
    final physical = event.physicalKey;
    final scan = _isVnc ? null : rdpScanCode(physical);
    final pressed = _isVnc
        ? _vncPressed.containsKey(physical)
        : _pressed.contains(scan);
    // A modifier sent before composition must still be released remotely.
    if (!pressed && _localTextInput.handlesKey(event)) {
      return KeyEventResult.skipRemainingHandlers;
    }
    final keyboard = HardwareKeyboard.instance;
    final paste =
        physical == PhysicalKeyboardKey.keyV &&
        (keyboard.isControlPressed || _isVnc && keyboard.isMetaPressed);
    if (_isVnc) {
      final symbol = down
          ? _vncPressed[physical] ?? vncKeySymbol(event)
          : _vncPressed.remove(physical);
      if (symbol == null) return KeyEventResult.ignored;
      if (down) _vncPressed[physical] = symbol;
      _queueKey(
        RdpKeyInput(symbol, down: down),
        paste: paste && event is KeyDownEvent,
      );
    } else {
      if (scan == null) return KeyEventResult.ignored;
      _forwardScan(scan, down: down, paste: paste);
    }
    return KeyEventResult.handled;
  }

  void _forwardScan(int scan, {required bool down, required bool paste}) {
    if (down) {
      _pressed.add(scan);
    } else if (!_pressed.remove(scan)) {
      return;
    }
    _queueKey(
      RdpKeyInput(scan & 0xff, down: down, extended: scan > 255),
      paste: paste,
    );
  }

  void _queueKey(RdpKeyInput key, {required bool paste}) {
    final clipboard = _clipboard;
    if (!key.down || !paste || clipboard == null) {
      _inputs.addEvent(key);
      return;
    }
    final generation = _localInputGeneration;
    _inputs.add(() async {
      if (await clipboard.syncBeforePaste() &&
          generation == _localInputGeneration) {
        await _writeInputs([key]);
      }
    });
  }

  void _pointer(Offset position, int flags) {
    final image = _surface;
    if (!image.hasImage) return;
    final x = position.dx.round().clamp(0, image.width - 1);
    final y = position.dy.round().clamp(0, image.height - 1);
    _inputs.addEvent(RdpPointerInput(x, y, flags));
  }

  void _flushMove({bool pace = false}) {
    _moveTimer?.cancel();
    _moveTimer = null;
    final position = _move;
    _move = null;
    if (position == null) return;
    _pointer(position, 0x0800);
    if (pace) {
      _moveTimer = Timer(
        Duration(milliseconds: _isVnc ? 16 : 8),
        () => _flushMove(pace: true),
      );
    }
  }

  void _flushWheel({bool pace = false}) {
    _wheelTimer?.cancel();
    _wheelTimer = null;
    final position = _wheelPosition;
    _wheelPosition = null;
    if (position == null) return;
    final dy = _wheelDeltaY.round();
    final dx = _wheelDeltaX.round();
    _wheelDeltaY -= dy;
    _wheelDeltaX -= dx;
    if (_failed || !_surface.hasImage || (dx == 0 && dy == 0)) return;
    if (pace) {
      _wheelTimer = Timer(_wheelInterval, () => _flushWheel(pace: true));
    }
    final x = position.dx.round().clamp(0, _surface.width - 1);
    final y = position.dy.round().clamp(0, _surface.height - 1);
    // VNC rounds each packet up to whole button pulses, at most eight.
    // RDP encodes the signed amount with eight magnitude bits.
    final maxStep = _isVnc ? 8 * _wheelUnit : 255;
    final generation = _localInputGeneration;
    _inputs.addWheel(dx, dy, (horizontal, vertical) async {
      var events = <RdpInputEvent>[];
      Future<void> sendAxis(int delta, int axis) async {
        final flags = axis | (delta > 0 ? 0x0100 : 0);
        var remaining = delta.abs();
        while (remaining > 0 &&
            !_failed &&
            generation == _localInputGeneration) {
          final step = math.min(remaining, maxStep);
          events.add(RdpPointerInput(x, y, flags, wheel: step));
          if (events.length == RdpInputQueue.maxBatchSize) {
            await _writeInputs(events);
            events = [];
          }
          remaining -= step;
        }
      }

      await sendAxis(vertical, 0x0200);
      await sendAxis(horizontal, 0x0400);
      if (events.isNotEmpty && generation == _localInputGeneration) {
        await _writeInputs(events);
      }
    });
  }

  void _moving(PointerEvent event) {
    if (!_acceptsInput || _toolCursor.value) return;
    _position = event.localPosition;
    if (_cursorState.value.image != null) _cursorPosition.value = _position;
    _cursorInside = true;
    _move = _position;
    // Send the first position now, then sample only the latest move per tick.
    if (_moveTimer == null) _flushMove(pace: true);
  }

  void _button(PointerEvent event, bool down) {
    if (!_acceptsInput) return;
    if (!down && _toolCursor.value) return;
    _resumeManualInput();
    if (down && _useLocalIme) {
      _imeAnchor = event.position;
      _syncLocalTextInput();
    }
    _focus.requestFocus();
    _flushMove();
    _flushWheel();
    _position = event.localPosition;
    if (_cursorInside) _cursorPosition.value = _position;
    const buttons = {
      kPrimaryMouseButton: 0x1000,
      kSecondaryMouseButton: 0x2000,
      kMiddleMouseButton: 0x4000,
    };
    for (final button in buttons.entries) {
      final wasDown = _buttons.contains(button.value);
      final isDown = down && event.buttons & button.key != 0;
      if (wasDown == isDown) continue;
      if (isDown) {
        _buttons.add(button.value);
      } else {
        _buttons.remove(button.value);
      }
      _pointer(_position, button.value | (isDown ? 0x8000 : 0));
    }
  }

  void _scroll(PointerSignalEvent event) {
    if (!_acceptsInput || event is! PointerScrollEvent) return;
    _resumeManualInput();
    GestureBinding.instance.pointerSignalResolver.register(event, (resolved) {
      if (!_acceptsInput || _toolCursor.value) return;
      _flushMove();
      _wheelPosition = event.localPosition;
      _wheelDeltaY += event.scrollDelta.dy;
      _wheelDeltaX += event.scrollDelta.dx;
      if (_wheelTimer != null) return;
      // Send whole detents immediately. Keep fine scrolling in one batch so
      // small trackpad deltas do not each produce a VNC button pulse.
      if (_wheelDeltaX % _wheelUnit == 0 && _wheelDeltaY % _wheelUnit == 0) {
        _flushWheel(pace: true);
      } else {
        _wheelTimer = Timer(_wheelInterval, _flushWheel);
      }
    });
  }

  void _cancelResize() {
    _resizeTimer?.cancel();
    _awaitingResolution = null;
  }

  bool get _canResize =>
      widget.dynamicResolution &&
      !_resizeBusy &&
      widget.active &&
      !_failed &&
      _activeShare == null;

  void _scheduleAutomaticResize() {
    if (_resizeBusy) return;
    _resizeTimer?.cancel();
    final viewport = _viewport;
    if (!_canResize ||
        !_surface.hasImage ||
        _resolution != null ||
        viewport == null ||
        viewport.size == _deferredAutoResolution ||
        (!viewport.tooSmall &&
            viewport.size.matchesAligned(_currentResolution))) {
      return;
    }
    _resizeTimer = Timer(const Duration(milliseconds: 350), () {
      if (mounted && widget.active && _resolution == null) {
        _applyAutomaticResolution();
      }
    });
  }

  void _selectResolution(String value) {
    final actual = _currentResolution;
    final resolution = value == 'auto'
        ? null
        : RdpResolution.presets.firstWhere(
            (r) => '${r.width}x${r.height}' == value,
            orElse: () => actual,
          );
    if (!_resizeBusy) _resizeTimer?.cancel();
    _deferredAutoResolution = null;
    setState(() {
      _resolution = resolution;
      _fallback = null;
    });
    if (resolution == null) {
      _applyAutomaticResolution(userInitiated: true);
    } else {
      unawaited(_resize(resolution, userInitiated: true));
    }
    _focus.requestFocus();
  }

  void _applyAutomaticResolution({bool userInitiated = false}) {
    final target = _viewport;
    if (target == null) return;
    if (target.tooSmall) {
      _useDefaultResolution();
    } else {
      unawaited(_resize(target.size, userInitiated: userInitiated));
    }
  }

  void _useDefaultResolution({bool mayRestore = true}) {
    setState(() {
      _cancelResize();
      _resolution = _currentResolution;
      _fallback = mayRestore
          ? _ResolutionFallback.restore
          : _ResolutionFallback.retain;
    });
    _restoreDefaultIfNeeded();
  }

  void _restoreDefaultIfNeeded() {
    final initial = _initialResolution;
    if (_fallback != _ResolutionFallback.restore ||
        initial == null ||
        !_canResize ||
        initial.matchesAligned(_currentResolution)) {
      return;
    }
    // A late resize confirmation can arrive after the timeout. Request the
    // original size once when needed, on the same session.
    _fallback = _ResolutionFallback.retain;
    unawaited(_resize(initial));
  }

  Future<void> _resize(
    RdpResolution target, {
    bool userInitiated = false,
  }) async {
    if (!_canResize || !_surface.hasImage || target == _currentResolution) {
      return;
    }
    _release();
    final serial = ++_resizeSerial;
    bool current() => mounted && !_failed && serial == _resizeSerial;
    final automaticRdpResize = !_isVnc && _resolution == null;
    setState(() => _awaitingResolution = target);
    try {
      final sent = await widget.session.resize(target.width, target.height);
      if (!current() || !_resizeBusy) return;
      if (!sent) {
        if (automaticRdpResize) {
          _useDefaultResolution(mayRestore: false);
        } else {
          _resizeFailed('远端不支持动态分辨率，已保留当前画面', notify: userInitiated);
        }
      } else {
        _resizeTimer = Timer(const Duration(seconds: 8), () {
          if (current() && _resizeBusy) {
            if (automaticRdpResize) {
              _useDefaultResolution();
              return;
            }
            final defer = !userInitiated && _isVnc;
            if (defer) _deferredAutoResolution = target;
            _resizeFailed(
              '远端未确认分辨率调整，已保留当前画面',
              notify: userInitiated,
              keepAutoMode: defer,
            );
          }
        });
      }
    } on Object catch (error) {
      if (!current()) return;
      if (error is RdpGraphicsException) {
        _fail(error);
        return;
      }
      if (!_resizeBusy) return;
      if (automaticRdpResize && error is RdpResolutionChangeException) {
        _useDefaultResolution();
        return;
      }
      _resizeFailed(
        error is SshEngineException ? error.message : '无法调整远程桌面分辨率，请重试',
        notify: _fallback == null,
      );
    }
  }

  void _resizeFailed(
    String message, {
    bool notify = true,
    bool keepAutoMode = false,
  }) {
    setState(() {
      _cancelResize();
      if (!keepAutoMode) _resolution = _currentResolution;
    });
    if (notify && widget.active) AppNotice.error(message);
  }

  void _secureAttention() {
    if (_activeShare?.blocksLocalInput == true) return;
    _resumeManualInput();
    _release();
    final session = widget.session;
    final keys = session is VncEngineSession
        ? const [0xffe3, 0xffe9, 0xffff]
        : const [0x1d, 0x38, 0x153];
    for (final down in [true, false]) {
      for (final key in down ? keys : keys.reversed) {
        if (session is VncEngineSession) {
          _inputs.addEvent(RdpKeyInput(key, down: down));
        } else {
          _sendScan(key, down: down);
        }
      }
    }
    _focus.requestFocus();
  }

  Widget _secureAttentionButton({bool locked = false}) => shadcn.OutlineButton(
    onPressed: locked ? null : _secureAttention,
    size: widget.fullscreen
        ? shadcn.ButtonSize.small
        : shadcn.ButtonSize.normal,
    child: const Text('Ctrl+Alt+Del'),
  );

  void _menuVisibilityChanged(bool open) {
    if (!mounted) return;
    if (open && _activeShare?.authorized == false) _activeShare?.stop();
    setState(() => _openMenus = math.max(0, _openMenus + (open ? 1 : -1)));
    if (open) _release();
    _syncRemoteKeyboard();
    if (_openMenus == 0 && widget.active && widget.windowFocused) {
      _focus.requestFocus();
    }
  }

  Widget _toolbar(BuildContext context) {
    final controls = Wrap(
      spacing: 8,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: _toolbarControls(),
    );
    final view = _desktopView;
    return Container(
      key: const ValueKey('rdp-toolbar'),
      width: double.infinity,
      decoration: BoxDecoration(
        color: AppTheme.surface(context),
        border: Border(bottom: BorderSide(color: AppTheme.border(context))),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: view == null
          ? controls
          : Obx(
              () => Wrap(
                spacing: 12,
                runSpacing: 6,
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  controls,
                  if (view.grant.value != null && view.prompt.value == null)
                    DesktopAccessStatus(view),
                ],
              ),
            ),
    );
  }

  List<Widget> _toolbarControls() {
    final image = _surface;
    final actual = _currentResolution;
    final fallbackNotice = _resolutionFallbackNotice;
    return [
      Text(
        !image.hasImage
            ? '远程桌面'.tr
            : '${widget.protocolLabel} · ${image.width} × ${image.height}',
        overflow: TextOverflow.ellipsis,
      ),
      if (widget.session is RdpNetworkSession)
        ValueListenableBuilder<RdpNetworkStats?>(
          valueListenable: _networkStats,
          builder: (_, stats, _) => RdpNetworkBadge(
            stats: stats,
            compact: widget.fullscreen,
            enabled: widget.active && !_failed,
            onSelectQualityMode: _selectQualityMode,
            onMenuVisibilityChanged: _menuVisibilityChanged,
          ),
        ),
      if (widget.dynamicResolution)
        AppMenuButton<String>(
          key: const ValueKey('rdp-resolution-menu'),
          enabled: !_resizeBusy && image.hasImage,
          semanticLabel: '分辨率'.tr,
          tooltip: '分辨率'.tr,
          selectedValue: _resolution == null
              ? 'auto'
              : '${_resolution!.width}x${_resolution!.height}',
          items: [
            ('auto', '自适应窗口'.tr),
            for (final r in RdpResolution.presets)
              ('${r.width}x${r.height}', r.label),
            if (image.hasImage && !RdpResolution.presets.contains(actual))
              ('${actual.width}x${actual.height}', actual.label),
          ],
          onSelected: _selectResolution,
          onMenuVisibilityChanged: _menuVisibilityChanged,
          icon: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (_resizeBusy)
                const SizedBox.square(
                  dimension: 14,
                  child: shadcn.CircularProgressIndicator(),
                )
              else
                const AppIcon(AppIcons.monitor, size: 16),
              if (!widget.fullscreen) ...[
                const SizedBox(width: 6),
                Text(
                  (_resolution == null
                          ? '自适应窗口'
                          : widget.session is VncEngineSession
                          ? '分辨率'
                          : '固定分辨率')
                      .tr,
                ),
              ],
              const SizedBox(width: 4),
              const AppIcon(AppIcons.chevronDown, size: 14),
            ],
          ),
        ),
      AppMenuButton<bool>(
        key: const ValueKey('rdp-keyboard-mode'),
        enabled: widget.active && !_failed,
        semanticLabel: '键盘输入模式'.tr,
        tooltip: '键盘输入模式'.tr,
        selectedValue: _useLocalIme,
        items: [(false, '远端键盘'.tr), (true, '本机输入法'.tr)],
        onSelected: _selectKeyboardMode,
        onMenuVisibilityChanged: _menuVisibilityChanged,
        icon: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text((_useLocalIme ? '本机输入法' : '远端键盘').tr),
            const SizedBox(width: 4),
            const AppIcon(AppIcons.chevronDown, size: 14),
          ],
        ),
      ),
      if (widget.session case final RdpAudioSession audio)
        RdpAudioMenu(
          key: ObjectKey(audio),
          session: audio,
          enabled: widget.active && !_failed && !widget.fullscreenBusy,
          onMenuVisibilityChanged: _menuVisibilityChanged,
          onReconnect: widget.onReconnectAudio,
        ),
      if (_desktopView case final view?)
        Obx(
          () => _secureAttentionButton(
            locked: view.grant.value?.controlsInput == true,
          ),
        )
      else
        _secureAttentionButton(),
      if (widget.fullscreen) ...[
        if (widget.onShowMain != null)
          AppIconButton(
            key: const ValueKey('rdp-show-main'),
            semanticLabel: '返回 PagaShell 主窗口'.tr,
            tooltip: '返回 PagaShell 主窗口'.tr,
            icon: const AppIcon(AppIcons.home, size: 16),
            onPressed: widget.fullscreenBusy ? null : widget.onShowMain,
          ),
        AppIconButton(
          key: const ValueKey('rdp-exit-fullscreen'),
          semanticLabel: '退出全屏'.tr,
          tooltip: '退出全屏'.tr,
          icon: const AppIcon(AppIcons.minimize, size: 16),
          onPressed: widget.fullscreenBusy ? null : widget.onToggleFullscreen,
        ),
        if (widget.onCloseFullscreenTab != null)
          AppIconButton(
            key: const ValueKey('rdp-fullscreen-close'),
            semanticLabel: '关闭当前标签'.tr,
            tooltip: '关闭当前标签'.tr,
            icon: const AppIcon(AppIcons.x, size: 16),
            onPressed: widget.fullscreenBusy
                ? null
                : widget.onCloseFullscreenTab,
          ),
      ] else
        ShortcutBindingBuilder(
          builder: (bindings) {
            final label = '全屏（@keys）'.trParams({
              'keys': bindings.label(AppShortcut.desktopFullscreen),
            });
            return AppIconButton(
              key: const ValueKey('rdp-enter-fullscreen'),
              semanticLabel: label,
              tooltip: label,
              icon: const AppIcon(AppIcons.maximize, size: 16),
              onPressed: widget.fullscreenBusy
                  ? null
                  : widget.onToggleFullscreen,
            );
          },
        ),
      if (fallbackNotice != null)
        Semantics(
          liveRegion: true,
          child: Text(
            fallbackNotice,
            key: const ValueKey('rdp-resolution-fallback'),
            style: TextStyle(
              fontSize: 12,
              color: shadcn.Theme.of(context).colorScheme.mutedForeground,
            ),
          ),
        ),
    ];
  }

  String? get _resolutionFallbackNotice {
    if (_fallback == null) return null;
    if (_resizeBusy) return '分辨率不满足自适应要求，正在切回默认分辨率…'.tr;
    final actual = _currentResolution;
    return (_initialResolution?.matchesAligned(actual) == true
            ? '分辨率不满足自适应要求，已使用默认分辨率（@size）'
            : '远端未切换到默认分辨率，已保留当前分辨率（@size）')
        .trParams({'size': actual.label});
  }

  @override
  void dispose() {
    _disposed = true;
    _acceptsInput = false;
    if (_desktopView case final view?) {
      _desktopTools?.detach(widget.session, view);
    }
    WidgetsBinding.instance.removeObserver(this);
    _windowsKeyboard.setEnabled(false);
    _cancelResize();
    _release();
    _localTextInput.close();
    widget.clipboardFocus?.release(_clipboard);
    _clipboard?.dispose();
    _focus.removeListener(_focusChanged);
    _focus.dispose();
    unawaited(_frames?.cancel());
    unawaited(_networkSub?.cancel());
    _surface.dispose();
    _cursorState.value.image?.dispose();
    _cursorState.value.nativeCursor?.release();
    _cursorState.dispose();
    _nativeCursors.dispose();
    _cursorPosition.dispose();
    _toolPoint.dispose();
    _toolCursor.dispose();
    _networkStats.dispose();
    super.dispose();
  }

  void _updateViewport(Size bounds) {
    if (!bounds.isFinite || bounds.isEmpty) return;
    final viewport = (
      size: RdpResolution.fromViewport(bounds.width, bounds.height),
      tooSmall: !_isVnc && bounds.shortestSide < RdpResolution.minimumDimension,
    );
    if (_viewport == viewport) return;
    _deferredAutoResolution = null;
    _viewport = viewport;
    _scheduleAutomaticResize();
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (!widget.fullscreen) _toolbar(context),
      Expanded(child: _display(context)),
    ],
  );

  // The approval prompt is always outside the captured remote pixels.
  Widget _display(BuildContext context) {
    final image = _surface;
    return Stack(
      fit: StackFit.expand,
      children: [
        LayoutBuilder(
          builder: (context, constraints) {
            _updateViewport(constraints.biggest);
            return Focus(
              focusNode: _focus,
              onKeyEvent: _key,
              child: ColoredBox(
                color: const Color(0xff000000),
                child: SizedBox.expand(
                  child: !image.hasImage
                      ? Center(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const shadcn.CircularProgressIndicator(),
                              const SizedBox(height: 12),
                              Text(
                                '正在等待远程桌面画面…'.tr,
                                style: const TextStyle(
                                  fontSize: 12,
                                  color: Color(0xFFB8C0CC),
                                ),
                              ),
                            ],
                          ),
                        )
                      : FittedBox(
                          fit: BoxFit.contain,
                          child: SizedBox(
                            width: image.width.toDouble(),
                            height: image.height.toDouble(),
                            child: Listener(
                              behavior: HitTestBehavior.opaque,
                              onPointerDown: (e) => _button(e, true),
                              onPointerUp: (e) => _button(e, e.buttons != 0),
                              onPointerCancel: (_) => _release(),
                              onPointerHover: _moving,
                              onPointerMove: _moving,
                              onPointerSignal: _scroll,
                              child: _desktopWithCursor(constraints.biggest),
                            ),
                          ),
                        ),
                ),
              ),
            );
          },
        ),
        if (widget.fullscreen)
          Positioned.fill(
            top: math.max(
              MediaQuery.paddingOf(context).top,
              shadcn.Theme.of(context).platform == TargetPlatform.macOS
                  ? 24
                  : 0,
            ),
            left: MediaQuery.paddingOf(context).left,
            right: MediaQuery.paddingOf(context).right,
            bottom: MediaQuery.paddingOf(context).bottom,
            child: RdpFullscreenToolbar(
              controls: _toolbarControls(),
              holdOpen: _openMenus > 0,
              notice: _resolutionFallbackNotice,
              onRefocus: _focus.requestFocus,
              status: _desktopView == null
                  ? null
                  : _fullscreenStatus(_desktopView!),
            ),
          ),
        if (_desktopView case final view?)
          Positioned.fill(child: DesktopAccessOverlay(view)),
        if (_clipboard != null)
          Positioned(
            left: 16,
            right: 16,
            bottom: 12,
            child: Obx(() {
              final progress = _clipboard!.progress.value;
              if (progress == null) return const SizedBox.shrink();
              return Center(
                child: shadcn.Card(
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const SizedBox(
                        width: 16,
                        height: 16,
                        child: shadcn.CircularProgressIndicator(),
                      ),
                      const SizedBox(width: 8),
                      Flexible(
                        child: Text(
                          progress.total == 0
                              ? '正在同步剪贴板'.tr
                              : '正在接收剪贴板文件（@percent%）'.trParams({
                                  'percent':
                                      (progress.transferred *
                                              100 ~/
                                              progress.total)
                                          .toString(),
                                }),
                        ),
                      ),
                      const SizedBox(width: 8),
                      AppIconButton(
                        key: const ValueKey('rdp-clipboard-cancel'),
                        semanticLabel: '取消剪贴板传输'.tr,
                        onPressed: () =>
                            unawaited(_clipboard!.cancelTransfer()),
                        icon: const AppIcon(AppIcons.x, size: 16),
                      ),
                    ],
                  ),
                ),
              );
            }),
          ),
      ],
    );
  }

  Widget _fullscreenStatus(DesktopView view) => Obx(() {
    if (view.grant.value == null || view.prompt.value != null) {
      return const SizedBox.shrink();
    }
    return SingleChildScrollView(
      child: shadcn.Card(
        key: const ValueKey('desktop-fullscreen-status'),
        theme: const shadcn.CardTheme(padding: EdgeInsets.all(6)),
        child: DesktopAccessStatus(view),
      ),
    );
  });

  Widget _desktopWithCursor(Size viewport) {
    final id = _surface.textureId;
    return ValueListenableBuilder<_CursorState>(
      valueListenable: _cursorState,
      child: Positioned.fill(
        child: RepaintBoundary(
          child: id != null
              ? ValueListenableBuilder<RdpNetworkStats?>(
                  valueListenable: _networkStats,
                  builder: (_, stats, _) => Texture(
                    textureId: id,
                    filterQuality: stats?.qualityTier == RdpQualityTier.low
                        ? ui.FilterQuality.none
                        : ui.FilterQuality.low,
                  ),
                )
              : CustomPaint(
                  key: const ValueKey('rdp-desktop-image'),
                  painter: RdpSurfacePainter(_surface),
                  isComplex: true,
                  willChange: true,
                ),
        ),
      ),
      builder: (_, state, desktop) => ValueListenableBuilder<bool>(
        valueListenable: _toolCursor,
        child: desktop,
        builder: (_, toolCursor, imageLayer) => MouseRegion(
          cursor: toolCursor ? SystemMouseCursors.basic : state.mouseCursor,
          onEnter: (event) {
            _position = event.localPosition;
            _cursorPosition.value = _position;
            _cursorInside = true;
          },
          onExit: (_) {
            _cursorPosition.value = null;
            _cursorInside = false;
          },
          child: Stack(
            children: [
              imageLayer!,
              if (toolCursor)
                Positioned.fill(
                  child: DesktopToolPointer(
                    position: _toolPoint,
                    viewport: viewport,
                    mcp: _activeShare?.caller?.mcp == true,
                  ),
                )
              else if (state.image case final image?)
                IgnorePointer(
                  child: Flow(
                    clipBehavior: Clip.none,
                    delegate: _CursorFlow(
                      _cursorPosition,
                      Offset(
                        state.cursor!.hotspotX.toDouble(),
                        state.cursor!.hotspotY.toDouble(),
                      ),
                    ),
                    children: [
                      RawImage(
                        key: const ValueKey('rdp-cursor-image'),
                        image: image,
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Moves the software cursor solely during paint without triggering Stack layout.
class _CursorFlow extends FlowDelegate {
  _CursorFlow(this.position, this.hotspot) : super(repaint: position);

  final ValueNotifier<Offset?> position;
  final Offset hotspot;

  @override
  void paintChildren(FlowPaintingContext context) {
    final point = position.value;
    if (point == null) return;
    final offset = point - hotspot;
    context.paintChild(
      0,
      transform: Matrix4.translationValues(offset.dx, offset.dy, 0),
    );
  }

  @override
  bool shouldRepaint(_CursorFlow oldDelegate) =>
      oldDelegate.position != position || oldDelegate.hotspot != hotspot;
}

class const _CursorState([
  final RdpCursor? cursor,
  final ui.Image? image,
  final RdpWindowsCursor? nativeCursor,
]) {
  MouseCursor get mouseCursor =>
      nativeCursor ??
      switch (cursor?.kind) {
        RdpCursorKind.bitmap || RdpCursorKind.hidden => SystemMouseCursors.none,
        _ => SystemMouseCursors.basic,
      };
}
