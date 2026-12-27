final class const WindowPlacement({
  required final int x,
  required final int y,
  required final int width,
  required final int height,
  required final bool maximized,
}) {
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
