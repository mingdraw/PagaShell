import 'dart:async';
import 'dart:math' show Rectangle, max;

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../../application/settings/settings_controller.dart';
import '../../../domain/window/app_window.dart';
import '../../components/app_icon.dart';
import '../../components/app_icon_button.dart';
import '../../components/app_list_row.dart';
import '../../navigation/app_notice.dart';
import '../../theme/app_theme.dart';
import '../agent_sidebar_scope.dart';

/// 左右侧栏使用同一组 Fluent 图标，收起时填充对应的一边。
class SidebarToggleIcon extends StatelessWidget {
  const SidebarToggleIcon({
    required this.visible,
    this.right = false,
    super.key,
  });

  final bool visible;
  final bool right;

  @override
  Widget build(BuildContext context) {
    final icon = SizedBox.square(
      dimension: AppTheme.sidebarIconSize,
      child: Stack(
        alignment: Alignment.center,
        children: [
          const AppIcon(AppIcons.panelLeftClose, size: 16),
          AnimatedOpacity(
            key: ValueKey(
              right ? 'workspace-toggle-fill' : 'sidebar-toggle-fill',
            ),
            opacity: visible ? 0 : 1,
            duration: MediaQuery.disableAnimationsOf(context)
                ? Duration.zero
                : AppTheme.sidebarTransitionDuration,
            curve: Curves.easeInOutCubic,
            child: const AppIcon(AppIcons.panelLeftOpen, size: 16),
          ),
        ],
      ),
    );
    return right ? Transform.flip(flipX: true, child: icon) : icon;
  }
}

class SidebarToggleButton extends StatelessWidget {
  const SidebarToggleButton({super.key});

  @override
  Widget build(BuildContext context) {
    final settings = Get.find<SettingsController>();
    final agentSidebar = AgentSidebarScope.maybeOf(context);
    return Obx(() {
      final visible =
          settings.sidebarVisible.value &&
          !(agentSidebar?.sidebarHiddenForSpace ?? false);
      return AppIconButton(
        key: const ValueKey('sidebar-toggle'),
        semanticLabel: (visible ? '隐藏侧边栏' : '显示侧边栏').tr,
        tooltip: (visible ? '隐藏侧边栏' : '显示侧边栏').tr,
        icon: SidebarToggleIcon(visible: visible),
        onPressed: () async {
          try {
            if (agentSidebar?.sidebarHiddenForSpace ?? false) {
              await agentSidebar!.showSidebar();
            } else {
              await settings.setSidebarVisible(!visible);
            }
          } on Object {
            AppNotice.error('保存失败，请重试'.tr);
          }
        },
      );
    });
  }
}

/// 顶部图标使用统一的点击尺寸，与平台窗口按钮垂直对齐。
class WindowHeaderButton extends StatelessWidget {
  const WindowHeaderButton({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: AppTheme.windowToolbarButtonSize,
    child: WindowDragBlocker(child: child),
  );
}

/// 只覆盖空白区域，避免窗口拖拽抢占标签、关闭按钮或侧栏开关的手势。
class WindowDragArea extends StatelessWidget {
  const WindowDragArea({super.key});

  @override
  Widget build(BuildContext context) {
    final platform = shadcn.Theme.of(context).platform;
    final isMac = platform == TargetPlatform.macOS;
    final onRelease = platform == TargetPlatform.windows;
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onSecondaryTapDown: isMac || onRelease
          ? null
          : (details) => Get.find<AppWindow>().showSystemMenu(
              details.globalPosition.dx,
              details.globalPosition.dy,
            ),
      onSecondaryTapUp: !isMac && onRelease
          ? (details) => Get.find<AppWindow>().showSystemMenu(
              details.globalPosition.dx,
              details.globalPosition.dy,
            )
          : null,
      onPanStart: (_) => unawaited(_startWindowDrag(context)),
      onDoubleTap: _toggleWindowMaximize,
      child: const SizedBox.expand(),
    );
  }
}

