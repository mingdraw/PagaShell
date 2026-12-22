part of 'dashboard_page.dart';

class _CallsPanel extends StatelessWidget {
  const _CallsPanel();

  @override
  Widget build(BuildContext context) {
    final calls = Get.find<CallStatistics>();
    final secondary = AppTheme.dashboardSecondary(context);
    return _Panel(
      key: const ValueKey('dashboard-calls'),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            decoration: _panelHeaderDecoration(context),
            constraints: const BoxConstraints(
              minHeight: AppTheme.dashboardSectionHeight,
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
                        tooltip: (_) => shadcn.TooltipContainer(
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(maxWidth: 280),
                            child: Text(
                              '每根柱表示一次调用的耗时，最新的在右侧。成功率和平均耗时包含所有结果。记录仅保留在内存中。'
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
                  key: const ValueKey('dashboard-call-settings'),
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
                color: AppTheme.dashboardSubtleBorder(context),
              );
              return Obx(() {
                final agent = calls.agent;
                final mcp = calls.mcp;
                final empty = agent.isEmpty && mcp.isEmpty;
                return Flex(
                  direction: horizontal ? Axis.horizontal : Axis.vertical,
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Flexible(
                      child: _CallSeries(
                        summary: CallSummary(agent),
                        agent: true,
                        compact: empty,
                      ),
                    ),
                    Flexible(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          border: horizontal
                              ? Border(left: line)
                              : Border(top: line),
                        ),
                        child: _CallSeries(
                          summary: CallSummary(mcp),
                          agent: false,
                          compact: empty,
                        ),
                      ),
                    ),
                  ],
                );
              });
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
        ? AppTheme.dashboardAccent(context)
        : AppTheme.dashboardToolIndigo(context);
    final secondary = AppTheme.dashboardSecondary(context);
    final count = summary.samples.length;
    final average = summary.averageMs;
    final metrics = [
      ('count', '调用次数'.tr, '$count'),
      ('rate', '成功率'.tr, _successRate(summary.success, count)),
      ('duration', '平均耗时'.tr, average == null ? '—' : _latency(average)),
    ];
    return Padding(
      key: ValueKey('dashboard-calls-$source'),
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
                DashboardIconWell(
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
                          textKey: ValueKey('dashboard-$source-count'),
                        )
                      else if (count > 0)
                        Text(
                          '峰值 @duration'.trParams({
                            'duration': _latency(summary.peakMs),
                          }),
                          style: TextStyle(fontSize: 11.5, color: secondary),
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
                              key: ValueKey('dashboard-$source-$key'),
                              style: TextStyle(
                                fontSize: 18,
                                fontWeight: FontWeight.w600,
                                color: key == 'count' ? accent : null,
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
              _CallChart(
                key: ValueKey('dashboard-$source-chart'),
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

/// 右侧是最新一次。每组按自己的最大耗时缩放，悬停时用图例位置显示单次读数。
class _CallChart extends StatefulWidget {
  const _CallChart({
    required this.summary,
    required this.accent,
    required this.other,
    super.key,
  });

  final CallSummary summary;
  final Color accent;
  final CallOutcome other;

  @override
  State<_CallChart> createState() => _CallChartState();
}

class _CallChartState extends State<_CallChart> {
  int? _hovered;

  void _hover(int? index) {
    if (_hovered != index) setState(() => _hovered = index);
  }

  @override
  Widget build(BuildContext context) {
    final summary = widget.summary;
    final samples = summary.samples;
    final slots = math.max(20, samples.length);
    final index = _hovered;
    final sample = index == null || index >= samples.length
        ? null
        : samples[index];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 7,
      children: [
        LayoutBuilder(
          builder: (context, size) {
            void inspect(PointerEvent event) {
              final i = ((1 - event.localPosition.dx / size.maxWidth) * slots)
                  .floor();
              _hover(i >= 0 && i < samples.length ? i : null);
            }

            return MouseRegion(
              onEnter: inspect,
              onHover: inspect,
              onExit: (_) => _hover(null),
              child: CustomPaint(
                size: const Size.fromHeight(34),
                painter: _LatencyBars(
                  summary: summary,
                  slots: slots,
                  accent: widget.accent,
                  track: AppTheme.dashboardTrack(context),
                  hovered: sample == null ? null : index,
                ),
              ),
            );
          },
        ),
        DefaultTextStyle.merge(
          style: TextStyle(
            fontSize: 11.5,
            color: AppTheme.dashboardSecondary(context),
          ),
          child: samples.isEmpty
              ? Text('暂无调用记录'.tr)
              : FittedBox(
                  alignment: Alignment.centerLeft,
                  fit: BoxFit.scaleDown,
                  child: Row(
                    spacing: 14,
                    children: [
                      if (sample != null) ...[
                        _Dot(sample.outcome.color(widget.accent)),
                        Text(sample.outcome.label),
                        Text(_clock(sample.timestamp)),
                        Text(_latency(sample.durationMs)),
                      ] else
                        for (final (status, count) in [
                          (CallOutcome.success, summary.success),
                          (CallOutcome.failed, summary.failed),
                          (
                            widget.other,
                            samples.length - summary.success - summary.failed,
                          ),
                        ])
                          Row(
                            spacing: 5,
                            children: [
                              _Dot(status.color(widget.accent)),
                              Text('${status.label} $count'),
                            ],
                          ),
                    ],
                  ),
                ),
        ),
      ],
    );
  }

  String _clock(DateTime timestamp) {
    final t = timestamp.toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${two(t.month)}/${two(t.day)}  ${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
  }
}

class _LatencyBars extends CustomPainter {
  const _LatencyBars({
    required this.summary,
    required this.slots,
    required this.accent,
    required this.track,
    required this.hovered,
  });

  final CallSummary summary;
  final int slots;
  final Color accent;
  final Color track;
  final int? hovered;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final samples = summary.samples;
    final peak = math.max(1, summary.peakMs);
    final step = size.width / slots;
    final width = math.min(12.0, step * .72);
    final paint = Paint();
    for (var i = 0; i < slots; i++) {
      final call = i < samples.length ? samples[i] : null;
      final ink = call?.outcome.color(accent) ?? track;
      final height = call == null
          ? 2.0
          : math.max(4.0, size.height * call.durationMs / peak);
      final center = size.width - step * (i + .5);
      paint.color = hovered == null || hovered == i
          ? ink
          : ink.withValues(alpha: .45);
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTWH(
            center - width / 2,
            size.height - height,
            width,
            height,
          ),
          const Radius.circular(2),
        ),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(_LatencyBars oldDelegate) =>
      oldDelegate.summary.samples != summary.samples ||
      oldDelegate.hovered != hovered ||
      oldDelegate.accent != accent ||
      oldDelegate.track != track;
}
