import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

/// 用实际渲染的前景色和背景色检查最亮的桌面，包含 shadcn 的默认文本样式。
void expectGlassTooltip(
  WidgetTester tester,
  List<Finder> labels, {
  required bool blurred,
}) {
  final tooltip = find.byType(shadcn.TooltipContainer);
  expect(tooltip, findsOneWidget);
  final background = tester
      .widgetList<DecoratedBox>(
        find.descendant(of: tooltip, matching: find.byType(DecoratedBox)),
      )
      .map((box) => box.decoration)
      .whereType<BoxDecoration>()
      .map((decoration) => decoration.color)
      .whereType<Color>()
      .firstWhere((color) => color.a > 0);
  final fill = Color.alphaBlend(background, const Color(0xFFFFFFFF));
  for (final label in labels) {
    final text = find.descendant(of: tooltip, matching: label);
    expect(text, findsOneWidget);
    final paragraph = tester.renderObject<RenderParagraph>(text);
    final ink = Color.alphaBlend(paragraph.text.style!.color!, fill);
    expect(
      (ink.computeLuminance() + .05) / (fill.computeLuminance() + .05),
      greaterThanOrEqualTo(4.5),
      reason: label.toString(),
    );
  }
  final blur = find.descendant(
    of: tooltip,
    matching: find.byType(BackdropFilter),
  );
  expect(background.a, blurred ? lessThan(1) : equals(1));
  expect(blur, blurred ? findsOneWidget : findsNothing);
}