/// Tab Pane 的空白区域支持拖窗及双击缩放，交互控件在手势竞争前被排除。
class WindowDragRegion extends StatelessWidget {
  const WindowDragRegion({
    required this.height,
    required this.child,
    super.key,
  });

  final double height;
  final Widget child;

  bool _acceptsPointer(BuildContext context, PointerDownEvent event) {
    final box = context.findRenderObject();
    if (box is! RenderBox) return false;
    final local = box.globalToLocal(event.position);
    if (local.dy < 0 || local.dy >= height) return false;
    final result = HitTestResult();
    RendererBinding.instance.hitTestInView(
      result,
      event.position,
      event.viewId,
    );
    return !result.path.any(
      (entry) =>
          entry.target is RenderMetaData &&
          (entry.target as RenderMetaData).metaData ==
              _WindowDragHitTest.blocked,
    );
  }

  @override
  Widget build(BuildContext context) {
    final platform = shadcn.Theme.of(context).platform;
    return RawGestureDetector(
      behavior: HitTestBehavior.translucent,
      gestures: {
        _WindowPanGestureRecognizer:
            GestureRecognizerFactoryWithHandlers<_WindowPanGestureRecognizer>(
              () => _WindowPanGestureRecognizer(debugOwner: this),
              (recognizer) {
                recognizer.acceptsPointer = (event) =>
                    _acceptsPointer(context, event);
                recognizer.onStart = (_) =>
                    unawaited(_startWindowDrag(context));
              },
            ),
        _WindowDoubleTapGestureRecognizer:
            GestureRecognizerFactoryWithHandlers<
              _WindowDoubleTapGestureRecognizer
            >(() => _WindowDoubleTapGestureRecognizer(debugOwner: this), (
              recognizer,
            ) {
              recognizer.acceptsPointer = (event) =>
                  _acceptsPointer(context, event);
              recognizer.onDoubleTap = _toggleWindowMaximize;
            }),
        if (platform != TargetPlatform.macOS)
          _WindowSecondaryTapGestureRecognizer:
              GestureRecognizerFactoryWithHandlers<
                _WindowSecondaryTapGestureRecognizer
              >(() => _WindowSecondaryTapGestureRecognizer(debugOwner: this), (
                recognizer,
              ) {
                recognizer.acceptsPointer = (event) =>
                    _acceptsPointer(context, event);
                recognizer.onSecondaryTapUp = platform == TargetPlatform.windows
                    ? (details) => _showWindowSystemMenu(details.globalPosition)
                    : null;
                recognizer.onSecondaryTapDown =
                    platform == TargetPlatform.windows
                    ? null
                    : (details) =>
                          _showWindowSystemMenu(details.globalPosition);
              }),
      },
      child: child,
    );
  }
}

enum _WindowDragHitTest { blocked }

class WindowDragBlocker extends StatelessWidget {
  const WindowDragBlocker({required this.child, super.key});

  final Widget child;

  @override
  Widget build(BuildContext context) => MetaData(
    metaData: _WindowDragHitTest.blocked,
    behavior: HitTestBehavior.translucent,
    child: child,
  );
}

class _WindowPanGestureRecognizer extends PanGestureRecognizer {
  _WindowPanGestureRecognizer({super.debugOwner});

  late bool Function(PointerDownEvent) acceptsPointer;

  @override
  bool isPointerAllowed(PointerEvent event) =>
      event is PointerDownEvent &&
      acceptsPointer(event) &&
      super.isPointerAllowed(event);
}

class _WindowDoubleTapGestureRecognizer extends DoubleTapGestureRecognizer {
  _WindowDoubleTapGestureRecognizer({super.debugOwner});

  late bool Function(PointerDownEvent) acceptsPointer;

