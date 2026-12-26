import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../theme/app_theme.dart';
import 'app_copy_button.dart';
import 'app_icon.dart';
import 'app_icon_button.dart';
import 'app_selectable_region.dart';

const _codeFallback = [
  'PingFang SC',
  'Microsoft YaHei',
  'Noto Sans CJK SC',
  'monospace',
];

/// 将 Markdown 语法树映射为原生组件；链接与图片保留可复制的文本。
class AppMarkdown extends StatefulWidget {
  const AppMarkdown(
    this.text, {
    this.streaming = false,
    this.onInsertToTerminal,
    this.defaultCodeLabel = '代码',
    super.key,
  });
  final String text;
  final bool streaming;
  final ValueChanged<String>? onInsertToTerminal;
  final String defaultCodeLabel;

  @override
  State<AppMarkdown> createState() => _AppMarkdownState();
}

class _AppMarkdownState extends State<AppMarkdown> {
  static const _maxDocuments = 64;
  static const _maxCacheUnits = 256 * 1024;
  static const _maxDocumentUnits = 48 * 1024;
  static final _documents = <String, List<md.Node>>{};
  static int _cachedUnits = 0;
  late List<md.Node> _nodes;
  String _settledPrefix = '';
  List<md.Node> _settledNodes = const [];

  @override
  void initState() {
    super.initState();
    _parse();
  }

  @override
  void didUpdateWidget(covariant AppMarkdown oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text) {
      _parse();
    } else if (oldWidget.streaming && !widget.streaming) {
      _settledPrefix = '';
      _settledNodes = const [];
      _parse();
    }
  }

  static final _listStart = RegExp(r'^(?:[-*+] |\d+[.)] )');

  static int _safeStreamingSplit(String text, int start) {
    var pos = start;
    var fenceChar = 0;
    var fenceLen = 0;
    var inPipeTable = false;
    var lastSafe = start;

    while (pos < text.length) {
      final nl = text.indexOf('\n', pos);
      final lineEnd = nl == -1 ? text.length : nl;
      final line = text.substring(pos, lineEnd);
      final trimmed = line.trimLeft();
      if (fenceChar != 0) {
        if (trimmed.isNotEmpty && trimmed.codeUnitAt(0) == fenceChar) {
          var run = 0;
          while (run < trimmed.length && trimmed.codeUnitAt(run) == fenceChar) {
            run++;
          }
          if (run >= fenceLen && trimmed.substring(run).trim().isEmpty) {
            fenceChar = 0;
            fenceLen = 0;
          }
        }
      } else if (trimmed.length >= 3 &&
          (trimmed.startsWith('```') || trimmed.startsWith('~~~'))) {
        final ch = trimmed.codeUnitAt(0);
        var run = 0;
        while (run < trimmed.length && trimmed.codeUnitAt(run) == ch) {
          run++;
        }
        fenceChar = ch;
        fenceLen = run;
        inPipeTable = false;
      } else if (trimmed.isEmpty) {
        inPipeTable = false;
        if (nl != -1) {
          // Only settle before a non-indented, non-list continuation line so
          // multi-paragraph lists and reference definitions keep structure.
          final nextStart = nl + 1;
          if (nextStart < text.length) {
            final nextNl = text.indexOf('\n', nextStart);
            final nextLine = text.substring(
              nextStart,
              nextNl == -1 ? text.length : nextNl,
            );
            final nextTrimmed = nextLine.trimLeft();
            final indented =
                nextLine.startsWith(' ') || nextLine.startsWith('\t');
            final isList = _listStart.hasMatch(nextTrimmed);
            if (nextTrimmed.isNotEmpty &&
                !indented &&
                !isList &&
                !nextTrimmed.startsWith('|')) {
              lastSafe = nextStart;
            }
          }
        }
      } else if (trimmed.startsWith('|') || trimmed.contains(' | ')) {
        inPipeTable = true;
      } else if (!inPipeTable && nl == -1) {
        break;
      }
      if (nl == -1) break;
      pos = nl + 1;
    }
    return lastSafe;
  }

  static List<md.Node> _parseMarkdown(String source) => List.unmodifiable(
    md.Document(
      extensionSet: md.ExtensionSet.gitHubFlavored,
      encodeHtml: false,
    ).parse(source),
  );

  void _parse() {
    final text = widget.text;
    if (widget.streaming) {
      if (!text.startsWith(_settledPrefix)) {
        _settledPrefix = '';
        _settledNodes = const [];
      }
      final nextSplit = _safeStreamingSplit(text, _settledPrefix.length);
      if (nextSplit > _settledPrefix.length) {
        final chunk = text.substring(_settledPrefix.length, nextSplit);
        _settledNodes = List.unmodifiable([
          ..._settledNodes,
          ..._parseMarkdown(chunk),
        ]);
        _settledPrefix = text.substring(0, nextSplit);
      }
      final tail = text.substring(_settledPrefix.length);
      final tailNodes = tail.isEmpty ? const <md.Node>[] : _parseMarkdown(tail);
      _nodes = _settledNodes.isEmpty
          ? tailNodes
          : tailNodes.isEmpty
          ? _settledNodes
          : List.unmodifiable([..._settledNodes, ...tailNodes]);
      return;
    }
    _settledPrefix = '';
    _settledNodes = const [];
    final cached = _documents.remove(text);
    if (cached != null) {
      _documents[text] = cached;
      _nodes = cached;
      return;
    }
    // Only the source and parsed nodes are shared. Styling, selection, and
    // per-message actions are constructed by each renderer.
    _nodes = _parseMarkdown(text);
    _cacheDocument();
  }

  // 流式中间版本不占用历史回复的共享缓存。末次增量没有变化时复用当前语法树。
  void _cacheDocument() {
    final text = widget.text;
    if (text.length > _maxDocumentUnits || _documents.containsKey(text)) return;
    _documents[text] = _nodes;
    _cachedUnits += text.length;
    while (_documents.length > _maxDocuments || _cachedUnits > _maxCacheUnits) {
      final oldest = _documents.keys.first;
      _documents.remove(oldest);
      _cachedUnits -= oldest.length;
    }
  }

  @override
  Widget build(BuildContext context) => AppSelectableRegion(
    preserveSelectionOnUpdate: widget.streaming,
    child: _MarkdownRenderer(
      context,
      onInsertToTerminal: widget.onInsertToTerminal,
      defaultCodeLabel: widget.defaultCodeLabel,
    ).blocks(_nodes),
  );
}

