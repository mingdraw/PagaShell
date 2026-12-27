import 'package:flutter/widgets.dart';

class const AppBrandIcon({required final double size, super.key})
    extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final pixels = size * MediaQuery.devicePixelRatioOf(context);
    // Workbench and About share one decoded icon per scale tier.
    final decodeWidth = pixels <= 64 ? 64 : (pixels <= 128 ? 128 : 256);
    return Image.asset(
      'assets/branding/app_icon_256.png',
      width: size,
      height: size,
      cacheWidth: decodeWidth,
      fit: BoxFit.contain,
      excludeFromSemantics: true,
    );
  }
}
