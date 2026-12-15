import 'dart:math' as math;
import 'dart:ui' show PointMode;

import 'package:flutter/widgets.dart';

import '../../theme/app_theme.dart';

/// 装饰层独立绘制，滚动或悬停在服务上时不需要重复绘制背景。
class WelcomeBackdrop extends StatelessWidget {
  const WelcomeBackdrop({super.key});

  @override
  Widget build(BuildContext context) => IgnorePointer(
    child: RepaintBoundary(
      child: CustomPaint(
        painter: _BackdropPainter(
          AppTheme.background(context),
          AppTheme.welcomeBackdropGlow(context),
          AppTheme.welcomeBackdropSecondaryGlow(context),
          AppTheme.welcomeBackdropDot(context),
        ),
      ),
    ),
  );
}

class _BackdropPainter extends CustomPainter {
  const _BackdropPainter(this.background, this.mint, this.blue, this.dot);
  final Color background;
  final Color mint;
  final Color blue;
  final Color dot;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final bounds = Offset.zero & size;
    final radius = math.min(size.longestSide * 0.62, 700.0);
    final origin = Offset(size.width * 0.63, size.height * 0.17);
    Shader fade(Color color, Offset center) =>
        RadialGradient(colors: [color, color.withValues(alpha: 0)])
            .createShader(Rect.fromCircle(center: center, radius: radius));

    canvas.drawRect(bounds, Paint()..shader = fade(mint, origin));
    canvas.drawRect(
      bounds,
      Paint()..shader = fade(blue, Offset(size.width * 0.18, 0)),
    );
    const step = 22.0;
    canvas.drawPoints(
      PointMode.points,
      [
        for (var x = step / 2; x < size.width; x += step)
          for (
            var y = step / 2;
            y < math.min(size.height, origin.dy + radius);
            y += step
          )
            Offset(x, y),
      ],
      Paint()
        ..strokeCap = StrokeCap.round
        ..strokeWidth = 1.5
        ..shader = fade(dot, origin),
    );

    // 页顶从激活标签的底色过渡到欢迎页的光晕，避免交界处出现色带。
    final top = Rect.fromLTWH(0, 0, size.width, AppTheme.sessionTabBarHeight);
    canvas.drawRect(
      top,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [background, background.withValues(alpha: 0)],
        ).createShader(top),
    );
  }

  @override
  bool shouldRepaint(_BackdropPainter oldDelegate) =>
      oldDelegate.background != background ||
      oldDelegate.mint != mint ||
      oldDelegate.blue != blue ||
      oldDelegate.dot != dot;
}

/// 用应用图标的终端提示符和连线绘制服务器插图，不依赖位图或持续运行的动画。
class WelcomeNetworkArt extends StatelessWidget {
  const WelcomeNetworkArt({super.key});

  @override
  Widget build(BuildContext context) => IgnorePointer(
    child: RepaintBoundary(
      child: FittedBox(
        alignment: Alignment.centerRight,
        child: CustomPaint(
          size: const Size(288, 106),
          painter: _NetworkPainter(
            AppTheme.welcomePanel(context),
            AppTheme.welcomeAccent(context),
            AppTheme.welcomeLocalTerminalAccent(context),
          ),
        ),
      ),
    ),
  );
}

class _NetworkPainter extends CustomPainter {
  const _NetworkPainter(this.surface, this.mint, this.blue);

  final Color surface;
  final Color mint;
  final Color blue;

