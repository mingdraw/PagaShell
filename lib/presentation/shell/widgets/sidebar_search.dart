part of 'sidebar.dart';

typedef _SearchDisplay = ({RegExp pattern, String detail, bool selected});

final _searchWhitespace = RegExp(r'\s+');
final _trailingSearchWhitespace = RegExp(r'\s$');
final _searchSeparator = RegExp(r'\s');

List<String> _searchTerms(String query) => query
    .trim()
    .toLowerCase()
    .split(_searchWhitespace)
    .where((s) => s.isNotEmpty)
    .toSet()
    .toList();

String? _trailingHashtagToken(String query) {
  if (query.isEmpty || _trailingSearchWhitespace.hasMatch(query)) return null;
  final last = query.substring(query.lastIndexOf(_searchSeparator) + 1);
  if (!last.startsWith('#')) return null;
  return last.substring(1);
}

List<String> _effectiveSearchTerms(String query) {
  final hashtag = _trailingHashtagToken(query);
  if (hashtag == null) return _searchTerms(query);
  final trimmed = query.trimRight();
  final lastSpace = trimmed.lastIndexOf(_searchSeparator);
  final withoutTrailing = lastSpace < 0 ? '' : trimmed.substring(0, lastSpace);
  return _searchTerms(withoutTrailing);
}

String _stripTrailingHashtagToken(String query) {
  final trimmed = query.trimRight();
  final lastSpace = trimmed.lastIndexOf(_searchSeparator);
  if (lastSpace < 0) return '';
  return '${trimmed.substring(0, lastSpace).trimRight()} ';
}

typedef _SearchDocument = ({
  SidebarSection section,
  String detail,
  String text,
  Host? host,
  Identity? identity,
});

// 只有三个分组标题会占用不可选择的行，不需要为每个搜索结果建立位置映射。
class _SidebarMatches {
  final hits = <_SearchDocument>[];
  final headings = <int, SidebarSection>{};

  void add(_SearchDocument row) {
    if (hits.isEmpty || hits.last.section != row.section) {
      headings[hits.length + headings.length] = row.section;
    }
    hits.add(row);
  }

  int indexAt(int slot) => slot - headings.keys.where((i) => i < slot).length;

  int slotOf(int index) {
    var slot = index;
    for (final heading in headings.keys) {
      if (slot < heading) break;
      slot++;
    }
    return slot;
  }
}

String _directoryPath(Folder? Function(String) folderById, String? parentId) {
  final parts = <String>[];
  final visited = <String>{};
  while (parentId != null && visited.add(parentId)) {
    final folder = folderById(parentId);
    if (folder == null) break;
    parts.add(folder.name);
    parentId = folder.parentId;
  }
  return parts.reversed.join(' / ');
}

List<_SearchDocument> _hostDocuments(
  HostTreeSnapshot tree,
  SidebarSection section,
  HostTreeSnapshot? gateways,
) {
  final documents = <_SearchDocument>[];
  final paths = <String?, String>{null: ''};
  final ordered = [for (final node in tree.nodes) ?node.host]
    ..sort((a, b) => a.name.compareTo(b.name));
  for (final host in ordered) {
    final path = paths.putIfAbsent(
      host.folderId,
      () => _directoryPath(tree.folderById, host.folderId),
    );
    final via = host.gatewayId == null
        ? null
        : gateways?[HostTreeItem.host(host.gatewayId!)]?.name;
    final detail = [
      if (path.isNotEmpty) path,
      host.address,
      if (via != null) '经由 @gateway'.trParams({'gateway': via}),
      if (host.tags.isNotEmpty) host.tags.join(', '),
      if (host.note.isNotEmpty) host.note,
    ].join(' · ');
    final typeLabel = section == SidebarSection.gateways
        ? host.gatewayType.label
        : host.protocolSearchTerms;
    documents.add((
      section: section,
      detail: detail,
      text: '${host.searchText} ${host.port} $detail $typeLabel'.toLowerCase(),
      host: host,
      identity: null,
    ));
  }
  return documents;
}

List<_SearchDocument> _identityDocuments(IdentityTreeSnapshot tree) {
  final documents = <_SearchDocument>[];
  final paths = <String?, String>{null: ''};
  final identities = [for (final node in tree.nodes) ?node.identity];
  final identityNames = {
    for (final item in identities) item.id: item.name.toLowerCase(),
  };
  identities.sort(
    (a, b) => identityNames[a.id]!.compareTo(identityNames[b.id]!),
  );
  for (final identity in identities) {
    final path = paths.putIfAbsent(
      identity.folderId,
      () => _directoryPath(tree.folderById, identity.folderId),
    );
    final detail = [
      if (path.isNotEmpty) path,
      if (identity.username.isNotEmpty) identity.username,
      identity.serviceType.label,
    ].join(' · ');
    documents.add((
      section: SidebarSection.identities,
      detail: detail,
      text: '${identity.name} $detail'.toLowerCase(),
      host: null,
      identity: identity,
    ));
  }
  return documents;
}

RegExp _searchPattern(List<String> terms) => RegExp(
  (terms.toList()..sort((a, b) => b.length.compareTo(a.length)))
      .map(RegExp.escape)
      .join('|'),
  caseSensitive: false,
);

Widget _sidebarMatchText(String text, RegExp? pattern, TextStyle style) {
  if (pattern == null) {
    return Text(
      text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: style,
    );
  }
  final spans = <InlineSpan>[];
  var start = 0;
  for (final match in pattern.allMatches(text)) {
    if (start < match.start) {
      spans.add(TextSpan(text: text.substring(start, match.start)));
    }
    spans.add(
      TextSpan(
        text: match[0],
        style: const TextStyle(fontWeight: FontWeight.w700),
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

Widget? _searchSubtitle(BuildContext context, _SearchDisplay? search) =>
    search == null
    ? null
    : _sidebarMatchText(
        search.detail,
        search.pattern,
        TextStyle(
          fontSize: 11,
          color: shadcn.Theme.of(context).colorScheme.mutedForeground,
        ),
      );
