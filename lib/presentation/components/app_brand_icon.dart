import 'package:flutter/widgets.dart';

class AppBrandIcon extends StatelessWidget {
  const AppBrandIcon({required this.size, super.key});

  final double size;

  @override
  Widget build(BuildContext context) => Image.asset(
    'assets/branding/app_icon_256.png',
    width: size,
    height: size,
    fit: BoxFit.contain,
    excludeFromSemantics: true,
  );
}
