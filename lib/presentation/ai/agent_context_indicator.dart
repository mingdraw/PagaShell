import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/ai/agent_controller.dart';
import '../components/app_icon_button.dart';
import '../components/app_menu.dart';
import '../navigation/app_notice.dart';
import '../theme/app_theme.dart';

Future<void> compactAgentContext(AgentController agent) async {
  final result = await agent.compactContext();
  if (agent.isClosed) return;
  switch (result) {
    case AgentCompactResult.remote:
      AppNotice.success('上下文已远程压缩');
    case AgentCompactResult.local:
      AppNotice.success('上下文已本地压缩');
    case AgentCompactResult.tooShort:
      AppNotice.success('当前上下文较短，无需压缩');
    case AgentCompactResult.busy:
      AppNotice.error('请在本轮对话完成后压缩上下文');
    case AgentCompactResult.cancelled:
      return;
  }
}

String _tokens(int value) {
  if (value < 1000) return '$value';
  final million = value >= 1000000;
  final scaled = value / (million ? 1000000 : 1000);
  final digits = scaled < 10
      ? 2
      : scaled < 100
      ? 1
      : 0;
  final number = digits == 0
      ? scaled.round().toString()
      : scaled.toStringAsFixed(digits).replaceFirst(RegExp(r'\.?0+$'), '');
  return '$number${million ? 'M' : 'k'}';
}

class const AgentContextIndicator(final AgentController agent, {super.key})
    extends StatelessWidget {
  @override
  Widget build(BuildContext context) => Obx(() {
    final usage = agent.contextUsage;
    final limit = usage.limit;
    final ratio = limit == null ? null : usage.used / limit;
    final percent = ratio == null
        ? null
        : ratio > 0 && ratio < .01
        ? '<1'
        : '${usage.used * 100 ~/ limit!}';
    final title = '上下文窗口'.tr;
    final status = percent == null
        ? '模型未提供上限'.tr
        : '@percent% 已用'.trParams({'percent': percent});
    final count = limit == null
        ? '已用 @used Token'.trParams({'used': _tokens(usage.used)})
        : '已用 @used Token，共 @limit'.trParams({
            'used': _tokens(usage.used),
            'limit': _tokens(limit),
          });
    final note = [
      if (usage.estimated) '用量为估算值'.tr,
      if (usage.reference) '上限参考模型公开规格'.tr,
    ].join(' · ');
    final colors = shadcn.Theme.of(context).colorScheme;
    final accent = switch (ratio) {
      null => colors.mutedForeground,
      >= .95 => AppTheme.menuDanger(context),
      >= .8 => AppTheme.workbenchPending(context),
      _ => AppTheme.workbenchAccent(context),
    };
    final enabled =
        usage.used > 0 && !agent.busy.value && !agent.canContinueTurn.value;
    return shadcn.Tooltip(
      tooltip: (context) => AppTheme.tooltip(
        context,
        key: const ValueKey('agent-context-tooltip'),
        workbench: true,
        child: DefaultTextStyle.merge(
          style: const TextStyle(fontSize: 13, height: 1.25),
          textAlign: TextAlign.center,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            spacing: 4,
            children: [
              Text(
                title,
                style: TextStyle(
                  color: AppTheme.workbenchSecondary(context),
                  fontSize: 12,
                ),
              ),
              Text(
                status,
                style: TextStyle(
                  color: accent,
                  fontSize: 14,
                  fontWeight: FontWeight.w600,
                ),
              ),
              Text(count, style: const TextStyle(fontWeight: FontWeight.w500)),
              if (limit != null)
                Text(
                  '达到 95% 时自动压缩'.tr,
                  style: TextStyle(
                    color: AppTheme.workbenchSecondary(context),
                    fontSize: 11,
                  ),
                ),
              if (note.isNotEmpty)
                Text(
                  note,
                  style: TextStyle(
                    color: AppTheme.workbenchSecondary(context),
                    fontSize: 11,
                  ),
                ),
            ],
          ),
        ),
      ),
      child: AppIconButton.text(
        key: const ValueKey('agent-context-usage'),
        density: shadcn.ButtonDensity.compact,
        semanticLabel: [
          title,
          status,
          count,
          if (note.isNotEmpty) note,
          '压缩上下文'.tr,
        ].join('，'),
        onPressed: () => shadcn.showDropdown<void>(
          context: context,
          builder: (_) => shadcn.DropdownMenu(
            children: appMenuItems<String>(
              [('compact', '${'压缩上下文'.tr}  /compact')],
              (_) => compactAgentContext(agent),
              disabledValues: {if (!enabled) 'compact'},
            ),
          ),
        ),
        icon: SizedBox.square(
          dimension: 20,
          child: Center(
            child: CustomPaint(
              painter: _ContextRing(ratio, accent, colors.mutedForeground),
              child: SizedBox.square(
                dimension: 14,
                child: ratio == null
                    ? Center(
                        child: Text(
                          '?',
                          style: TextStyle(
                            color: colors.mutedForeground,
                            fontSize: 9,
                            height: 1,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      )
                    : null,
              ),
            ),
          ),
        ),
      ),
    );
  });
}

class _ContextRing(final double? ratio, final Color color, final Color track)
    extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final radius = size.shortestSide / 2 - 1.1;
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.2
      ..color = track.withValues(alpha: .35);
    canvas.drawCircle(center, radius, paint);
    final value = ratio;
    if (value == null || value <= 0) return;
    paint.color = color;
    paint.strokeCap = StrokeCap.round;
    canvas.drawArc(
      Rect.fromCircle(center: center, radius: radius),
      -math.pi / 2,
      2 * math.pi * math.min(value, 1),
      false,
      paint,
    );
  }

  @override
  bool shouldRepaint(_ContextRing oldDelegate) =>
      oldDelegate.ratio != ratio ||
      oldDelegate.color != color ||
      oldDelegate.track != track;
}
