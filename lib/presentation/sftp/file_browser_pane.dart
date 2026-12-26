import 'dart:async';
import 'dart:collection';
import 'dart:math' show max, min;

import 'package:collection/collection.dart' show lowerBound;
import 'package:file_drop/file_drop.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:path/path.dart' as p;
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../domain/entities/file_entry.dart';
import '../../domain/entities/small_text_file.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_list_row.dart';
import '../components/app_menu.dart';
import '../localization/app_translations.dart';
import '../navigation/app_notice.dart';
import '../settings/shortcut_bindings.dart';
import '../theme/app_theme.dart';
import 'file_path_breadcrumb.dart';

/// 固定表示左、右栏。左栏可以从本机切换到另一台 SSH 服务。
enum FileBrowserSide { local, remote }

enum _FileSortField { name, size, modified }

class _FileToolbarAction {
  const _FileToolbarAction(
    this.id,
    this.label,
    this.icon,
    this.onPressed, {
    this.active = false,
  });

  final String id;
  final String label;
  final AppIcons icon;
  final VoidCallback? onPressed;
  final bool active;
}

typedef FileBrowserEntry = FileEntry;

typedef _FileRow = ({FileEntry entry, String lowerName});

// Ordered half-open ranges. The screen order and the selection are immutable
// for the lifetime of a drag or a transfer, even across directory refreshes.
class _FileSelection extends UnmodifiableListView<FileEntry> {
  _FileSelection(List<_FileRow> rows, this.edges) : super(_files(rows, edges));

  static final empty = _FileSelection(const [], const []);
  final List<int> edges;

  bool containsRow(int row) => lowerBound(edges, row + 1).isOdd;

  static Iterable<FileEntry> _files(List<_FileRow> rows, List<int> edges) {
    if (edges.isEmpty) return const [];
    final first = edges.first;
    if (edges.length == 2) {
      return Iterable.generate(
        edges.last - first,
        (i) => rows[first + i].entry,
      );
    }
    // Map a position in the transfer list to its range without expanding it.
    var count = 0;
    final ends = [
      for (var i = 0; i < edges.length; i += 2)
        count += edges[i + 1] - edges[i],
    ];
    // Transfers normally read in order. Only a random jump needs a search.
    var range = 0;
    var start = 0;
    var end = ends.first;
    var offset = first;
    return Iterable.generate(count, (i) {
      if (i < start || i >= end) {
        range = i == end ? range + 1 : lowerBound(ends, i + 1);
        start = range == 0 ? 0 : ends[range - 1];
        end = ends[range];
        offset = edges[2 * range] - start;
      }
      return rows[offset + i].entry;
    });
  }
}

/// 仅用于本标签页两侧之间的文件拖放，携带拖动开始时的绝对路径。
class FileTransferDrag {
  const FileTransferDrag({
    required this.sessionId,
    this.peerId,
    this.rightId,
    required this.source,
    required this.path,
    required this.name,
    this.selectedFiles,
    this.isDirectory = false,
  });

  final String sessionId;
  final String? peerId;
  final String? rightId;
  final FileBrowserSide source;
  final String path;
  final String name;
  final List<FileBrowserEntry>? selectedFiles;
  final bool isDirectory;

  List<FileBrowserEntry> get files =>
      selectedFiles ??
      [FileBrowserEntry(name: name, path: path, isDir: isDirectory, size: 0)];
}

class FileBrowserPane extends StatefulWidget {
  const FileBrowserPane({
    required this.sessionId,
    this.peerId,
    this.rightId,
    this.serviceName,
    this.transferService,
    this.transferEnabled = true,
    this.endpointSelector,
    this.onPasswordGrant,
    this.passwordGranted = false,
    required this.side,
    required this.cwd,
    required this.entries,
    required this.loading,
    required this.error,
    required this.onNavigate,
    required this.onRefresh,
    required this.onOpen,
    required this.onTransfer,
    required this.onDrop,
    this.onPathSubmitted,
    this.onDismissError,
    this.onUp,
    this.onBrowse,
    this.onAuthorize,
    this.onUpload,
    this.onUploadDirectory,
    this.onMkdir,
    this.onRename,
    this.onDelete,
    this.onEditText,
    this.onEditPermissions,
    this.recentDirectories = const [],
    this.roots = const [],
    this.onMove,
    this.showHidden = false,
    this.onShowHiddenChanged,
    this.active = true,
    this.focusOnActivate = false,
    this.onExternalDrop,
    super.key,
  });

  final String sessionId;
  final String? peerId;
  final String? rightId;
  final String? serviceName;
  final String? transferService;
  final Widget? endpointSelector;
  final VoidCallback? onPasswordGrant;
  final bool passwordGranted;
  final FileBrowserSide side;
  final String cwd;
  final List<FileBrowserEntry> entries;
  final bool loading;
  final String? error;
  final ValueChanged<String> onNavigate;
  final ValueChanged<String>? onPathSubmitted;
  final VoidCallback onRefresh;
  final VoidCallback? onDismissError;
  final ValueChanged<FileBrowserEntry> onOpen;
  final bool transferEnabled;
  final ValueChanged<List<FileBrowserEntry>> onTransfer;
  final void Function(FileTransferDrag data, String directory) onDrop;
  final VoidCallback? onUp;
  final VoidCallback? onBrowse;
  final VoidCallback? onAuthorize;
  final VoidCallback? onUpload;
  final VoidCallback? onUploadDirectory;
  final VoidCallback? onMkdir;
  final ValueChanged<FileBrowserEntry>? onRename;
  final ValueChanged<List<FileBrowserEntry>>? onDelete;
  final ValueChanged<FileBrowserEntry>? onEditText;
  final ValueChanged<FileBrowserEntry>? onEditPermissions;
  final List<String> recentDirectories;
  final List<String> roots;
  final void Function(FileTransferDrag data, String directory)? onMove;
  final bool showHidden;
  final ValueChanged<bool>? onShowHiddenChanged;
  bool get _showAll => onShowHiddenChanged == null || showHidden;
  final bool active;
  final bool focusOnActivate;
  final void Function(List<DropItem> files, String directory)? onExternalDrop;

  @override
  State<FileBrowserPane> createState() => _FileBrowserPaneState();
}

class _FileBrowserPaneState extends State<FileBrowserPane> {
  static const _rowHeight = 34.0;

  final _selection = ValueNotifier(_FileSelection.empty);
  _FileSelection get _selected => _selection.value;
  final _blockSizes = <int, int>{};
  final _focus = FocusNode();
  final _scroll = ScrollController();
  final _pathController = TextEditingController();
  final _pathFocus = FocusNode();
  final _filterController = TextEditingController();
  final _filterFocus = FocusNode();
  List<_FileRow>? _allRows;
  late List<_FileRow> _orderedEntries;
  List<_FileRow> entries = const [];
  _FileSortField _sortField = _FileSortField.name;
  bool _sortAscending = true;
  bool _editingPath = false;
  bool _filtering = false;
  String _filterQuery = '';
  int? _anchor;
  int _focusedIndex = 0;
  int? _collapseSelectionPointer;
  String? _externalHoverPath;
  final _fileListDropKey = GlobalKey();
  (String, FileBrowserSide, bool, bool, bool, String?, String?, String?)?
  _listLayout;
  late Widget _listView;
  int? _selectionPointer;
  Offset? _selectionOrigin;
  Offset? _selectionPosition;
  final _selectionRect = ValueNotifier(Rect.zero);
  _FileSelection _selectionBeforeDrag = _FileSelection.empty;
  int? _selectionAnchorBeforeDrag;
  int _selectionFocusBeforeDrag = 0;
  bool _selectionDragging = false;
  bool _selectionToggle = false;
  bool _selectionAdditive = false;
  Timer? _selectionScrollTimer;

  String get sessionId => widget.sessionId;
  FileBrowserSide get side => widget.side;
  bool get _remote => side == FileBrowserSide.remote || widget.peerId != null;
  String? get _copyLabel => widget.transferService == null
      ? null
      : '传输到 @service'.trParams({'service': widget.transferService!});
  String get cwd => widget.cwd;
  bool get loading => widget.loading;
  String? get error => widget.error;
  VoidCallback get onRefresh => widget.onRefresh;
  ValueChanged<FileBrowserEntry> get onOpen => widget.onOpen;
  ValueChanged<List<FileBrowserEntry>>? get onTransfer =>
      widget.transferEnabled ? widget.onTransfer : null;
  void Function(FileTransferDrag, String) get onDrop => widget.onDrop;
  VoidCallback? get onBrowse => widget.onBrowse;
  VoidCallback? get onAuthorize => widget.onAuthorize;
  VoidCallback? get onUpload => widget.onUpload;
  VoidCallback? get onMkdir => widget.onMkdir;
  ValueChanged<FileBrowserEntry>? get onRename => widget.onRename;
  ValueChanged<List<FileBrowserEntry>>? get onDelete => widget.onDelete;

