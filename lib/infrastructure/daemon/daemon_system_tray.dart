import 'dart:async';

import '../../domain/daemon/daemon_client.dart';
import '../../domain/tray/system_tray.dart';

/// 主窗口拥有原生托盘，进程内 Rust 服务按状态变化推送菜单。
class DaemonSystemTray implements ExternallyManagedTray {
  DaemonSystemTray(this._daemon, this._native);

  final DaemonClient _daemon;
  final SystemTray _native;

  void Function(String itemId)? _onMenuItemSelected;
  StreamSubscription<DaemonEvent>? _eventsSub;
  final _pendingActions = <String>[];
  bool _initialized = false;
  bool _hasLiveMenu = false;
  bool _disposed = false;
  bool _backgroundMode = false;

  @override
  void setEventHandler({
    void Function()? onIconActivated,
    void Function(String itemId)? onMenuItemSelected,
  }) {
    _onMenuItemSelected = onMenuItemSelected;
    _native.setEventHandler(
      onIconActivated: onIconActivated,
      onMenuItemSelected: _handleNativeAction,
    );
    _flushPendingActions();
  }

  void _handleNativeAction(String id) {
    if (_disposed) return;
    // 窗口和退出操作不经过服务请求队列，网络连接卡住时仍可使用。
    if (id.startsWith('proxy.') || id.startsWith('x11.')) {
      unawaited(_sendServiceAction(id));
    } else {
      _dispatchAction(id);
    }
  }

  Future<void> _sendServiceAction(String id) async {
    try {
      await _daemon.request('tray.action', {'id': id});
    } on Object {
      // 操作可能已生效，不能重放开关动作。
      _dispatchAction('window.show');
    }
  }

  @override
  Future<void> initialize() async {
    if (_disposed || _eventsSub != null) return;
    _eventsSub = _daemon.events.listen(_handleEvent);
    await _native.initialize();
    if (_disposed) return;
    _initialized = true;
    _flushPendingActions();
    if (!_hasLiveMenu) unawaited(_loadInitialMenu());
  }

  Future<void> _loadInitialMenu() async {
    // 首次配置同步完成前也要能从托盘恢复窗口或退出。
    try {
      final data = await _daemon.request('tray.menu_state');
      if (!_disposed && !_hasLiveMenu) _applyMenu(data);
    } on Object {
      // ui.attach 完成后仍会推送完整菜单。
    }
  }

  void _applyMenu(Map<String, dynamic> data) {
    final tooltip = data['tooltip'];
    if (tooltip is! String || data['items'] is! List) return;
    unawaited(
      update(
        SystemTrayState(
          tooltip: tooltip,
          hasActiveServices: data['hasActiveServices'] == true,
          items: _items(data['items']),
        ),
      ),
    );
  }

  void _handleEvent(DaemonEvent event) {
    if (_disposed) return;
    switch (event.event) {
      case 'tray.state':
        final first = !_hasLiveMenu;
        _hasLiveMenu = true;
        _applyMenu(event.data);
        // ui.attach 默认窗口可见，补发附着前已经发生的隐藏操作。
        if (first && _backgroundMode) unawaited(_syncVisibility());
      case 'ui.command':
        final action = event.data['action'];
        if (action is String && action.isNotEmpty) {
          _dispatchAction(action);
        }
      case 'ui.focus':
        _dispatchAction('window.show');
    }
  }

  static List<SystemTrayMenuItem> _items(Object? raw) {
    if (raw is! List) return const [];
    return [
      for (final item in raw.whereType<Map<String, dynamic>>())
        SystemTrayMenuItem(
          id: item['id'] as String?,
          label: item['label'] as String? ?? '',
          kind: switch (item['kind']) {
            'checkbox' => SystemTrayMenuItemKind.checkbox,
            'separator' => SystemTrayMenuItemKind.separator,
            'submenu' => SystemTrayMenuItemKind.submenu,
            _ => SystemTrayMenuItemKind.normal,
          },
          enabled: item['enabled'] != false,
          checked: item['checked'] == true,
          children: _items(item['children']),
        ),
    ];
  }

  void _dispatchAction(String action) {
    if (_disposed) return;
    final handler = _onMenuItemSelected;
    if (_initialized && handler != null) {
      handler(action);
      return;
    }
    if (_pendingActions.length >= 32) {
      _pendingActions.removeAt(0);
    }
    _pendingActions.add(action);
  }

  void _flushPendingActions() {
    if (_disposed || !_initialized) return;
    final handler = _onMenuItemSelected;
    if (handler == null || _pendingActions.isEmpty) return;
    final queued = List<String>.of(_pendingActions);
    _pendingActions.clear();
    for (final action in queued) {
      handler(action);
    }
  }

  @override
  Future<void> update(SystemTrayState state) async {
    if (!_disposed) await _native.update(state);
  }

  @override
  Future<void> setBackgroundMode(bool active) async {
    if (_disposed || _backgroundMode == active) return;
    _backgroundMode = active;
    await _native.setBackgroundMode(active);
    if (_disposed || _backgroundMode != active) return;
    await _syncVisibility();
  }

  Future<void> _syncVisibility() async {
    try {
      await _daemon
          .request('ui.set_visible', {'visible': !_backgroundMode})
          .timeout(const Duration(seconds: 1));
    } on Object {
      // 窗口切换瞬间若通道正在断开则忽略。
    }
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _pendingActions.clear();
    await _eventsSub?.cancel();
    _eventsSub = null;
    await _native.dispose();
  }
}
