import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/settings/settings_controller.dart';
import '../../domain/entities/glass_style.dart';
import '../components/app_icon.dart';
import '../navigation/app_notice.dart';
import '../theme/app_theme.dart';

Future<void> _save(SettingsController settings, GlassStyle style) async {
  try {
    await settings.setGlassStyle(style);
  } on Object {
    AppNotice.error('保存失败，请重试');
  }
}

class _GlassSlider extends StatefulWidget {
  const _GlassSlider({
    required this.settings,
    required this.id,
    required this.label,
    required this.value,
    required this.max,
    required this.update,
    this.min = 0,
    this.suffix = '',
  });

  final SettingsController settings;
  final String id;
  final String label;
  final int value;
  final int min;
  final int max;
  final String suffix;
  final GlassStyle Function(int) update;

  @override
  State<_GlassSlider> createState() => _GlassSliderState();
}

class _GlassSliderState extends State<_GlassSlider> {
  static const _previewDelay = Duration(milliseconds: 150);
  int? _pointer;
  double? _position;
  Timer? _debounce;
  GlassStyle? _original;
  GlassStyle? _preview;

  void _commit(int value) =>
      unawaited(_save(widget.settings, widget.update(value)));

  void _change(shadcn.SliderValue next) {
    if (_pointer == null) {
      // 键盘或辅助功能调节没有指针抬起事件。
      _commit(next.value.round());
      return;
    }
    // 连续移动只更新当前滑块及读数，停住后再通知主题、缩略图和原生窗口。
    setState(() => _position = next.value);
    _debounce?.cancel();
    _debounce = Timer(_previewDelay, () {
      final style = widget.update(_position!.round());
      final current = widget.settings.glassStyle.value;
      if (style == current) return;
      _original ??= current;
      _preview = style;
      widget.settings.previewGlassStyle(style);
    });
  }

  void _clearDrag() {
    _debounce?.cancel();
    _debounce = null;
    _pointer = null;
    _position = null;
    _original = null;
    _preview = null;
  }

  void _cancelDrag() {
    final settings = widget.settings;
    final original = _original;
    final preview = _preview;
    _clearDrag();
    if (original == null) return;
    // 切换主题会在组件树锁定时销毁滑块，等本轮结束后再撤回仍生效的预览。
    scheduleMicrotask(() {
      if (!settings.isClosed && settings.glassStyle.value == preview) {
        settings.previewGlassStyle(original);
      }
    });
  }

  void _finish(PointerEvent event) {
    if (_pointer != event.pointer) return;
    final value = _position?.round();
    setState(_clearDrag);
    if (value != null) _commit(value);
  }

  @override
  void dispose() {
    _cancelDrag();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final position = _position ?? widget.value.toDouble();
    final value = position.round();
    final display = '$value${widget.suffix}';
    final step = 1 / (widget.max - widget.min);
    return RepaintBoundary(
      child: Column(
        spacing: 6,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(widget.label, style: const TextStyle(fontSize: 12)),
              ),
              Text(
                display,
                style: const TextStyle(
                  fontSize: 12,
                  fontFeatures: [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
          Semantics(
            label: widget.label,
            value: display,
            slider: true,
            increasedValue: value < widget.max
                ? '${value + 1}${widget.suffix}'
                : null,
            decreasedValue: value > widget.min
                ? '${value - 1}${widget.suffix}'
                : null,
            onIncrease: value < widget.max ? () => _commit(value + 1) : null,
            onDecrease: value > widget.min ? () => _commit(value - 1) : null,
            // 受控 Slider 在松手值等于当前预览值时会跳过 onChangeEnd。
            child: Listener(
              onPointerDown: (event) => _pointer ??= event.pointer,
              onPointerMove: (event) {
                // 同一帧内拖回上次绘制的位置时 shadcn 会跳过 onChanged。
                // 在手势识别器分发新值前，先丢弃尚未绘制的中间值。
                if (_pointer == event.pointer &&
                    event.delta.dx != 0 &&
                    _position != null) {
                  _position = position;
                }
              },
              onPointerUp: _finish,
              onPointerCancel: (event) {
                if (_pointer == event.pointer) setState(_cancelDrag);
              },
              child: shadcn.Slider(
                key: ValueKey(widget.id),
                value: shadcn.SliderValue.single(position),
                min: widget.min.toDouble(),
                max: widget.max.toDouble(),
                // 离散模式拖动时每一档都有补间，改为连续跟手，方向键仍调整一档。
                increaseStep: step,
                decreaseStep: step,
                onChanged: _change,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class GlassStyleSettings extends StatelessWidget {
  const GlassStyleSettings({required this.settings, super.key});

  final SettingsController settings;

  @override
  Widget build(BuildContext context) => Obx(() {
    final style = settings.glassStyle.value;
    String? description;
    if (style.opacityPercent == 100) {
      description = '降低不透明度后才能看到模糊效果。'.tr;
    } else if (!settings.desktopBlurSupported.value ||
        MediaQuery.highContrastOf(context)) {
      description = '窗口透明效果取决于系统支持，模糊强度仅影响应用内弹层。'.tr;
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 10,
      children: [
        Row(
          spacing: 18,
          children: [
            Expanded(
              child: Column(
                spacing: 14,
                children: [
                  _GlassSlider(
                    settings: settings,
                    id: 'glass-opacity',
                    label: '不透明度'.tr,
                    value: style.opacityPercent,
                    min: GlassStyle.minOpacity,
                    max: 100,
                    suffix: '%',
                    update: (value) => settings.glassStyle.value.copyWith(
                      opacityPercent: value,
                    ),
                  ),
                  _GlassSlider(
                    settings: settings,
                    id: 'glass-blur',
                    label: '模糊强度'.tr,
                    value: style.blur,
                    max: GlassStyle.maxBlur,
                    update: (value) =>
                        settings.glassStyle.value.copyWith(blur: value),
                  ),
                ],
              ),
            ),
            Column(
              spacing: 4,
              children: [
                const _GlassSample(),
                shadcn.GhostButton(
                  key: const ValueKey('glass-reset'),
                  density: shadcn.ButtonDensity.compact,
                  onPressed: () => _save(settings, const GlassStyle()),
                  child: Text('恢复默认'.tr, style: const TextStyle(fontSize: 12)),
                ),
              ],
            ),
          ],
        ),
        if (description != null)
          Text(
            description,
            style: TextStyle(
              fontSize: 12,
              color: shadcn.Theme.of(context).colorScheme.mutedForeground,
            ),
          ),
      ],
    );
  });
}

/// 使用有明确色块边界的底图，即使系统没有桌面模糊也能看到参数变化。
class _GlassSample extends StatelessWidget {
  const _GlassSample();

  @override
  Widget build(BuildContext context) {
    final theme = shadcn.Theme.of(context);
    return ExcludeSemantics(
      child: RepaintBoundary(
        key: const ValueKey('glass-preview'),
        child: Container(
          width: 112,
          height: 68,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            gradient: AppTheme.glassPreviewGradient,
            borderRadius: theme.borderRadiusLg,
          ),
          child: shadcn.SurfaceCard(
            theme: shadcn.CardTheme(
              padding: const EdgeInsets.symmetric(horizontal: 31, vertical: 13),
              // 缩略图同步缩小采样半径，让中、高档仍能看出边缘变化。
              surfaceBlur: (theme.surfaceBlur ?? 0) / 3,
            ),
            child: const AppIcon(AppIcons.terminal, size: 18),
          ),
        ),
      ),
    );
  }
}
