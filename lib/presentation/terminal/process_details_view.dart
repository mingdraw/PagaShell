import 'package:flutter/widgets.dart';
import 'package:get/get.dart';

import '../../domain/ssh/operation_format.dart';
import '../../domain/ssh/process_manager.dart';
import 'operation_details_state.dart';
import 'operations_details_scaffold.dart';

class const ProcessDetailsView({
  required final RemoteProcess process,
  required final Future<ProcessDetails> Function(RemoteProcess) readDetails,
  required final VoidCallback onBack,
  super.key,
}) extends StatefulWidget {
  @override
  State<ProcessDetailsView> createState() => _ProcessDetailsViewState();
}

class _ProcessDetailsViewState
    extends OperationDetailsState<ProcessDetailsView, ProcessDetails> {
  @override
  Future<ProcessDetails> readDetails() => widget.readDetails(widget.process);

  @override
  Widget build(BuildContext context) => buildDetails(
    id: 'process-details',
    title: '进程详情'.tr,
    onBack: widget.onBack,
    loadingLabel: '正在获取进程详情…'.tr,
    fallbackError: '无法读取进程详情，请重试',
    content: _content,
  );

  Widget _content(ProcessDetails details) {
    final process = details.process;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _row('进程名称'.tr, processDisplayName(process.name)),
        _row(
          'PID',
          '${process.pid}',
          copyable: true,
          copyKey: const ValueKey('process-details-copy-pid'),
        ),
        _row('父进程 PID'.tr, '${details.parentPid}'),
        _row('用户名'.tr, process.user),
        _row('进程状态'.tr, details.state),
        _row('启动时间'.tr, process.startedAt),
        _row('运行时长'.tr, details.elapsed),
        _row('CPU', '${process.cpuPercent.toStringAsFixed(1)}%'),
        _row(
          '内存占用'.tr,
          '${details.memoryPercent.toStringAsFixed(1)}% / ${formatBinaryBytes(process.memoryBytes)}',
        ),
        _row('虚拟内存'.tr, formatBinaryBytes(details.virtualMemoryBytes)),
        _row('Nice 值'.tr, '${details.nice}'),
        _row(
          '执行路径'.tr,
          details.executablePath ?? '路径不可用'.tr,
          valueKey: const ValueKey('process-details-path'),
          copyable: details.executablePath != null,
          copyKey: const ValueKey('process-details-copy-path'),
        ),
      ],
    );
  }

  Widget _row(
    String label,
    String value, {
    Key? valueKey,
    bool copyable = false,
    Key? copyKey,
  }) => OperationsDetailField(
    label: label,
    value: value,
    valueKey: valueKey,
    copyable: copyable,
    copyKey: copyKey,
  );
}