  bool get _canMkdir =>
      onMkdir != null && cwd.isNotEmpty && !loading && error == null;

  _FileSelection _range(
    int first,
    int end, {
    _FileSelection? base,
    bool toggle = false,
  }) {
    if (first == end) return base ?? _FileSelection.empty;
    final edges = base?.edges;
    if (edges == null || edges.isEmpty) {
      return _FileSelection(entries, [first, end]);
    }
    if (toggle) {
      // XOR flips just the two transitions, including when a gap closes.
      final next = edges.toList();
      for (final edge in [first, end]) {
        final i = lowerBound(next, edge);
        if (i < next.length && next[i] == edge) {
          next.removeAt(i);
        } else {
          next.insert(i, edge);
        }
      }
      return _FileSelection(entries, next);
    }
    final left = lowerBound(edges, first);
    final right = lowerBound(edges, end + 1);
    return _FileSelection(entries, [
      ...edges.take(left),
      if (left.isEven) first,
      if (right.isEven) end,
      ...edges.skip(right),
    ]);
  }

  void _selectRows(_FileSelection selection) {
    if (listEquals(_selected.edges, selection.edges)) return;
    // Only the first selection or clearing it changes toolbar availability.
    if (_selected.isEmpty != selection.isEmpty) {
      setState(() => _selection.value = selection);
    } else {
      _selection.value = selection;
    }
  }

  void _clearSelection() {
    _selection.value = _FileSelection.empty;
    _anchor = null;
  }

  @override
  void initState() {
    super.initState();
    _rebuildOrder();
    _scroll.addListener(_selectionScrolled);
    _focusListWhenActive();
  }

