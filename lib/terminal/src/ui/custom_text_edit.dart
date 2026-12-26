import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

class CustomTextEdit extends StatefulWidget {
  const CustomTextEdit({
    super.key,
    required this.child,
    required this.onInsert,
    required this.onDelete,
    required this.onComposing,
    required this.onAction,
    required this.onKeyEvent,
    required this.focusNode,
    this.autofocus = false,
    this.readOnly = false,
    // this.initEditingState = TextEditingValue.empty,
    this.inputType = TextInputType.text,
    this.inputAction = TextInputAction.newline,
    this.keyboardAppearance = Brightness.light,
    this.deleteDetection = false,
  });

  final Widget child;

  final void Function(String) onInsert;

  final void Function() onDelete;

  final void Function(String?) onComposing;

  final void Function(TextInputAction) onAction;

  final KeyEventResult Function(FocusNode, KeyEvent) onKeyEvent;

  final FocusNode focusNode;

  final bool autofocus;

  final bool readOnly;

  final TextInputType inputType;

  final TextInputAction inputAction;

  final Brightness keyboardAppearance;

  final bool deleteDetection;

  @override
  CustomTextEditState createState() => CustomTextEditState();
}

class CustomTextEditState extends State<CustomTextEdit> with TextInputClient {
  TextInputConnection? _connection;

  @override
  void initState() {
    widget.focusNode.addListener(_onFocusChange);
    super.initState();
  }

  @override
  void didUpdateWidget(CustomTextEdit oldWidget) {
    super.didUpdateWidget(oldWidget);

    if (widget.focusNode != oldWidget.focusNode) {
      oldWidget.focusNode.removeListener(_onFocusChange);
      widget.focusNode.addListener(_onFocusChange);
    }

    if (!_shouldCreateInputConnection) {
      _closeInputConnectionIfNeeded();
    } else {
      if (oldWidget.readOnly && widget.focusNode.hasFocus) {
        _openInputConnection();
      }
    }
  }

