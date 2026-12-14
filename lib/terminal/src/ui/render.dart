import 'dart:async';
import 'dart:math' show max;
import 'dart:ui';

import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:pagashell/terminal/src/core/buffer/cell_offset.dart';
import 'package:pagashell/terminal/src/core/buffer/line.dart';
import 'package:pagashell/terminal/src/core/buffer/range.dart';
import 'package:pagashell/terminal/src/core/mouse/button.dart';
import 'package:pagashell/terminal/src/core/mouse/button_state.dart';
import 'package:pagashell/terminal/src/terminal.dart';
import 'package:pagashell/terminal/src/ui/controller.dart';
import 'package:pagashell/terminal/src/ui/cursor_type.dart';
import 'package:pagashell/terminal/src/ui/painter.dart';
import 'package:pagashell/terminal/src/ui/selection_mode.dart';
import 'package:pagashell/terminal/src/ui/terminal_size.dart';
import 'package:pagashell/terminal/src/ui/terminal_text_style.dart';
import 'package:pagashell/terminal/src/ui/terminal_theme.dart';

typedef EditableRectCallback = void Function(
  Size size,
  Matrix4 transform,
  Rect caretRect,
);

class RenderTerminal extends RenderBox with RelayoutWhenSystemFontsChangeMixin {
  RenderTerminal({
    required this._terminal,
    required this._controller,
    required this._offset,
    required this._padding,
    required this._autoResize,
    this._resizeSuspended = false,
    required TerminalStyle textStyle,
    required TextScaler textScaler,
    double devicePixelRatio = 1.0,
    required TerminalTheme theme,
    required this._focusNode,
    required this._cursorType,
    required this._alwaysShowCursor,
    this._onEditableRect,
    this._composingText,
  }) : _painter = TerminalPainter(
         theme: theme,
         textStyle: textStyle,
         textScaler: textScaler,
         devicePixelRatio: devicePixelRatio,
       );

  Terminal _terminal;
  set terminal(Terminal terminal) {
    if (_terminal == terminal) return;
    if (attached) _terminal.removeListener(_onTerminalChange);
    _terminal = terminal;
    _paintedScreen = null;
    if (attached) _terminal.addListener(_onTerminalChange);
    // 新终端尚未收到过尺寸，跳过节流立即同步。
    _hasResized = false;
    _resizeTerminalIfNeeded();
    markNeedsLayout();
  }

  TerminalController _controller;
  set controller(TerminalController controller) {
    if (_controller == controller) return;
    if (attached) _controller.removeListener(_onControllerUpdate);
    _controller = controller;
    if (attached) _controller.addListener(_onControllerUpdate);
    markNeedsLayout();
  }

  ViewportOffset _offset;
  set offset(ViewportOffset value) {
    if (value == _offset) return;
    if (attached) _offset.removeListener(_onScroll);
    _offset = value;
    if (attached) _offset.addListener(_onScroll);
    markNeedsLayout();
  }

  EdgeInsets _padding;
  set padding(EdgeInsets value) {
    if (value == _padding) return;
    _padding = value;
    markNeedsLayout();
  }

  bool _autoResize;
  set autoResize(bool value) {
    if (value == _autoResize) return;
    _autoResize = value;
    markNeedsLayout();
  }

  /// 后台标签（[TickerMode] 关闭）暂缓向 PTY 同步尺寸，回到前台时补发。
  ///
  /// 宽度变化会让 Rust 内核重排并重传整份回滚；侧边栏动画、拖拽调宽时
  /// 所有常驻终端每帧都会重新布局，逐帧同步的代价随标签数线性增长。
  bool _resizeSuspended;
  set resizeSuspended(bool value) {
    if (value == _resizeSuspended) return;
    _resizeSuspended = value;
    if (!value) {
      if (_resizePending) markNeedsLayout();
      _onTerminalChange();
    }
  }

  /// 两次向 PTY 同步尺寸的最小间隔；首次立即同步，间隔内的变化合并为一次。
  static const resizeInterval = Duration(milliseconds: 150);
  Timer? _resizeCooldown;
  bool _resizePending = false;
  bool _hasResized = false;

