import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../domain/entities/host.dart';
import '../theme/app_theme.dart';

/// 服务名称悬停提示，不占用标签和快捷操作的空间。
class HostTooltip extends StatefulWidget {
  const HostTooltip({required this.host, required this.child, super.key});

  final Host host;
  final Widget child;

  @override
  State<HostTooltip> createState() => _HostTooltipState();
}

class _HostTooltipState extends State<HostTooltip> {
  final _overlay = shadcn.OverlayController();
  Timer? _timer;

  void _schedule() {
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 500), () {
      final host = widget.host;
      unawaited(
        _overlay.show<void>(
          context,
          shadcn.TooltipConfiguration(
            // 随滚动定位，避免默认的 ContextAnchor 在鼠标静止时逐帧轮询。
            anchor: shadcn.LinkedAnchor(this),
            anchorAlignment: Alignment.bottomLeft,
            alignment: Alignment.topLeft,
          ),
          adaptive: false,
          builder: (_) => IgnorePointer(child: _HostDetails(host)),
        ),
      );
    });
  }

  void _hide() {
    _timer?.cancel();
    _overlay.close();
  }

  @override
  void dispose() {
    _timer?.cancel();
    _overlay.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => shadcn.OverlayAnchor(
    anchor: this,
    child: MouseRegion(
      onEnter: (_) => _schedule(),
      onExit: (_) => _hide(),
      child: Listener(onPointerDown: (_) => _hide(), child: widget.child),
    ),
  );
}

class _HostDetails extends StatelessWidget {
  const _HostDetails(this.host);

  final Host host;

  @override
  Widget build(BuildContext context) {
    final theme = shadcn.Theme.of(context);
    final colors = theme.colorScheme;
    final glass = AppTheme.isGlass(context);
    final note = host.note.trim();
    return AppTheme.tooltip(
      context,
      defaults: AppTheme.hostTooltipTheme,
      child: ConstrainedBox(
        constraints: const BoxConstraints(
          maxWidth: AppTheme.hostTooltipMaxWidth,
        ),
        child: IntrinsicWidth(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                host.name,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 2),
              Text(
                host.address,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.typography.mono.copyWith(
                  fontSize: 11.5,
                  height: 1.4,
                  color:
                      AppTheme.tooltipAccent(context) ??
                      colors.primaryForeground.withValues(alpha: 0.85),
                ),
              ),
              if (note.isNotEmpty) ...[
                const SizedBox(height: 6),
                ColoredBox(
                  color: glass
                      ? colors.border
                      : colors.primaryForeground.withValues(alpha: 0.22),
                  child: const SizedBox(height: 1),
                ),
                const SizedBox(height: 6),
                Text(
                  note,
                  maxLines: 6,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    height: 1.45,
                    color: glass ? colors.mutedForeground : null,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
