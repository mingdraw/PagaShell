import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

class TerminalGestureDetector extends StatefulWidget {
  const TerminalGestureDetector({
    super.key,
    this.child,
    this.onSingleTapUp,
    this.onTapUp,
    this.onTapDown,
    this.onTapCancel,
    this.onSecondaryTapDown,
    this.onSecondaryTapUp,
    this.onTertiaryTapDown,
    this.onTertiaryTapUp,
    this.onLongPressStart,
    this.onLongPressMoveUpdate,
    this.onLongPressUp,
    this.onDragStart,
    this.onDragUpdate,
    this.onDoubleTapDown,
    this.onTripleTapDown,
  });

  final Widget? child;

  final GestureTapUpCallback? onTapUp;

  final GestureTapUpCallback? onSingleTapUp;

  final GestureTapDownCallback? onTapDown;

  final GestureTapCancelCallback? onTapCancel;

  final GestureTapDownCallback? onSecondaryTapDown;

  final GestureTapUpCallback? onSecondaryTapUp;

  final GestureTapDownCallback? onDoubleTapDown;

  final GestureTapDownCallback? onTripleTapDown;

  final GestureTapDownCallback? onTertiaryTapDown;

  final GestureTapUpCallback? onTertiaryTapUp;

  final GestureLongPressStartCallback? onLongPressStart;

  final GestureLongPressMoveUpdateCallback? onLongPressMoveUpdate;

  final GestureLongPressUpCallback? onLongPressUp;

  final GestureDragStartCallback? onDragStart;

  final GestureDragUpdateCallback? onDragUpdate;

  @override
  State<TerminalGestureDetector> createState() =>
      _TerminalGestureDetectorState();
}

class _TerminalGestureDetectorState extends State<TerminalGestureDetector> {
  Timer? _tapTimer;
  Offset? _firstTapOffset;
  int _tapCount = 0;

  // The down handler is force-run on success of a single tap and optimistically
  // run before a long press success.
  void _handleTapDown(TapDownDetails details) {
    widget.onTapDown?.call(details);

    final first = _firstTapOffset;
    if (first == null ||
        (details.globalPosition - first).distance > kDoubleTapSlop) {
      _resetTaps();
      _firstTapOffset = details.globalPosition;
      _tapCount = 1;
      return;
    }
    _tapTimer?.cancel();
    _tapCount++;
    if (_tapCount == 2) widget.onDoubleTapDown?.call(details);
    if (_tapCount == 3) widget.onTripleTapDown?.call(details);
  }

  void _handleTapUp(TapUpDetails details) {
    widget.onTapUp?.call(details);
    if (_tapCount == 1) widget.onSingleTapUp?.call(details);
    if (_tapCount == 3) {
      _resetTaps();
    } else {
      _tapTimer = Timer(kDoubleTapTimeout, _resetTaps);
    }
  }

  void _handleTapCancel() {
    _resetTaps();
    widget.onTapCancel?.call();
  }

  void _resetTaps() {
    _tapTimer?.cancel();
    _tapTimer = null;
    _firstTapOffset = null;
    _tapCount = 0;
  }

  @override
  void dispose() {
    _resetTaps();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final gestures = <Type, GestureRecognizerFactory>{};

    gestures[TapGestureRecognizer] =
        GestureRecognizerFactoryWithHandlers<TapGestureRecognizer>(
          () => TapGestureRecognizer(debugOwner: this),
          (TapGestureRecognizer instance) {
            instance
              ..onTapDown = _handleTapDown
              ..onTapUp = _handleTapUp
              ..onTapCancel = _handleTapCancel
              ..onSecondaryTapDown = widget.onSecondaryTapDown
              ..onSecondaryTapUp = widget.onSecondaryTapUp
              ..onTertiaryTapDown = widget.onTertiaryTapDown
              ..onTertiaryTapUp = widget.onTertiaryTapUp;
          },
        );

    gestures[LongPressGestureRecognizer] =
        GestureRecognizerFactoryWithHandlers<LongPressGestureRecognizer>(
          () => LongPressGestureRecognizer(
            debugOwner: this,
            supportedDevices: {
              PointerDeviceKind.touch,
              // PointerDeviceKind.mouse, // for debugging purposes only
            },
          ),
          (LongPressGestureRecognizer instance) {
            instance
              ..onLongPressStart = widget.onLongPressStart
              ..onLongPressMoveUpdate = widget.onLongPressMoveUpdate
              ..onLongPressUp = widget.onLongPressUp;
          },
        );

    gestures[PanGestureRecognizer] =
        GestureRecognizerFactoryWithHandlers<PanGestureRecognizer>(
          () => PanGestureRecognizer(
            debugOwner: this,
            supportedDevices: <PointerDeviceKind>{PointerDeviceKind.mouse},
          ),
          (PanGestureRecognizer instance) {
            instance
              ..dragStartBehavior = DragStartBehavior.down
              ..onStart = widget.onDragStart
              ..onUpdate = widget.onDragUpdate;
          },
        );

    return RawGestureDetector(
      gestures: gestures,
      excludeFromSemantics: true,
      child: widget.child,
    );
  }
}
