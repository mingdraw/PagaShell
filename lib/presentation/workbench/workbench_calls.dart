part of 'workbench_page.dart';

class _CallsPanel extends StatelessWidget {
  const _CallsPanel();

  @override
  Widget build(BuildContext context) {
    final calls = Get.find<CallStatistics>();
    final secondary = AppTheme.workbenchSecondary(context);
    return _Panel(
      key: const ValueKey('workbench-calls'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            decoration: _panelHeaderDecoration(context),
            constraints: const BoxConstraints(
              minHeight: AppTheme.workbenchSectionHeight,
            ),
            padding: const EdgeInsets.fromLTRB(14, 4, 8, 4),
            child: Row(
              spacing: 8,
              children: [
                Expanded(
                  child: Wrap(
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 10,
                    children: [
                      Text(
                        '调用统计'.tr,
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      shadcn.Tooltip(
                        tooltip: (context) => AppTheme.tooltip(
                          context,
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 280),
                            child: Text(
                              '每格表示一次调用，最新的在右侧。成功调用按耗时分级着色，红色表示失败，黄色表示取消或拒绝。成功率和平均耗时包含所有结果。Agent 和 MCP 各保留最近 50 次调用，日志保存在本机 PagaShell/logs 目录。'
                                  .tr,
                            ),
                          ),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          spacing: 4,
                          children: [
                            Flexible(
                              child: Text(
                                '各取最近 @count 次'.trParams({
                                  'count': '${CallStatistics.limit}',
                                }),
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: secondary,
                                ),
                              ),
                            ),
                            AppIcon(AppIcons.info, color: secondary, size: 13),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                AppIconButton.ghost(
                  key: const ValueKey('workbench-call-settings'),
                  semanticLabel: 'AI 设置'.tr,
                  tooltip: 'AI 设置'.tr,
                  icon: AppIcon(AppIcons.settings2, size: 16, color: secondary),
                  onPressed: () => Get.find<SessionController>().openSettings(
                    tab: SettingsTab.ai,
                  ),
                ),
              ],
            ),
          ),
          LayoutBuilder(
            builder: (context, size) {
              final scale = MediaQuery.textScalerOf(context).scale(12) / 12;
              final horizontal = size.maxWidth >= 500 * math.max(1, scale);
              final line = BorderSide(
                color: AppTheme.workbenchSubtleBorder(context),
              );
              return Flex(
                direction: horizontal ? Axis.horizontal : Axis.vertical,
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Flexible(
                    child: Obx(
                      () => _CallSeries(
                        summary: CallSummary(calls.agent),
                        agent: true,
                        compact: calls.agent.isEmpty && calls.mcp.isEmpty,
                      ),
                    ),
                  ),
                  Flexible(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        border: horizontal
                            ? Border(left: line)
                            : Border(top: line),
                      ),
                      child: Obx(
                        () => _CallSeries(
                          summary: CallSummary(calls.mcp),
                          agent: false,
                          compact: calls.agent.isEmpty && calls.mcp.isEmpty,
                        ),
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}

String _latency(int ms) =>
    ms < 1000 ? '$ms ms' : '${(ms / 1000).toStringAsFixed(2)} s';

String _successRate(int success, int count) {
  if (count == 0) return '—';
  final rate = success * 100 / count;
  return '${rate.toStringAsFixed(rate % 1 == 0 ? 0 : 1)}%';
}

Color _sampleColor(
  CallSample sample,
  CallSummary summary,
  Color accent,
  List<Color> heatRamp,
) => sample.outcome == CallOutcome.success
    ? heatRamp[summary.latencyLevel(sample.durationMs)]
    : sample.outcome.color(accent);

class _CallSeries extends StatelessWidget {
  const _CallSeries({
    required this.summary,
    required this.agent,
    required this.compact,
  });

  final CallSummary summary;
  final bool agent;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final source = agent ? 'agent' : 'mcp';
    final accent = agent
        ? AppTheme.workbenchAccent(context)
        : AppTheme.workbenchToolIndigo(context);
    final secondary = AppTheme.workbenchSecondary(context);
    final count = summary.samples.length;
    final average = summary.averageMs;
    final rate = count == 0 ? null : summary.success * 100 / count;
    final rateColor = switch (rate) {
      final value? when value < 70 => AppTheme.menuDanger(context),
      final value? when value < 90 => AppTheme.workbenchPending(context),
      _ => null,
    };
    final metrics = [
      ('count', '调用次数'.tr, '$count'),
      ('rate', '成功率'.tr, _successRate(summary.success, count)),
      ('duration', '平均耗时'.tr, average == null ? '—' : _latency(average)),
    ];
    return Padding(
      key: ValueKey('workbench-calls-$source'),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
      child: DefaultTextStyle.merge(
        style: const TextStyle(
          height: 1.3,
          fontFeatures: [FontFeature.tabularFigures()],
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 10,
          children: [
            Row(
              spacing: 8,
              children: [
                WorkbenchIconWell(
                  icon: agent ? AppIcons.bot : AppIcons.compose,
                  color: accent,
                  tinted: true,
                  size: 24,
                  iconSize: 15,
                  radius: 6,
                ),
                Expanded(
                  child: Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 6,
                    children: [
                      Text(
                        agent ? 'Agent 模型'.tr : 'MCP'.tr,
                        style: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      if (compact)
                        _Count(
                          0,
                          highlight: false,
                          textKey: ValueKey('workbench-$source-count'),
                        )
                      else if (count > 0)
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: AppTheme.workbenchSurfaceMuted(context),
                            borderRadius: BorderRadius.circular(99),
                            border: Border.all(
                              color: AppTheme.workbenchSubtleBorder(context),
                            ),
                          ),
                          child: Text(
                            '峰值 @duration'.trParams({
                              'duration': _latency(summary.peakMs),
                            }),
                            style: TextStyle(fontSize: 11, color: secondary),
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ),
            if (compact)
              Text(
                '暂无调用记录'.tr,
                style: TextStyle(fontSize: 11.5, color: secondary),
              )
            else ...[
              Row(
                spacing: 4,
                children: [
                  for (final (key, name, value) in metrics)
                    Expanded(
                      flex: key == 'duration' ? 4 : 3,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        spacing: 2,
                        children: [
                          FittedBox(
                            fit: BoxFit.scaleDown,
                            child: Text(
                              value,
                              key: ValueKey('workbench-$source-$key'),
                              style: TextStyle(
                                fontSize: 18,
                                fontWeight: FontWeight.w600,
                                color: switch (key) {
                                  'count' => accent,
                                  'rate' => rateColor,
                                  _ => null,
                                },
                              ),
                            ),
                          ),
                          Text(
                            name,
                            style: TextStyle(fontSize: 11.5, color: secondary),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
              _CallTracker(
                key: ValueKey('workbench-$source-chart'),
                source: source,
                summary: summary,
                accent: accent,
                other: agent ? CallOutcome.cancelled : CallOutcome.denied,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

extension on CallOutcome {
  String get label => switch (this) {
    CallOutcome.success => '成功'.tr,
    CallOutcome.failed => '失败'.tr,
    CallOutcome.cancelled => '已取消'.tr,
    CallOutcome.denied => '已拒绝'.tr,
  };

  Color color(Color accent) => switch (this) {
    CallOutcome.success => accent,
    CallOutcome.failed => StatusColors.failed,
    CallOutcome.cancelled ||
    CallOutcome.denied => AppTheme.serverStatusWarningColor,
  };
}

final class _HoveredCall {
  const _HoveredCall({required this.sample, required this.color});

  final CallSample sample;
  final Color color;

  @override
  bool operator ==(Object other) =>
      other is _HoveredCall && other.sample == sample && other.color == color;

  @override
  int get hashCode => Object.hash(sample, color);
}

/// 右侧是最新一次。成功调用按对数耗时分四阶着色，悬停时在上方显示浮动详情卡。
class _CallTracker extends StatefulWidget {
  const _CallTracker({
    required this.source,
    required this.summary,
    required this.accent,
    required this.other,
    super.key,
  });

  final String source;
  final CallSummary summary;
  final Color accent;
  final CallOutcome other;

  @override
  State<_CallTracker> createState() => _CallTrackerState();
}

class _CallTrackerState extends State<_CallTracker> {
  static const _slots = CallStatistics.limit;
  static const _padH = 5.0;

  final _overlay = shadcn.OverlayController();
  ValueNotifier<_HoveredCall?>? _activeHovered;
  int? _hoveredIndex;

  void _inspect(PointerEvent event, double boxWidth, List<Color> heatRamp) {
    if (boxWidth <= 0) return;
    final trackWidth = math.max(1.0, boxWidth - _padH * 2);
    final clampedX = (event.localPosition.dx - _padH).clamp(
      0.0,
      math.max(0.0, trackWidth - 0.001),
    );
    final index = ((1 - clampedX / trackWidth) * _slots).floor().clamp(
      0,
      _slots - 1,
    );
    if (index >= widget.summary.samples.length) {
      _clearHover();
      return;
    }
    if (_hoveredIndex == index && _overlay.hasOpenOverlay) {
      return;
    }
    final slotCenterX =
        _padH + trackWidth - (index + 0.5) * (trackWidth / _slots);
    final normalizedX = ((slotCenterX / boxWidth) * 2 - 1).clamp(-1.0, 1.0);
    final sample = widget.summary.samples[index];
    final color = _sampleColor(sample, widget.summary, widget.accent, heatRamp);
    if (_hoveredIndex != index) {
      setState(() => _hoveredIndex = index);
    }
    _showHoverOverlay(_HoveredCall(sample: sample, color: color), normalizedX);
  }

  void _showHoverOverlay(_HoveredCall data, double normalizedX) {
    final config = shadcn.TooltipConfiguration(
      anchor: shadcn.LinkedAnchor(this),
      anchorAlignment: Alignment(normalizedX, -1.0),
      alignment: Alignment.bottomCenter,
      offset: const Offset(0, -AppTheme.workbenchTrackerHoverGap),
      showDuration: Duration.zero,
      dismissDuration: Duration.zero,
    );
    final active = _activeHovered;
    if (active != null && _overlay.hasOpenOverlay) {
      active.value = data;
      unawaited(
        _overlay.show<void>(
          context,
          config,
          adaptive: false,
          builder: (_) => _CallHoverOverlay(notifier: active),
        ),
      );
      return;
    }
    final notifier = ValueNotifier<_HoveredCall?>(data);
    _activeHovered = notifier;
    unawaited(
      _overlay.show<void>(
        context,
        config,
        adaptive: false,
        builder: (_) => _CallHoverOverlay(notifier: notifier),
      ),
    );
    if (!_overlay.hasOpenOverlay) {
      _activeHovered = null;
      notifier.dispose();
    }
  }

  void _clearHover() {
    if (_hoveredIndex != null) {
      setState(() => _hoveredIndex = null);
    }
    _activeHovered = null;
    _overlay.close(true);
  }

  @override
  void didUpdateWidget(_CallTracker oldWidget) {
    super.didUpdateWidget(oldWidget);
    final hovered = _hoveredIndex;
    if (hovered == null) return;
    if (hovered >= widget.summary.samples.length) {
      _hoveredIndex = null;
      _activeHovered = null;
      _overlay.closeLater();
      return;
    }
    if (oldWidget.summary.samples != widget.summary.samples ||
        oldWidget.accent != widget.accent) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final current = _hoveredIndex;
        final notifier = _activeHovered;
        if (current == null ||
            notifier == null ||
            current >= widget.summary.samples.length) {
          return;
        }
        final sample = widget.summary.samples[current];
        final heatRamp = AppTheme.workbenchHeatRamp(context, widget.accent);
        notifier.value = _HoveredCall(
          sample: sample,
          color: _sampleColor(sample, widget.summary, widget.accent, heatRamp),
        );
      });
    }
  }

  @override
  void dispose() {
    _activeHovered = null;
    _overlay.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final summary = widget.summary;
    final samples = summary.samples;
    final heatRamp = AppTheme.workbenchHeatRamp(context, widget.accent);
    final emptyColor = AppTheme.workbenchTrackerEmpty(context);
    final secondary = AppTheme.workbenchSecondary(context);
    final hovered = _hoveredIndex;
    final activeHover = hovered == null || hovered >= samples.length
        ? null
        : hovered;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8,
      children: [
        shadcn.OverlayAnchor(
          anchor: this,
          child: LayoutBuilder(
            builder: (context, size) => MouseRegion(
              onEnter: (event) => _inspect(event, size.maxWidth, heatRamp),
              onHover: (event) => _inspect(event, size.maxWidth, heatRamp),
              onExit: (_) => _clearHover(),
              child: Container(
                height: AppTheme.workbenchTrackerHeight,
                decoration: BoxDecoration(
                  color: AppTheme.workbenchSurfaceMuted(context),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: AppTheme.workbenchSubtleBorder(context),
                  ),
                ),
                child: RepaintBoundary(
                  child: CustomPaint(
                    size: const Size(
                      double.infinity,
                      AppTheme.workbenchTrackerHeight,
                    ),
                    painter: _HeatmapTrackerPainter(
                      summary: summary,
                      slots: _slots,
                      accent: widget.accent,
                      heatRamp: heatRamp,
                      emptyColor: emptyColor,
                      hovered: activeHover,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        DefaultTextStyle.merge(
          style: TextStyle(fontSize: 11.5, color: secondary),
          child: samples.isEmpty
              ? Text('暂无调用记录'.tr)
              : Wrap(
                  alignment: WrapAlignment.spaceBetween,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  spacing: 12,
                  runSpacing: 6,
                  children: [
                    Wrap(
                      spacing: 12,
                      runSpacing: 4,
                      children: [
                        for (final (status, count) in [
                          (CallOutcome.success, summary.success),
                          (CallOutcome.failed, summary.failed),
                          (widget.other, summary.other),
                        ])
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            spacing: 5,
                            children: [
                              _Dot(status.color(widget.accent)),
                              Text('${status.label} $count'),
                            ],
                          ),
                      ],
                    ),
                    if (summary.success > 0)
                      Row(
                        key: ValueKey('workbench-${widget.source}-heat-legend'),
                        mainAxisSize: MainAxisSize.min,
                        spacing: 4,
                        children: [
                          Text('快'.tr),
                          for (final color in heatRamp)
                            Container(
                              width: 7,
                              height: 10,
                              decoration: BoxDecoration(
                                color: color,
                                borderRadius: BorderRadius.circular(2),
                              ),
                            ),
                          Text('慢'.tr),
                        ],
                      ),
                  ],
                ),
        ),
      ],
    );
  }
}

class _CallHoverOverlay extends StatefulWidget {
  const _CallHoverOverlay({required this.notifier});

  final ValueNotifier<_HoveredCall?> notifier;

  @override
  State<_CallHoverOverlay> createState() => _CallHoverOverlayState();
}

class _CallHoverOverlayState extends State<_CallHoverOverlay> {
  @override
  void dispose() {
    widget.notifier.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => IgnorePointer(
    child: ValueListenableBuilder<_HoveredCall?>(
      valueListenable: widget.notifier,
      builder: (context, data, _) => data == null
          ? const SizedBox.shrink()
          : _CallHoverCard(hovered: data),
    ),
  );
}

class _CallHoverCard extends StatelessWidget {
  const _CallHoverCard({required this.hovered});

  final _HoveredCall hovered;

  @override
  Widget build(BuildContext context) {
    final theme = shadcn.Theme.of(context);
    final sample = hovered.sample;
    const key = ValueKey('workbench-call-hover-card');
    final glass = AppTheme.isGlass(context);
    final latencyColor =
        AppTheme.tooltipAccent(context) ??
        (sample.outcome == CallOutcome.success
            ? theme.colorScheme.foreground
            : hovered.color);
    final content = DefaultTextStyle.merge(
      style: TextStyle(
        color: glass ? null : theme.colorScheme.foreground,
        fontSize: 12,
        height: 1.3,
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
      child: IntrinsicWidth(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 3,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              spacing: 12,
              children: [
                Row(
                  mainAxisSize: MainAxisSize.min,
                  spacing: 6,
                  children: [
                    _Dot(hovered.color),
                    Text(
                      sample.outcome.label,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                  ],
                ),
                Text(
                  _latency(sample.durationMs),
                  style: theme.typography.mono.copyWith(
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                    color: latencyColor,
                  ),
                ),
              ],
            ),
            Text(
              _clock(sample.timestamp),
              style: TextStyle(
                fontSize: 11,
                color: AppTheme.workbenchSecondary(context),
              ),
            ),
          ],
        ),
      ),
    );
    if (glass) return AppTheme.tooltip(context, key: key, child: content);
    return Container(
      key: key,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
      decoration: BoxDecoration(
        color: AppTheme.workbenchHoverCard(context),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: AppTheme.workbenchBorder(context)),
        boxShadow: AppTheme.workbenchPopoverShadow(context),
      ),
      child: content,
    );
  }

  String _clock(DateTime timestamp) {
    final t = timestamp.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(t.month)}/${two(t.day)}  ${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
  }
}

class _HeatmapTrackerPainter extends CustomPainter {
  const _HeatmapTrackerPainter({
    required this.summary,
    required this.slots,
    required this.accent,
    required this.heatRamp,
    required this.emptyColor,
    required this.hovered,
  });

  final CallSummary summary;
  final int slots;
  final Color accent;
  final List<Color> heatRamp;
  final Color emptyColor;
  final int? hovered;

  static const _padH = 5.0;
  static const _padV = 5.0;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final samples = summary.samples;
    final trackWidth = math.max(1.0, size.width - _padH * 2);
    final innerHeight = math.max(4.0, size.height - _padV * 2);
    final step = trackWidth / slots;
    final gap = (step * 0.30).clamp(1.1, 2.4);
    final width = math.max(1.6, step - gap);
    final fillPaint = Paint()..style = PaintingStyle.fill;
    final haloPaint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.2;

    for (var i = 0; i < slots; i++) {
      final center = _padH + trackWidth - step * (i + 0.5);
      if (i >= samples.length) {
        final height = innerHeight * 0.58;
        final radius = math.min(2.5, width / 2);
        fillPaint.color = hovered == null
            ? emptyColor
            : emptyColor.withValues(alpha: 0.65);
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            Rect.fromLTWH(
              center - width / 2,
              (size.height - height) / 2,
              width,
              height,
            ),
            Radius.circular(radius),
          ),
          fillPaint,
        );
        continue;
      }

      final call = samples[i];
      final isHovered = hovered == i;
      final height = isHovered ? innerHeight : innerHeight * 0.82;
      final radius = math.min(3.0, width / 2);
      final base = _sampleColor(call, summary, accent, heatRamp);
      final rect = Rect.fromLTWH(
        center - width / 2,
        (size.height - height) / 2,
        width,
        height,
      );
      final rrect = RRect.fromRectAndRadius(rect, Radius.circular(radius));
      if (isHovered) {
        haloPaint.color = base.withValues(alpha: 0.38);
        canvas.drawRRect(
          RRect.fromRectAndRadius(
            rect.inflate(1.1),
            Radius.circular(radius + 0.8),
          ),
          haloPaint,
        );
      }
      fillPaint.color = hovered == null || isHovered
          ? base
          : base.withValues(alpha: 0.42);
      canvas.drawRRect(rrect, fillPaint);
    }
  }

  @override
  bool shouldRepaint(_HeatmapTrackerPainter oldDelegate) =>
      oldDelegate.summary.samples != summary.samples ||
      oldDelegate.hovered != hovered ||
      oldDelegate.accent != accent ||
      oldDelegate.emptyColor != emptyColor ||
      oldDelegate.heatRamp.first != heatRamp.first ||
      oldDelegate.heatRamp.last != heatRamp.last;
}
