import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/rdp/desktop_tools.dart';
import '../../application/rdp/rdp_clipboard_controller.dart';
import '../../application/session/session.dart';
import '../../application/session/session_controller.dart';
import '../components/app_icon.dart';
import '../navigation/app_notice.dart';
import '../shell/session_close_confirmation.dart';
import '../shell/workspace_visibility.dart';
import '../src/find_optional.dart';
import 'desktop_access_overlay.dart';
import 'rdp_desktop_panel.dart';
import 'rdp_window_platform.dart';

class _DesktopWindow(final Session session) {
  ui.FlutterView? view;
  Future<void>? opening;
  Future<void>? closing;
  bool visible = true;

  bool get busy => opening != null || closing != null;
  DesktopView? get desktop =>
      findOptional<DesktopTools>()?.attachedView(session.desktopSession!);
}

/// Keep the view anchor outside the workspace's Offstage, TickerMode and
/// visibility scopes. Hiding the main window must not suspend other windows.
class const RdpDesktopWindows({
  super.key,
  required final Future<void> Function() showMain,
  required final Widget child,
}) extends StatefulWidget {
  @override
  RdpDesktopWindowsState createState() => RdpDesktopWindowsState();
}

class RdpDesktopWindowsState extends State<RdpDesktopWindows> {
  final _platform = findOptional<RdpWindowPlatform>() ?? RdpWindowPlatform();
  final _sessions = Get.find<SessionController>();
  final _windows = <String, _DesktopWindow>{};
  final _clipboardFocus = RdpClipboardFocus();
  late final Worker _changes;
  int? _focused;
  bool _mainFocused = true;
  int _version = 0;

  bool get remoteFocused => _focused != null;

  bool closeFocused() {
    final id = _focused;
    if (id == null) return false;
    _event(id, 'close');
    return true;
  }

  Future<bool> activateExisting(String id) async {
    final window = _windows[id];
    if (window == null || !_connected(window)) return false;
    await window.opening;
    if (!mounted ||
        !identical(_windows[id], window) ||
        window.closing != null) {
      return false;
    }
    await _activate(window);
    return mounted && identical(_windows[id], window);
  }

  @override
  void initState() {
    super.initState();
    _platform.listen(_event);
    _changes = ever(_sessions.sessions, (_) {
      for (final window in _windows.values.toList()) {
        if (!_connected(window)) unawaited(_exit(window, retired: true));
      }
    });
  }

  void _refresh() {
    if (mounted) setState(() => _version++);
  }

  bool _connected(_DesktopWindow window) =>
      _sessions.boundSession(window.session) != null;

  void _event(int id, String event) {
    if (!mounted) return;
    final window = _windows.values
        .where((w) => w.view?.viewId == id)
        .firstOrNull;
    if (window == null) return;
    switch (event) {
      case 'close':
        unawaited(_exit(window, closeTab: true));
      case 'exit':
        unawaited(_exit(window, alreadyWindowed: true));
      case 'focus':
        _mainFocused = false;
        _focused = id;
        window.visible = true;
        _refresh();
      case 'blur':
      case 'hide':
        if (_focused == id) _focused = null;
        if (event == 'hide') {
          window.visible = false;
          // A pending first request still requires a visible target. An
          // existing grant keeps the remote surface available offstage.
          final desktop = window.desktop;
          if (desktop != null && !desktop.authorized) desktop.stop();
        }
        _refresh();
      case 'restore':
        window.visible = true;
        _refresh();
    }
  }

  void mainFocused() {
    if (_mainFocused) return;
    _mainFocused = true;
    _focused = null;
    _refresh();
  }

  Future<void> _showMain() async {
    final previous = _focused;
    try {
      await widget.showMain();
      if (mounted && (_focused == previous || _focused == null)) mainFocused();
    } on Object {
      // A failed foreground request must not strand a window mid-transition.
      if (mounted) AppNotice.error('无法显示主窗口，请重试'.tr);
    }
  }

  Future<void> enter(String id) async {
    final session = _sessions.sessionById(id);
    if (!mounted ||
        session == null ||
        session.phase != SessionPhase.ready ||
        session.kind != SessionKind.remoteDesktop ||
        session.desktopSession == null) {
      return;
    }
    final previous = _windows[id];
    if (previous != null) {
      if (identical(previous.session.desktopSession, session.desktopSession)) {
        if (!previous.busy) await _activate(previous);
        return;
      }
      // A reconnect can reuse a tab ID while the previous window is exiting.
      await _exit(previous, retired: true);
      if (!mounted ||
          _sessions.boundSession(session) == null ||
          _windows.containsKey(id)) {
        return;
      }
    }
    final window = _DesktopWindow(session);
    _windows[id] = window;
    window.desktop?.cancelPendingApproval();
    window.opening = _open(window);
    _refresh();
    try {
      await window.opening;
    } finally {
      window.opening = null;
      _refresh();
    }
  }