  void _focusListWhenActive() {
    if (!widget.active || !widget.focusOnActivate) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.active) _focus.requestFocus();
    });
  }

  void _rebuildOrder({bool visibilityOnly = false}) {
    if (!visibilityOnly) _allRows = null;
    final showAll = widget._showAll;
    // 默认隐藏时只排序可见文件。完整顺序一旦生成，切换开关只需过滤。
    final all = _allRows;
    if (all == null) {
      _orderedEntries = _sortRows(showAll);
      if (_orderedEntries.length == widget.entries.length) {
        _allRows = _orderedEntries;
      }
    } else {
      _orderedEntries = showAll
          ? all
          : [
              for (final row in all)
                if (row.entry.visible) row,
            ];
    }
    _showEntries(_matches(_orderedEntries), subset: visibilityOnly && !showAll);
  }

  List<_FileRow> _sortRows(bool showAll) {
    final field = _sortField;
    return [
      for (final entry in widget.entries)
        if (showAll || entry.visible)
          (entry: entry, lowerName: entry.lowerName),
    ]..sort((left, right) {
      final a = left.entry;
      final b = right.entry;
      if (a.isDir != b.isDir) return a.isDir ? -1 : 1;
      var result = switch (field) {
        _FileSortField.name => 0,
        _FileSortField.size => a.size.compareTo(b.size),
        _FileSortField.modified =>
          (a.modified?.millisecondsSinceEpoch ?? -1).compareTo(
            b.modified?.millisecondsSinceEpoch ?? -1,
          ),
      };
      if (result == 0) result = left.lowerName.compareTo(right.lowerName);
      if (result == 0) result = a.name.compareTo(b.name);
      return _sortAscending ? result : -result;
    });
  }

  List<_FileRow> _matches(List<_FileRow> source) {
    final query = _filterQuery;
    if (query.isEmpty) return _orderedEntries;
    // 输入共同前缀时，保留原列表，直到遇到第一个被排除的文件。
    List<_FileRow>? matches;
    for (var i = 0; i < source.length; i++) {
      final row = source[i];
      if (row.lowerName.contains(query)) {
        matches?.add(row);
      } else {
        matches ??= source.sublist(0, i);
      }
    }
    return matches ?? source;
  }

  void _showEntries(List<_FileRow> rows, {bool subset = false}) {
    if (_selectionPointer != null) _resetSelectionDrag();
    final previous = entries;
    if (identical(rows, previous)) return;
    entries = rows;
    _listLayout = null;
    _blockSizes.clear();
    if (_anchor case final anchor?) {
      final path = previous[anchor].entry.path;
      final index = rows.indexWhere((row) => row.entry.path == path);
      _anchor = index < 0 ? null : index;
    }
    if (_selected.isEmpty) return;
    if (subset && _selected.length == previous.length) {
      _selection.value = _range(0, rows.length);
      return;
    }
    final paths = {for (final entry in _selected) entry.path};
    final edges = <int>[];
    for (var i = 0; i < rows.length; i++) {
      if (paths.contains(rows[i].entry.path) != edges.length.isOdd) {
        edges.add(i);
      }
    }
    if (edges.length.isOdd) edges.add(rows.length);
    _selection.value = _FileSelection(rows, edges);
  }

  void _openFilter() {
    if (loading) return;
    setState(() => _filtering = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _filtering) _filterFocus.requestFocus();
    });
  }

  void _closeFilter() {
    if (!_filtering && _filterQuery.isEmpty) return;
    setState(() {
      _filtering = false;
      _filterQuery = '';
      _filterController.clear();
      _showEntries(_orderedEntries);
    });
    _focus.requestFocus();
  }

  void _updateFilter(String value) {
    final query = value.trim().toLowerCase();
    if (query == _filterQuery) return;
    final subset = query.contains(_filterQuery);
    _filterQuery = query;
    _focusedIndex = 0;
    final rows = _matches(subset ? entries : _orderedEntries);
    // 空目录仍需切换“无匹配文件”提示。拖选期间需清除选框。
    if (rows.isNotEmpty &&
        identical(rows, entries) &&
        _selectionPointer == null) {
      return;
    }
    setState(() => _showEntries(rows, subset: subset));
  }

  void _copyText(String text) {
    if (text.isEmpty) return;
    unawaited(Clipboard.setData(ClipboardData(text: text)));
    AppNotice.success('已复制'.tr);
  }

  void _toggleSort(_FileSortField field) {
    setState(() {
      if (_sortField == field) {
        _sortAscending = !_sortAscending;
      } else {
        _sortField = field;
        _sortAscending = field == _FileSortField.name;
      }
      _rebuildOrder();
      _focusedIndex = _anchor ?? _focusedIndex;
    });
  }

  void _startPathEdit() {
    if (!widget.active || loading || cwd.isEmpty) return;
    setState(() {
      _editingPath = true;
      _pathController.value = TextEditingValue(
        text: cwd,
        selection: TextSelection(baseOffset: 0, extentOffset: cwd.length),
      );
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.active && _editingPath) _pathFocus.requestFocus();
    });
  }

  void _focusPathEditor() {
    if (!_editingPath) {
      _startPathEdit();
      return;
    }
    _pathController.selection = TextSelection(
      baseOffset: 0,
      extentOffset: _pathController.text.length,
    );
    _pathFocus.requestFocus();
  }

  void _navigateFromPathBar(String path) {
    _focus.requestFocus();
    widget.onNavigate(path);
  }

  void _submitPathEdit() {
    final target = _pathController.text.trim();
    setState(() => _editingPath = false);
    _focus.requestFocus();
    if (target.isEmpty) return;
    if (widget.onPathSubmitted case final submit?) {
      submit(target);
    } else if (target != cwd) {
      widget.onNavigate(target);
    }
  }

  void _cancelPathEdit({bool restoreFocus = true}) {
    if (!_editingPath) return;
    setState(() => _editingPath = false);
    if (restoreFocus && widget.active) _focus.requestFocus();
  }

  void _dismissPathEditor(PointerDownEvent event) {
    final box = context.findRenderObject();
    final clickedHere =
        box is RenderBox &&
        box.hasSize &&
        (Offset.zero & box.size).contains(box.globalToLocal(event.position));
    // If another pane was clicked, leave its pending focus request alone.
    _cancelPathEdit(restoreFocus: clickedHere);
  }

  RenderBox? get _selectionViewport {
    final box = _fileListDropKey.currentContext?.findRenderObject();
    return box is RenderBox && box.hasSize ? box : null;
  }

  void _beginSelection(PointerDownEvent event) {
    if (event.kind != PointerDeviceKind.mouse ||
        event.buttons != kPrimaryMouseButton ||
        !widget.active ||
        loading ||
        error != null ||
        _selectionPointer != null) {
      return;
    }
    final box = _selectionViewport;
    if (box == null) return;
    final local = box.globalToLocal(event.position);
    final offset = _scroll.hasClients ? _scroll.offset : 0.0;
    final inRow =
        local.dx >= AppTheme.fileSelectionGutter &&
        local.dx < box.size.width - AppTheme.fileSelectionGutter &&
        local.dy + offset < entries.length * _rowHeight;
    // 条目上的拖动仍由 Draggable 发起文件传输；空白处才开始框选。
    if (inRow) return;
    // 有滚动条时让出右侧的命中区域，避免拖动滚动条触发框选。
    if (_scroll.hasClients &&
        _scroll.position.maxScrollExtent > 0 &&
        local.dx >= box.size.width - AppTheme.fileSelectionGutter) {
      return;
    }
    _focus.requestFocus();
    final keyboard = HardwareKeyboard.instance;
    setState(() {
      _selectionPointer = event.pointer;
      _selectionOrigin = local + Offset(0, offset);
      _selectionPosition = event.position;
      _selectionBeforeDrag = _selected;
      _selectionAnchorBeforeDrag = _anchor;
      _selectionFocusBeforeDrag = _focusedIndex;
      _selectionToggle = keyboard.isMetaPressed || keyboard.isControlPressed;
      _selectionAdditive = keyboard.isShiftPressed;
      if (!_selectionToggle && !_selectionAdditive) _clearSelection();
    });
  }

  void _moveSelection(PointerMoveEvent event) {
    if (_selectionPointer != event.pointer) return;
    _selectionPosition = event.position;
    _updateSelectionRect();
    _updateSelectionScrolling();
  }

  void _updateSelectionRect() {
    final box = _selectionViewport;
    final origin = _selectionOrigin;
    final position = _selectionPosition;
    if (box == null || origin == null || position == null) return;
    final local = box.globalToLocal(position);
    final offset = _scroll.hasClients ? _scroll.offset : 0.0;
    if (!_selectionDragging &&
        (local + Offset(0, offset) - origin).distance <
            AppTheme.fileSelectionDragThreshold) {
      return;
    }
    _selectionDragging = true;
    final point = Offset(
      local.dx.clamp(0.0, box.size.width),
      local.dy.clamp(0.0, box.size.height) + offset,
    );
    final rect = Rect.fromPoints(origin, point);
    _selectionRect.value = rect.shift(Offset(0, -offset));
    var first = 0;
    var end = 0;
    if (rect.width > 0 &&
        rect.height > 0 &&
        rect.right > AppTheme.fileSelectionGutter &&
        rect.left < box.size.width - AppTheme.fileSelectionGutter) {
      first = (rect.top / _rowHeight).floor().clamp(0, entries.length);
      end = (rect.bottom / _rowHeight).ceil().clamp(0, entries.length);
    }
    _selectRows(
      _range(
        first,
        end,
        base: _selectionToggle || _selectionAdditive
            ? _selectionBeforeDrag
            : null,
        toggle: _selectionToggle,
      ),
    );
  }

  void _selectionScrolled() {
    if (mounted && _selectionDragging) _updateSelectionRect();
  }

  double _selectionScrollDelta() {
    final box = _selectionViewport;
    final position = _selectionPosition;
    if (!_selectionDragging ||
        !_scroll.hasClients ||
        box == null ||
        position == null) {
      return 0;
    }
    final point = box.globalToLocal(position);
    if (point.dx < 0 || point.dx > box.size.width) return 0;
    const edge = AppTheme.fileSelectionEdgeExtent;
    final delta = point.dy < edge
        ? point.dy - edge
        : point.dy > box.size.height - edge
        ? point.dy - (box.size.height - edge)
        : 0.0;
    final scroll = _scroll.position;
    if ((delta < 0 && scroll.pixels <= scroll.minScrollExtent) ||
        (delta > 0 && scroll.pixels >= scroll.maxScrollExtent)) {
      return 0;
    }
    return delta.clamp(-edge, edge);
  }

  void _updateSelectionScrolling() {
    if (_selectionScrollDelta() == 0) {
      _selectionScrollTimer?.cancel();
      _selectionScrollTimer = null;
      return;
    }
    _selectionScrollTimer ??= Timer.periodic(
      AppTheme.fileSelectionScrollInterval,
      (_) {
        final delta = _selectionScrollDelta();
        if (!mounted || delta == 0) {
          _selectionScrollTimer?.cancel();
          _selectionScrollTimer = null;
          return;
        }
        final position = _scroll.position;
        _scroll.jumpTo(
          (position.pixels + delta).clamp(
            position.minScrollExtent,
            position.maxScrollExtent,
          ),
        );
      },
    );
  }

  void _resetSelectionDrag() {
    _selectionScrollTimer?.cancel();
    _selectionScrollTimer = null;
    _selectionPointer = null;
    _selectionOrigin = null;
    _selectionPosition = null;
    _selectionRect.value = Rect.zero;
    _selectionBeforeDrag = _FileSelection.empty;
    _selectionAnchorBeforeDrag = null;
    _selectionDragging = false;
  }

  void _endSelection(PointerUpEvent event) {
    if (_selectionPointer != event.pointer) return;
    setState(() {
      if (_selectionDragging && _selected.isNotEmpty) {
        _focusedIndex = _selected.edges.last - 1;
        _anchor = _selected.edges.first;
      }
      _resetSelectionDrag();
    });
  }

  void _cancelSelection(PointerCancelEvent event) {
    if (_selectionPointer != event.pointer) return;
    setState(() {
      _selection.value = _selectionBeforeDrag;
      _anchor = _selectionAnchorBeforeDrag;
      _focusedIndex = _selectionFocusBeforeDrag;
      _resetSelectionDrag();
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 弹窗会禁用 DropTarget，插件在更新子组件时同步触发 onLeave。
    // 提前清除悬停状态，避免在构建期间再次调用 setState。
    if (_externalHoverPath != null &&
        ModalRoute.isCurrentOf(context) == false) {
      _externalHoverPath = null;
    }
  }

  @override
  void didUpdateWidget(FileBrowserPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.active || oldWidget.sessionId != sessionId) {
      _focusListWhenActive();
    }
    final directoryChanged =
        oldWidget.cwd != cwd || oldWidget.sessionId != sessionId;
    final entriesChanged =
        !identical(oldWidget.entries, widget.entries) &&
        (oldWidget.entries.length != widget.entries.length ||
            oldWidget.entries.indexed.any(
              (item) => !item.$2.sameContents(widget.entries[item.$1]),
            ));
    if (!widget.active ||
        loading ||
        error != null ||
        directoryChanged ||
        entriesChanged) {
      _resetSelectionDrag();
    }
    if (!widget.active || loading || error != null || oldWidget.cwd != cwd) {
      _externalHoverPath = null;
    }
    if (directoryChanged) {
      _editingPath = false;
      _filtering = false;
      _filterQuery = '';
      _filterController.clear();
      _clearSelection();
      _focusedIndex = 0;
      _collapseSelectionPointer = null;
      final directory = cwd;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && cwd == directory && _scroll.hasClients) {
          _scroll.jumpTo(0);
        }
      });
    }
    if (entriesChanged || directoryChanged) {
      _rebuildOrder();
    } else if (oldWidget._showAll != widget._showAll) {
      _rebuildOrder(visibilityOnly: true);
    }
  }

  @override
  void dispose() {
    _resetSelectionDrag();
    _selectionRect.dispose();
    _selection.dispose();
    _pathController.dispose();
    _pathFocus.dispose();
    _filterController.dispose();
    _filterFocus.dispose();
    _focus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _select(int index, {bool? range, bool? additive}) {
    if (loading || index >= entries.length) return;
    _focus.requestFocus();
    final keyboard = HardwareKeyboard.instance;
    final extend = range ?? keyboard.isShiftPressed;
    final toggle =
        additive ?? (keyboard.isMetaPressed || keyboard.isControlPressed);
    final anchor = extend ? _anchor : null;
    final wasEmpty = _selected.isEmpty;
    _focusedIndex = index;
    _selectRows(
      _range(
        min(anchor ?? index, index),
        max(anchor ?? index, index) + 1,
        base: toggle ? _selected : null,
        toggle: toggle && anchor == null,
      ),
    );
    if (anchor == null) _anchor = index;
    // 底栏出现或消失时要等新的可视高度，其他定位和选区同帧更新。
    if (wasEmpty != _selected.isEmpty ||
        !_scroll.hasClients ||
        !_scroll.position.hasContentDimensions) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _revealFocusedRow());
    } else {
      _revealFocusedRow();
    }
  }

  void _revealFocusedRow() {
    if (!mounted || !_scroll.hasClients) return;
    final position = _scroll.position;
    final top = _focusedIndex * _rowHeight;
    final bottom = top + _rowHeight;
    final offset = top < position.pixels
        ? top
        : bottom > position.pixels + position.viewportDimension
        ? bottom - position.viewportDimension
        : position.pixels;
    if (offset != position.pixels) {
      _scroll.jumpTo(offset.clamp(0.0, position.maxScrollExtent));
    }
  }

  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (!widget.active || loading) return KeyEventResult.ignored;
    final bindings = shortcutBindingsOf(context);
    if (cwd.isNotEmpty &&
        bindings.accepts(AppShortcut.filePath, event, repeats: true)) {
      if (event is KeyDownEvent) _focusPathEditor();
      return KeyEventResult.handled;
    }
    if (_editingPath || _pathFocus.hasFocus || _filterFocus.hasFocus) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    final keyboard = HardwareKeyboard.instance;
    final primary = keyboard.isMetaPressed || keyboard.isControlPressed;
    if (event is KeyRepeatEvent &&
        (key == LogicalKeyboardKey.f5 ||
            key == LogicalKeyboardKey.f2 ||
            key == LogicalKeyboardKey.delete ||
            key == LogicalKeyboardKey.enter ||
            key == LogicalKeyboardKey.numpadEnter ||
            (keyboard.isMetaPressed && key == LogicalKeyboardKey.backspace) ||
            (primary && key == LogicalKeyboardKey.keyR))) {
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.f5 ||
        (primary && key == LogicalKeyboardKey.keyR)) {
      onRefresh();
      return KeyEventResult.handled;
    }
    if (bindings.accepts(AppShortcut.fileSearch, event, repeats: true)) {
      if (event is KeyDownEvent) _openFilter();
      return KeyEventResult.handled;
    }
    final isMac = shadcn.Theme.of(context).platform == TargetPlatform.macOS;
    final toggleHidden = isMac
        ? keyboard.isMetaPressed &&
              keyboard.isShiftPressed &&
              key == LogicalKeyboardKey.period
        : keyboard.isControlPressed &&
              !keyboard.isShiftPressed &&
              key == LogicalKeyboardKey.keyH;
    final showHiddenChanged = widget.onShowHiddenChanged;
    if (toggleHidden && showHiddenChanged != null) {
      if (event is KeyDownEvent) showHiddenChanged(!widget.showHidden);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.delete ||
        (keyboard.isMetaPressed && key == LogicalKeyboardKey.backspace)) {
      if (_selected.isNotEmpty && onDelete != null) {
        onDelete!(_selected);
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    final parentShortcut =
        !primary &&
        (key == LogicalKeyboardKey.backspace ||
            (!isMac &&
                keyboard.isAltPressed &&
                !keyboard.isShiftPressed &&
                (key == LogicalKeyboardKey.arrowUp ||
                    key == LogicalKeyboardKey.arrowLeft)));
    final goUp = widget.onUp;
    if (parentShortcut && goUp != null) {
      if (event is KeyDownEvent || key == LogicalKeyboardKey.backspace) goUp();
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.f2 &&
        _selected.length == 1 &&
        onRename != null) {
      onRename!(_selected.single);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.escape && _filtering) {
      _closeFilter();
      return KeyEventResult.handled;
    }
    if (entries.isEmpty) return KeyEventResult.ignored;
    if (primary && key == LogicalKeyboardKey.keyA) {
      _selectRows(_range(0, entries.length));
      _anchor ??= 0;
    } else if (key == LogicalKeyboardKey.escape) {
      setState(() {
        _resetSelectionDrag();
        _clearSelection();
      });
    } else if ((key == LogicalKeyboardKey.enter ||
            key == LogicalKeyboardKey.numpadEnter) &&
        _selected.length == 1) {
      final entry = _selected.single;
      if (entry.isDir) {
        onOpen(entry);
      } else {
        onTransfer?.call([entry]);
      }
    } else if (key == LogicalKeyboardKey.arrowDown ||
        key == LogicalKeyboardKey.arrowUp ||
        key == LogicalKeyboardKey.pageDown ||
        key == LogicalKeyboardKey.pageUp ||
        key == LogicalKeyboardKey.home ||
        key == LogicalKeyboardKey.end) {
      final current = _selected.isEmpty ? 0 : _focusedIndex;
      final pageRows = _scroll.hasClients
          ? (_scroll.position.viewportDimension / _rowHeight).floor().clamp(
              1,
              entries.length,
            )
          : 1;
      final next = switch (key) {
        LogicalKeyboardKey.home => 0,
        LogicalKeyboardKey.end => entries.length - 1,
        LogicalKeyboardKey.arrowDown => _selected.isEmpty ? 0 : current + 1,
        LogicalKeyboardKey.pageDown => current + pageRows,
        LogicalKeyboardKey.pageUp => current - pageRows,
        _ => current - 1,
      };
      _select(next.clamp(0, entries.length - 1), additive: false);
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  KeyEventResult _filterKey(FocusNode node, KeyEvent event) {
    final key = event.logicalKey;
    final escape = key == LogicalKeyboardKey.escape;
    if (!escape &&
        key != LogicalKeyboardKey.enter &&
        key != LogicalKeyboardKey.numpadEnter &&
        key != LogicalKeyboardKey.arrowDown) {
      return KeyEventResult.ignored;
    }
    if (!_filterController.value.composing.isCollapsed) {
      return KeyEventResult.skipRemainingHandlers;
    }
    if (event is KeyDownEvent) {
      if (escape) {
        _closeFilter();
      } else if (_selected.isEmpty && entries.isNotEmpty) {
        _select(0, range: false, additive: false);
      } else {
        _focus.requestFocus();
      }
    }
    return KeyEventResult.handled;
  }

  bool _accepts(FileTransferDrag data) =>
      onTransfer != null &&
      !loading &&
      error == null &&
      cwd.isNotEmpty &&
      data.sessionId == sessionId &&
      data.peerId == widget.peerId &&
      data.rightId == widget.rightId &&
      data.source != side;

  bool _acceptsDirectory(FileTransferDrag data, FileBrowserEntry directory) {
    if (_accepts(data)) return true;
    if (widget.onMove == null ||
        loading ||
        error != null ||
        data.sessionId != sessionId ||
        data.peerId != widget.peerId ||
        data.rightId != widget.rightId ||
        data.source != side) {
      return false;
    }
    final paths = _remote ? p.posix : p.context;
    return data.files.every(
      (entry) =>
          !paths.equals(entry.path, directory.path) &&
          !paths.equals(paths.dirname(entry.path), directory.path) &&
          (!entry.isDir || !paths.isWithin(entry.path, directory.path)),
    );
  }

  String _externalDirectory(Offset position) {
    if (loading || !_scroll.hasClients) return cwd;
    final viewport = _fileListDropKey.currentContext?.findRenderObject();
    if (viewport is! RenderBox || !viewport.attached || !viewport.hasSize) {
      return cwd;
    }
    final local = viewport.globalToLocal(position);
    if (!viewport.paintBounds.contains(local) ||
        local.dx < AppTheme.fileSelectionGutter ||
        local.dx >= viewport.size.width - AppTheme.fileSelectionGutter) {
      return cwd;
    }
    final index = ((local.dy + _scroll.offset) / _rowHeight).floor();
    if (index < 0 || index >= entries.length) return cwd;
    final entry = entries[index].entry;
    return entry.isDir ? entry.path : cwd;
  }

  void _setExternalHover(String? path) {
    if (_externalHoverPath == path) return;
    setState(() => _externalHoverPath = path);
  }

  List<_FileToolbarAction> _toolbarActions() {
    final local = side == FileBrowserSide.local;
    final canTransfer = !loading && error == null;
    return [
      if (widget.onPasswordGrant != null)
        _FileToolbarAction(
          'password-grant',
          widget.passwordGranted
              ? '撤销下一批传输的密码授权'.tr
              : '允许向「@name」传递本服务的登录密码'.trParams({
                  'name': widget.transferService!,
                }),
          widget.passwordGranted ? AppIcons.shieldAlert : AppIcons.shieldKey,
          widget.onPasswordGrant,
          active: widget.passwordGranted,
        ),
      if (widget.onUploadDirectory != null)
        _FileToolbarAction(
          'upload-directory',
          '上传文件夹'.tr,
          AppIcons.folderUp,
          canTransfer ? widget.onUploadDirectory : null,
        ),
      if (onUpload != null)
        _FileToolbarAction(
          'upload-file',
          '上传文件'.tr,
          AppIcons.fileUp,
          canTransfer ? onUpload : null,
        ),
      if (onBrowse != null)
        _FileToolbarAction(
          'browse',
          '选择本地目录'.tr,
          AppIcons.folderOpen,
          onBrowse,
        ),
      if (onMkdir != null)
        _FileToolbarAction(
          'new-folder',
          '新建目录'.tr,
          AppIcons.folderPlus,
          _canMkdir ? onMkdir : null,
        ),
      _FileToolbarAction('refresh', '刷新'.tr, AppIcons.refreshCw, onRefresh),
      if (onTransfer case final transfer?)
        _FileToolbarAction(
          'transfer-selected',
          _copyLabel ?? (local ? '上传所选文件' : '下载所选文件').tr,
          widget.peerId != null
              ? (local ? AppIcons.arrowRight : AppIcons.arrowLeft)
              : (local ? AppIcons.upload : AppIcons.download),
          canTransfer && _selected.isNotEmpty
              ? () => transfer(_selected)
              : null,
        ),
      _FileToolbarAction(
        'filter-toggle',
        '筛选当前目录'.tr,
        AppIcons.search,
        loading ? null : (_filtering ? _closeFilter : _openFilter),
        active: _filtering,
      ),
    ];
  }

  final _toolbarTextWidths =
      <(String, TextStyle, TextScaler, TextDirection), double>{};

  double _toolbarTextWidth(BuildContext context, String text, TextStyle style) {
    final effectiveStyle = DefaultTextStyle.of(context).style.merge(style);
    final scaler = MediaQuery.textScalerOf(context);
    final direction = Directionality.of(context);
    final key = (text, effectiveStyle, scaler, direction);
    final cached = _toolbarTextWidths[key];
    if (cached != null) return cached;
    final painter = TextPainter(
      text: TextSpan(text: text, style: effectiveStyle),
      textDirection: direction,
      textScaler: scaler,
      maxLines: 1,
    )..layout();
    final width = painter.width.ceilToDouble();
    painter.dispose();
    if (_toolbarTextWidths.length >= 64) _toolbarTextWidths.clear();
    return _toolbarTextWidths[key] = width;
  }

  Widget _toolbarRow(BuildContext context) {
    final theme = shadcn.Theme.of(context);
    final colors = theme.colorScheme;
    final iconColor = colors.mutedForeground;
    final disabledIconColor = iconColor.withValues(alpha: 0.55);
    final local = !_remote;
    final title = widget.serviceName ?? (local ? '本地文件' : '远程文件').tr;
    const titleStyle = TextStyle(fontSize: 13, fontWeight: FontWeight.w600);
    final hiddenLabel = '隐藏文件'.tr;
    final hiddenStyle = TextStyle(fontSize: 11, color: colors.mutedForeground);
    final showHiddenChanged = widget.onShowHiddenChanged;
    final actions = _toolbarActions();
    return SizedBox(
      height: AppTheme.fileBrowserToolbarRowHeight,
      child: Padding(
        padding: EdgeInsets.only(
          left: widget.endpointSelector == null
              ? 12
              : 12 - AppTheme.fileEndpointInset,
          right: 12,
        ),
        child: LayoutBuilder(
          builder: (context, constraints) {
            final width = constraints.maxWidth;
            final compact = width < AppTheme.fileToolbarCompactWidth;
            final density = compact
                ? shadcn.ButtonDensity.iconDense
                : shadcn.ButtonDensity.icon;
            final buttonSize = compact
                ? AppTheme.fileToolbarCompactButtonSize
                : AppTheme.fileToolbarButtonSize;
            final switchWidth = 36 * theme.scaling;
            final selectable = widget.endpointSelector != null;
            final showTitleIcon = !selectable && width >= 120;
            final gap = width >= 120 ? 8.0 : 4.0;
            const titleIconSize = 15.0;
            final reservedWidth =
                min(
                  _toolbarTextWidth(context, title, titleStyle) +
                      (selectable ? 48 : 0),
                  selectable ? 164.0 : 140.0,
                ) +
                (selectable &&
                        widget.peerId != null &&
                        side == FileBrowserSide.local &&
                        onTransfer != null
                    ? AppTheme.fileRouteWidth
                    : 0) +
                gap +
                (showTitleIcon ? titleIconSize + gap : 0) +
                (showHiddenChanged != null ? switchWidth + gap : 0);
            final actionWidth = width - reservedWidth;
            final slots = (actionWidth / buttonSize).floor().clamp(
              1,
              actions.length,
            );
            final directCount = slots == actions.length ? slots : slots - 1;
            final overflow = actions.skip(directCount).toList();
            final detailWidth = actionWidth - actions.length * buttonSize;
            final hiddenLabelWidth =
                _toolbarTextWidth(context, hiddenLabel, hiddenStyle) + gap;
            final showHiddenLabel =
                showHiddenChanged != null && detailWidth >= hiddenLabelWidth;
            return Row(
              children: [
                if (showTitleIcon) ...[
                  AppIcon(
                    local ? AppIcons.monitor : AppIcons.server,
                    size: titleIconSize,
                    color: iconColor,
                  ),
                  SizedBox(width: gap),
                ],
                Expanded(
                  child:
                      widget.endpointSelector ??
                      Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: titleStyle,
                      ),
                ),
                SizedBox(width: gap),
                for (final action in actions.take(directCount))
                  SizedBox.square(
                    dimension: buttonSize,
                    child: AppIconButton(
                      key: ValueKey('sftp-${side.name}-${action.id}'),
                      semanticLabel: action.label,
                      tooltip: action.label,
                      density: density,
                      icon: AppIcon(
                        action.icon,
                        size: 16,
                        color: action.onPressed == null
                            ? disabledIconColor
                            : action.id == 'password-grant' && action.active
                            ? colors.destructive
                            : action.active
                            ? colors.foreground
                            : iconColor,
                      ),
                      onPressed: action.onPressed,
                    ),
                  ),
                if (overflow.isNotEmpty)
                  SizedBox.square(
                    dimension: buttonSize,
                    child: AppMenuButton<_FileToolbarAction>(
                      key: ValueKey('sftp-${side.name}-toolbar-overflow'),
                      semanticLabel: '更多文件操作'.tr,
                      tooltip: '更多文件操作'.tr,
                      density: density,
                      icon: AppIcon(
                        AppIcons.ellipsis,
                        size: 16,
                        color: iconColor,
                      ),
                      items: [
                        for (final action in overflow) (action, action.label),
                      ],
                      icons: {
                        for (final action in overflow) action: action.icon,
                      },
                      disabledValues: {
                        for (final action in overflow)
                          if (action.onPressed == null) action,
                      },
                      onSelected: (action) => action.onPressed?.call(),
                    ),
                  ),
                if (showHiddenChanged != null) ...[
                  SizedBox(width: gap),
                  if (showHiddenLabel) ...[
                    Text(hiddenLabel, style: hiddenStyle),
                    SizedBox(width: gap),
                  ],
                  shadcn.Tooltip(
                    tooltip: (context) =>
                        AppTheme.tooltip(context, child: Text('显示隐藏文件'.tr)),
                    child: Semantics(
                      label: '显示隐藏文件'.tr,
                      child: shadcn.Switch(
                        value: widget.showHidden,
                        onChanged: showHiddenChanged,
                      ),
                    ),
                  ),
                ],
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _pathRow() => SizedBox(
    height: AppTheme.fileBrowserToolbarRowHeight,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: _editingPath
          ? TapRegion(
              enabled: widget.active,
              onTapOutside: _dismissPathEditor,
              child: Row(
                children: [
                  Expanded(
                    child: CallbackShortcuts(
                      bindings: {
                        const SingleActivator(LogicalKeyboardKey.escape):
                            _cancelPathEdit,
                      },
                      child: shadcn.TextField(
                        key: ValueKey('sftp-${side.name}-path-input'),
                        controller: _pathController,
                        focusNode: _pathFocus,
                        filled: true,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 5,
                        ),
                        style: const TextStyle(fontSize: 12),
                        // The row dismisses the editor without clearing focus
                        // requested by the pane that received the click.
                        onTapOutside: (_) {},
                        onSubmitted: (_) => _submitPathEdit(),
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  AppIconButton(
                    key: ValueKey('sftp-${side.name}-path-submit'),
                    semanticLabel: '前往路径'.tr,
                    tooltip: '前往路径'.tr,
                    density: shadcn.ButtonDensity.compact,
                    icon: const AppIcon(AppIcons.check, size: 15),
                    onPressed: _submitPathEdit,
                  ),
                  AppIconButton(
                    key: ValueKey('sftp-${side.name}-path-cancel'),
                    semanticLabel: '取消编辑路径'.tr,
                    tooltip: '取消编辑路径'.tr,
                    density: shadcn.ButtonDensity.compact,
                    icon: const AppIcon(AppIcons.x, size: 15),
                    onPressed: _cancelPathEdit,
                  ),
                ],
              ),
            )
          : _pathNavigation(),
    ),
  );

  Widget _pathNavigation() => LayoutBuilder(
    builder: (context, constraints) {
      final showRecentLabel =
          constraints.maxWidth >= AppTheme.filePathRecentLabelMinWidth;
      final muted = shadcn.Theme.of(context).colorScheme.mutedForeground;
      final pathLabel = '输入路径'.tr;
      final labelStyle = TextStyle(fontSize: 11, color: muted);
      return Row(
        spacing: 4,
        children: [
          if (!_remote && widget.roots.length > 1)
            AppMenuButton<String>(
              key: const ValueKey('sftp-local-drive-switcher'),
              items: [for (final root in widget.roots) (root, root)],
              onSelected: _navigateFromPathBar,
              enabled: !loading,
              semanticLabel: '切换磁盘'.tr,
              tooltip: '切换磁盘'.tr,
              density: shadcn.ButtonDensity.compact,
              icon: Row(
                mainAxisSize: MainAxisSize.min,
                spacing: 4,
                children: [
                  Text(
                    p.windows
                        .rootPrefix(cwd)
                        .replaceFirst(RegExp(r'[\\/]$'), ''),
                    style: labelStyle,
                    overflow: TextOverflow.ellipsis,
                  ),
                  AppIcon(AppIcons.chevronDown, size: 12, color: muted),
                ],
              ),
            ),
          Expanded(
            child: FilePathBreadcrumb(
              path: cwd,
              remote: _remote,
              onNavigate: loading ? null : _navigateFromPathBar,
              onTapEmpty: loading || cwd.isEmpty ? null : _startPathEdit,
            ),
          ),
          AppIconButton(
            key: ValueKey('sftp-${side.name}-edit-path'),
            semanticLabel: pathLabel,
            tooltip: pathLabel,
            density: shadcn.ButtonDensity.compact,
            onPressed: loading || cwd.isEmpty ? null : _startPathEdit,
            icon: AppIcon(AppIcons.pencil, size: 14, color: muted),
          ),
          AppMenuButton<String>(
            key: ValueKey('sftp-${side.name}-recent-directories'),
            items: [
              for (final path in widget.recentDirectories)
                if (path != cwd) (path, path),
            ],
            emptyLabel: '暂无最近目录'.tr,
            onSelected: _navigateFromPathBar,
            enabled: !loading && cwd.isNotEmpty,
            semanticLabel: '最近目录'.tr,
            tooltip: '最近目录'.tr,
            density: shadcn.ButtonDensity.compact,
            icon: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 4,
              children: [
                AppIcon(AppIcons.history, size: 14, color: muted),
                if (showRecentLabel) Text('最近目录'.tr, style: labelStyle),
                AppIcon(AppIcons.chevronDown, size: 12, color: muted),
              ],
            ),
          ),
        ],
      );
    },
  );

  // 焦点、标签激活和选框变化不影响行布局。排序或筛选替换数据时由 _showEntries 失效。
  Widget _fileRows(bool showSize, bool showModified) {
    final layout = (
      sessionId,
      side,
      showSize,
      showModified,
      error != null,
      _externalHoverPath,
      widget.peerId,
      widget.rightId,
    );
    if (_listLayout != layout) {
      _listLayout = layout;
      _listView = ListView.builder(
        key: ValueKey('sftp-${side.name}-file-list'),
        controller: _scroll,
        padding: const EdgeInsets.symmetric(
          horizontal: AppTheme.fileSelectionGutter,
        ),
        itemExtent: _rowHeight,
        itemCount: entries.length,
        itemBuilder: (_, index) => _entry(index, showSize, showModified),
      );
    }
    return _listView;
  }

  Widget _fileList() => LayoutBuilder(
    key: _fileListDropKey,
    builder: (context, constraints) {
      final colors = shadcn.Theme.of(context).colorScheme;
      final showSize =
          constraints.maxWidth >= AppTheme.fileSizeColumnMinPaneWidth;
      final showModified =
          constraints.maxWidth >= AppTheme.fileModifiedColumnMinPaneWidth;
      return _FileContextMenu(
        enabled: !loading,
        items: () => appMenuItems<String>(
          [
            ('refresh', '刷新'.tr),
            if (_canMkdir) ('mkdir', '新建目录'.tr),
            if (cwd.isNotEmpty) ('copy-cwd', '复制当前路径'.tr),
          ],
          (value) {
            switch (value) {
              case 'refresh':
                onRefresh();
              case 'mkdir':
                onMkdir?.call();
              case 'copy-cwd':
                _copyText(cwd);
            }
          },
          icons: const {
            'refresh': AppIcons.refreshCw,
            'mkdir': AppIcons.folderPlus,
            'copy-cwd': AppIcons.folderMarker,
          },
        ),
        child: Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: _beginSelection,
          onPointerMove: _moveSelection,
          onPointerUp: _endSelection,
          onPointerCancel: _cancelSelection,
          child: Stack(
            fit: StackFit.expand,
            clipBehavior: Clip.hardEdge,
            children: [
              if (loading)
                const Center(
                  child: SizedBox(
                    width: 20,
                    height: 20,
                    child: shadcn.CircularProgressIndicator(strokeWidth: 2),
                  ),
                )
              else if (entries.isEmpty)
                Center(
                  child: Text(
                    (_filterQuery.isNotEmpty ? '无匹配文件' : '空目录').tr,
                    style: TextStyle(
                      fontSize: 12,
                      color: colors.mutedForeground,
                    ),
                  ),
                )
              else
                _fileRows(showSize, showModified),
              if (_selectionPointer != null)
                ValueListenableBuilder(
                  valueListenable: _selectionRect,
                  builder: (_, selection, child) {
                    final rect = selection.intersect(
                      Offset.zero & constraints.biggest,
                    );
                    if (rect.isEmpty) return const SizedBox.shrink();
                    return Positioned.fromRect(rect: rect, child: child!);
                  },
                  child: IgnorePointer(
                    child: DecoratedBox(
                      key: ValueKey('sftp-${side.name}-selection-box'),
                      decoration: BoxDecoration(
                        color: colors.primary.withValues(alpha: 0.12),
                        border: Border.all(
                          color: colors.primary.withValues(alpha: 0.8),
                        ),
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      );
    },
  );

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final browser = Focus(
      focusNode: _focus,
      onFocusChange: (focused) {
        if (!focused && _selectionPointer != null) {
          setState(_resetSelectionDrag);
        }
      },
      onKeyEvent: _onKeyEvent,
      child: DragTarget<FileTransferDrag>(
        onWillAcceptWithDetails: (details) => _accepts(details.data),
        onAcceptWithDetails: (details) => onDrop(details.data, cwd),
        builder: (context, candidates, rejected) => Container(
          key: ValueKey('sftp-${side.name}-pane'),
          decoration: BoxDecoration(
            color: candidates.isEmpty && _externalHoverPath != cwd
                ? AppTheme.surface(context)
                : colors.primary.withValues(alpha: 0.08),
            border: Border.all(
              color: candidates.isEmpty && _externalHoverPath != cwd
                  ? shadcn.Colors.transparent
                  : colors.primary,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _toolbarRow(context),
              _pathRow(),
              const shadcn.Divider(),
              if (_filtering)
                Container(
                  padding: const EdgeInsets.fromLTRB(12, 6, 8, 6),
                  decoration: BoxDecoration(
                    border: Border(
                      bottom: BorderSide(color: AppTheme.border(context)),
                    ),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Focus(
                          canRequestFocus: false,
                          onKeyEvent: _filterKey,
                          child: shadcn.TextField(
                            key: ValueKey('sftp-${side.name}-filter'),
                            controller: _filterController,
                            focusNode: _filterFocus,
                            filled: true,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 4,
                            ),
                            style: const TextStyle(fontSize: 12),
                            placeholder: Text(
                              '筛选当前目录文件…'.tr,
                              style: const TextStyle(fontSize: 12),
                            ),
                            features: const [
                              shadcn.InputFeature.leading(
                                AppIcon(AppIcons.search, size: 13),
                              ),
                            ],
                            onChanged: _updateFilter,
                          ),
                        ),
                      ),
                      const SizedBox(width: 4),
                      AppIconButton(
                        key: ValueKey('sftp-${side.name}-filter-clear'),
                        semanticLabel: '关闭筛选'.tr,
                        tooltip: '关闭筛选'.tr,
                        density: shadcn.ButtonDensity.compact,
                        icon: const AppIcon(AppIcons.x, size: 14),
                        onPressed: _closeFilter,
                      ),
                    ],
                  ),
                ),
              SizedBox(
                height: 26,
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final showSize =
                        constraints.maxWidth >=
                        AppTheme.fileSizeColumnMinPaneWidth;
                    final showModified =
                        constraints.maxWidth >=
                        AppTheme.fileModifiedColumnMinPaneWidth;
                    return Padding(
                      padding: const EdgeInsets.only(left: 35, right: 12),
                      child: DefaultTextStyle.merge(
                        style: TextStyle(
                          fontSize: 11,
                          color: colors.mutedForeground,
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: _sortHeader(
                                context,
                                _FileSortField.name,
                                '名称'.tr,
                                tooltip: '按名称排序'.tr,
                              ),
                            ),
                            if (showSize)
                              SizedBox(
                                width: AppTheme.fileSizeColumnWidth,
                                child: _sortHeader(
                                  context,
                                  _FileSortField.size,
                                  '大小'.tr,
                                  tooltip: '按大小排序'.tr,
                                  alignRight: true,
                                ),
                              ),
                            if (showModified) ...[
                              const SizedBox(width: 12),
                              SizedBox(
                                width: AppTheme.fileModifiedColumnWidth,
                                child: _sortHeader(
                                  context,
                                  _FileSortField.modified,
                                  '更新时间'.tr,
                                  tooltip: '按更新时间排序'.tr,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    );
                  },
                ),
              ),
              if (error != null)
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          AppTranslations.error(error!),
                          style: TextStyle(
                            fontSize: 12,
                            color: colors.destructive,
                          ),
                        ),
                      ),
                      if (onAuthorize != null) ...[
                        const SizedBox(width: 8),
                        shadcn.OutlineButton(
                          onPressed: onAuthorize,
                          child: Text('授权访问'.tr),
                        ),
                      ],
                      const SizedBox(width: 4),
                      AppIconButton(
                        key: ValueKey('sftp-${side.name}-error-retry'),
                        semanticLabel: '重试'.tr,
                        tooltip: '重试'.tr,
                        onPressed: loading ? null : onRefresh,
                        icon: AppIcon(
                          AppIcons.rotateCw,
                          size: 14,
                          color: colors.mutedForeground,
                        ),
                      ),
                      if (widget.onDismissError != null)
                        AppIconButton(
                          key: ValueKey('sftp-${side.name}-error-dismiss'),
                          semanticLabel: '关闭提示'.tr,
                          tooltip: '关闭提示'.tr,
                          onPressed: widget.onDismissError,
                          icon: AppIcon(
                            AppIcons.x,
                            size: 14,
                            color: colors.mutedForeground,
                          ),
                        ),
                    ],
                  ),
                ),
              Expanded(
                child: ValueListenableBuilder(
                  valueListenable: _selection,
                  child: _fileList(),
                  builder: (context, selected, list) => Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(child: list!),
                      if (selected.isNotEmpty && !loading && error == null)
                        _selectionBar(context),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
    final pane = Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (event) {
        if (widget.active &&
            event.buttons == kPrimaryButton &&
            !_focus.hasFocus) {
          _focus.requestFocus();
        }
      },
      child: browser,
    );
    if (side != FileBrowserSide.remote || widget.onExternalDrop == null) {
      return pane;
    }
    // 仅允许当前标签中未被弹窗遮挡的远程目录接收系统拖放。
    final enabled =
        widget.active &&
        !loading &&
        error == null &&
        cwd.isNotEmpty &&
        (ModalRoute.isCurrentOf(context) ?? true);
    return DropTarget(
      enabled: enabled,
      acceptedKinds: const {DropItemKind.file, DropItemKind.directory},
      onEnter: (details) =>
          _setExternalHover(_externalDirectory(details.globalPosition)),
      onMove: (details) =>
          _setExternalHover(_externalDirectory(details.globalPosition)),
      onLeave: () => _setExternalHover(null),
      onDrop: (details) => widget.onExternalDrop!(
        details.items,
        _externalDirectory(details.globalPosition),
      ),
      child: pane,
    );
  }

  Widget _sortHeader(
    BuildContext context,
    _FileSortField field,
    String label, {
    required String tooltip,
    bool alignRight = false,
  }) {
    final active = _sortField == field;
    final colors = shadcn.Theme.of(context).colorScheme;
    final labelColor = active ? colors.foreground : colors.mutedForeground;
    return shadcn.Tooltip(
      tooltip: (context) => AppTheme.tooltip(context, child: Text(tooltip)),
      child: Semantics(
        button: true,
        label: tooltip,
        child: MouseRegion(
          cursor: SystemMouseCursors.click,
          child: GestureDetector(
            key: ValueKey('sftp-${side.name}-sort-${field.name}'),
            behavior: HitTestBehavior.opaque,
            onTap: loading ? null : () => _toggleSort(field),
            child: Row(
              mainAxisAlignment: alignRight
                  ? MainAxisAlignment.end
                  : MainAxisAlignment.start,
              children: [
                Flexible(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                      color: labelColor,
                    ),
                  ),
                ),
                if (active) ...[
                  const SizedBox(width: 2),
                  AppIcon(
                    _sortAscending ? AppIcons.chevronUp : AppIcons.chevronDown,
                    size: 12,
                    color: labelColor,
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  int _fileBytes(int first, int end) {
    var bytes = 0;
    for (var i = first; i < end; i++) {
      final entry = entries[i].entry;
      if (!entry.isDir) bytes += entry.size;
    }
    return bytes;
  }

  // Only cache complete blocks touched by the selection. A small selection at
  // the end of a large directory never needs to visit the preceding files.
  int _selectionSize() {
    const block = 256;
    var totalSize = 0;
    final edges = _selected.edges;
    for (var i = 0; i < edges.length; i += 2) {
      var first = edges[i];
      final end = edges[i + 1];
      while (first < end) {
        final next = min(first + block - first % block, end);
        totalSize += next - first == block
            ? (_blockSizes[first] ??= _fileBytes(first, next))
            : _fileBytes(first, next);
        first = next;
      }
    }
    return totalSize;
  }

  Widget _selectionBar(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    // Directories always precede files, for every sort order.
    final hasFile = !_selected.last.isDir;
    final summary = '已选 @count 项'.trParams({'count': '${_selected.length}'});
    return Container(
      key: ValueKey('sftp-${side.name}-selection-bar'),
      height: 30,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: AppTheme.sidebar(context),
        border: Border(top: BorderSide(color: AppTheme.border(context))),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              hasFile
                  ? '$summary · ${formatFileSize(_selectionSize())}'
                  : summary,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11, color: colors.mutedForeground),
            ),
          ),
          AppIconButton(
            key: ValueKey('sftp-${side.name}-selection-clear'),
            semanticLabel: '取消选择'.tr,
            tooltip: '取消选择'.tr,
            density: shadcn.ButtonDensity.compact,
            icon: const AppIcon(AppIcons.x, size: 14),
            onPressed: () => setState(_clearSelection),
          ),
        ],
      ),
    );
  }

  List<shadcn.MenuItem> _entryMenu(
    FileBrowserEntry entry,
    List<FileBrowserEntry> targets,
  ) {
    final multi = targets.length > 1;
    final actions = [
      if (entry.isDir && !multi) ('open', '打开'.tr),
      if (!multi &&
          !entry.isDir &&
          !entry.isSymlink &&
          entry.size <= smallTextFileByteLimit &&
          widget.onEditText != null)
        ('edit-text', '查看／编辑文本'.tr),
      if (!multi &&
          !entry.isSymlink &&
          entry.permissions != null &&
          widget.onEditPermissions != null)
        ('permissions', '权限设置…'.tr),
      if (onTransfer != null)
        (
          side == FileBrowserSide.local ? 'upload' : 'download',
          _copyLabel ?? (side == FileBrowserSide.local ? '上传' : '下载').tr,
        ),
      if (!multi && onRename != null) ('rename', '重命名'.tr),
      ('copy-path', '复制路径'.tr),
      if (!multi) ('copy-name', '复制名称'.tr),
      if (onDelete != null) ('delete', '删除'.tr),
    ];
    void action(String value) {
      switch (value) {
        case 'open':
          onOpen(entry);
        case 'edit-text':
          widget.onEditText?.call(entry);
        case 'permissions':
          widget.onEditPermissions?.call(entry);
        case 'upload':
        case 'download':
          onTransfer?.call(targets);
        case 'rename':
          onRename?.call(entry);
        case 'copy-path':
          _copyText(targets.map((item) => item.path).join('\n'));
        case 'copy-name':
          _copyText(entry.name);
        case 'delete':
          onDelete?.call(targets);
      }
    }

    return appMenuItems(
      actions,
      action,
      icons: const {
        'edit-text': AppIcons.fileText,
        'permissions': AppIcons.shieldCheck,
        'copy-path': AppIcons.link,
        'copy-name': AppIcons.letterCase,
      },
    );
  }

  Widget _entryContent(
    BuildContext context,
    int index,
    FileBrowserEntry entry,
    bool selected,
    bool showSize,
    bool showModified,
  ) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final selectedForeground = AppTheme.fileSelectionForeground(context);
    final row = Listener(
      onPointerDown: (event) {
        if (event.buttons == kPrimaryMouseButton) {
          final keyboard = HardwareKeyboard.instance;
          if (selected &&
              !keyboard.isControlPressed &&
              !keyboard.isMetaPressed &&
              !keyboard.isShiftPressed) {
            // 已选中的整组保留到拖拽开始；普通点击在松开时收为单项。
            _collapseSelectionPointer = event.pointer;
            _focus.requestFocus();
          } else {
            _collapseSelectionPointer = null;
            _select(index);
          }
        } else if (event.buttons == kSecondaryMouseButton && !selected) {
          _select(index, range: false, additive: false);
        }
      },
      onPointerUp: (event) {
        if (_collapseSelectionPointer == event.pointer) {
          _collapseSelectionPointer = null;
          if (index < entries.length &&
              entries[index].entry.path == entry.path) {
            _select(index, range: false, additive: false);
          }
        }
      },
      onPointerCancel: (event) {
        if (_collapseSelectionPointer == event.pointer) {
          _collapseSelectionPointer = null;
        }
      },
      child: _FileContextMenu(
        items: () => _entryMenu(entry, selected ? _selected : [entry]),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          // 消费单击，避免列表空白区的手势在双击判定后清空选择。
          onTap: () {},
          onDoubleTap: () {
            final keyboard = HardwareKeyboard.instance;
            if (keyboard.isControlPressed ||
                keyboard.isMetaPressed ||
                keyboard.isShiftPressed) {
              return;
            } else if (entry.isDir) {
              onOpen(entry);
            } else {
              onTransfer?.call([entry]);
            }
          },
          child: AppSurfaceAction(
            key: ValueKey('sftp-${side.name}-row-${entry.path}'),
            selected: selected,
            selectedColor: AppTheme.fileSelectionBackground(context),
            disableTransition: true,
            child: SizedBox(
              height: _rowHeight,
              child: Row(
                children: [
                  const SizedBox(width: 12 - AppTheme.fileSelectionGutter),
                  AppIcon(
                    entry.isDir ? AppIcons.folder : AppIcons.file,
                    size: 15,
                    color: selected
                        ? selectedForeground
                        : entry.isDir
                        ? colors.primary
                        : colors.mutedForeground,
                  ),
                  if (entry.isSymlink)
                    shadcn.Tooltip(
                      tooltip: (context) => AppTheme.tooltip(
                        context,
                        child: Text(
                          entry.symlinkTarget == null
                              ? '软链接'.tr
                              : '软链接 → @path'.trParams({
                                  'path': entry.symlinkTarget!,
                                }),
                        ),
                      ),
                      child: const Padding(
                        padding: EdgeInsets.only(left: 3),
                        child: AppIcon(AppIcons.link, size: 12),
                      ),
                    ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      entry.name,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 13,
                        color: selected
                            ? selectedForeground
                            : colors.foreground,
                      ),
                    ),
                  ),
                  if (showSize)
                    SizedBox(
                      width: AppTheme.fileSizeColumnWidth,
                      child: Text(
                        entry.isDir ? '—' : formatFileSize(entry.size),
                        textAlign: TextAlign.right,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          color: selected
                              ? selectedForeground
                              : colors.mutedForeground,
                        ),
                      ),
                    ),
                  if (showModified) ...[
                    const SizedBox(width: 12),
                    SizedBox(
                      width: AppTheme.fileModifiedColumnWidth,
                      child: Text(
                        formatFileModified(entry.modified),
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 11,
                          color: selected
                              ? selectedForeground
                              : colors.mutedForeground,
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(width: 12 - AppTheme.fileSelectionGutter),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    return entry.isDir
        ? DragTarget<FileTransferDrag>(
            onWillAcceptWithDetails: (details) =>
                _acceptsDirectory(details.data, entry),
            onAcceptWithDetails: (details) {
              if (details.data.source == side) {
                widget.onMove?.call(details.data, entry.path);
              } else {
                onDrop(details.data, entry.path);
              }
            },
            builder: (context, candidates, rejected) => ColoredBox(
              color: candidates.isEmpty && _externalHoverPath != entry.path
                  ? shadcn.Colors.transparent
                  : colors.primary.withValues(alpha: 0.16),
              child: row,
            ),
          )
        : row;
  }

  Widget _entry(int index, bool showSize, bool showModified) {
    final entry = entries[index].entry;
    Widget content(bool selected) => Builder(
      builder: (context) => _entryContent(
        context,
        index,
        entry,
        selected,
        showSize,
        showModified,
      ),
    );
    Widget draggable(Widget draggableRow, List<FileBrowserEntry> targets) =>
        Draggable<FileTransferDrag>(
          key: ValueKey('sftp-${side.name}-${entry.path}'),
          maxSimultaneousDrags: loading || error != null ? 0 : 1,
          onDragStarted: () => _collapseSelectionPointer = null,
          data: FileTransferDrag(
            sessionId: sessionId,
            peerId: widget.peerId,
            rightId: widget.rightId,
            source: side,
            path: entry.path,
            name: entry.name,
            isDirectory: entry.isDir,
            selectedFiles: targets,
          ),
          dragAnchorStrategy: pointerDragAnchorStrategy,
          feedback: Builder(
            builder: (_) => shadcn.Card(
              child: SizedBox(
                width: 200,
                child: Text(
                  targets.length > 1
                      ? '已选择 @count 个文件'.trParams({
                          'count': '${targets.length}',
                        })
                      : entry.name,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
          ),
          childWhenDragging: Opacity(opacity: 0.4, child: draggableRow),
          child: draggableRow,
        );
    // 未选中行可整体复用。选中行只更新拖动时携带的快照，菜单在打开时取选区。
    late final normal = draggable(content(false), [entry]);
    late final highlighted = content(true);
    return ValueListenableBuilder(
      valueListenable: _selection,
      builder: (_, selection, _) => selection.containsRow(index)
          ? draggable(highlighted, selection)
          : normal,
    );
  }
}

/// Wait for the gesture to resolve so a row and its surrounding list cannot
/// both open a menu when the secondary button is held down.
class _FileContextMenu extends StatelessWidget {
  const _FileContextMenu({
    required this.items,
    required this.child,
    this.enabled = true,
  });

  final List<shadcn.MenuItem> Function() items;
  final Widget child;
  final bool enabled;

  void _show(BuildContext context, Offset position) {
    final menu = items();
    shadcn.showDropdown<void>(
      context: context,
      position: position + const Offset(8, 0),
      alignment: Alignment.topLeft,
      anchorAlignment: Alignment.topRight,
      offset: Offset.zero,
      follow: false,
      dismissBackdropFocus: false,
      builder: (_) => shadcn.DropdownMenu(children: menu),
    );
  }

  @override
  Widget build(BuildContext context) {
    final longPressEnabled = switch (shadcn.Theme.of(context).platform) {
      TargetPlatform.iOS ||
      TargetPlatform.android ||
      TargetPlatform.fuchsia => enabled,
      _ => false,
    };
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onSecondaryTapUp: enabled
          ? (details) => _show(context, details.globalPosition)
          : null,
      onLongPressStart: longPressEnabled
          ? (details) => _show(context, details.globalPosition)
          : null,
      child: child,
    );
  }
}

String formatFileSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
  }
  return '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
}

String formatFileModified(DateTime? modified) {
  if (modified == null) return '—';
  final local = modified.toLocal();
  String pad(int value) => value.toString().padLeft(2, '0');
  return '${local.year.toString().padLeft(4, '0')}-${pad(local.month)}-${pad(local.day)} '
      '${pad(local.hour)}:${pad(local.minute)}:${pad(local.second)}';
}
