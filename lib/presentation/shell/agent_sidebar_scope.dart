import 'package:flutter/widgets.dart';

/// 协调标准模式和 AI 模式的侧栏、工作区与对话入口。
class const AgentSidebarScope({
  required final bool sidebarHiddenForSpace,
  required final Future<void> Function() showSidebar,
  final Future<void> Function()? toggleSidebar,
  final VoidCallback? showAgent,
  final VoidCallback? showWorkspace,
  final bool workspaceVisible = true,
  final ValueChanged<String>? onQuoteTerminalSelection,
  required super.child,
  super.key,
}) extends InheritedWidget {
  bool get isAiMode => showAgent != null;

  static AgentSidebarScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<AgentSidebarScope>();

  static AgentSidebarScope? read(BuildContext context) =>
      context.getInheritedWidgetOfExactType<AgentSidebarScope>();

  @override
  bool updateShouldNotify(AgentSidebarScope oldWidget) =>
      oldWidget.sidebarHiddenForSpace != sidebarHiddenForSpace ||
      oldWidget.workspaceVisible != workspaceVisible ||
      oldWidget.showAgent != showAgent ||
      oldWidget.showWorkspace != showWorkspace ||
      oldWidget.toggleSidebar != toggleSidebar ||
      oldWidget.onQuoteTerminalSelection != onQuoteTerminalSelection;
}