  @override
  bool isPointerAllowed(PointerEvent event) =>
      event is PointerDownEvent &&
      acceptsPointer(event) &&
      super.isPointerAllowed(event);
}

class _WindowSecondaryTapGestureRecognizer extends TapGestureRecognizer {
  _WindowSecondaryTapGestureRecognizer({super.debugOwner});

  late bool Function(PointerDownEvent) acceptsPointer;

  @override
  bool isPointerAllowed(PointerEvent event) =>
      event is PointerDownEvent &&
      event.buttons == kSecondaryMouseButton &&
      acceptsPointer(event) &&
      super.isPointerAllowed(event);
}

void _showWindowSystemMenu(Offset position) =>
    Get.find<AppWindow>().showSystemMenu(position.dx, position.dy);

Future<void> _startWindowDrag(BuildContext context) async {
  if (shadcn.Theme.of(context).platform == TargetPlatform.macOS) {
    await const MethodChannel('pagashell/window')
        .invokeMethod<void>('startWindowDrag');
  } else {
    await Get.find<AppWindow>().startDragging();
  }
}

Future<void> _toggleWindowMaximize() async {
  final window = Get.find<AppWindow>();
  if (await window.isMaximized()) {
    await window.unmaximize();
  } else {
    await window.maximize();
  }
}

class WindowButtons extends StatelessWidget {
  const WindowButtons({super.key});

  @override
  Widget build(BuildContext context) {
    if (shadcn.Theme.of(context).platform == TargetPlatform.windows) {
      return _WindowsWindowButtons(window: Get.find<AppWindow>());
    }
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _CaptionButton(
          icon: AppIcons.minus,
          semanticLabel: '最小化'.tr,
          onPressed: () => Get.find<AppWindow>().minimize(),
        ),
        _CaptionButton(
          icon: AppIcons.windowMaximize,
          semanticLabel: '最大化 / 还原'.tr,
          onPressed: _toggleWindowMaximize,
        ),
        _CaptionButton(
          icon: AppIcons.x,
          semanticLabel: '关闭'.tr,
          hoverColor: const Color(0xFFE81123),
          onPressed: () => Get.find<AppWindow>().close(),
        ),
      ],
    );
  }
}

class _CaptionButton extends StatelessWidget {
  const _CaptionButton({
    required this.icon,
    required this.semanticLabel,
    required this.onPressed,
    this.hoverColor,
  });

  final AppIcons icon;
  final String semanticLabel;
  final Future<void> Function() onPressed;
  final Color? hoverColor;

  @override
  Widget build(BuildContext context) => Semantics(
    label: semanticLabel,
    button: true,
    child: AppSurfaceAction(
      hoverColor: hoverColor,
      hoverIconColor: hoverColor == null ? null : const Color(0xFFFFFFFF),
      onTap: onPressed,
      child: SizedBox(
        width: AppTheme.captionButtonWidth(context),
        height: double.infinity,
        child: AppIcon(icon, size: 15),
      ),
    ),
  );
}

enum _CaptionGlyph { minimize, maximize, restore, close }

class _WindowsWindowButtons extends StatefulWidget {
  const _WindowsWindowButtons({required this.window});

  final AppWindow window;

  @override
  State<_WindowsWindowButtons> createState() => _WindowsWindowButtonsState();
}