  Future<void> _open(_DesktopWindow window) async {
    final session = window.session;
    try {
      final view = await _platform.create(
        '${session.title} · ${session.host.serviceType.label} — PagaShell',
      );
      if (!mounted) {
        await _destroy(view);
        return;
      }
      window.view = view;
      if (!_connected(window) || window.closing != null) return;
      _refresh();
      await WidgetsBinding.instance.endOfFrame;
      if (!mounted || !_connected(window) || window.closing != null) return;
      if (!await _platform.action(view.viewId, 'show')) {
        throw StateError('Desktop fullscreen unavailable');
      }
    } on Object {
      if (!mounted) return;
      await _remove(window);
      if (mounted && _connected(window)) AppNotice.error('无法进入全屏，请重试'.tr);
    }
  }

  Future<void> _activate(_DesktopWindow window) async {
    final view = window.view;
    if (view == null || window.busy) return;
    try {
      if (await _platform.action(view.viewId, 'activate')) return;
    } on Object {
      // Restore the still-connected panel if the native view went away.
    }
    if (mounted) await _exit(window, retired: true);
  }

  Future<void> _exit(
    _DesktopWindow window, {
    bool closeTab = false,
    bool retired = false,
    bool alreadyWindowed = false,
  }) async {
    if (window.closing case final pending?) return pending;
    // A vanished native window can be retired while its desktop is still
    // connected. Only a close request or a stale engine ends that control.
    if (closeTab || !_connected(window)) {
      window.desktop?.stop();
    } else {
      window.desktop?.cancelPendingApproval();
    }
    window.closing = _leave(window, closeTab, retired, alreadyWindowed);
    _refresh();
    try {
      await window.closing;
    } finally {
      window.closing = null;
      _refresh();
    }
  }

  Future<void> _leave(
    _DesktopWindow window,
    bool closeTab,
    bool retired,
    bool alreadyWindowed,
  ) async {
    await window.opening;
    final id = window.session.id;
    if (!mounted || !identical(_windows[id], window)) return;
    final view = window.view;
    if (view != null && !alreadyWindowed && !retired && _connected(window)) {
      try {
        if (!await _platform.action(view.viewId, 'leave')) {
          throw StateError('Desktop still fullscreen');
        }
      } on Object {
        if (mounted && _connected(window)) {
          AppNotice.error('无法退出全屏，请重试'.tr);
          return;
        }
      }
    }
    if (!mounted) return;
    if (!retired && _connected(window)) {
      if (!closeTab) _sessions.activate(id);
      // Restore a minimized main window before waiting on the next frame.
      // A desktop embedder can suspend vsync when the last view is hidden.
      await _showMain();
    }
    if (!mounted) return;
    await _remove(window);
    if (mounted && !retired && closeTab && _connected(window)) {
      await requestSessionTabClose(_sessions, [id]);
    }
  }

  Future<void> _remove(_DesktopWindow window) async {
    final id = window.session.id;
    if (!identical(_windows[id], window)) return;
    _windows.remove(id);
    final view = window.view;
    if (_focused == view?.viewId) _focused = null;
    if (_windows.isEmpty) _mainFocused = true;
    _refresh();
    if (view == null) return;
    // The panel and its RenderObjects must migrate before native teardown.
    await WidgetsBinding.instance.endOfFrame;
    await _destroy(view);
  }

  Future<void> _destroy(ui.FlutterView view) async {
    try {
      await _platform.action(view.viewId, 'destroy');
    } on Object {
      // The runner also releases its windows on application shutdown.
    }
  }

