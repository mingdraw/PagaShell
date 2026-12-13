import 'package:flutter/widgets.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

/// 仅用于没有点击操作的文字徽标。沿用 shadcn 样式和悬停反馈。
class AppTextBadge extends StatefulWidget {
  const AppTextBadge(this.text, {this.style, this.leading, super.key})
    : _button = const shadcn.ButtonStyle.outline(
        size: shadcn.ButtonSize.small,
        density: shadcn.ButtonDensity.dense,
      );

  const AppTextBadge.secondary(this.text, {this.style, this.leading, super.key})
    : _button = const shadcn.ButtonStyle.secondary(
        size: shadcn.ButtonSize.small,
        density: shadcn.ButtonDensity.dense,
      );

  final shadcn.ButtonStyle _button;
  final String text;
  final TextStyle? style;
  final Widget? leading;

  @override
  State<AppTextBadge> createState() => _AppTextBadgeState();
}

class _AppTextBadgeState extends State<AppTextBadge> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final states = _hovered
        ? const {WidgetState.hovered}
        : const <WidgetState>{};
    final style = widget._button;
    final textStyle = style
        .textStyle(context, states)
        .copyWith(fontWeight: FontWeight.w500);
    final label = Text(widget.text, style: textStyle.merge(widget.style));
    return MouseRegion(
      cursor: style.mouseCursor(context, states),
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: TweenAnimationBuilder<Decoration?>(
        duration: shadcn.kDefaultDuration,
        tween: DecorationTween(end: style.decoration(context, states)),
        builder: (_, decoration, child) =>
            DecoratedBox(decoration: decoration!, child: child),
        child: Padding(
          padding: style.padding(context, states),
          child: widget.leading == null
              ? label
              : Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 6,
                  children: [widget.leading!, label],
                ),
        ),
      ),
    );
  }
}
