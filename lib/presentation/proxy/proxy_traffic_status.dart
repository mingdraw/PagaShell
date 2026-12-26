import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../domain/proxy/dynamic_proxy_engine.dart';
import '../shell/workspace_visibility.dart';

class ProxyTrafficStatus extends StatefulWidget {
  const ProxyTrafficStatus({
    required this.source,
    this.active = true,
    this.compact = false,
    super.key,
  });

  final DynamicProxyTrafficSource source;
  final bool active;
  final bool compact;

  @override
  State<ProxyTrafficStatus> createState() => _ProxyTrafficStatusState();
}

class _ProxyTrafficStatusState extends State<ProxyTrafficStatus>
    with WorkspaceVisibilityObserver<ProxyTrafficStatus> {
  final _clock = Stopwatch()..start();
  Timer? _timer;
  ProxyTraffic? _last;
  int _sampleTime = 0;
  double _sentRate = 0;
  double _receivedRate = 0;
  bool _sampling = false;
  int _generation = 0;

  bool get _polling => widget.active && workspaceVisible;

  @override
  void initState() {
    super.initState();
    unawaited(_sample());
  }

  @override
  void onWorkspaceVisibilityChanged() {
    _generation++;
    _timer?.cancel();
    if (_polling) unawaited(_sample());
  }

  @override
  void didUpdateWidget(ProxyTrafficStatus oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active != widget.active) {
      _generation++;
      _timer?.cancel();
      if (_polling) unawaited(_sample());
    }
  }

  Future<void> _sample() async {
    if (!_polling || _sampling) return;
    _sampling = true;
    final generation = _generation;
    try {
      final sample = await widget.source.readTraffic().timeout(
        const Duration(seconds: 3),
      );
      if (!mounted || generation != _generation || sample == null) return;
      final now = _clock.elapsedMilliseconds;
      final previous = _last;
      final elapsed = (now - _sampleTime) / 1000;
      setState(() {
        _sentRate = previous != null && elapsed > 0
            ? (sample.sent - previous.sent).clamp(0, sample.sent) / elapsed
            : 0;
        _receivedRate = previous != null && elapsed > 0
            ? (sample.received - previous.received).clamp(0, sample.received) /
                  elapsed
            : 0;
        _last = sample;
        _sampleTime = now;
      });
    } on Object {
      // Keep the last successful statistics and the rate baseline.
    } finally {
      _sampling = false;
      if (mounted && _polling) {
        _timer = Timer(const Duration(seconds: 1), () => unawaited(_sample()));
      }
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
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
                    'rate': proxyBytes(_sentRate),
                    'total': proxyBytes(sample.sent),
                  }),
                ),
                Text(
                  '接收 @rate/s · 累计 @total'.trParams({
                    'rate': proxyBytes(_receivedRate),
                    'total': proxyBytes(sample.received),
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
