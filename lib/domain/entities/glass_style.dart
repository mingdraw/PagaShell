/// 玻璃主题的调节参数。切换到其他主题时仍保留上次的选择。
class GlassStyle {
  const GlassStyle({this.opacityPercent = 68, this.blur = 18})
    : assert(opacityPercent >= minOpacity && opacityPercent <= 100),
      assert(blur >= 0 && blur <= maxBlur);

  // 给菜单和弹层保留底色，避免低模糊时文字与下层内容重叠。
  static const minOpacity = 35;
  static const maxBlur = 40;

  final int opacityPercent;
  final int blur;

  GlassStyle copyWith({int? opacityPercent, int? blur}) => GlassStyle(
    opacityPercent: (opacityPercent ?? this.opacityPercent).clamp(
      minOpacity,
      100,
    ),
    blur: (blur ?? this.blur).clamp(0, maxBlur),
  );

  factory GlassStyle.fromJson(Object? json) {
    if (json is! Map<String, dynamic>) return const GlassStyle();
    final opacity = json['opacityPercent'];
    final blur = json['blur'];
    return const GlassStyle().copyWith(
      opacityPercent: opacity is int ? opacity : null,
      blur: blur is int ? blur : null,
    );
  }

  Map<String, Object> toJson() => {
    'opacityPercent': opacityPercent,
    'blur': blur,
  };

  @override
  bool operator ==(Object other) =>
      other is GlassStyle &&
      other.opacityPercent == opacityPercent &&
      other.blur == blur;

  @override
  int get hashCode => Object.hash(opacityPercent, blur);
}
