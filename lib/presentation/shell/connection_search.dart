import 'dart:async';

import 'package:collection/collection.dart' show IterableEquality;
import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';

import '../../domain/entities/host.dart';
import '../../domain/ssh/ssh_endpoint.dart';
import 'connect_flow.dart';

class HostSearchEntry {
  HostSearchEntry(this.host);

  final Host host;
  late final String _searchText =
      '${host.searchText} ${host.port} ${host.note.toLowerCase()} ${host.protocolSearchTerms}';
}

/// 启动页和命令面板共用匹配规则，各自保留输入过程中的增量索引。
class HostSearchIndex<T extends HostSearchEntry> {
  HostSearchIndex(this._create);

  final T Function(Host) _create;
  List<Host>? _indexedHosts;
  List<T> _byName = const [];
  List<T> _all = const [];
  List<T> _matches = const [];
  String _lastQuery = '';
  RegExp? _pattern;
  RegExp? get pattern => _pattern;
  Set<String> _recent = const {};
  Set<String> _connected = const {};

  static final _space = RegExp(r'\s+');

  static List<String> tokens(String query) => query
      .trim()
      .toLowerCase()
      .split(_space)
      .where((term) => term.isNotEmpty)
      .toList();

  void _updateHosts(
    List<Host> sorted,
    Set<String> recentIds,
    Set<String> connectedIds,
  ) {
    if (!identical(_indexedHosts, sorted)) {
      _indexedHosts = sorted;
      // 编辑单条服务后可沿用其余对象的搜索文本。Host 的相等比较只判断 ID。
      _byName = List.generate(sorted.length, (i) {
        final host = sorted[i];
        return i < _byName.length && identical(_byName[i].host, host)
            ? _byName[i]
            : _create(host);
      }, growable: false);
    } else if (const IterableEquality<String>().equals(_recent, recentIds) &&
        setEquals(_connected, connectedIds)) {
      return;
    }
    _recent = recentIds;
    _connected = connectedIds;
    _lastQuery = '';
    _matches = const [];
    _all = _byName;
    if (recentIds.isEmpty && connectedIds.isEmpty) return;
    final recent = <String, T>{};
    final connected = <T>[];
    final others = <T>[];
    for (final entry in _byName) {
      final id = entry.host.id;
      if (recentIds.contains(id)) {
        recent[id] = entry;
      } else if (connectedIds.contains(id)) {
        connected.add(entry);
      } else {
        others.add(entry);
      }
    }
    others.insertAll(0, [
      for (final id in recentIds) ?recent[id],
      ...connected,
    ]);
    _all = others;
  }

  List<T> search(
    List<Host> sorted,
    List<String> terms, {
    required Set<String> recentIds,
    Set<String> connectedIds = const {},
  }) {
    _updateHosts(sorted, recentIds, connectedIds);
    if (terms.isEmpty) {
      _lastQuery = '';
      _pattern = null;
      return _all;
    }
    final query = terms.join(' ');
    if (query == _lastQuery) return _matches;
    _pattern = connectionSearchPattern(terms);
    // 末尾追加时只核对上轮命中的服务，从被续写的词或第一个新词开始。
    var source = _all;
    if (_lastQuery.isNotEmpty && query.startsWith(_lastQuery)) {
      source = _matches;
      final start = query.lastIndexOf(' ', _lastQuery.length) + 1;
      terms = query.substring(start).split(' ');
    }
    _lastQuery = query;
    final matches = <T>[];
    outer:
    for (final entry in source) {
      for (final term in terms) {
        if (!entry._searchText.contains(term)) continue outer;
      }
      matches.add(entry);
    }
    return _matches = matches;
  }
}

RegExp connectionSearchPattern(List<String> terms) => RegExp(
  (terms.toList()..sort((a, b) => b.length.compareTo(a.length)))
      .map(RegExp.escape)
      .join('|'),
  caseSensitive: false,
  unicode: true,
);

/// 只为可见的搜索结果截取备注，给命中词留出位置，避免长备注把它挤到行尾。
String hostSearchDetail(Host host, RegExp? pattern, {String? fallback}) {
  final note = host.note;
  final match = note.isEmpty ? null : pattern?.firstMatch(note);
  if (match == null) return fallback ?? host.address;
  final before = note
      .substring(0, match.start)
      .characters
      .takeLast(6)
      .toString();
  final after = note.substring(match.end).characters.take(14).toString();
  final excerpt = [
    if (before.length < match.start) '…',
    before,
    match[0]!,
    after,
    if (match.end + after.length < note.length) '…',
  ].join().replaceAll(HostSearchIndex._space, ' ').trim();
  return '$excerpt · ${host.address}';
}