  @override
  void dispose() {
    _caretTimer?.cancel();
    _caretTimer = null;
    widget.focusNode.removeListener(_onFocusChange);
    _closeInputConnectionIfNeeded(notify: false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Focus(
      focusNode: widget.focusNode,
      autofocus: widget.autofocus,
      onKeyEvent: _onKeyEvent,
      child: widget.child,
    );
  }

  bool get hasInputConnection => _connection != null && _connection!.attached;

  void requestKeyboard() {
    if (widget.focusNode.hasFocus) {
      _openInputConnection();
    } else {
      widget.focusNode.requestFocus();
    }
  }

  void closeKeyboard() {
    if (hasInputConnection) {
      _connection?.close();
    }
  }

  void setEditingState(TextEditingValue value) {
    _currentEditingState = value;
    _connection?.setEditingState(value);
  }

  // 最近一次请求的输入区域、全局变换，以及已经发给当前输入连接的值。
  // 终端每帧都可能调度上报区域，只在变化时发送平台消息；连接建立时补发。
  Size? _editableSize;
  Matrix4? _editableTransform;
  Rect? _caretRect;
  Size? _sentEditableSize;
  Matrix4? _sentEditableTransform;
  Rect? _sentCaretRect;
  Timer? _caretTimer;
  static const _caretThrottle = Duration(milliseconds: 120);

  void setEditableRect(Size size, Matrix4 transform, Rect caretRect) {
    _editableSize = size;
    _editableTransform = transform.clone();
    _caretRect = caretRect;
    _sendEditableRect();
  }

  void _sendEditableRect({bool flushCaret = false}) {
    final size = _editableSize;
    final transform = _editableTransform;
    final caretRect = _caretRect;
    if (!hasInputConnection ||
        size == null ||
        transform == null ||
        caretRect == null) {
      return;
    }

    final geometryChanged =
        size != _sentEditableSize || transform != _sentEditableTransform;
    if (geometryChanged) {
      _sentEditableSize = size;
      _sentEditableTransform = transform.clone();
      _connection?.setEditableSizeAndTransform(size, transform);
    }

    if (caretRect != _sentCaretRect) {
      final immediate =
          flushCaret ||
          geometryChanged ||
          _sentCaretRect == null ||
          !_currentEditingState.composing.isCollapsed;
      if (!immediate) {
        _caretTimer ??= Timer(_caretThrottle, () {
          _caretTimer = null;
          _sendEditableRect(flushCaret: true);
        });
        return;
      }
      _caretTimer?.cancel();
      _caretTimer = null;
      _sentCaretRect = caretRect;
      // Windows 通过 setComposingRect 定位候选框，macOS 使用 setCaretRect。
      _connection?.setComposingRect(caretRect);
      _connection?.setCaretRect(caretRect);
    }
  }

  void _onFocusChange() {
    _openOrCloseInputConnectionIfNeeded();
  }

  KeyEventResult _onKeyEvent(FocusNode focusNode, KeyEvent event) {
    if (_currentEditingState.composing.isCollapsed) {
      return widget.onKeyEvent(focusNode, event);
    }

    return KeyEventResult.skipRemainingHandlers;
  }

  void _openOrCloseInputConnectionIfNeeded() {
    if (widget.focusNode.hasFocus && widget.focusNode.consumeKeyboardToken()) {
      _openInputConnection();
    } else if (!widget.focusNode.hasFocus) {
      _closeInputConnectionIfNeeded();
    }
  }

  bool get _shouldCreateInputConnection => kIsWeb || !widget.readOnly;

  void _openInputConnection() {
    if (!_shouldCreateInputConnection) {
      return;
    }

    if (hasInputConnection) {
      _connection!.show();
    } else {
      final config = TextInputConfiguration(
        viewId: View.of(context).viewId,
        inputType: widget.inputType,
        inputAction: widget.inputAction,
        keyboardAppearance: widget.keyboardAppearance,
        autocorrect: false,
        enableSuggestions: false,
        enableIMEPersonalizedLearning: false,
      );

      _connection = TextInput.attach(this, config);
      _sentEditableSize = null;
      _sentEditableTransform = null;
      _sentCaretRect = null;
      _currentEditingState = _initEditingState;

      _connection!.show();

      _connection!.setEditingState(_initEditingState);
      _sendEditableRect();
    }
  }

  void _closeInputConnectionIfNeeded({bool notify = true}) {
    if (_connection != null && _connection!.attached) {
      _connection!.close();
    }
    _connection = null;
    _sentEditableSize = null;
    _sentEditableTransform = null;
    _sentCaretRect = null;
    _currentEditingState = _initEditingState;
    if (notify && mounted) {
      widget.onComposing(null);
    }
  }

  TextEditingValue get _initEditingState => widget.deleteDetection
      ? const TextEditingValue(
          text: '  ',
          selection: TextSelection.collapsed(offset: 2),
        )
      : const TextEditingValue(
          text: '',
          selection: TextSelection.collapsed(offset: 0),
        );

  late var _currentEditingState = _initEditingState.copyWith();

  @override
  TextEditingValue? get currentTextEditingValue {
    return _currentEditingState;
  }

  @override
  AutofillScope? get currentAutofillScope {
    return null;
  }

  @override
  void updateEditingValue(TextEditingValue value) {
    // Get input after composing is done
    if (!value.composing.isCollapsed) {
      _currentEditingState = value;
      final composingText = value.composing.textInside(value.text);
      widget.onComposing(composingText);
      return;
    }

    widget.onComposing(null);

    if (value.text.length < _initEditingState.text.length) {
      widget.onDelete();
    } else {
      final textDelta = value.text.startsWith(_initEditingState.text)
          ? value.text.substring(_initEditingState.text.length)
          : value.text;
      if (textDelta.isNotEmpty) {
        widget.onInsert(textDelta);
      }
    }

    // 同步复位编辑状态，防止快速输入时连续回调重复提交。
    _currentEditingState = _initEditingState;
    if (value.text != _initEditingState.text ||
        value.composing != TextRange.empty) {
      _connection?.setEditingState(_initEditingState);
    }
  }

  @override
  void performAction(TextInputAction action) {
    // print('performAction $action');
    widget.onAction(action);
  }

  @override
  void updateFloatingCursor(RawFloatingCursorPoint point) {
    // print('updateFloatingCursor $point');
  }

  @override
  void showAutocorrectionPromptRect(int start, int end) {
    // print('showAutocorrectionPromptRect');
  }

  @override
  void connectionClosed() {
    _connection = null;
    _sentEditableSize = null;
    _sentEditableTransform = null;
    _sentCaretRect = null;
    _currentEditingState = _initEditingState;
    if (mounted) {
      widget.onComposing(null);
    }
  }

  @override
  void performPrivateCommand(String action, Map<String, dynamic> data) {
    // print('performPrivateCommand $action');
  }

  @override
  void insertTextPlaceholder(Size size) {
    // print('insertTextPlaceholder');
  }

  @override
  void removeTextPlaceholder() {
    // print('removeTextPlaceholder');
  }

  @override
  void showToolbar() {
    // print('showToolbar');
  }
}
