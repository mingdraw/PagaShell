part of 'session_controller.dart';

/// 存储分屏及独立 ID 的标签；其余单窗格标签从会话列表派生。
class _SessionTabs {
  final _layouts = <String, SessionTab>{}.obs;
  final _membershipVersion = 0.obs;
  int _cachedVersion = -1;
  Map<String, int> _indices = const {};
  List<SessionTab>? _cached;
  Map<String, SessionTab> _byTab = const {};
  Map<String, SessionTab> _bySession = const {};
  int _nextDetachedTab = 1;

  int? indexOf(String id) => _indices[id];

  void indexSessions(List<Session> sessions) {
    _indices = {for (var i = 0; i < sessions.length; i++) sessions[i].id: i};
    _membershipVersion.value++;
  }

  List<SessionTab> list() {
    final layouts = _layouts(); // Track selection and split changes in Obx.
    final version = _membershipVersion.value;
    if (_cached case final cached? when _cachedVersion == version) {
      return cached;
    }
    final memberships = <String, SessionTab>{
      for (final tab in layouts.values)
        for (final id in tab.sessionIds) id: tab,
    };
    _bySession = {};
    _byTab = {};
    for (final id in _indices.keys) {
      final tab = memberships[id] ?? SessionTab.single(id);
      _bySession[id] = tab;
      _byTab[tab.id] = tab;
    }
    _cachedVersion = version;
    return _cached = List.unmodifiable(_byTab.values);
  }

  SessionTab? byId(String id) {
    list();
    return _byTab[id];
  }

  SessionTab? forSession(String? id) {
    list();
    return _bySession[id];
  }

  void split(
    SessionTab tab,
    String target,
    String added,
    SessionSplitAxis axis, {
    bool before = false,
  }) {
    _cached = null;
    _layouts[tab.id] = SessionTab(
      id: tab.id,
      layout: tab.layout.split(target, added, axis, before: before),
      selectedSessionId: added,
    );
  }

  String detach(SessionTab tab, String id) {
    final remaining = _withoutPane(tab, id)!;
    final detached = SessionTab(
      id: 'detached-tab-${_nextDetachedTab++}',
      layout: SessionPane(id),
      selectedSessionId: id,
    );
    _cached = null;
    _layouts.value = {..._layouts, tab.id: remaining, detached.id: detached};
    return detached.id;
  }

  void activate(String id) {
    if (_layouts.isEmpty) return;
    final tab = forSession(id);
    if (tab == null || tab.selectedSessionId == id) return;
    _cached = null;
    _layouts[tab.id] = SessionTab(
      id: tab.id,
      layout: tab.layout,
      selectedSessionId: id,
    );
  }

  void remove(Map<String, String> tabIds) {
    if (_layouts.isEmpty) return;
    Map<String, SessionTab>? updated;
    for (final entry in tabIds.entries) {
      final tab = (updated ?? _layouts)[entry.value];
      if (tab == null) continue;
      updated ??= {..._layouts};
      // 整个分屏组一起关闭时，无需为每个中间状态重新构建布局树。
      final remaining =
          tabIds.length > 1 && tab.sessionIds.every(tabIds.containsKey)
          ? null
          : _withoutPane(tab, entry.key);
      if (remaining == null) {
        updated.remove(tab.id);
      } else {
        updated[tab.id] = remaining;
      }
    }
    if (updated == null) return;
    _cached = null;
    _layouts.value = updated;
  }

  SessionTab? _withoutPane(SessionTab tab, String id) {
    final layout = tab.layout.remove(id);
    if (layout == null) return null;
    var selected = tab.selectedSessionId;
    if (selected == id) {
      final ids = layout.sessionIds.toList();
      final previousIndex = tab.sessionIds.toList().indexOf(id);
      selected = ids[previousIndex.clamp(0, ids.length - 1)];
    }
    return SessionTab(id: tab.id, layout: layout, selectedSessionId: selected);
  }
}
