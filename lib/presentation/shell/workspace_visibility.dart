import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/widgets.dart';

/// Provides the window's visibility independently of the selected tab.
class const WorkspaceVisibility({
  required final ValueListenable<bool> notifier,
  required super.child,
  super.key,
}) extends InheritedWidget {
  @override
  bool updateShouldNotify(WorkspaceVisibility oldWidget) =>
      notifier != oldWidget.notifier;
}

/// Stops polling immediately, even if Flutter cannot build a hidden window.
mixin WorkspaceVisibilityObserver<W extends StatefulWidget> on State<W> {
  ValueListenable<bool>? _visibility;

  bool get workspaceVisible => _visibility?.value ?? false;

  void onWorkspaceVisibilityChanged();

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 初次解析依赖前不采样。独立面板没有窗口通知源时视为始终可见。
    final visibility =
        context
            .dependOnInheritedWidgetOfExactType<WorkspaceVisibility>()
            ?.notifier ??
        const AlwaysStoppedAnimation(true);
    if (identical(visibility, _visibility)) return;
    _visibility?.removeListener(onWorkspaceVisibilityChanged);
    _visibility = visibility;
    visibility.addListener(onWorkspaceVisibilityChanged);
    onWorkspaceVisibilityChanged();
  }

  @override
  void dispose() {
    _visibility?.removeListener(onWorkspaceVisibilityChanged);
    super.dispose();
  }
}
