import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/rendering.dart' show ScrollDirection, ViewportOffset;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/session/session.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_selectable_region.dart';
import '../components/export_file.dart';
import '../localization/app_translations.dart';
import '../navigation/app_notice.dart';
import '../shell/workspace_visibility.dart';
import '../theme/app_theme.dart';
import 'terminal_search_field.dart';

class const DockerLogsPanel({
  required final Session session,
  required final bool active,
  required final Stream<String>? output,
  required final void Function(Stream<String>, Object?) onEnded,
  final VoidCallback? onReconnect,
  final Future<bool> Function(Uint8List, String) saveFile = saveExportFile,
  super.key,
}) extends StatefulWidget {
  @override
  State<DockerLogsPanel> createState() => _DockerLogsPanelState();
}

class _DockerLogsPanelState extends State<DockerLogsPanel>
    with WorkspaceVisibilityObserver<DockerLogsPanel> {
  static const _gutterWidth = 48.0;
  final _scroll = ScrollController();
  final _horizontal = ScrollController();
  final _filter = TextEditingController();
  var _buffer = _LogBuffer();
  StreamSubscription<String>? _subscription;
  Timer? _update;
  bool _following = true;
  bool _wrap = true;

  bool get _liveVisible => widget.active && workspaceVisible;
  ListQueue<_LogLine> get _visible => _buffer.visible.lines;
  String get _visibleText => _visible.map((line) => line.text).join('\n');
  String get _shortId {
    final id = widget.session.dockerTarget!.id;
    return id.substring(0, math.min(id.length, 12));
  }

  @override
  void initState() {
    super.initState();
    _filter.addListener(_filterChanged);
    _subscribe();
  }

  @override
  void onWorkspaceVisibilityChanged() {
    if (_liveVisible) {
      if (_buffer.dirty) _flush();
    } else {
      _update?.cancel();
      _update = null;
    }
  }

  @override
  void didUpdateWidget(covariant DockerLogsPanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.output, widget.output)) _subscribe();
    if (widget.active != oldWidget.active) {
      if (widget.active && !_buffer.dirty) _scrollAfterLayout();
      onWorkspaceVisibilityChanged();
    }
  }

  void _subscribe() {
    unawaited(_subscription?.cancel());
    _subscription = null;
    final output = widget.output;
    if (output == null) return;
    _update?.cancel();
    _update = null;
    _resetBuffer();
    final ansi = _LogAnsiFilter();
    _following = true;
    void finish([Object? error]) {
      if (!mounted || !identical(widget.output, output)) return;
      _flush();
      widget.onEnded(output, error);
    }

    _subscription = output.listen(
      (chunk) {
        if (!mounted || !identical(widget.output, output)) return;
        final text = ansi.sanitize(chunk);
        if (text.isEmpty) return;
        _buffer.add(text);
        if (_following && _liveVisible) {
          _update ??= Timer(const Duration(milliseconds: 100), _flush);
        }
      },
      onError: (Object error) => finish(error),
      onDone: finish,
      cancelOnError: true,
    );
  }

  void _resetBuffer() {
    _buffer = _LogBuffer()..filter(_filter.text);
  }

  void _filterChanged() {
    if (!_buffer.filter(_filter.text)) return;
    setState(() {});
    _scrollAfterLayout(toEnd: _following);
  }

  void _flush() {
    _update?.cancel();
    _update = null;
    if (!mounted || !_following || !_liveVisible || !_buffer.dirty) return;
    // 工具栏的行数、导出开关和丢弃提示必须与正文在同一批次更新。
    setState(_buffer.publish);
    _scrollAfterLayout();
  }

  void _scrollAfterLayout({bool toEnd = true}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          !widget.active ||
          (toEnd && !_following) ||
          !_scroll.hasClients) {
        return;
      }
      final position = _scroll.position;
      if (position.hasContentDimensions) {
        _scroll.jumpTo(
          toEnd ? position.maxScrollExtent : position.minScrollExtent,
        );
      }
    });
  }

  void _pauseFollow() {
    if (_following) setState(() => _following = false);
  }

  void _followTail() {
    setState(() {
      _following = true;
      _buffer.publish();
    });
    _scrollAfterLayout();
  }

  Future<void> _copyLogs() async {
    try {
      await Clipboard.setData(ClipboardData(text: _visibleText));
      if (mounted) AppNotice.success('已复制');
    } on Object {
      if (mounted) AppNotice.error('无法复制日志');
    }
  }

  Future<void> _exportLogs() async {
    final bytes = utf8.encode(_visibleText);
    try {
      if (await widget.saveFile(bytes, 'docker-$_shortId.log') && mounted) {
        AppNotice.success('日志已导出');
      }
    } on Object {
      if (mounted) AppNotice.error('无法导出日志');
    }
  }

  @override
  void dispose() {
    _update?.cancel();
    unawaited(_subscription?.cancel());
    _scroll.dispose();
    _horizontal.dispose();
    _filter.dispose();
    super.dispose();
  }

  Widget _output(shadcn.ColorScheme colors, TextStyle style) => RepaintBoundary(
    child: ColoredBox(
      key: const ValueKey('docker-live-log-output'),
      color: colors.card,
      child: _visible.isEmpty
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: Text(
                  (widget.session.phase.isBusy
                          ? '正在打开容器日志…'
                          : _buffer.filtered
                          ? '没有匹配的日志'
                          : '暂无日志输出')
                      .tr,
                  style: TextStyle(color: colors.mutedForeground),
                ),
              ),
            )
          : NotificationListener<UserScrollNotification>(
              onNotification: (event) {
                if (event.depth == 0 &&
                    event.direction == ScrollDirection.forward) {
                  _pauseFollow();
                }
                return false;
              },
              child: Listener(
                onPointerDown: (_) => _pauseFollow(),
                child: AppSelectableRegion(
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      final longest = _wrap ? 0 : _buffer.visible.longest;
                      return SingleChildScrollView(
                        controller: _horizontal,
                        scrollDirection: Axis.horizontal,
                        child: SizedBox(
                          width: math.max(
                            constraints.maxWidth,
                            longest * style.fontSize! + _gutterWidth + 16,
                          ),
                          child: _LogList(
                            controller: _scroll,
                            itemCount: _visible.length,
                            itemBuilder: (context, index) {
                              final line = _visible.elementAt(index);
                              return Padding(
                                padding: const EdgeInsets.only(right: 12),
                                child: Row(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    SizedBox(
                                      width: _gutterWidth,
                                      child: SelectionContainer.disabled(
                                        child: Padding(
                                          padding: const EdgeInsets.only(
                                            right: 12,
                                          ),
                                          child: Text(
                                            '${line.id + 1}',
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                            textAlign: TextAlign.end,
                                            style: style.copyWith(
                                              color: colors.mutedForeground,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                    Expanded(
                                      child: Text(
                                        line.text.isEmpty ? ' ' : line.text,
                                        key: ValueKey(line.id),
                                        softWrap: _wrap,
                                        style: style,
                                      ),
                                    ),
                                  ],
                                ),
                              );
                            },
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final theme = shadcn.Theme.of(context);
    final colors = theme.colorScheme;
    final style = theme.typography.mono.copyWith(
      fontSize: 13,
      height: 1.55,
      color: colors.foreground,
    );
    return ColoredBox(
      color: colors.background,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 10,
          children: [
            _toolbar(context),
            if (widget.session.error case final error?)
              Text(
                AppTranslations.error(error),
                style: TextStyle(color: colors.destructive),
              )
            else if (_buffer.discarded)
              Text(
                '仅显示最近的日志内容'.tr,
                style: TextStyle(fontSize: 12, color: colors.mutedForeground),
              ),
            Expanded(
              child: Container(
                clipBehavior: Clip.antiAlias,
                decoration: BoxDecoration(
                  borderRadius: theme.borderRadiusMd,
                  border: Border.all(color: AppTheme.border(context)),
                ),
                child: _output(colors, style),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _toolbar(BuildContext context) {
    final theme = shadcn.Theme.of(context);
    final colors = theme.colorScheme;
    final followLabel = (_following ? '暂停跟随' : '继续跟随').tr;
    final session = widget.session;
    final target = session.dockerTarget!;
    final status = switch (session.phase) {
      SessionPhase.ready => _following ? '实时跟踪中' : '已暂停跟随',
      SessionPhase.closed => '日志流已结束',
      SessionPhase.failed => '已断开',
      _ => '正在打开容器日志…',
    };
    final statusColor = switch (session.phase) {
      SessionPhase.ready when _following => StatusColors.ready,
      SessionPhase.failed => colors.destructive,
      _ => colors.mutedForeground,
    };
    final heading = Row(
      spacing: 8,
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            color: colors.accent,
            borderRadius: theme.borderRadiusMd,
          ),
          child: SizedBox.square(
            dimension: 34,
            child: Center(
              child: AppIcon(
                AppIcons.fileText,
                size: 17,
                color: colors.foreground,
              ),
            ),
          ),
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                target.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                  fontWeight: FontWeight.w600,
                  fontSize: 17,
                ),
              ),
              Text(
                '${session.host.name} · $_shortId',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, color: colors.mutedForeground),
              ),
            ],
          ),
        ),
        Flexible(
          child: shadcn.OutlineBadge(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 6,
              children: [
                SizedBox.square(
                  dimension: 7,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: statusColor,
                    ),
                  ),
                ),
                Flexible(
                  child: Text(
                    status.tr,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
    final search = Row(
      spacing: 8,
      children: [
        Expanded(
          child: TerminalSearchField(
            fieldKey: const ValueKey('docker-log-filter'),
            clearKey: const ValueKey('docker-log-clear-filter'),
            controller: _filter,
            semanticLabel: '筛选日志'.tr,
            hintText: '筛选日志'.tr,
          ),
        ),
        Flexible(
          child: Text(
            '匹配 @matched / 共 @total 行'.trParams({
              'matched': '${_visible.length}',
              'total': '${_buffer.snapshot.lines.length}',
            }),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 11, color: colors.mutedForeground),
          ),
        ),
      ],
    );
    Widget button(
      String key,
      String label,
      AppIcons icon,
      VoidCallback? action,
    ) => SizedBox.square(
      dimension: AppTheme.terminalToolbarButtonSize,
      child: AppIconButton(
        key: ValueKey('docker-log-$key'),
        semanticLabel: label,
        tooltip: label,
        onPressed: action,
        icon: AppIcon(icon, size: 15),
      ),
    );
    final wrapLabel = (_wrap ? '关闭自动换行' : '开启自动换行').tr;
    final actions = Wrap(
      spacing: 4,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        button(
          'follow',
          followLabel,
          _following ? AppIcons.pause : AppIcons.play,
          _following ? _pauseFollow : _followTail,
        ),
        Semantics(
          toggled: _wrap,
          child: button(
            'wrap',
            wrapLabel,
            _wrap ? AppIcons.wrapText : AppIcons.wrapTextOff,
            () {
              if (!_wrap && _horizontal.hasClients) _horizontal.jumpTo(0);
              setState(() => _wrap = !_wrap);
              if (_following) _scrollAfterLayout();
            },
          ),
        ),
        button(
          'clear',
          '清空日志'.tr,
          AppIcons.listX,
          () => setState(_resetBuffer),
        ),
        button('retry', '重新拉流'.tr, AppIcons.refreshCw, widget.onReconnect),
        button(
          'copy',
          '复制日志'.tr,
          AppIcons.copy,
          _visible.isEmpty ? null : () => unawaited(_copyLogs()),
        ),
        button(
          'export',
          '导出日志'.tr,
          AppIcons.download,
          _visible.isEmpty ? null : () => unawaited(_exportLogs()),
        ),
      ],
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 10,
      children: [
        heading,
        LayoutBuilder(
          builder: (context, constraints) => constraints.maxWidth >= 580
              ? Row(
                  spacing: 12,
                  children: [
                    Expanded(child: search),
                    actions,
                  ],
                )
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: 6,
                  children: [search, actions],
                ),
        ),
      ],
    );
  }
}

class _LogList extends ListView {
  _LogList({
    required super.controller,
    required int itemCount,
    required Widget Function(BuildContext, int) itemBuilder,
  }) : super.builder(
         padding: const EdgeInsets.symmetric(vertical: 8),
         itemCount: itemCount,
         itemBuilder: itemBuilder,
       );

  @override
  Widget buildViewport(
    BuildContext context,
    ViewportOffset offset,
    AxisDirection direction,
    List<Widget> slivers,
  ) =>
      // The scrollable owns selection autoscroll. Join the actual lines inside it.
      AppBlockSelection(
        child: super.buildViewport(context, offset, direction, slivers),
      );
}

typedef _LogLine = ({int id, String text});

/// 可见行只做增量增删。不换行时才需要最长行宽，删掉旧峰值后按需重算。
class _LogRows([final String query = '']) {
  final lines = ListQueue<_LogLine>();
  int? _longest;

  int get longest => _longest ??= lines.fold<int>(
    0,
    (length, row) => math.max(length, row.text.length),
  );

  void add(_LogLine line) {
    if (query.isNotEmpty && !line.text.toLowerCase().contains(query)) return;
    lines.addLast(line);
    if (_longest case final previous? when previous < line.text.length) {
      _longest = line.text.length;
    }
  }

  void trim(int firstId, int partialId) {
    if (lines.isNotEmpty && lines.last.id == partialId) {
      if (lines.removeLast().text.length == _longest) _longest = null;
    }
    while (lines.isNotEmpty && lines.first.id < firstId) {
      if (lines.removeFirst().text.length == _longest) _longest = null;
    }
  }
}

/// Keep a bounded tail and evict complete rows. While paused, the view keeps its
/// last snapshot so output does not move selected text or the scroll position.
class _LogBuffer {
  static const _maxUnits = 96 * 1024;
  static const _maxRows = 4096;
  static const _maxLine = 16 * 1024;
  final _lines = ListQueue<_LogLine>();
  final _partial = StringBuffer();
  bool _partialTruncated = false;
  int _units = 0;
  int _nextId = 0;
  bool discarded = false;
  bool dirty = false;
  int _published = 0;
  final snapshot = _LogRows();
  _LogRows? _matches;
  bool get filtered => _matches != null;
  _LogRows get visible => _matches ?? snapshot;

  bool filter(String text) {
    final query = text.trim().toLowerCase();
    if (query == visible.query) return false;
    _matches = query.isEmpty ? null : _LogRows(query);
    if (_matches case final matches?) snapshot.lines.forEach(matches.add);
    return true;
  }

  void publish() {
    dirty = false;
    final first = _nextId - _lines.length;
    snapshot.trim(first, _published);
    _matches?.trim(first, _published);
    void append(_LogLine line) {
      snapshot.add(line);
      _matches?.add(line);
    }

    for (var i = math.max(0, _published - first); i < _lines.length; i++) {
      append(_lines.elementAt(i));
    }
    _published = _nextId;
    if (_partial.isNotEmpty) append((id: _nextId, text: _tail));
  }

  String get _tail => _partialTruncated ? '…$_partial' : _partial.toString();

  void add(String chunk) {
    dirty = true;
    var from = 0;
    for (
      var end = chunk.indexOf('\n');
      end != -1;
      end = chunk.indexOf('\n', from)
    ) {
      _append(chunk.substring(from, end));
      final text = _tail;
      _lines.addLast((id: _nextId++, text: text));
      _units += text.length + 1;
      _partial.clear();
      _partialTruncated = false;
      _trim();
      from = end + 1;
    }
    _append(chunk.substring(from));
    _trim();
  }

  void _append(String text) {
    if (text.isEmpty) return;
    if (_partial.length + text.length <= _maxLine) {
      _partial.write(text);
      return;
    }
    final value = '${_partial.toString()}$text';
    _partialTruncated = true;
    discarded = true;
    var start = value.length - _maxLine;
    final unit = value.codeUnitAt(start);
    if (unit >= 0xdc00 && unit <= 0xdfff) start++;
    _partial
      ..clear()
      ..write(value.substring(start));
  }

  void _trim() {
    while (_units + _partial.length > _maxUnits || _lines.length >= _maxRows) {
      _units -= _lines.removeFirst().text.length + 1;
      discarded = true;
    }
  }
}

enum _EscapeState { text, escape, csi, controlString, stringEscape }

/// A control sequence can span multiple chunks, including OSC hyperlinks.
class _LogAnsiFilter {
  _EscapeState _state = _EscapeState.text;

  String sanitize(String chunk) {
    final result = StringBuffer();
    for (var i = 0; i < chunk.length; i++) {
      final unit = chunk.codeUnitAt(i);
      switch (_state) {
        case _EscapeState.text:
          if ((unit >= 32 && unit < 0x7f) ||
              unit > 0x9f ||
              unit == 9 ||
              unit == 10) {
            result.writeCharCode(unit);
          } else if (unit == 0x1b) {
            _state = _EscapeState.escape;
          } else if (unit == 0x9b) {
            _state = _EscapeState.csi;
          } else if (const {0x90, 0x98, 0x9d, 0x9e, 0x9f}.contains(unit)) {
            _state = _EscapeState.controlString;
          }
        case _EscapeState.escape:
          if (unit == 0x5b) {
            _state = _EscapeState.csi;
          } else if (const {0x50, 0x58, 0x5d, 0x5e, 0x5f}.contains(unit)) {
            _state = _EscapeState.controlString;
          } else if (unit >= 0x30) {
            _state = _EscapeState.text;
          }
        case _EscapeState.csi:
          if (unit == 0x1b) {
            _state = _EscapeState.escape;
          } else if (unit >= 0x40 && unit <= 0x7e) {
            _state = _EscapeState.text;
          }
        case _EscapeState.controlString:
          if (unit == 7 || unit == 0x9c) {
            _state = _EscapeState.text;
          } else if (unit == 0x1b) {
            _state = _EscapeState.stringEscape;
          }
        case _EscapeState.stringEscape:
          if (unit == 0x5c || unit == 7 || unit == 0x9c) {
            _state = _EscapeState.text;
          } else if (unit != 0x1b) {
            _state = _EscapeState.controlString;
          }
      }
    }
    return result.toString();
  }
}
