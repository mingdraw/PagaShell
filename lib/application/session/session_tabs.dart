part of 'session_controller.dart';

typedef _TabIndex = ({
  List<SessionTab> tabs,
  Map<String, SessionTab> byTab,
  Map<String, SessionTab> bySession,
});

/// 分屏与独立 ID 才有布局。列表和两种查找索引一次生成、一起失效。
class _SessionTabs {
  final _layouts = <String, SessionTab>{}.obs;
  Map<String, int> _indices = const {};
  _TabIndex? _cached;
  int _nextDetachedTab = 1;

  int? indexOf(String id) => _indices[id];

  void indexSessions(List<Session> sessions) {
    _indices = {for (var i = 0; i < sessions.length; i++) sessions[i].id: i};
    _changed();
  }

  void _changed() {
    _cached = null;
    _layouts.refresh();
  }

  _TabIndex get index {
    final layouts = _layouts(); // 命中缓存也要让 Obx 订阅布局变化。
    if (_cached case final cached?) return cached;
    final bySession = {
      for (final tab in layouts.values)
        for (final id in tab.sessionIds) id: tab,
    };
    final byTab = <String, SessionTab>{};
    for (final id in _indices.keys) {
      final tab = bySession[id] ??= SessionTab.single(id);
      byTab[tab.id] = tab;
    }
    return _cached = (
      tabs: List<SessionTab>.unmodifiable(byTab.values),
      byTab: byTab,
      bySession: bySession,
    );
  }

  SessionTab? forSession(String? id) {
    final tab = index.bySession[id];
    return _indices.containsKey(id) ? tab : null;
  }

  void split(
    SessionTab tab,
    String target,
    String added,
    SessionSplitAxis axis, {
    bool before = false,
  }) {
    _layouts()[tab.id] = SessionTab(
      id: tab.id,
      layout: tab.layout.split(target, added, axis, before: before),
      selectedSessionId: added,
    );
    _changed();
  }

  String detach(SessionTab tab, String id) {
    final remaining = _withoutPane(tab, id)!;
    final detached = SessionTab(
      id: 'detached-tab-${_nextDetachedTab++}',
      layout: SessionPane(id),
      selectedSessionId: id,
    );
    _layouts().addAll({tab.id: remaining, detached.id: detached});
    _changed();
    return detached.id;
  }

  void activate(String id) {
    if (_layouts.isEmpty) return;
    final tab = forSession(id);
    if (tab == null || tab.selectedSessionId == id) return;
    _layouts()[tab.id] = SessionTab(
      id: tab.id,
      layout: tab.layout,
      selectedSessionId: id,
    );
    _changed();
  }

  void remove(Map<String, String> tabIds) {
    final layouts = _layouts();
    if (layouts.isEmpty) return;
    var changed = false;
    for (final entry in tabIds.entries) {
      final tab = layouts[entry.value];
      if (tab == null) continue;
      changed = true;
      // 整个分屏组一起关闭时，无需为每个中间状态重新构建布局树。
      final remaining =
          tabIds.length > 1 && tab.sessionIds.every(tabIds.containsKey)
          ? null
          : _withoutPane(tab, entry.key);
      if (remaining == null) {
        layouts.remove(tab.id);
      } else {
        layouts[tab.id] = remaining;
      }
    }
    if (changed) _changed();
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
