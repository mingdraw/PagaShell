import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/rdp/rdp_clipboard_controller.dart';
import '../../application/rdp/rdp_scan_codes.dart';
import '../../domain/entities/shortcut_chord.dart';
import '../../domain/rdp/rdp_clipboard.dart';
import '../../domain/rdp/rdp_engine.dart';
import '../../domain/rdp/rdp_network_stats.dart';
import '../../domain/rdp/rdp_resolution.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../../domain/vnc/vnc_engine.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_menu.dart';
import '../navigation/app_notice.dart';
import '../settings/shortcut_bindings.dart';
import '../shell/workspace_visibility.dart';
import '../theme/app_theme.dart';
import '../vnc/vnc_keyboard.dart';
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
class RdpDesktopPanel extends StatefulWidget {
  const RdpDesktopPanel({
    super.key,
    required this.session,
    required this.active,
    required this.onError,
    this.fullscreen = false,
    this.fullscreenBusy = false,
    this.onToggleFullscreen,
    this.onCloseFullscreenTab,
    this.onReconnectAudio,
    this.protocolLabel = 'RDP',
    this.dynamicResolution = true,
  });
  final RdpEngineSession session;
  final bool active;
  final ValueChanged<String> onError;
  final bool fullscreen;
  final bool fullscreenBusy;
  final VoidCallback? onToggleFullscreen;
  final VoidCallback? onCloseFullscreenTab;
  final Future<void> Function(bool enabled)? onReconnectAudio;
  final String protocolLabel;
  final bool dynamicResolution;
  @override
  State<RdpDesktopPanel> createState() => _RdpDesktopPanelState();
}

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
  Future<void> _visibilityWork = Future<void>.value();
  StreamSubscription<RdpNetworkStats>? _networkSub;
  final _networkStats = ValueNotifier<RdpNetworkStats?>(null);
  final _surface = RdpSurface();
  final _cursorPosition = ValueNotifier<Offset?>(null);
  final _cursorVisible = ValueNotifier<bool>(false);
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
  bool _framesPaused = false;
  bool _releaseRequested = false;
  bool _presentationReleased = false;
  RdpResolution? _resolution;
  RdpResolution? _initialResolution;
  RdpResolution? _viewport;
  bool _viewportTooSmall = false;
  RdpResolution? _awaitingResolution;
  RdpResolution? _deferredAutoResolution;
  bool _resolutionFallback = false;
  bool _mayRestoreDefault = false;
  bool _resizeBusy = false;
  PhysicalKeyboardKey? _fullscreenShortcutKey;
  int _resizeSerial = 0;
  Timer? _resizeDebounce;
  Timer? _resizeConfirmation;
  bool _useLocalIme = false;
  late final RdpLocalTextInput _localTextInput;
  late final RdpWindowsKeyboard _windowsKeyboard;
  Offset? _imeAnchor;
  int _openMenus = 0;
  static const _imeTextChunk = 2048;
  static const _wheelUnit = 120;
  static const _wheelInterval = Duration(milliseconds: 16);

  bool get _appResumed => _lifecycle == AppLifecycleState.resumed;
  // A desktop window can remain visible beside the app that has input focus.
  bool get _windowVisible =>
      workspaceVisible &&
      (_appResumed || _lifecycle == AppLifecycleState.inactive);
  bool get _acceptsInput =>
      widget.active && _appResumed && workspaceVisible && !_failed;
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
    if (widget.active) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _focus.requestFocus();
      });
    }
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
            if (mounted &&
                binding == _frameBindingGeneration &&
                !_framesPaused) {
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

  Future<void> _decode(RdpFrame frame, int binding) async {
    if (!mounted || _framesPaused || binding != _frameBindingGeneration) return;
    final previousWidth = _surface.width;
    final previousHeight = _surface.height;
    final previousTexture = _surface.textureId;
    ui.Image? cursorImage;
    RdpWindowsCursor? nativeCursor;
    try {
      await _surface.apply(frame);
      if (!mounted || _framesPaused || binding != _frameBindingGeneration) {
        return;
      }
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
      if (!mounted || _framesPaused || binding != _frameBindingGeneration) {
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
      if (resizeConfirmed) {
        _resizeConfirmation?.cancel();
        _awaitingResolution = null;
        _deferredAutoResolution = null;
        _resizeBusy = false;
      }
      if (layoutChanged) {
        _deferredAutoResolution = null;
      }
      if (layoutChanged && _awaitingResolution == null && _resolution != null) {
        _resolution = actual;
      }
      if (cursor != null) {
        final previous = _cursorState.value;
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
    setState(() {
      _failed = true;
      _resizeBusy = false;
    });
    unawaited(_stopFrames());
    _inputs.cancel();
    _localTextInput.close();
    _windowsKeyboard.setEnabled(false);
    _resizeDebounce?.cancel();
    _resizeConfirmation?.cancel();
    _clipboard?.setActive(false);
    widget.onError(message);
  }

  void _send(Future<void> Function() action) {
    if (_failed) return;
    _inputs.add(action);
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
    if (_disposed || !mounted) return;
    final release = !_windowVisible;
    final paused = !widget.active || release;
    if (paused == _framesPaused && release == _releaseRequested) return;
    _framesPaused = paused;
    _releaseRequested = release;
    _visibilityWork = _visibilityWork
        .then((_) => _applyFrameVisibility(paused, release: release))
        .catchError((Object error, StackTrace _) {
          if (!_disposed && mounted) _fail(error);
        });
  }

  Future<void> _applyFrameVisibility(
    bool paused, {
    required bool release,
  }) async {
    if (_disposed || !mounted) return;
    final session = widget.session;
    if (paused) {
      if (session case final RdpFrameVisibilitySession visibleSession) {
        visibleSession.setFramesVisible(false);
      }
      if (release && !_presentationReleased) {
        await _stopFrames();
        if (_disposed || !mounted) return;
        _surface.suspend();
        final previous = _cursorState.value;
        _cursorState.value = const _CursorState();
        previous.image?.dispose();
        previous.nativeCursor?.release();
        if (session case final RdpPresentationSession presentation) {
          await presentation.suspendPresentation();
          if (_disposed || !mounted) return;
        }
        _presentationReleased = true;
      } else if (!release && !_presentationReleased) {
        _frames?.pause();
      }
    } else {
      if (_presentationReleased) {
        if (session case final RdpPresentationSession presentation) {
          await presentation.resumePresentation();
          if (_disposed || !mounted) return;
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
    if (_disposed || !mounted) return;
    _syncNetworkStats();
    _syncClipboard();
  }

  @override
  void onWorkspaceVisibilityChanged() {
    if (!workspaceVisible) _release();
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

  void _syncKeyboard() {
    final session = widget.session;
    if (session is! RdpKeyboardSyncSession ||
        !_acceptsInput ||
        !_focus.hasFocus) {
      return;
    }
    final locks = HardwareKeyboard.instance.lockModesEnabled;
    final flags =
        (locks.contains(KeyboardLockMode.scrollLock) ? 1 : 0) |
        (locks.contains(KeyboardLockMode.numLock) ? 2 : 0) |
        (locks.contains(KeyboardLockMode.capsLock) ? 4 : 0);
    _send(() => session.synchronizeKeyboard(flags));
  }

  void _syncLocalTextInput() {
    if (!_useLocalIme || !_acceptsInput || !_focus.hasFocus) {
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
      _acceptsInput &&
      widget.fullscreen &&
      !widget.fullscreenBusy &&
      _focus.hasFocus &&
      _openMenus == 0 &&
      widget.session is! VncEngineSession;

  void _syncRemoteKeyboard() => _windowsKeyboard.setEnabled(_captureKeyboard);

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
    if (!_acceptsInput || !_focus.hasFocus) return;
    final session = widget.session;
    for (var offset = 0; offset < text.length;) {
      var end = math.min(offset + _imeTextChunk, text.length);
      if (end < text.length && (text.codeUnitAt(end - 1) & 0xfc00) == 0xd800) {
        end--;
      }
      final chunk = text.substring(offset, end);
      _send(() => session.text(chunk));
      offset = end;
    }
  }

  void _bindNetworkStats() {
    unawaited(_networkSub?.cancel());
    _networkSub = null;
    final session = widget.session;
    if (session is! RdpNetworkSession) {
      _networkStats.value = null;
      _surface.setLowQuality(false);
      return;
    }
    _networkStats.value = session.latestNetworkStats;
    _surface.setLowQuality(
      _networkStats.value?.qualityTier == RdpQualityTier.low,
    );
    _networkSub = session.networkStats.listen((stats) {
      if (!mounted) return;
      _surface.setLowQuality(stats.qualityTier == RdpQualityTier.low);
      if (_networkStats.value != stats) {
        _networkStats.value = stats;
      }
    });
  }

  void _syncNetworkStats() {
    final session = widget.session;
    final shouldListen =
        !_framesPaused && widget.active && _windowVisible && !_failed;
    if (!shouldListen) {
      unawaited(_networkSub?.cancel());
      _networkSub = null;
      return;
    }
    if (session is RdpNetworkSession && _networkSub == null) {
      _bindNetworkStats();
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
    _clipboard?.setActive(widget.active && _clipboardAvailable);
    _clipboard?.setForeground(_appResumed);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _lifecycle = state;
    if (!_appResumed) _release();
    _syncFrames();
    _syncLocalTextInput();
    _syncRemoteKeyboard();
    _syncKeyboard();
    _syncClipboard();
    _syncNetworkStats();
  }

  @override
  void didUpdateWidget(RdpDesktopPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.session, oldWidget.session)) {
      _bindNetworkStats();
    }
    _syncFrames();
    _syncClipboard();
    _syncNetworkStats();
    if (widget.active && !oldWidget.active) {
      _focus.requestFocus();
      _restoreDefaultIfNeeded();
      _scheduleAutomaticResize();
    }
    if (!widget.active && oldWidget.active) {
      _release();
      _focus.unfocus();
      _resizeDebounce?.cancel();
      _resizeConfirmation?.cancel();
      _resizeSerial++;
      _awaitingResolution = null;
      _resizeBusy = false;
    }
    if (widget.fullscreen != oldWidget.fullscreen) {
      _release();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.active) {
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
        _send(() async {
          if (physical == PhysicalKeyboardKey.keyV) {
            if (!await _clipboard!.syncBeforePaste()) return;
          }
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
    final vncSession = widget.session;
    if (vncSession is VncEngineSession) {
      // A modifier sent before composition must still be released remotely.
      if (!_vncPressed.containsKey(event.physicalKey) &&
          _localTextInput.handlesKey(event)) {
        return KeyEventResult.skipRemainingHandlers;
      }
      final down = event is! KeyUpEvent;
      final symbol = down
          ? _vncPressed[event.physicalKey] ?? vncKeySymbol(event)
          : _vncPressed.remove(event.physicalKey);
      if (symbol == null) return KeyEventResult.ignored;
      if (down) _vncPressed[event.physicalKey] = symbol;
      final clipboard = _clipboard;
      final isPaste =
          down &&
          event is KeyDownEvent &&
          event.physicalKey == PhysicalKeyboardKey.keyV &&
          (HardwareKeyboard.instance.isControlPressed ||
              HardwareKeyboard.instance.isMetaPressed);
      if (isPaste && clipboard != null) {
        _send(() async {
          if (!await clipboard.syncBeforePaste()) return;
          await _writeInputs([RdpKeyInput(symbol, down: true)]);
        });
      } else {
        _inputs.addEvent(RdpKeyInput(symbol, down: down));
      }
      return KeyEventResult.handled;
    }
    final scan = rdpScanCode(event.physicalKey);
    // A modifier sent before composition must still be released remotely.
    if ((scan == null || !_pressed.contains(scan)) &&
        _localTextInput.handlesKey(event)) {
      return KeyEventResult.skipRemainingHandlers;
    }
    if (scan == null) return KeyEventResult.ignored;
    _forwardScan(
      scan,
      down: event is! KeyUpEvent,
      paste:
          event.physicalKey == PhysicalKeyboardKey.keyV &&
          HardwareKeyboard.instance.isControlPressed,
    );
    return KeyEventResult.handled;
  }

  void _forwardScan(int scan, {required bool down, required bool paste}) {
    if (down) {
      _pressed.add(scan);
    } else if (!_pressed.remove(scan)) {
      return;
    }
    final clipboard = _clipboard;
    if (down && paste && clipboard != null) {
      _send(() async {
        if (!await clipboard.syncBeforePaste()) return;
        await _writeInputs([
          RdpKeyInput(scan & 0xff, down: down, extended: scan > 255),
        ]);
      });
    } else {
      _sendScan(scan, down: down);
    }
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
    _inputs.addWheel(dx, dy, (horizontal, vertical) async {
      var events = <RdpInputEvent>[];
      Future<void> sendAxis(int delta, int axis) async {
        final flags = axis | (delta > 0 ? 0x0100 : 0);
        var remaining = delta.abs();
        while (remaining > 0 && !_failed) {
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
      if (events.isNotEmpty) await _writeInputs(events);
    });
  }

  void _moving(PointerEvent event) {
    if (!_acceptsInput) return;
    _position = event.localPosition;
    _cursorPosition.value = _position;
    if (!_cursorVisible.value) _cursorVisible.value = true;
    _move = _position;
    // Send the first position now, then sample only the latest move per tick.
    if (_moveTimer == null) _flushMove(pace: true);
  }

  void _button(PointerEvent event, bool down) {
    if (!_acceptsInput) return;
    if (down && _useLocalIme) {
      _imeAnchor = event.position;
      _syncLocalTextInput();
    }
    _focus.requestFocus();
    _flushMove();
    _flushWheel();
    _position = event.localPosition;
    _cursorPosition.value = _position;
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
    GestureBinding.instance.pointerSignalResolver.register(event, (resolved) {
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

  void _scheduleAutomaticResize() {
    _resizeDebounce?.cancel();
    if (!widget.dynamicResolution ||
        _resolution != null ||
        _viewport == null ||
        _viewport == _deferredAutoResolution ||
        (!_viewportTooSmall && _viewport!.matchesAligned(_currentResolution)) ||
        _resizeBusy ||
        !widget.active ||
        _failed ||
        !_surface.hasImage) {
      return;
    }
    _resizeDebounce = Timer(const Duration(milliseconds: 350), () {
      if (mounted &&
          widget.active &&
          _resolution == null &&
          _viewport != null) {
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
    _resizeDebounce?.cancel();
    _deferredAutoResolution = null;
    setState(() {
      _resolution = resolution;
      _resolutionFallback = false;
      _mayRestoreDefault = false;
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
    if (_viewportTooSmall) {
      _useDefaultResolution();
    } else {
      unawaited(_resize(target, userInitiated: userInitiated));
    }
  }

  void _useDefaultResolution({bool mayRestore = true}) {
    _resizeConfirmation?.cancel();
    _resizeDebounce?.cancel();
    setState(() {
      _resolution = _currentResolution;
      _resolutionFallback = true;
      _mayRestoreDefault = mayRestore;
      _awaitingResolution = null;
      _resizeBusy = false;
    });
    _restoreDefaultIfNeeded();
  }

  void _restoreDefaultIfNeeded() {
    final initial = _initialResolution;
    if (!_mayRestoreDefault ||
        initial == null ||
        !widget.dynamicResolution ||
        !widget.active ||
        _failed ||
        _resizeBusy ||
        initial.matchesAligned(_currentResolution)) {
      return;
    }
    // A late resize confirmation can arrive after the timeout. Request the
    // original size once when needed, on the same session.
    _mayRestoreDefault = false;
    unawaited(_resize(initial));
  }

  Future<void> _resize(
    RdpResolution target, {
    bool userInitiated = false,
  }) async {
    if (!widget.dynamicResolution ||
        _resizeBusy ||
        !widget.active ||
        _failed ||
        !_surface.hasImage ||
        target == _currentResolution) {
      return;
    }
    _release();
    final serial = ++_resizeSerial;
    final automaticRdpResize = !_isVnc && _resolution == null;
    setState(() {
      _resizeBusy = true;
      _awaitingResolution = target;
    });
    try {
      final sent = await widget.session.resize(target.width, target.height);
      if (!mounted ||
          _failed ||
          serial != _resizeSerial ||
          _awaitingResolution == null) {
        return;
      }
      if (!sent) {
        if (automaticRdpResize) {
          _useDefaultResolution(mayRestore: false);
        } else {
          _resizeFailed('远端不支持动态分辨率，已保留当前画面', notify: userInitiated);
        }
      } else {
        _resizeConfirmation = Timer(const Duration(seconds: 8), () {
          if (mounted &&
              serial == _resizeSerial &&
              _awaitingResolution != null) {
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
      if (!mounted || _failed || serial != _resizeSerial) return;
      if (error is RdpGraphicsException) {
        _fail(error);
        return;
      }
      if (_awaitingResolution == null) return;
      if (automaticRdpResize && error is RdpResolutionChangeException) {
        _useDefaultResolution();
        return;
      }
      _resizeFailed(
        error is SshEngineException ? error.message : '无法调整远程桌面分辨率，请重试',
        notify: !_resolutionFallback,
      );
    }
  }

  void _resizeFailed(
    String message, {
    bool notify = true,
    bool keepAutoMode = false,
  }) {
    _resizeConfirmation?.cancel();
    _resizeDebounce?.cancel();
    setState(() {
      _resizeBusy = false;
      _awaitingResolution = null;
      if (!keepAutoMode) {
        _resolution = _currentResolution;
      }
    });
    if (notify && widget.active) AppNotice.error(message);
  }

  void _secureAttention() {
    _release();
    final vncSession = widget.session;
    if (vncSession is VncEngineSession) {
      for (final symbol in [0xffe3, 0xffe9, 0xffff]) {
        _send(() => vncSession.keySymbol(symbol, down: true));
      }
      for (final symbol in [0xffff, 0xffe9, 0xffe3]) {
        _send(() => vncSession.keySymbol(symbol, down: false));
      }
      _focus.requestFocus();
      return;
    }
    for (final scan in [0x1d, 0x38, 0x153]) {
      _sendScan(scan, down: true);
    }
    for (final scan in [0x153, 0x38, 0x1d]) {
      _sendScan(scan, down: false);
    }
    _focus.requestFocus();
  }

  void _menuVisibilityChanged(bool open) {
    if (!mounted) return;
    setState(() => _openMenus = math.max(0, _openMenus + (open ? 1 : -1)));
    if (open) _release();
    _syncRemoteKeyboard();
    if (_openMenus == 0 && widget.active) _focus.requestFocus();
  }

  Widget _toolbar(BuildContext context) => Container(
    key: const ValueKey('rdp-toolbar'),
    width: double.infinity,
    decoration: BoxDecoration(
      color: AppTheme.surface(context),
      border: Border(bottom: BorderSide(color: AppTheme.border(context))),
    ),
    padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
    child: Wrap(
      spacing: 8,
      runSpacing: 8,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: _toolbarControls(),
    ),
  );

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
      shadcn.OutlineButton(
        onPressed: _secureAttention,
        size: widget.fullscreen
            ? shadcn.ButtonSize.small
            : shadcn.ButtonSize.normal,
        child: const Text('Ctrl+Alt+Del'),
      ),
      if (widget.fullscreen) ...[
        shadcn.OutlineButton(
          key: const ValueKey('rdp-exit-fullscreen'),
          onPressed: widget.fullscreenBusy ? null : widget.onToggleFullscreen,
          size: shadcn.ButtonSize.small,
          leading: const AppIcon(AppIcons.minimize, size: 15),
          child: Text('退出全屏'.tr),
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
    if (!_resolutionFallback) return null;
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
    WidgetsBinding.instance.removeObserver(this);
    _windowsKeyboard.setEnabled(false);
    _resizeDebounce?.cancel();
    _resizeConfirmation?.cancel();
    _release();
    _localTextInput.close();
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
    _cursorVisible.dispose();
    _networkStats.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final image = _surface;
    return Stack(
      fit: StackFit.expand,
      children: [
        Column(
          children: [
            if (!widget.fullscreen) _toolbar(context),
            Expanded(
              child: LayoutBuilder(
                builder: (context, constraints) {
                  if (constraints.maxWidth.isFinite &&
                      constraints.maxHeight.isFinite &&
                      constraints.maxWidth > 0 &&
                      constraints.maxHeight > 0) {
                    final viewport = RdpResolution.fromViewport(
                      constraints.maxWidth,
                      constraints.maxHeight,
                    );
                    final tooSmall =
                        !_isVnc &&
                        (constraints.maxWidth <
                                RdpResolution.minimumDimension ||
                            constraints.maxHeight <
                                RdpResolution.minimumDimension);
                    if (_viewport != viewport ||
                        _viewportTooSmall != tooSmall) {
                      _deferredAutoResolution = null;
                      _viewport = viewport;
                      _viewportTooSmall = tooSmall;
                      _scheduleAutomaticResize();
                    }
                  }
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
                                    onPointerUp: (e) =>
                                        _button(e, e.buttons != 0),
                                    onPointerCancel: (_) => _release(),
                                    onPointerHover: _moving,
                                    onPointerMove: _moving,
                                    onPointerSignal: _scroll,
                                    child: _desktopWithCursor(),
                                  ),
                                ),
                              ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
        if (widget.fullscreen)
          Positioned(
            top: math.max(
              MediaQuery.paddingOf(context).top,
              shadcn.Theme.of(context).platform == TargetPlatform.macOS
                  ? 24
                  : 0,
            ),
            left: 0,
            right: 0,
            child: Align(
              alignment: Alignment.topCenter,
              child: RdpFullscreenToolbar(
                controls: _toolbarControls(),
                holdOpen: _openMenus > 0,
                notice: _resolutionFallbackNotice,
                onRefocus: _focus.requestFocus,
              ),
            ),
          ),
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

  Widget _desktopWithCursor() {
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
      builder: (_, state, desktop) => MouseRegion(
        cursor: state.mouseCursor,
        onEnter: (event) {
          _cursorPosition.value = event.localPosition;
          _cursorVisible.value = true;
        },
        onExit: (_) {
          _cursorPosition.value = null;
          _cursorVisible.value = false;
        },
        child: Stack(
          children: [
            desktop!,
            if (state.image case final image?)
              ValueListenableBuilder<bool>(
                valueListenable: _cursorVisible,
                child: _CursorPositionLayer(
                  position: _cursorPosition,
                  hotspot: Offset(
                    state.cursor!.hotspotX.toDouble(),
                    state.cursor!.hotspotY.toDouble(),
                  ),
                  child: IgnorePointer(
                    child: RawImage(
                      key: const ValueKey('rdp-cursor-image'),
                      image: image,
                    ),
                  ),
                ),
                builder: (_, visible, child) =>
                    visible ? child! : const SizedBox.shrink(),
              ),
          ],
        ),
      ),
    );
  }
}

/// Moves the software cursor solely during paint without triggering Stack layout.
class _CursorPositionLayer extends SingleChildRenderObjectWidget {
  const _CursorPositionLayer({
    required this.position,
    required this.hotspot,
    super.child,
  });

  final ValueNotifier<Offset?> position;
  final Offset hotspot;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderCursorPositionLayer(position, hotspot);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderCursorPositionLayer renderObject,
  ) {
    renderObject
      ..position = position
      ..hotspot = hotspot;
  }
}

class _RenderCursorPositionLayer extends RenderProxyBox {
  _RenderCursorPositionLayer(this._position, this._hotspot);

  ValueNotifier<Offset?> _position;
  Offset _hotspot;

  set position(ValueNotifier<Offset?> value) {
    if (identical(_position, value)) return;
    if (attached) _position.removeListener(markNeedsPaint);
    _position = value;
    if (attached) _position.addListener(markNeedsPaint);
    markNeedsPaint();
  }

  set hotspot(Offset value) {
    if (_hotspot == value) return;
    _hotspot = value;
    markNeedsPaint();
  }

  @override
  bool get isRepaintBoundary => true;

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _position.addListener(markNeedsPaint);
  }

  @override
  void detach() {
    _position.removeListener(markNeedsPaint);
    super.detach();
  }

  Offset get _offset {
    final pos = _position.value;
    return pos == null ? Offset.zero : pos - _hotspot;
  }

  @override
  void applyPaintTransform(RenderObject child, Matrix4 transform) {
    final delta = _offset;
    transform.translateByDouble(delta.dx, delta.dy, 0, 1);
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final currentChild = child;
    if (currentChild == null || _position.value == null) return;
    context.paintChild(currentChild, offset + _offset);
  }
}

class _CursorState {
  const _CursorState([this.cursor, this.image, this.nativeCursor]);

  final RdpCursor? cursor;
  final ui.Image? image;
  final RdpWindowsCursor? nativeCursor;

  MouseCursor get mouseCursor =>
      nativeCursor ??
      switch (cursor?.kind) {
        RdpCursorKind.bitmap || RdpCursorKind.hidden => SystemMouseCursors.none,
        _ => SystemMouseCursors.basic,
      };
}
