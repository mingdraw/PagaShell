import 'package:flutter/widgets.dart';

/// 布局过渡动画期间暂缓向终端底层发送中间尺寸；允许嵌套且任一外层暂停即生效。
class TerminalResizeSuspension extends StatelessWidget {
  const TerminalResizeSuspension({
    required this.suspended,
    required this.child,
    super.key,
  });

  final bool suspended;
  final Widget child;

  static bool of(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<_TerminalResizeSuspensionScope>()
          ?.suspended ??
      false;

  @override
  Widget build(BuildContext context) {
    final effective = suspended || of(context);
    return _TerminalResizeSuspensionScope(suspended: effective, child: child);
  }
}

class _TerminalResizeSuspensionScope extends InheritedWidget {
  const _TerminalResizeSuspensionScope({
    required this.suspended,
    required super.child,
  });

  final bool suspended;

  @override
  bool updateShouldNotify(_TerminalResizeSuspensionScope oldWidget) =>
      suspended != oldWidget.suspended;
}