  set textStyle(TerminalStyle value) {
    if (value == _painter.textStyle) return;
    _painter.textStyle = value;
    markNeedsLayout();
  }

  set textScaler(TextScaler value) {
    if (value == _painter.textScaler) return;
    _painter.textScaler = value;
    markNeedsLayout();
  }

  set devicePixelRatio(double value) {
    if (value == _painter.devicePixelRatio) return;
    _painter.devicePixelRatio = value;
    markNeedsLayout();
  }

  set theme(TerminalTheme value) {
    if (value == _painter.theme) return;
    _painter.theme = value;
    markNeedsPaint();
  }

  FocusNode _focusNode;
  set focusNode(FocusNode value) {
    if (value == _focusNode) return;
    if (attached) _focusNode.removeListener(_onFocusChange);
    _focusNode = value;
    if (attached) _focusNode.addListener(_onFocusChange);
    markNeedsPaint();
  }

  TerminalCursorType _cursorType;
  set cursorType(TerminalCursorType value) {
    if (value == _cursorType) return;
    _cursorType = value;
    markNeedsPaint();
  }

  bool _alwaysShowCursor;
  set alwaysShowCursor(bool value) {
    if (value == _alwaysShowCursor) return;
    _alwaysShowCursor = value;
    markNeedsPaint();
  }

  EditableRectCallback? _onEditableRect;
  set onEditableRect(EditableRectCallback? value) {
    if (value == _onEditableRect) return;
    _onEditableRect = value;
    markNeedsLayout();
  }

  String? _composingText;
  set composingText(String? value) {
    if (value == _composingText) return;
    _composingText = value;
    markNeedsPaint();
  }

  TerminalSize? _viewportSize;

  final TerminalPainter _painter;

  /// 按行录制的绘制结果，只保留上一次绘制时可见的行。行内容
  /// （[BufferLine.version]）或绘制配置（[TerminalPainter.generation]）
  /// 未变时直接重放，滚动、光标移动和局部输出不再逐格重绘整个视口。
  Map<BufferLine, _LinePicture> _linePictures = Map.identity();
  Map<BufferLine, _LinePicture> _nextLinePictures = Map.identity();
  int _linePicturesGeneration = 0;

  /// 当前缓存的行数，供测试观察。
  @visibleForTesting
  int get cachedLinePictureCount => _linePictures.length;

  /// 累计录制的行数，供测试确认未变化的行被复用。
  @visibleForTesting
  int linePictureRecordCount = 0;

  Picture _linePicture(BufferLine line, Map<BufferLine, _LinePicture> next) {
    final cached = _linePictures.remove(line);
    if (cached != null && cached.version == line.version) {
      next[line] = cached;
      return cached.picture;
    }
    cached?.picture.dispose();
    final recorder = PictureRecorder();
    _painter.paintLine(Canvas(recorder), Offset.zero, line);
    final picture = recorder.endRecording();
    linePictureRecordCount++;
    next[line] = _LinePicture(line.version, picture);
    return picture;
  }

  void _disposeLinePictures() {
    for (final entry in _linePictures.values) {
      entry.picture.dispose();
    }
    _linePictures.clear();
  }

  @override
  void dispose() {
    _resizeCooldown?.cancel();
    _disposeLinePictures();
    _painter.dispose();
    super.dispose();
  }

  var _stickToBottom = true;
  static const scrollBottomTolerance = 1.0;

  void _onScroll() {
    final maxExtent = switch (_offset) {
      final ScrollPosition position when position.hasContentDimensions =>
        position.maxScrollExtent,
      _ => _maxScrollExtent,
    };
    _stickToBottom = maxExtent - _scrollOffset <= scrollBottomTolerance;
    markNeedsPaint();
    _scheduleEditableRect();
  }

  void _onFocusChange() {
    markNeedsPaint();
  }

  /// 行数和已应用的原生网格高度决定滚动范围；仅内容变化时只需重绘。
  int _layoutLineCount = -1;
  int _layoutViewHeight = -1;

  // 比较实际绘制过的屏幕。后台收到更新时，不能提前把它当成已绘制。
  Record? _paintedScreen;
  Record get _screen {
    final buffer = _terminal.buffer;
    return (
      buffer.textRevision,
      buffer.cursorX,
      buffer.cursorY,
      _terminal.cursorVisibleMode,
    );
  }