class _MarkdownRenderer {
  _MarkdownRenderer(
    this.context, {
    this.onInsertToTerminal,
    this.defaultCodeLabel = '代码',
  });
  final BuildContext context;
  final ValueChanged<String>? onInsertToTerminal;
  final String defaultCodeLabel;
  static const _bodyStyle = TextStyle(fontSize: 13, height: 1.65);
  static const _blockTags = {
    'p',
    'h1',
    'h2',
    'h3',
    'h4',
    'h5',
    'h6',
    'pre',
    'blockquote',
    'ul',
    'ol',
    'table',
    'hr',
  };

  Widget blocks(List<md.Node> nodes, {TextStyle? style}) {
    final widgets = <Widget>[];
    final inline = <md.Node>[];
    void flush() {
      if (inline.isEmpty) return;
      widgets.add(_paragraph(List.of(inline), style: style));
      inline.clear();
    }

    for (final node in nodes) {
      if (node is md.Element && _blockTags.contains(node.tag)) {
        flush();
        widgets.add(_block(node, style: style));
      } else {
        inline.add(node);
      }
    }
    flush();
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: widgets,
    );
  }

  Widget _block(md.Element element, {TextStyle? style}) {
    final children = element.children ?? const <md.Node>[];
    switch (element.tag) {
      case 'pre':
        final code = children.whereType<md.Element>().firstOrNull;
        final text = code?.textContent ?? element.textContent;
        final language =
            code?.attributes['class']
                ?.split(' ')
                .where((value) => value.startsWith('language-'))
                .firstOrNull
                ?.substring('language-'.length) ??
            '';
        return AppMarkdownCodeBlock(
          code: text.endsWith('\n') ? text.substring(0, text.length - 1) : text,
          language: language,
          defaultLabel: defaultCodeLabel,
          onInsertToTerminal: onInsertToTerminal,
        );
      case 'ul':
      case 'ol':
        return _list(element, style: style);
      case 'blockquote':
        return Container(
          margin: const EdgeInsets.symmetric(vertical: 6),
          padding: const EdgeInsets.only(left: 10),
          decoration: BoxDecoration(
            border: Border(
              left: BorderSide(color: AppTheme.border(context), width: 3),
            ),
          ),
          child: blocks(
            children,
            style: (style ?? const TextStyle()).copyWith(
              color: shadcn.Theme.of(context).colorScheme.mutedForeground,
            ),
          ),
        );
      case 'table':
        return _table(element);
      case 'hr':
        return Container(
          margin: const EdgeInsets.symmetric(vertical: 10),
          height: 1,
          color: AppTheme.border(context),
        );
      default:
        if (element.tag.startsWith('h') && element.tag.length == 2) {
          final level = int.tryParse(element.tag.substring(1));
          if (level != null && level >= 1 && level <= 6) {
            return _paragraph(
              children,
              style: (style ?? const TextStyle()).copyWith(
                fontSize: [21.0, 19.0, 17.0, 15.0, 14.0, 13.0][level - 1],
                fontWeight: FontWeight.w600,
                height: 1.4,
              ),
            );
          }
        }
        return _paragraph(children, style: style);
    }
  }

  Widget _list(md.Element element, {TextStyle? style}) {
    final items = (element.children ?? const <md.Node>[])
        .whereType<md.Element>()
        .where((node) => node.tag == 'li')
        .toList();
    final start = int.tryParse(element.attributes['start'] ?? '') ?? 1;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < items.length; i++)
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (element.tag == 'ol' ||
                    items[i].attributes['class'] != 'task-list-item')
                  Padding(
                    padding: const EdgeInsets.only(top: 4, right: 8),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minWidth: 16),
                      child: Text(
                        element.tag == 'ol' ? '${start + i}.' : '•',
                        textAlign: TextAlign.right,
                        style: _bodyStyle.merge(style),
                      ),
                    ),
                  ),
                Expanded(child: blocks(items[i].children ?? [], style: style)),
              ],
            ),
        ],
      ),
    );
  }

  Widget _table(md.Element element) {
    final rows = <md.Element>[];
    void collect(md.Element node) {
      if (node.tag == 'tr') {
        rows.add(node);
      } else {
        for (final child
            in node.children?.whereType<md.Element>() ?? const <md.Element>[]) {
          collect(child);
        }
      }
    }

    collect(element);
    final cells = [
      for (final row in rows)
        (row.children ?? const <md.Node>[]).whereType<md.Element>().toList(),
    ];
    if (cells.isEmpty) return const SizedBox.shrink();
    final columns = cells.fold(
      0,
      (count, row) => row.length > count ? row.length : count,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Table(
          defaultColumnWidth: const IntrinsicColumnWidth(),
          defaultVerticalAlignment: TableCellVerticalAlignment.top,
          border: TableBorder.all(color: AppTheme.border(context)),
          children: [
            for (final row in cells)
              TableRow(
                decoration: row.any((cell) => cell.tag == 'th')
                    ? BoxDecoration(color: AppTheme.surface(context))
                    : null,
                children: [
                  for (var i = 0; i < columns; i++)
                    ConstrainedBox(
                      constraints: const BoxConstraints(
                        minWidth: 80,
                        maxWidth: 220,
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 4,
                        ),
                        child: i >= row.length
                            ? const SizedBox.shrink()
                            : _paragraph(
                                row[i].children ?? [],
                                style: row[i].tag == 'th'
                                    ? const TextStyle(
                                        fontWeight: FontWeight.w600,
                                      )
                                    : null,
                                textAlign: switch (row[i].attributes['align']) {
                                  'center' => TextAlign.center,
                                  'right' => TextAlign.right,
                                  _ => TextAlign.left,
                                },
                              ),
                      ),
                    ),
                ],
              ),
          ],
        ),
      ),
    );
  }

  Widget _paragraph(
    List<md.Node> nodes, {
    TextStyle? style,
    TextAlign textAlign = TextAlign.start,
  }) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 4),
    child: Text.rich(
      TextSpan(children: [for (final node in nodes) _inline(node)]),
      style: _bodyStyle.merge(style),
      textAlign: textAlign,
    ),
  );

  InlineSpan _inline(md.Node node) {
    if (node is! md.Element) return TextSpan(text: node.textContent);
    final children = [
      for (final child in node.children ?? const <md.Node>[]) _inline(child),
    ];
    switch (node.tag) {
      case 'br':
        return const TextSpan(text: '\n');
      case 'input':
        return TextSpan(
          text: node.attributes.containsKey('checked') ? '☑ ' : '☐ ',
        );
      case 'img':
        final alt = node.attributes['alt'] ?? '';
        return TextSpan(text: '$alt (${node.attributes['src'] ?? ''})');
      case 'a':
        final href = node.attributes['href'] ?? '';
        return TextSpan(
          style: TextStyle(
            color: shadcn.Theme.of(context).colorScheme.primary,
            decoration: TextDecoration.underline,
          ),
          children: [
            ...children,
            if (href.isNotEmpty && href != node.textContent)
              TextSpan(text: ' ($href)'),
          ],
        );
      default:
        return TextSpan(
          children: children,
          style: switch (node.tag) {
            'strong' => const TextStyle(fontWeight: FontWeight.w600),
            'em' => const TextStyle(fontStyle: FontStyle.italic),
            'del' => const TextStyle(decoration: TextDecoration.lineThrough),
            'code' => TextStyle(
              fontFamily: 'Cascadia Mono',
              fontFamilyFallback: _codeFallback,
              fontSize: 12,
              backgroundColor: AppTheme.surface(context),
            ),
            _ => null,
          },
        );
    }
  }
}

