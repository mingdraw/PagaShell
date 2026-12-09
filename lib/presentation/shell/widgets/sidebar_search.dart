part of 'sidebar.dart';

typedef _SearchDisplay = ({RegExp pattern, String detail, bool selected});

typedef _SidebarSearchHit = ({
  SidebarSection section,
  int slot,
  String detail,
  Host? host,
  Identity? identity,
});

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

typedef _SearchSources = ({
  List<Host> hosts,
  List<Folder> folders,
  List<Identity> identities,
  List<Folder> identityFolders,
  List<Host> gateways,
  List<Folder> gatewayFolders,
  Locale? locale,
});

typedef _SearchDocument = ({
  SidebarSection section,
  String detail,
  String text,
  Host? host,
  Identity? identity,
});

class _SidebarSearchCatalog {
  _SidebarSearchCatalog(_SearchSources data)
    : _sources = (
        hosts: data.hosts.toList(),
        folders: data.folders.toList(),
        identities: data.identities.toList(),
        identityFolders: data.identityFolders.toList(),
        gateways: data.gateways.toList(),
        gatewayFolders: data.gatewayFolders.toList(),
        locale: data.locale,
      ),
      _documents = _buildDocuments(data);

  final _SearchSources _sources;
  final List<_SearchDocument> _documents;

  // GetX collections can mutate in place, so keep a snapshot of their items.
  bool isCurrent(_SearchSources data) =>
      _sources.locale == data.locale &&
      listEquals(_sources.hosts, data.hosts) &&
      listEquals(_sources.folders, data.folders) &&
      listEquals(_sources.identities, data.identities) &&
      listEquals(_sources.identityFolders, data.identityFolders) &&
      listEquals(_sources.gateways, data.gateways) &&
      listEquals(_sources.gatewayFolders, data.gatewayFolders);

  List<_SidebarSearchHit> search(
    List<String> terms,
    bool Function(Host host)? serviceFilter,
  ) {
    final hits = <_SidebarSearchHit>[];
    var slot = -1;
    SidebarSection? last;
    for (final row in _documents) {
      if (serviceFilter != null &&
          (row.section != SidebarSection.services ||
              !serviceFilter(row.host!))) {
        continue;
      }
      if (!terms.every(row.text.contains)) continue;
      if (last != row.section) slot++;
      last = row.section;
      hits.add((
        section: row.section,
        slot: ++slot,
        detail: row.detail,
        host: row.host,
        identity: row.identity,
      ));
    }
    return hits;
  }
}

List<_SearchDocument> _buildDocuments(_SearchSources data) {
  final documents = <_SearchDocument>[];

  String directory(Map<String, Folder> folders, String? parentId) {
    final parts = <String>[];
    final visited = <String>{};
    while (parentId != null && visited.add(parentId)) {
      final folder = folders[parentId];
      if (folder == null) break;
      parts.add(folder.name);
      parentId = folder.parentId;
    }
    return parts.reversed.join(' / ');
  }

  final gatewayNames = {
    for (final gateway in data.gateways) gateway.id: gateway.name,
  };

  void addHosts(
    List<Host> hosts,
    List<Folder> allFolders,
    SidebarSection section,
  ) {
    final folders = {for (final folder in allFolders) folder.id: folder};
    final paths = <String?, String>{};
    final ordered = hosts.toList()..sort((a, b) => a.name.compareTo(b.name));
    for (final host in ordered) {
      final path = paths.putIfAbsent(
        host.folderId,
        () => directory(folders, host.folderId),
      );
      final via = gatewayNames[host.gatewayId];
      final detail = [
        if (path.isNotEmpty) path,
        host.address,
        if (via != null) '经由 @gateway'.trParams({'gateway': via}),
        if (host.tags.isNotEmpty) host.tags.join(', '),
        if (host.note.isNotEmpty) host.note,
      ].join(' · ');
      final typeLabel = section == SidebarSection.gateways
          ? host.gatewayType.label
          : host.serviceType.label;
      documents.add((
        section: section,
        detail: detail,
        text: '${host.searchText} ${host.port} $detail $typeLabel'
            .toLowerCase(),
        host: host,
        identity: null,
      ));
    }
  }

  addHosts(data.hosts, data.folders, SidebarSection.services);
  final folders = {
    for (final folder in data.identityFolders) folder.id: folder,
  };
  final paths = <String?, String>{};
  final identityNames = {
    for (final item in data.identities) item.id: item.name.toLowerCase(),
  };
  final identities = data.identities.toList()
    ..sort((a, b) => identityNames[a.id]!.compareTo(identityNames[b.id]!));
  for (final identity in identities) {
    final path = paths.putIfAbsent(
      identity.folderId,
      () => directory(folders, identity.folderId),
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
  addHosts(data.gateways, data.gatewayFolders, SidebarSection.gateways);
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