  void _onTerminalChange() {
    // 后台标签仍接收所有帧，重新显示时一次性同步滚动范围和绘制。
    if (_resizeSuspended && layer?.attached != true) return;
    if (_terminal.buffer.lines.length != _layoutLineCount ||
        _terminal.viewHeight != _layoutViewHeight) {
      markNeedsLayout();
    } else if (_paintedScreen != _screen) {
      markNeedsPaint();
    }
    _scheduleEditableRect();
  }

  // 选区与高亮只影响绘制。
  void _onControllerUpdate() {
    markNeedsPaint();
  }

  @override
  final isRepaintBoundary = true;

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _offset.addListener(_onScroll);
    _terminal.addListener(_onTerminalChange);
    _controller.addListener(_onControllerUpdate);
    _focusNode.addListener(_onFocusChange);
    if (_resizePending) _resizeTerminalIfNeeded();
  }

  @override
  void detach() {
    super.detach();
    _offset.removeListener(_onScroll);
    _terminal.removeListener(_onTerminalChange);
    _controller.removeListener(_onControllerUpdate);
    _focusNode.removeListener(_onFocusChange);
    // 未发出的尺寸保留在 _resizePending，重新挂载（如全屏切换）时补发。
    _resizeCooldown?.cancel();
    _resizeCooldown = null;
  }

  @override
  bool hitTestSelf(Offset position) {
    return true;
  }

  @override
  void systemFontsDidChange() {
    _painter.clearFontCache();
    super.systemFontsDidChange();
  }

  @override
  void performLayout() {
    size = constraints.biggest;
    _layoutLineCount = _terminal.buffer.lines.length;
    _layoutViewHeight = _terminal.viewHeight;

    _updateViewportSize();

    _updateScrollOffset();
    _scheduleEditableRect();
  }

  /// The distance from the top of the terminal to the top of the viewport.
  double get _scrollOffset => _offset.pixels;

  /// The height of a terminal line in pixels. This includes the line spacing.
  /// Height of the entire terminal is expected to be a multiple of this value.
  double get lineHeight => _painter.cellSize.height;

  /// Get the top-left corner of the cell at [cellOffset] in pixels.
  Offset getOffset(CellOffset cellOffset) {
    final row = cellOffset.y;
    final col = cellOffset.x;
    final x = col * _painter.cellSize.width;
    final y = row * _painter.cellSize.height;
    return Offset(x + _padding.left, y + _padding.top - _scrollOffset);
  }

  /// Get the [CellOffset] of the cell that [offset] is in.
  CellOffset getCellOffset(Offset offset) {
    final lineCount = _terminal.buffer.lines.length;
    if (lineCount == 0) return const CellOffset(0, 0);
    final x = offset.dx - _padding.left;
    final y = offset.dy - _padding.top + _scrollOffset;
    final row = y ~/ _painter.cellSize.height;
    final col = x ~/ _painter.cellSize.width;
    return CellOffset(
      col.clamp(0, _terminal.viewWidth - 1),
      row.clamp(0, lineCount - 1),
    );
  }

  /// Selects entire words in the terminal that contains [from] and [to].
  void selectWord(Offset from, [Offset? to]) {
    final fromOffset = getCellOffset(from);
    final fromBoundary = _terminal.buffer.getWordBoundary(fromOffset);
    if (fromBoundary == null) return;
    if (to == null) {
      _controller.setSelection(
        _terminal.buffer.createAnchorFromOffset(fromBoundary.begin),
        _terminal.buffer.createAnchorFromOffset(fromBoundary.end),
        mode: SelectionMode.line,
      );
    } else {
      final toOffset = getCellOffset(to);
      final toBoundary = _terminal.buffer.getWordBoundary(toOffset);
      if (toBoundary == null) return;
      final range = fromBoundary.merge(toBoundary);
      _controller.setSelection(
        _terminal.buffer.createAnchorFromOffset(range.begin),
        _terminal.buffer.createAnchorFromOffset(range.end),
        mode: SelectionMode.line,
      );
    }
  }

  void selectLine(Offset position) {
    final lines = _terminal.buffer.lines;
    if (lines.length == 0) return;
    final line = lines[getCellOffset(position).y];
    _controller.setSelection(
      line.createAnchor(0),
      line.createAnchor(line.length),
      mode: SelectionMode.line,
    );
  }

  /// Selects characters in the terminal that starts from [from] to [to]. At
  /// least one cell is selected even if [from] and [to] are same.
  void selectCharacters(Offset from, [Offset? to]) {
    if (_terminal.buffer.lines.length == 0) return;
    final fromPosition = getCellOffset(from);
    if (to == null) {
      _controller.setSelection(
        _terminal.buffer.createAnchorFromOffset(fromPosition),
        _terminal.buffer.createAnchorFromOffset(fromPosition),
      );
    } else {
      final toPosition = getCellOffset(to);
      final reverse = _controller.selectionMode == SelectionMode.block
          ? toPosition.x < fromPosition.x
          : toPosition.isBefore(fromPosition);
      _controller.setSelection(
        _terminal.buffer.createAnchorFromOffset(
          reverse ? fromPosition.trailingEdge : fromPosition,
        ),
        _terminal.buffer.createAnchorFromOffset(
          reverse ? toPosition : toPosition.trailingEdge,
        ),
      );
    }
  }

  /// Send a mouse event at [offset] with [button] being currently in [buttonState].
  bool mouseEvent(
    TerminalMouseButton button,
    TerminalMouseButtonState buttonState,
    Offset offset,
  ) {
    final position = getCellOffset(offset);
    return _terminal.mouseInput(button, buttonState, position);
  }

  bool _editableRectScheduled = false;

  /// 输入法区域在帧结束后计算：此时布局已更新，同一帧内多次终端更新
  /// 只换算一次坐标；与上次相同的区域由 CustomTextEdit 去重。
  void _scheduleEditableRect() {
    if (_editableRectScheduled || _onEditableRect == null) return;
    _editableRectScheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _editableRectScheduled = false;
      if (attached && hasSize) _notifyEditableRect();
    });
  }

  void _notifyEditableRect() {
    final localCaretRect = cursorOffset & _painter.cellSize;
    _onEditableRect?.call(size, getTransformTo(null), localCaretRect);
  }

  /// Update the viewport size in cells based on the current widget size in
  /// pixels.
  void _updateViewportSize() {
    if (size <= _painter.cellSize) {
      return;
    }

    final viewportSize = TerminalSize(
      size.width ~/ _painter.cellSize.width,
      _viewportHeight ~/ _painter.cellSize.height,
    );

    if (_viewportSize != viewportSize) {
      _viewportSize = viewportSize;
      _resizeTerminalIfNeeded();
    } else if (_resizePending && !_resizeSuspended && _resizeCooldown == null) {
      _resizeTerminalIfNeeded();
    }
  }

  /// Notify the underlying terminal that the viewport size has changed.
  void _resizeTerminalIfNeeded() {
    if (!_autoResize || _viewportSize == null) return;
    if (_hasResized &&
        (_resizeSuspended || _resizeCooldown != null || !attached)) {
      _resizePending = true;
      return;
    }
    _applyResize();
  }

  void _applyResize() {
    final viewportSize = _viewportSize;
    if (viewportSize == null) return;
    _resizePending = false;
    _hasResized = true;
    _terminal.resize(
      viewportSize.width,
      viewportSize.height,
      _painter.cellSize.width.round(),
      _painter.cellSize.height.round(),
    );
    _resizeCooldown?.cancel();
    _resizeCooldown = Timer(resizeInterval, _onResizeCooldown);
  }

  void _onResizeCooldown() {
    _resizeCooldown = null;
    if (_resizePending && !_resizeSuspended && attached && _autoResize) {
      _applyResize();
    }
  }

  /// Update the scroll offset based on the current terminal state. This should
  /// be called in [performLayout] after the viewport size has been updated.
  void _updateScrollOffset() {
    _offset.applyViewportDimension(_viewportHeight);
    final maxScrollExtent = _maxScrollExtent;
    // 先校正贴底，再提交滚动范围，否则尺寸变化时旧位置可能越界，
    // ScrollPosition 会启动回弹；其后续帧又会覆盖这里的贴底位置。
    for (var attempt = 0; attempt < 10; attempt++) {
      if (_stickToBottom) {
        final correction = maxScrollExtent - _scrollOffset;
        if (correction != 0) _offset.correctBy(correction);
      }
      if (_offset.applyContentDimensions(0, maxScrollExtent)) {
        if (_offset case final ScrollPosition position) {
          _controller.onScrollLayout?.call(position);
        }
        return;
      }
      // 滚动范围收缩时 physics 可能校正历史浏览位置，需按新位置重试。
    }
    assert(false, 'Terminal scroll dimensions did not settle.');
  }

  bool get _isComposingText {
    return _composingText != null && _composingText!.isNotEmpty;
  }

  bool get _shouldShowCursor {
    return _terminal.cursorVisibleMode || _alwaysShowCursor || _isComposingText;
  }

  double get _viewportHeight {
    return size.height - _padding.vertical;
  }

  double get _maxScrollExtent {
    // PTY 尺寸只容纳完整行，贴底也须使用相同的行数。按物理高度相减
    // 会把不足一行的余量变成滚动偏移，拖动分屏时首行因而被裁掉一截。
    // 余量留在末行下方；回看历史时仍保留原有的像素滚动位置。
    final visibleRows = max(_viewportHeight ~/ lineHeight, 1);
    // 缩小视口后，旧帧仍可能包含原网格底部的空行。等待原生尺寸帧
    // 应用后再增加回滚范围，避免先把欢迎信息和提示符滚出视口。
    final layoutRows = _autoResize
        ? max(visibleRows, _terminal.viewHeight)
        : visibleRows;
    return max(_terminal.buffer.lines.length - layoutRows, 0) * lineHeight;
  }

  double get _lineOffset {
    return -_scrollOffset + _padding.top;
  }

  /// The offset of the cursor from the top left corner of this render object.
  Offset get cursorOffset {
    return Offset(
      _terminal.buffer.cursorX * _painter.cellSize.width,
      _terminal.buffer.absoluteCursorY * _painter.cellSize.height + _lineOffset,
    );
  }

  Size get cellSize {
    return _painter.cellSize;
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    _paintedScreen = _screen;
    _paint(context, offset);
    context.setWillChangeHint();
  }

  void _paint(PaintingContext context, Offset offset) {
    final canvas = context.canvas;

    final lines = _terminal.buffer.lines;
    final charHeight = _painter.cellSize.height;
    if (lines.length == 0 || charHeight <= 0) {
      _disposeLinePictures();
      return;
    }

    final firstLineOffset = _scrollOffset - _padding.top;
    final lastLineOffset = _scrollOffset + size.height + _padding.bottom;

    final firstLine = firstLineOffset ~/ charHeight;
    final lastLine = lastLineOffset ~/ charHeight;

    final effectFirstLine = firstLine.clamp(0, lines.length - 1);
    final effectLastLine = lastLine.clamp(0, lines.length - 1);

    if (_linePicturesGeneration != _painter.generation) {
      _disposeLinePictures();
      _linePicturesGeneration = _painter.generation;
    }
    var baseX = offset.dx;
    var baseY = offset.dy;
    final translation = MatrixUtils.getAsTranslation(getTransformTo(null));
    if (translation != null) {
      baseX += _painter.snapToPhysicalPixel(translation.dx) - translation.dx;
      baseY += _painter.snapToPhysicalPixel(translation.dy) - translation.dy;
    } else {
      baseX = _painter.snapToPhysicalPixel(baseX);
      baseY = _painter.snapToPhysicalPixel(baseY);
    }

    final visible = _nextLinePictures;
    for (var i = effectFirstLine; i <= effectLastLine; i++) {
      final line = lines[i];
      if (line.storedColumns == 0) continue;
      final picture = _linePicture(line, visible);
      final y = _painter.snapToPhysicalPixel(i * charHeight + _lineOffset);
      canvas
        ..save()
        ..translate(baseX, baseY + y)
        ..drawPicture(picture)
        ..restore();
    }
    // 移出视口或已淘汰的行立即释放。
    _disposeLinePictures();
    _nextLinePictures = _linePictures;
    _linePictures = visible;

    if (_terminal.buffer.absoluteCursorY >= effectFirstLine &&
        _terminal.buffer.absoluteCursorY <= effectLastLine) {
      canvas
        ..save()
        ..translate(baseX, baseY);
      if (_isComposingText) {
        _paintComposingText(canvas, cursorOffset);
      }

      if (_shouldShowCursor) {
        _painter.paintCursor(
          canvas,
          cursorOffset,
          cursorType: _cursorType,
          hasFocus: _focusNode.hasFocus,
        );
      }
      canvas.restore();
    }

    for (final highlight in _controller.highlights) {
      highlight.range?.visitRows(effectFirstLine, effectLastLine, (
        row,
        start,
        end,
      ) {
        _paintCells(
          canvas,
          row,
          start ?? 0,
          end ?? _terminal.viewWidth,
          highlight.color,
          underline: highlight.underline,
        );
      });
    }

    for (var row = effectFirstLine; row <= effectLastLine; row++) {
      final line = lines[row];
      for (final highlight in _controller.searchHighlightsFor(line)) {
        if (highlight.version != line.version || !highlight.match.attached) {
          continue;
        }
        final selected = _controller.isSelectedSearchMatch(highlight.index);
        final color = _controller.searchHighlightColor(highlight.index);
        final start = highlight.start ?? 0;
        final end = highlight.end ?? line.length;
        _paintCells(
          canvas,
          row,
          start,
          end,
          selected ? color.withValues(alpha: .18) : color,
        );
        if (selected) {
          _paintCells(canvas, row, start, end, color, underline: true);
        }
      }
    }

    final selection = _controller.selection;
    if (selection != null && !selection.isCollapsed) {
      canvas
        ..save()
        ..translate(baseX, baseY);
      _paintSelection(canvas, selection, effectFirstLine, effectLastLine);
      canvas.restore();
    }
  }

  /// Paints the text that is currently being composed in IME to [canvas] at
  /// [offset]. [offset] is usually the cursor position.
  void _paintComposingText(Canvas canvas, Offset offset) {
    final composingText = _composingText;
    if (composingText == null) {
      return;
    }

    final style = _painter.textStyle.toTextStyle(
      color: _painter.resolveForegroundColor(_terminal.cursor.foreground),
      backgroundColor: _painter.theme.background,
      underline: true,
    );

    final builder = ParagraphBuilder(_painter.paragraphStyle);
    builder.addPlaceholder(
      offset.dx,
      _painter.cellSize.height,
      PlaceholderAlignment.middle,
    );
    builder.pushStyle(style.getTextStyle(textScaler: _painter.textScaler));
    builder.addText(composingText);

    final paragraph = builder.build();
    paragraph.layout(ParagraphConstraints(width: size.width));

    canvas.drawParagraph(paragraph, Offset(0, offset.dy));
    paragraph.dispose();
  }

  void _paintSelection(
    Canvas canvas,
    BufferRange selection,
    int firstLine,
    int lastLine,
  ) {
    final fill = _painter.theme.selectionOverlay;
    final cellWidth = _painter.cellSize.width;
    selection.visitRows(firstLine, lastLine, (row, from, to) {
      final start = from ?? 0;
      final end = to ?? _terminal.viewWidth;
      if (start >= end) return;
      final y = _painter.snapToPhysicalPixel(row * lineHeight + _lineOffset);
      _painter.paintHighlight(
        canvas,
        Offset(start * cellWidth, y),
        end - start,
        fill,
      );
    });
  }

  void _paintCells(
    Canvas canvas,
    int row,
    int start,
    int end,
    Color color, {
    bool underline = false,
  }) {
    if (start >= end) return;
    final startOffset = Offset(
      start * _painter.cellSize.width,
      row * _painter.cellSize.height + _lineOffset,
    );

    if (underline) {
      canvas.drawRect(
        Rect.fromLTWH(
          startOffset.dx,
          startOffset.dy + _painter.cellSize.height - 2,
          (end - start) * _painter.cellSize.width,
          1,
        ),
        Paint()..color = color,
      );
    } else {
      _painter.paintHighlight(canvas, startOffset, end - start, color);
    }
  }
}

class _LinePicture {
  const _LinePicture(this.version, this.picture);

  final int version;
  final Picture picture;
}
