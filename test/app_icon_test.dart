import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:get/get.dart';
import 'package:pagashell/presentation/theme/app_theme.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'support/shadcn_test_app.dart';

void main() {
  tearDown(Get.reset);

  for (final (label, theme) in [
    ('浅色', AppTheme.shadcnLight),
    ('深色', AppTheme.shadcnDark),
  ]) {
    testWidgets('$label主题下全部 SVG 图标在紧凑尺寸中正常渲染且不触发 ColorFilter 离屏层', (
      tester,
    ) async {
      await tester.pumpWidget(
        ShadcnTestApp(
          theme: theme,
          home: Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              for (final icon in AppIcons.values) AppIcon(icon, size: 16),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(SvgPicture), findsNWidgets(AppIcons.values.length));
      for (final icon in tester.widgetList<SvgPicture>(
        find.byType(SvgPicture),
      )) {
        expect(icon.colorFilter, isNull);
        final loader = icon.bytesLoader as SvgStringLoader;
        expect(loader.theme?.currentColor, theme.colorScheme.foreground);
        expect(icon.width, 16);
        expect(icon.height, 16);
      }
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('SVG 图标继承 IconTheme 并合并前景透明度', (tester) async {
    const color = Color(0xFF336699);
    await tester.pumpWidget(
      const ShadcnTestApp(
        home: Center(
          child: IconTheme(
            data: IconThemeData(size: 18, color: color, opacity: 0.4),
            child: AppIcon(AppIcons.server),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final icon = tester.widget<SvgPicture>(find.byType(SvgPicture));
    final loader = icon.bytesLoader as SvgStringLoader;
    expect(icon.colorFilter, isNull);
    expect(icon.width, 18);
    expect(icon.height, 18);
    expect(loader.theme?.currentColor, color.withValues(alpha: 0.4));
    expect(tester.getSize(find.byType(SvgPicture)), const Size.square(18));
    expect(tester.takeException(), isNull);
  });

  for (final icon in [AppIcons.panelLeftClose, AppIcons.statusCpu]) {
    testWidgets('${icon.name} 保留着色图形与透明背景', (tester) async {
      final boundaryKey = GlobalKey();
      const tint = Color(0xFF2288EE);
      await tester.pumpWidget(
        ShadcnTestApp(
          home: Center(
            child: RepaintBoundary(
              key: boundaryKey,
              child: AppIcon(icon, size: 24, color: tint),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final boundary =
          boundaryKey.currentContext!.findRenderObject()!
              as RenderRepaintBoundary;
      await tester.runAsync(() async {
        final image = await boundary.toImage(pixelRatio: 1);
        try {
          final rgba = (await image.toByteData(
            format: ui.ImageByteFormat.rawRgba,
          ))!;
          var tintedPixels = 0;
          var transparentPixels = 0;
          for (var i = 0; i < rgba.lengthInBytes; i += 4) {
            final a = rgba.getUint8(i + 3);
            if (a == 0) {
              transparentPixels++;
            } else if (rgba.getUint8(i + 2) > rgba.getUint8(i)) {
              tintedPixels++;
            }
          }
          expect(tintedPixels, greaterThan(0));
          expect(transparentPixels, greaterThan(0));
        } finally {
          image.dispose();
        }
      });
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('125% 非整数缩放下图标尺寸吸附到整物理像素并保持外框与居中', (tester) async {
    tester.view.devicePixelRatio = 1.25;
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      const ShadcnTestApp(
        home: Center(
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              AppIcon(AppIcons.x, size: 15),
              AppIcon(AppIcons.settings, size: 16),
              AppIcon(AppIcons.search, size: 13),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final svgs = tester
        .widgetList<SvgPicture>(find.byType(SvgPicture))
        .toList();
    // 15 * 1.25 = 18.75 -> 18px (14.4), 16 * 1.25 = 20px (16.0), 13 * 1.25 = 16.25 -> 16px (12.8)
    expect(svgs[0].width, closeTo(14.4, 1e-6));
    expect(svgs[1].width, closeTo(16.0, 1e-6));
    expect(svgs[2].width, closeTo(12.8, 1e-6));
    expect(tester.getSize(find.byType(AppIcon).first), const Size.square(15));
    expect(tester.takeException(), isNull);
  });

  testWidgets('窗口按钮的紧约束不拉伸 SVG 且保留无障碍名称', (tester) async {
    final semantics = tester.ensureSemantics();
    try {
      await tester.pumpWidget(
        const ShadcnTestApp(
          home: Center(
            child: SizedBox(
              width: 44,
              height: 36,
              child: AppIcon(
                AppIcons.x,
                size: 15,
                color: shadcn.Colors.red,
                semanticLabel: '关闭窗口',
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.getSize(find.byType(SvgPicture)), const Size.square(15));
      expect(
        tester.getCenter(find.byType(SvgPicture)),
        tester.getCenter(find.byType(AppIcon)),
      );
      expect(find.bySemanticsLabel('关闭窗口'), findsOneWidget);
      expect(tester.takeException(), isNull);
    } finally {
      semantics.dispose();
    }
  });
}
