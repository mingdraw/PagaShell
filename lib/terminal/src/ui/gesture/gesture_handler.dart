import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:pagashell/terminal/src/core/mouse/button.dart';
import 'package:pagashell/terminal/src/core/mouse/button_state.dart';
import 'package:pagashell/terminal/src/core/mouse/mode.dart';
import 'package:pagashell/terminal/src/terminal_view.dart';
import 'package:pagashell/terminal/src/ui/controller.dart';
import 'package:pagashell/terminal/src/ui/gesture/gesture_detector.dart';
import 'package:pagashell/terminal/src/ui/pointer_input.dart';
import 'package:pagashell/terminal/src/ui/render.dart';

class TerminalGestureHandler extends StatefulWidget {
  const TerminalGestureHandler({
    super.key,
    required this.terminalView,
    required this.terminalController,
    this.child,
    this.onTapUp,
    this.onSingleTapUp,
    this.onTapDown,
    this.onSecondaryTapDown,
    this.onSecondaryTapUp,
    this.onTertiaryTapDown,
    this.onTertiaryTapUp,
    this.readOnly = false,
  });

  final TerminalViewState terminalView;

  final TerminalController terminalController;

  final Widget? child;

  final GestureTapUpCallback? onTapUp;

  final GestureTapUpCallback? onSingleTapUp;

  final GestureTapDownCallback? onTapDown;

  final GestureTapDownCallback? onSecondaryTapDown;

  final GestureTapUpCallback? onSecondaryTapUp;

  final GestureTapDownCallback? onTertiaryTapDown;

  final GestureTapUpCallback? onTertiaryTapUp;

  final bool readOnly;

  @override
  State<TerminalGestureHandler> createState() => _TerminalGestureHandlerState();
}

class _TerminalGestureHandlerState extends State<TerminalGestureHandler> {
  TerminalViewState get terminalView => widget.terminalView;

  RenderTerminal get renderTerminal => terminalView.renderTerminal;

  DragStartDetails? _lastDragStartDetails;

  LongPressStartDetails? _lastLongPressStartDetails;
  Offset? _reportedPrimaryDown;

  @override
  Widget build(BuildContext context) {
    return TerminalGestureDetector(
      onTapUp: onTapUp,
      onSingleTapUp: widget.onSingleTapUp,
      onTapDown: onTapDown,
      onTapCancel: onTapCancel,
      onSecondaryTapDown: onSecondaryTapDown,
      onSecondaryTapUp: onSecondaryTapUp,
      onTertiaryTapDown: onTertiaryTapDown,
      onTertiaryTapUp: onTertiaryTapUp,
      onLongPressStart: onLongPressStart,
      onLongPressMoveUpdate: onLongPressMoveUpdate,
      // onLongPressUp: onLongPressUp,
      onDragStart: onDragStart,
      onDragUpdate: onDragUpdate,
      onDoubleTapDown: onDoubleTapDown,
      onTripleTapDown: onTripleTapDown,
      child: widget.child,
    );
  }

  bool get _shouldSendTapEvent =>
      !widget.readOnly &&
      widget.terminalController.shouldSendPointerInput(PointerInput.tap);

  bool get _reportsPrimaryButton =>
      _shouldSendTapEvent &&
      !HardwareKeyboard.instance.isShiftPressed &&
      terminalView.widget.terminal.mouseMode != MouseMode.none;

  void _tapDown(
    GestureTapDownCallback? callback,
    TapDownDetails details,
    TerminalMouseButton button,
  ) {
    // Check if the terminal should and can handle the tap down event.
    var handled = false;
    if (_shouldSendTapEvent) {
      handled = renderTerminal.mouseEvent(
        button,
        TerminalMouseButtonState.down,
        details.localPosition,
      );
    }
    // If the event was not handled by the terminal, use the supplied callback.
    if (!handled) {
      callback?.call(details);
    }
  }

  void _tapUp(
    GestureTapUpCallback? callback,
    TapUpDetails details,
    TerminalMouseButton button,
  ) {
    // Check if the terminal should and can handle the tap up event.
    var handled = false;
    if (_shouldSendTapEvent) {
      handled = renderTerminal.mouseEvent(
        button,
        TerminalMouseButtonState.up,
        details.localPosition,
      );
    }
    // If the event was not handled by the terminal, use the supplied callback.
    if (!handled) {
      callback?.call(details);
    }
  }

  void onTapDown(TapDownDetails details) {
    if (_reportsPrimaryButton &&
        renderTerminal.mouseEvent(
          TerminalMouseButton.left,
          TerminalMouseButtonState.down,
          details.localPosition,
        )) {
      _reportedPrimaryDown = details.localPosition;
    }
    widget.onTapDown?.call(details);
  }

  void onTapUp(TapUpDetails details) {
    if (_reportedPrimaryDown == null) {
      widget.onTapUp?.call(details);
    } else {
      _releasePrimary(details.localPosition);
    }
  }

  void onTapCancel() {
    final position = _reportedPrimaryDown;
    if (position != null) _releasePrimary(position);
  }

  void _releasePrimary(Offset position) {
    _reportedPrimaryDown = null;
    renderTerminal.mouseEvent(
      TerminalMouseButton.left,
      TerminalMouseButtonState.up,
      position,
    );
  }

  void onSecondaryTapDown(TapDownDetails details) {
    _tapDown(widget.onSecondaryTapDown, details, TerminalMouseButton.right);
  }

  void onSecondaryTapUp(TapUpDetails details) {
    _tapUp(widget.onSecondaryTapUp, details, TerminalMouseButton.right);
  }

  void onTertiaryTapDown(TapDownDetails details) {
    _tapDown(widget.onTertiaryTapDown, details, TerminalMouseButton.middle);
  }

  void onTertiaryTapUp(TapUpDetails details) {
    _tapUp(widget.onTertiaryTapUp, details, TerminalMouseButton.middle);
  }

  void onDoubleTapDown(TapDownDetails details) {
    if (_reportedPrimaryDown == null) {
      renderTerminal.selectWord(details.localPosition);
    }
  }

  void onTripleTapDown(TapDownDetails details) {
    if (_reportedPrimaryDown == null) {
      renderTerminal.selectLine(details.localPosition);
    }
  }

  void onLongPressStart(LongPressStartDetails details) {
    _lastLongPressStartDetails = details;
    renderTerminal.selectWord(details.localPosition);
  }

  void onLongPressMoveUpdate(LongPressMoveUpdateDetails details) {
    renderTerminal.selectWord(
      _lastLongPressStartDetails!.localPosition,
      details.localPosition,
    );
  }

  // void onLongPressUp() {}

  void onDragStart(DragStartDetails details) {
    _lastDragStartDetails = null;
    if (_reportsPrimaryButton) return;
    _lastDragStartDetails = details;

    details.kind == PointerDeviceKind.mouse
        ? renderTerminal.selectCharacters(details.localPosition)
        : renderTerminal.selectWord(details.localPosition);
  }

  void onDragUpdate(DragUpdateDetails details) {
    final start = _lastDragStartDetails;
    if (start == null) return;
    renderTerminal.selectCharacters(start.localPosition, details.localPosition);
  }
}
