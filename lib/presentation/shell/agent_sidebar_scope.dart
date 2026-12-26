import 'package:flutter/widgets.dart';

/// 协调标准模式和 AI 模式的侧栏、工作区与对话入口。
class AgentSidebarScope extends InheritedWidget {
  const AgentSidebarScope({
    required this.sidebarHiddenForSpace,
    required this.showSidebar,
    this.toggleSidebar,
    this.showAgent,
    this.showWorkspace,
    this.workspaceVisible = true,
    this.onQuoteTerminalSelection,
    required super.child,
    super.key,
  });

  final bool sidebarHiddenForSpace;
  final Future<void> Function() showSidebar;
  final Future<void> Function()? toggleSidebar;
  final VoidCallback? showAgent;
  final VoidCallback? showWorkspace;
  bool get isAiMode => showAgent != null;
  final bool workspaceVisible;
  final ValueChanged<String>? onQuoteTerminalSelection;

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
