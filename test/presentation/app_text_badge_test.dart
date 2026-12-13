import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pagashell/presentation/components/app_text_badge.dart';
import 'package:pagashell/presentation/theme/app_theme.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

void main() {
  for (final secondary in [false, true]) {
    testWidgets('只读徽标沿用${secondary ? '次要' : '轮廓'}徽标的尺寸、字体和悬停样式，不创建按钮和焦点', (
      tester,
    ) async {
      const dot = SizedBox.square(dimension: 6);
      const label = '运行中';
      await tester.pumpWidget(
        shadcn.ShadcnApp(
          theme: AppTheme.shadcnLight,
          home: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (secondary)
                  const shadcn.SecondaryBadge(child: Text('RDP'))
                else
                  const shadcn.OutlineBadge(
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [dot, SizedBox(width: 6), Text(label)],
                    ),
                  ),
                if (secondary)
                  const AppTextBadge.secondary('RDP')
                else
                  const AppTextBadge(label, leading: dot),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final badge = find.byType(AppTextBadge);
      final original = find.byType(
        secondary ? shadcn.SecondaryBadge : shadcn.OutlineBadge,
      );
      Finder inside(Finder root, Type type) =>
          find.descendant(of: root, matching: find.byType(type));
      TextStyle? style(Finder root) => tester
          .renderObject<RenderParagraph>(inside(root, RichText))
          .text
          .style;
      expect(tester.getSize(badge), tester.getSize(original));
      expect(style(badge)?.fontSize, style(original)?.fontSize);
      expect(style(badge)?.fontWeight, style(original)?.fontWeight);
      expect(style(badge)?.color, style(original)?.color);
      expect(inside(badge, shadcn.Button), findsNothing);
      expect(inside(badge, Focus), findsNothing);

      Decoration decoration() =>
          tester.widget<DecoratedBox>(inside(badge, DecoratedBox)).decoration;
      final idle = decoration();
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer();
      await mouse.moveTo(tester.getCenter(badge));
      await tester.pumpAndSettle();
      expect(decoration(), isNot(idle));
      expect(tester.getSize(badge), tester.getSize(original));
      await mouse.moveTo(Offset.zero);
      await tester.pumpAndSettle();
      expect(decoration(), idle);
      await mouse.removePointer();
    });
  }
}