class _WindowsWindowButtonsState extends State<_WindowsWindowButtons>
    with AppWindowListener {
  bool _maximized = false;
  bool _focused = true;
  int _stateVersion = 0;

  @override
  void initState() {
    super.initState();
    _listen();
  }

  @override
  void didUpdateWidget(covariant _WindowsWindowButtons oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.window == widget.window) return;
    oldWidget.window.removeListener(this);
    _listen();
  }

  void _listen() {
    widget.window.addListener(this);
    final version = ++_stateVersion;
    unawaited(
      widget.window.isMaximized().then((value) {
        if (mounted && version == _stateVersion) _updateMaximized(value);
      }),
    );
  }

  @override
  void dispose() {
    widget.window.removeListener(this);
    super.dispose();
  }

  void _updateMaximized(bool value) {
    _stateVersion++;
    if (_maximized != value) setState(() => _maximized = value);
  }

  @override
  void onWindowMaximized() => _updateMaximized(true);

  @override
  void onWindowUnmaximized() => _updateMaximized(false);

  @override
  void onWindowBlur() {
    if (_focused) setState(() => _focused = false);
  }

  @override
  void onWindowFocus() {
    if (!_focused) setState(() => _focused = true);
  }

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      _WindowsCaptionButton(
        glyph: _CaptionGlyph.minimize,
        focused: _focused,
        label: '最小化'.tr,
        onPressed: widget.window.minimize,
      ),
      _MaximizeButtonArea(
        window: widget.window,
        child: _WindowsCaptionButton(
          glyph: _maximized ? _CaptionGlyph.restore : _CaptionGlyph.maximize,
          focused: _focused,
          label: (_maximized ? '还原' : '最大化').tr,
          onPressed: _toggleWindowMaximize,
        ),
      ),
      _WindowsCaptionButton(
        glyph: _CaptionGlyph.close,
        focused: _focused,
        label: '关闭'.tr,
        onPressed: widget.window.close,
      ),
    ],
  );
}

class _WindowsCaptionButton extends StatelessWidget {
  const _WindowsCaptionButton({
    required this.glyph,
    required this.focused,
    required this.label,
    required this.onPressed,
  });