Text connectionMatchText(
  String text,
  RegExp? pattern,
  TextStyle style, {
  Color? matchColor,
}) {
  final spans = <InlineSpan>[];
  var start = 0;
  for (final match in pattern?.allMatches(text) ?? const <RegExpMatch>[]) {
    if (start < match.start) {
      spans.add(TextSpan(text: text.substring(start, match.start)));
    }
    spans.add(
      TextSpan(
        text: match[0],
        style: TextStyle(fontWeight: FontWeight.w700, color: matchColor),
      ),
    );
    start = match.end;
  }
  if (spans.isEmpty) {
    return Text(
      text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: style,
    );
  }
  if (start < text.length) spans.add(TextSpan(text: text.substring(start)));
  return Text.rich(
    TextSpan(children: spans),
    style: style,
    maxLines: 1,
    overflow: TextOverflow.ellipsis,
  );
}

String connectionShortcutHint(Host? host, bool isMac) {
  if (host == null) return '回车连接'.tr;
  if (!host.supportsSshChannels) return '回车连接 · ⇧↵ 新建会话'.tr;
  return isMac
      ? '回车连接 · ⌘↵ 文件传输 · ⇧↵ 新建会话'.tr
      : '回车连接 · Ctrl+↵ 文件传输 · ⇧↵ 新建会话'.tr;
}

class TemporarySshTarget {
  TemporarySshTarget._(this.hostname, this.username, this.port);

  final String hostname;
  final String username;
  final int port;

  static TemporarySshTarget? parse(String query) {
    final endpoint = parseSshEndpoint(query);
    if (endpoint == null) return null;
    return TemporarySshTarget._(
      endpoint.hostname,
      endpoint.username ?? ServiceType.ssh.defaultUsername,
      endpoint.port ?? ServiceType.ssh.defaultPort,
    );
  }

  String get title {
    final address = hostname.contains(':') ? '[$hostname]' : hostname;
    return '临时连接 @address'.trParams({'address': '$username@$address:$port'});
  }

  void connect(BuildContext context) => unawaited(
    connectToHost(
      context,
      Host(
        id: 'temporary-${DateTime.now().microsecondsSinceEpoch}',
        name: hostname,
        hostname: hostname,
        username: username,
        port: port,
      ),
      temporary: true,
      forceNew: true,
    ),
  );
}

/// 确认输入法选词时不连接，等回车释放后再切换焦点，避免连发进入新终端。
class ConnectionSearchKeys {
  ({PhysicalKeyboardKey key, bool transfer, bool newSession})? _pendingEnter;

  void cancel() => _pendingEnter = null;

  KeyEventResult handle(
    KeyEvent event, {
    required TextEditingValue input,
    required ValueChanged<int> onMove,
    required void Function(bool transfer, bool forceNew) onConfirm,
  }) {
    final enter =
        event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter;
    if (enter && event is KeyUpEvent) {
      final pending = _pendingEnter;
      if (pending == null || event.physicalKey != pending.key) {
        return KeyEventResult.ignored;
      }
      cancel();
      if (!event.synthesized && input.composing.isCollapsed) {
        onConfirm(pending.transfer, pending.newSession);
      }
      return KeyEventResult.handled;
    }
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    if (enter && event is KeyDownEvent) cancel();
    if (!input.composing.isCollapsed) {
      return KeyEventResult.skipRemainingHandlers;
    }
    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowDown:
      case LogicalKeyboardKey.arrowUp:
        onMove(event.logicalKey == LogicalKeyboardKey.arrowUp ? -1 : 1);
        return KeyEventResult.handled;
      case LogicalKeyboardKey.enter:
      case LogicalKeyboardKey.numpadEnter:
        if (event is KeyRepeatEvent) return KeyEventResult.handled;
        final keyboard = HardwareKeyboard.instance;
        _pendingEnter = (
          key: event.physicalKey,
          transfer: keyboard.isMetaPressed || keyboard.isControlPressed,
          newSession: keyboard.isShiftPressed,
        );
        return KeyEventResult.handled;
      default:
        return KeyEventResult.ignored;
    }
  }
}
