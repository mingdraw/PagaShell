import 'dart:async';

import '../../domain/daemon/daemon_client.dart';
import '../../domain/tray/system_tray.dart';

/// 守护进程持有原生托盘图标时的轻量级代理托盘实现：仅接收来自守护进程的 UI 唤醒指令与回传窗口可见性。
class DaemonSystemTray implements ExternallyManagedTray {
  DaemonSystemTray(this._daemon, {this.focusActionId = 'window.show'});

  final DaemonClient _daemon;
  final String focusActionId;

  void Function(String itemId)? _onMenuItemSelected;
  StreamSubscription<DaemonEvent>? _eventsSub;
  final _pendingActions = <String>[];
  bool _initialized = false;
  bool _disposed = false;
  bool _backgroundMode = false;

  @override
  void setEventHandler({
    void Function()? onIconActivated,
    void Function(String itemId)? onMenuItemSelected,
  }) {
    _onMenuItemSelected = onMenuItemSelected;
    _flushPendingActions();
  }

  @override
  Future<void> initialize() async {
    if (_disposed || _initialized) return;
    _initialized = true;
    _eventsSub = _daemon.events.listen(_handleEvent);
    _flushPendingActions();
  }

  void _handleEvent(DaemonEvent event) {
    if (_disposed) return;
    switch (event.event) {
      case 'ui.command':
        final action = event.data['action'];
        if (action is String && action.isNotEmpty) {
          _dispatchAction(action);
        }
      case 'ui.focus':
        _dispatchAction(focusActionId);
    }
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
    // 托盘菜单与提示文案由 Rust 守护进程依据 DaemonState 原生构建与维护。
  }

  @override
  Future<void> setBackgroundMode(bool active) async {
    if (_disposed || _backgroundMode == active) return;
    _backgroundMode = active;
    try {
      await _daemon.request('ui.set_visible', {'visible': !active});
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
  }
}
