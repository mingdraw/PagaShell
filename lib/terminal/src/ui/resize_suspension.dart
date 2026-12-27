import 'package:flutter/widgets.dart';

/// 布局过渡动画期间暂缓向终端底层发送中间尺寸；允许嵌套且任一外层暂停即生效。
class const TerminalResizeSuspension({
  required final bool suspended,
  required final Widget child,
  super.key,
}) extends StatelessWidget {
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

class const _TerminalResizeSuspensionScope({
  required final bool suspended,
  required super.child,
}) extends InheritedWidget {
  @override
  bool updateShouldNotify(_TerminalResizeSuspensionScope oldWidget) =>
      suspended != oldWidget.suspended;
}