  final _CaptionGlyph glyph;
  final bool focused;
  final String label;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final dark = colors.brightness == Brightness.dark;
    final closes = glyph == _CaptionGlyph.close;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    return Semantics(
      label: label,
      button: true,
      child: shadcn.Clickable(
        onPressed: onPressed,
        disableTransition: true,
        decoration: WidgetStateProperty.resolveWith((states) {
          final hovered = states.contains(WidgetState.hovered);
          final pressed = states.contains(WidgetState.pressed);
          return BoxDecoration(
            color: switch ((closes, pressed, hovered)) {
              (true, true, _) => const Color(0xFFB42D20),
              (true, false, true) => const Color(0xFFC42B1C),
              (false, true, _) =>
                dark ? const Color(0x1FFFFFFF) : const Color(0x14000000),
              (false, false, true) =>
                dark ? const Color(0x14FFFFFF) : const Color(0x0D000000),
              _ => const Color(0x00000000),
            },
          );
        }),
        iconTheme: WidgetStateProperty.resolveWith((states) {
          final interacting =
              states.contains(WidgetState.hovered) ||
              states.contains(WidgetState.pressed);
          return IconThemeData(
            color: switch ((closes, focused, interacting)) {
              (true, _, true) => const Color(0xFFFFFFFF),
              (_, false, false) => colors.foreground.withValues(alpha: 0.55),
              _ => colors.foreground,
            },
          );
        }),
        child: SizedBox(
          width: AppTheme.windowButtonWidth,
          height: double.infinity,
          child: Builder(
            builder: (context) => CustomPaint(
              painter: _CaptionGlyphPainter(
                glyph: glyph,
                color: IconTheme.of(context).color ?? colors.foreground,
                dpr: dpr,
                origin: () => (context.findRenderObject() as RenderBox)
                    .localToGlobal(Offset.zero),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CaptionGlyphPainter extends CustomPainter {
  const _CaptionGlyphPainter({
    required this.glyph,
    required this.color,
    required this.dpr,
    required this.origin,
  });

  final _CaptionGlyph glyph;
  final Color color;
  final double dpr;
  final Offset Function() origin;

  @override
  void paint(Canvas canvas, Size size) {
    final position = origin();
    final pixels = (10 * dpr).round();
    final extent = pixels / dpr;
    final pixel = 1 / dpr;
    final strokePixels = max(1, dpr.round());
    final stroke = strokePixels * pixel;
    final left =
        ((position.dx + (size.width - extent) / 2) * dpr).round() / dpr -
        position.dx;
    final top =
        ((position.dy + (size.height - extent) / 2) * dpr).round() / dpr -
        position.dy;
    final rect = Rect.fromLTWH(left, top, extent, extent);
    final paint = Paint()
      ..color = color
      ..isAntiAlias = false;
    switch (glyph) {
      case _CaptionGlyph.minimize:
        final y = top + ((pixels - strokePixels) ~/ 2) * pixel;
        canvas.drawRect(Rect.fromLTWH(left, y, extent, stroke), paint);
      case _CaptionGlyph.maximize:
        paint
          ..style = PaintingStyle.stroke
          ..strokeWidth = stroke;
        canvas.drawRect(rect.deflate(stroke / 2), paint);
      case _CaptionGlyph.restore:
        final offset = (2 * dpr).round() / dpr;
        canvas.drawRect(
          Rect.fromLTRB(left + offset, top, rect.right, top + stroke),
          paint,
        );
        canvas.drawRect(
          Rect.fromLTRB(
            rect.right - stroke,
            top + stroke,
            rect.right,
            rect.bottom - offset,
          ),
          paint,
        );
        canvas.drawRect(
          Rect.fromLTWH(left + offset, top + stroke, stroke, offset - stroke),
          paint,
        );
        canvas.drawRect(
          Rect.fromLTWH(
            rect.right - offset,
            rect.bottom - offset - stroke,
            offset,
            stroke,
          ),
          paint,
        );
        paint
          ..style = PaintingStyle.stroke
          ..strokeWidth = stroke;
        canvas.drawRect(
          Rect.fromLTRB(
            left,
            top + offset,
            rect.right - offset,
            rect.bottom,
          ).deflate(stroke / 2),
          paint,
        );
      case _CaptionGlyph.close:
        final inset = rect.deflate(stroke / 2);
        paint
          ..isAntiAlias = true
          ..strokeWidth = stroke
          ..strokeCap = StrokeCap.square;
        canvas.drawLine(inset.topLeft, inset.bottomRight, paint);
        canvas.drawLine(inset.topRight, inset.bottomLeft, paint);
    }
  }

  @override
  bool shouldRepaint(_CaptionGlyphPainter oldDelegate) =>
      oldDelegate.glyph != glyph ||
      oldDelegate.color != color ||
      oldDelegate.dpr != dpr;
}

class _MaximizeButtonArea extends SingleChildRenderObjectWidget {
  const _MaximizeButtonArea({required this.window, required super.child});

  final AppWindow window;

  @override
  _RenderMaximizeButtonArea createRenderObject(BuildContext context) =>
      _RenderMaximizeButtonArea(window);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderMaximizeButtonArea renderObject,
  ) {
    renderObject.window = window;
  }
}

class _RenderMaximizeButtonArea extends RenderProxyBox {
  _RenderMaximizeButtonArea(this._window);

  AppWindow _window;
  Rectangle<double>? _reported;
  bool _pendingReport = false;

  set window(AppWindow value) {
    if (_window == value) return;
    _clear();
    _window = value;
    markNeedsPaint();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    super.paint(context, offset);
    if (_pendingReport) return;
    _pendingReport = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _pendingReport = false;
      if (!attached || !hasSize) return;
      final origin = localToGlobal(Offset.zero);
      if (!origin.isFinite) return;
      final bounds = Rectangle(origin.dx, origin.dy, size.width, size.height);
      if (bounds == _reported) return;
      _window.setMaximizeButtonBounds(bounds);
      _reported = bounds;
    });
  }

  void _clear() {
    if (_reported == null) return;
    _window.setMaximizeButtonBounds(null);
    _reported = null;
  }

  @override
  void detach() {
    _clear();
    super.detach();
  }
}