  @override
  void paint(Canvas canvas, Size size) {
    final bounds = Offset.zero & size;
    final pen = Paint()
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;
    final fill = Paint();
    final grid = Paint()
      ..strokeWidth = 0.75
      ..shader =
          RadialGradient(
            colors: [mint.withValues(alpha: 0.2), mint.withValues(alpha: 0)],
          ).createShader(
            Rect.fromCenter(center: bounds.center, width: 280, height: 280),
          );
    canvas.save();
    canvas.clipRect(bounds);
    for (var i = -7; i < 14; i++) {
      final y = i * 20.0;
      canvas.drawLine(Offset(0, y), Offset(288, y + 144), grid);
      canvas.drawLine(Offset(0, y), Offset(288, y - 144), grid);
    }

    void route(Color color, List<Offset> points) {
      final path = Path()..addPolygon(points, false);
      canvas.drawPath(
        path,
        pen
          ..strokeWidth = 1.35
          ..color = color.withValues(alpha: 0.58),
      );
      final end = points.last;
      canvas.drawCircle(end, 5, fill..color = color.withValues(alpha: 0.12));
      canvas.drawCircle(end, 2.25, fill..color = color);
    }

    route(mint, const [
      Offset(166, 72),
      Offset(110, 44),
      Offset(58, 70),
      Offset(26, 54),
    ]);
    route(blue, const [Offset(163, 69), Offset(114, 93.5), Offset(71, 72)]);
    route(mint, const [Offset(161, 72), Offset(242, 31.5), Offset(273, 47)]);
    route(blue, const [Offset(176, 69), Offset(224, 93), Offset(259, 75.5)]);
    route(mint, const [Offset(169, 65), Offset(99, 30), Offset(67, 46)]);

    // 同一菱形平面沿竖直方向叠放，前面板留出指示灯的高度。
    void slab(
      Offset center,
      double w,
      double depth,
      Color color, {
      bool server = false,
    }) {
      final h = w / 2;
      final tint = Color.lerp(surface, color, 0.06)!;
      final edge = color.withValues(alpha: 0.55);
      canvas.save();
      canvas.translate(center.dx, center.dy);
      final side = Path()
        ..moveTo(-w, 0)
        ..lineTo(-w, depth - 2)
        ..quadraticBezierTo(-w, depth, -w + 3, depth + 1.5)
        ..lineTo(-3, h + depth - 1.5)
        ..quadraticBezierTo(0, h + depth, 3, h + depth - 1.5)
        ..lineTo(w - 3, depth + 1.5)
        ..quadraticBezierTo(w, depth, w, depth - 2)
        ..lineTo(w, 0)
        ..close();
      canvas.drawPath(side, fill..color = tint);
      canvas.drawPath(
        side,
        fill
          ..shader = LinearGradient(
            colors: [
              color.withValues(alpha: 0.2),
              color.withValues(alpha: 0.02),
            ],
          ).createShader(side.getBounds()),
      );
      fill.shader = null;
      canvas.drawPath(
        side,
        pen
          ..color = edge
          ..strokeWidth = 1,
      );
      final top = Path()
        ..moveTo(-w + 3, -2)
        ..lineTo(-3, -h + 1.5)
        ..quadraticBezierTo(0, -h, 3, -h + 1.5)
        ..lineTo(w - 3, -2)
        ..quadraticBezierTo(w + 3, 0, w - 3, 2)
        ..lineTo(3, h - 1.5)
        ..quadraticBezierTo(0, h, -3, h - 1.5)
        ..lineTo(-w + 3, 2)
        ..quadraticBezierTo(-w - 3, 0, -w + 3, -2)
        ..close();
      canvas.drawPath(top, fill..color = Color.lerp(surface, color, 0.18)!);
      canvas.drawPath(top, pen..color = color.withValues(alpha: 0.8));
      if (server) {
        for (final x in [10.0, 15.0, 20.0]) {
          canvas.drawCircle(
            Offset(x, h - x / 2 + depth / 2),
            1.25,
            fill..color = color,
          );
        }
        canvas.drawLine(
          Offset(-w + 8, 4 + depth / 2),
          Offset(-w + 19, 9.5 + depth / 2),
          pen
            ..color = color.withValues(alpha: 0.72)
            ..strokeWidth = 1.8,
        );
      }
      canvas.restore();
    }

    slab(const Offset(99, 24), 11, 7, mint);
    slab(const Offset(243, 23), 15, 9, blue);
    slab(const Offset(68, 65), 19, 8, blue);
    slab(const Offset(224, 87), 10, 6, mint);
    for (var i = 2; i >= 0; i--) {
      slab(Offset(167, 27 + i * 15.0), 42, 11, mint, server: true);
    }
    final prompt = Path()
      ..moveTo(154, 21)
      ..lineTo(164, 27)
      ..lineTo(154, 33)
      ..moveTo(168, 33)
      ..lineTo(179, 33);
    canvas.drawPath(
      prompt,
      pen
        ..color = mint
        ..strokeWidth = 2.8,
    );
    canvas.restore();
  }

  @override
  bool shouldRepaint(_NetworkPainter oldDelegate) =>
      oldDelegate.surface != surface ||
      oldDelegate.mint != mint ||
      oldDelegate.blue != blue;
}
