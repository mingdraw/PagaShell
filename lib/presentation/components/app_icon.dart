import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import 'app_icons.dart';

export 'app_icons.dart';

/// 应用矢量图标：沿用 shadcn 控件提供的尺寸、前景色和禁用透明度。
///
/// 通过 [SvgTheme.currentColor] 直接着色的矢量路径跳过 `ColorFilter` 触发的
/// `saveLayer` 离屏光栅化，并将绘制尺寸与原点吸附到物理像素网格，避免 Windows
/// 125%/150% 非整数缩放下小图标发虚。
class AppIcon extends StatelessWidget {
  const AppIcon(
    this.icon, {
    this.size,
    this.color,
    this.semanticLabel,
    super.key,
  });

  const AppIcon.refresh({
    required bool loading,
    AppIcons idleIcon = AppIcons.refreshCw,
    this.size,
    this.color,
    this.semanticLabel,
    super.key,
  }) : icon = loading ? AppIcons.hourglass : idleIcon;

  final AppIcons icon;
  final double? size;
  final Color? color;
  final String? semanticLabel;

  static double _snapDimension(double dimension, double devicePixelRatio) {
    if (devicePixelRatio <= 0 || !dimension.isFinite) return dimension;
    final floored = (dimension * devicePixelRatio + 1e-6).floorToDouble();
    if (floored <= 0) return dimension;
    return floored / devicePixelRatio;
  }

  static bool _cacheSized = false;
  static void _ensureSvgCacheCapacity() {
    if (_cacheSized) return;
    _cacheSized = true;
    if (svg.cache.maximumSize < 1024) {
      svg.cache.maximumSize = 1024;
    }
  }

  @override
  Widget build(BuildContext context) {
    _ensureSvgCacheCapacity();
    final theme = IconTheme.of(context);
    final dimension = size ?? theme.size ?? 24;
    final foreground =
        color ?? theme.color ?? shadcn.Theme.of(context).colorScheme.foreground;
    final opacity = theme.opacity ?? 1;
    final effectiveColor = opacity == 1
        ? foreground
        : foreground.withValues(alpha: foreground.a * opacity);
    final dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 1;
    final paintDimension = _snapDimension(dimension, dpr);
    final image = ExcludeSemantics(
      child: SizedBox.square(
        dimension: dimension,
        child: Center(
          child: _PixelSnappedPaint(
            devicePixelRatio: dpr,
            child: SvgPicture.string(
              icon.svg,
              width: paintDimension,
              height: paintDimension,
              alignment: Alignment.center,
              theme: SvgTheme(currentColor: effectiveColor),
            ),
          ),
        ),
      ),
    );
    return semanticLabel == null
        ? image
        : Semantics(label: semanticLabel, image: true, child: image);
  }
}

class _PixelSnappedPaint extends SingleChildRenderObjectWidget {
  const _PixelSnappedPaint({required this.devicePixelRatio, super.child});

  final double devicePixelRatio;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderPixelSnappedPaint(devicePixelRatio);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderPixelSnappedPaint renderObject,
  ) {
    renderObject.devicePixelRatio = devicePixelRatio;
  }
}

class _RenderPixelSnappedPaint extends RenderProxyBox {
  _RenderPixelSnappedPaint(this._devicePixelRatio);

  double _devicePixelRatio;
  set devicePixelRatio(double value) {
    if (_devicePixelRatio == value) return;
    _devicePixelRatio = value;
    markNeedsPaint();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final currentChild = child;
    if (currentChild == null) return;
    final dpr = _devicePixelRatio;
    if (dpr <= 0 || !dpr.isFinite) {
      context.paintChild(currentChild, offset);
      return;
    }
    final translation = MatrixUtils.getAsTranslation(getTransformTo(null));
    if (translation != null) {
      final dx = (translation.dx * dpr).roundToDouble() / dpr - translation.dx;
      final dy = (translation.dy * dpr).roundToDouble() / dpr - translation.dy;
      context.paintChild(currentChild, offset.translate(dx, dy));
      return;
    }
    final snapped = Offset(
      (offset.dx * dpr).roundToDouble() / dpr,
      (offset.dy * dpr).roundToDouble() / dpr,
    );
    context.paintChild(currentChild, snapped);
  }
}