  @override
  void dispose() {
    _changes.dispose();
    _platform.listen(null);
    for (final window in _windows.values) {
      if (window.view case final view?) unawaited(_destroy(view));
    }
    _windows.clear();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RdpFullscreenScope(
    windows: this,
    version: _version,
    child: ViewAnchor(
      view: _windows.isEmpty
          ? null
          : ViewCollection(
              views: [
                for (final window in _windows.values)
                  if (window.view case final view?)
                    View(
                      key: ObjectKey(view),
                      view: view,
                      child: Overlay(
                        initialEntries: [
                          OverlayEntry(
                            builder: (context) => RdpSessionView(
                              session: window.session,
                              active: true,
                              fullscreen: true,
                            ),
                          ),
                        ],
                      ),
                    ),
              ],
            ),
      child: Stack(
        fit: StackFit.expand,
        children: [
          widget.child,
          if (findOptional<DesktopTools>() case final tools?)
            DesktopBackgroundShares(
              tools,
              onShow: (id) async {
                if (!await activateExisting(id) && mounted) {
                  _sessions.activate(id);
                }
              },
            ),
        ],
      ),
    ),
  );
}

class const RdpFullscreenScope({
  super.key,
  required final RdpDesktopWindowsState windows,
  required final int version,
  required super.child,
}) extends InheritedWidget {
  static RdpDesktopWindowsState? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<RdpFullscreenScope>()?.windows;

  @override
  bool updateShouldNotify(RdpFullscreenScope oldWidget) =>
      version != oldWidget.version;
}

// Keep exactly one frame subscriber, texture, input queue and keyboard state
// across a reparent into another FlutterView or back into the original tab.
class const _PanelKey(super.value)
    extends GlobalObjectKey<State<RdpDesktopPanel>> {}

class const RdpSessionView({
  required final Session session,
  required final bool active,
  final bool fullscreen = false,
  super.key,
}) extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final windows = RdpFullscreenScope.maybeOf(context);
    final source = session.desktopSession!;
    final candidate = windows?._windows[session.id];
    final window = identical(candidate?.session.desktopSession, source)
        ? candidate
        : null;
    if (!fullscreen && windows != null && window?.view != null) {
      return _FullscreenPlaceholder(windows, window!, active);
    }
    if (fullscreen && window?.view == null) return const SizedBox.shrink();
    final controller = Get.find<SessionController>();
    return RdpDesktopPanel(
      key: _PanelKey(source),
      session: source,
      protocolLabel: session.host.serviceType.label,
      active: active && (!fullscreen || window!.visible),
      windowFocused: fullscreen
          ? windows!._focused == window!.view!.viewId
          : windows?._mainFocused ?? true,
      clipboardFocus: windows?._clipboardFocus,
      fullscreen: fullscreen,
      fullscreenBusy: window?.busy ?? false,
      onToggleFullscreen: windows == null
          ? null
          : () => unawaited(
              fullscreen ? windows._exit(window!) : windows.enter(session.id),
            ),
      onCloseFullscreenTab: fullscreen
          ? () => unawaited(windows!._exit(window!, closeTab: true))
          : null,
      onShowMain: fullscreen ? () => unawaited(windows!._showMain()) : null,
      onReconnectAudio:
          session.host.isRdp && controller.canReconnect(session.id)
          ? (enabled) => controller.reconnectDesktopAudio(
              session.id,
              source: source,
              enabled: enabled,
            )
          : null,
      onError: (message) =>
          controller.desktopFailed(session.id, message, source: source),
    );
  }
}

class const _FullscreenPlaceholder(
  final RdpDesktopWindowsState windows,
  final _DesktopWindow window,
  final bool active,
) extends StatefulWidget {
  @override
  State<_FullscreenPlaceholder> createState() => _FullscreenPlaceholderState();
}

class _FullscreenPlaceholderState extends State<_FullscreenPlaceholder>
    with WorkspaceVisibilityObserver {
  final _tools = findOptional<DesktopTools>();
  DesktopView? _view;

  @override
  void didUpdateWidget(_FullscreenPlaceholder oldWidget) {
    super.didUpdateWidget(oldWidget);
    onWorkspaceVisibilityChanged();
  }

  @override
  void onWorkspaceVisibilityChanged() {
    final next = workspaceVisible && widget.active
        ? widget.window.desktop
        : null;
    if (identical(next, _view)) return;
    if (_view case final old?) _tools?.setTabVisible(old, false);
    _view = next;
    if (next != null) _tools?.setTabVisible(next, true);
  }

  @override
  void dispose() {
    if (_view case final old?) _tools?.setTabVisible(old, false);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final window = widget.window;
    final windows = widget.windows;
    final colors = shadcn.Theme.of(context).colorScheme;
    final view = window.desktop;
    return Center(
      key: ValueKey('desktop-fullscreen-${window.session.id}'),
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            AppIcon(AppIcons.monitor, size: 38, color: colors.mutedForeground),
            const SizedBox(height: 16),
            Text(
              '当前画面已全屏显示'.tr,
              style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 6),
            Text(
              '${window.session.host.serviceType.label} · ${window.session.title}',
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              textAlign: TextAlign.center,
              style: TextStyle(color: colors.mutedForeground),
            ),
            const SizedBox(height: 20),
            Wrap(
              alignment: WrapAlignment.center,
              spacing: 10,
              runSpacing: 10,
              children: [
                shadcn.PrimaryButton(
                  key: const ValueKey('desktop-show-window'),
                  onPressed: window.busy
                      ? null
                      : () => unawaited(windows._activate(window)),
                  child: Text('定位全屏窗口'.tr),
                ),
                shadcn.OutlineButton(
                  key: const ValueKey('desktop-return-tab'),
                  onPressed: window.busy
                      ? null
                      : () => unawaited(windows._exit(window)),
                  child: Text('移回当前标签'.tr),
                ),
              ],
            ),
            if (view != null) DesktopAccessStatus(view, inTab: true),
          ],
        ),
      ),
    );
  }
}
