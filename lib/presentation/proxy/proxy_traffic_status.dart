import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/session/src/refresh_cycle.dart';
import '../../domain/proxy/dynamic_proxy_engine.dart';
import '../shell/workspace_visibility.dart';

class const ProxyTrafficStatus({
  required final DynamicProxyTrafficSource source,
  final bool active = true,
  final bool compact = false,
  super.key,
}) extends StatefulWidget {
  @override
  State<ProxyTrafficStatus> createState() => _ProxyTrafficStatusState();
}

class _ProxyTrafficStatusState extends State<ProxyTrafficStatus>
    with WorkspaceVisibilityObserver<ProxyTrafficStatus> {
  final _clock = Stopwatch()..start();
  final _refresh = RefreshCycle();
  ({ProxyTraffic traffic, int time, double sentRate, double receivedRate})?
  _last;

  @override
  void onWorkspaceVisibilityChanged() {
    final enabled = widget.active && workspaceVisible;
    if (!_refresh.setEnabled(enabled)) _refresh.invalidate();
    if (enabled) unawaited(_sample());
  }

  @override
  void didUpdateWidget(ProxyTrafficStatus oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active != widget.active) onWorkspaceVisibilityChanged();
  }

  Future<void> _sample() async {
    final request = _refresh.begin(null);
    if (request == null) return;
    try {
      final sample = await widget.source.readTraffic().timeout(
        const Duration(seconds: 3),
      );
      if (!_refresh.current(request) || sample == null) return;
      final now = _clock.elapsedMilliseconds;
      final previous = _last;
      final elapsed = (now - (previous?.time ?? now)) / 1000;
      double rate(int total, int? last) => last == null || elapsed <= 0
          ? 0
          : (total - last).clamp(0, total) / elapsed;
      setState(
        () => _last = (
          traffic: sample,
          time: now,
          sentRate: rate(sample.sent, previous?.traffic.sent),
          receivedRate: rate(sample.received, previous?.traffic.received),
        ),
      );
    } on Object {
      // Keep the last successful statistics and the rate baseline.
    } finally {
      _refresh.running = false;
      if (_refresh.enabled) {
        _refresh.timer = Timer(const Duration(seconds: 1), _sample);
      }
    }
  }

  @override
  void dispose() {
    _refresh.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final sample = _last;
    final content = DefaultTextStyle.merge(
      style: TextStyle(
        fontSize: widget.compact ? 11.5 : 12,
        color: colors.mutedForeground,
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
      child: sample == null
          ? Text('等待流量采样…'.tr)
          : Wrap(
              spacing: widget.compact ? 12 : 16,
              runSpacing: 4,
              children: [
                Text(
                  '发送 @rate/s · 累计 @total'.trParams({
                    'rate': proxyBytes(sample.sentRate),
                    'total': proxyBytes(sample.traffic.sent),
                  }),
                ),
                Text(
                  '接收 @rate/s · 累计 @total'.trParams({
                    'rate': proxyBytes(sample.receivedRate),
                    'total': proxyBytes(sample.traffic.received),
                  }),
                ),
              ],
            ),
    );
    if (widget.compact) return content;
    return Padding(padding: const EdgeInsets.only(top: 8), child: content);
  }
}

String proxyBytes(num bytes) {
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var unit = 0;
  var value = bytes.toDouble();
  while (value >= 1024 && unit < units.length - 1) {
    value /= 1024;
    unit++;
  }
  return '${value.toStringAsFixed(unit == 0 ? 0 : 1)} ${units[unit]}';
}
