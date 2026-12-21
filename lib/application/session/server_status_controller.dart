import 'package:get/get.dart' hide interval;

import '../../domain/ssh/server_status.dart';
import 'operations_controller.dart';

/// 趋势仅保留图表使用的值，不延长原生计数基线和磁盘拓扑的生命周期。
typedef ServerStatusPoint = ({
  double uptimeSeconds,
  double? cpuFraction,
  double? memoryFraction,
  Map<String, IoRate> network,
  Map<String, IoRate> disks,
});

/// 每个页签独立持有；展开且处于活动页签时采样，不并发执行采集。
class ServerStatusController extends PollingController<ServerStatusSample> {
  ServerStatusController({required this.source, super.interval});

  final ServerStatusSource source;
  final Rxn<ServerStatusSample> status = Rxn<ServerStatusSample>();
  static const _historyLimit = 24;
  final history = <ServerStatusPoint>[].obs;

  @override
  bool get queueManual => false;
  @override
  bool get canRetry => error.value != '服务状态仅支持 Linux 和 macOS';
  @override
  String failureMessage(Object cause) => '无法获取服务状态，请重试';
  @override
  Future<ServerStatusSample> readSample() =>
      source.readServerStatus(previous: previousSample);

  @override
  void applySample(ServerStatusSample sample, ServerStatusSample? previous) {
    if (history.length >= _historyLimit) history.removeAt(0);
    history.add((
      uptimeSeconds: sample.uptimeSeconds,
      cpuFraction: sample.cpuFraction,
      memoryFraction: sample.memoryTotal > 0 ? sample.memoryFraction : null,
      network: sample.network,
      disks: sample.disks,
    ));
    status.value = sample;
  }

  // 按启动时间计时，慢主机在下一次轮询前至少休息一小段时间。
  @override
  Duration nextDelay(Duration elapsed) {
    if (error.value != null) return interval;
    final ms = interval.inMilliseconds;
    return Duration(
      milliseconds: (ms - elapsed.inMilliseconds).clamp(ms.clamp(0, 1000), ms),
    );
  }

  Future<void> refreshStatus({bool automatic = false}) =>
      refreshPanel(automatic: automatic);
}