class AppMarkdownCodeBlock extends StatelessWidget {
  const AppMarkdownCodeBlock({
    required this.code,
    this.language = '',
    this.defaultLabel = '代码',
    this.onInsertToTerminal,
    super.key,
  });
  final String code;
  final String language;
  final String defaultLabel;
  final ValueChanged<String>? onInsertToTerminal;

  @override
  Widget build(BuildContext context) {
    final selection = SelectionContainer.maybeOf(context);
    final content = Text(
      code,
      style: const TextStyle(
        fontFamily: 'Cascadia Mono',
        fontFamilyFallback: _codeFallback,
        fontSize: 12,
        height: 1.6,
      ),
    );
    return Container(
      margin: const EdgeInsets.symmetric(vertical: 6),
      decoration: BoxDecoration(
        color: AppTheme.surface(context),
        border: Border.all(color: AppTheme.border(context)),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 4, 4, 0),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    language.isEmpty ? defaultLabel.tr : language,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 11),
                  ),
                ),
                if (onInsertToTerminal != null && code.trim().isNotEmpty)
                  AppIconButton(
                    key: const ValueKey('code-insert-terminal'),
                    semanticLabel: '填入终端'.tr,
                    tooltip: '填入终端'.tr,
                    icon: const AppIcon(AppIcons.terminal, size: 13),
                    onPressed: () => onInsertToTerminal!(code),
                  ),
                AppCopyButton(text: code),
              ],
            ),
          ),
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.all(10),
            child: selection == null
                ? AppSelectableRegion(child: content)
                : content,
          ),
        ],
      ),
    );
  }
}
