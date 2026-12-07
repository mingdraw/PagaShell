final class WindowPlacement {
  const WindowPlacement({
    required this.x,
    required this.y,
    required this.width,
    required this.height,
    required this.maximized,
  });

  final int x;
  final int y;
  final int width;
  final int height;
  final bool maximized;

  static WindowPlacement? fromJson(Object? data) {
    if (data
        case {
          'x': final int x,
          'y': final int y,
          'width': final int width,
          'height': final int height,
          'maximized': final bool maximized,
        }
        when width > 0 && height > 0) {
      return WindowPlacement(
        x: x,
        y: y,
        width: width,
        height: height,
        maximized: maximized,
      );
    }
    return null;
  }

  Map<String, Object> toJson() => {
    'x': x,
    'y': y,
    'width': width,
    'height': height,
    'maximized': maximized,
  };
}
