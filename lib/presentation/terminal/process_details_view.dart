import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../domain/ssh/process_manager.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../localization/app_translations.dart';
import 'operations_details_scaffold.dart';

class ProcessDetailsView extends StatefulWidget {
  const ProcessDetailsView({
    required this.process,
    required this.readDetails,
    required this.onBack,
    super.key,
  });

  final RemoteProcess process;
  final Future<ProcessDetails> Function(RemoteProcess) readDetails;
  final VoidCallback onBack;

  @override
  State<ProcessDetailsView> createState() => _ProcessDetailsViewState();
}

class _ProcessDetailsViewState extends State<ProcessDetailsView> {
  late Future<ProcessDetails> _details;

  @override
  void initState() {
    super.initState();
    _details = widget.readDetails(widget.process);
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<ProcessDetails>(
    future: _details,
    builder: (context, snapshot) {
      final loading = snapshot.connectionState != ConnectionState.done;
      return OperationsDetailsScaffold(
        title: '进程详情'.tr,
        onBack: widget.onBack,
        backKey: const ValueKey('process-details-close'),
        refreshKey: const ValueKey('process-details-refresh'),
        hasError: snapshot.hasError,
        onRefresh: loading
            ? null
            : () => setState(() {
                _details = widget.readDetails(widget.process);
              }),
        child: loading
            ? Padding(
                padding: const EdgeInsets.symmetric(vertical: 24),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const SizedBox.square(
                      dimension: 16,
                      child: shadcn.CircularProgressIndicator(),
                    ),
                    const SizedBox(width: 10),
                    Flexible(child: Text('正在获取进程详情…'.tr)),
                  ],
                ),
              )
            : snapshot.hasError
            ? Text(
                AppTranslations.error(
                  snapshot.error is SshEngineException
                      ? (snapshot.error! as SshEngineException).message
                      : '无法读取进程详情，请重试',
                ),
                key: const ValueKey('process-details-error'),
                style: TextStyle(
                  color: shadcn.Theme.of(context).colorScheme.destructive,
                ),
              )
            : _content(snapshot.requireData),
      );
    },
  );

  Widget _content(ProcessDetails details) {
    final process = details.process;
    final name = process.name.split('/').last;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _row('进程名称'.tr, name.isEmpty ? process.name : name),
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
          '${details.memoryPercent.toStringAsFixed(1)}% / ${_bytes(process.memoryBytes)}',
        ),
        _row('虚拟内存'.tr, _bytes(details.virtualMemoryBytes)),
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

  static String _bytes(int value) {
    const units = ['B', 'KiB', 'MiB', 'GiB', 'TiB'];
    var amount = value.toDouble();
    var index = 0;
    while (amount >= 1024 && index < units.length - 1) {
      amount /= 1024;
      index++;
    }
    return '${amount.toStringAsFixed(index == 0 ? 0 : 1)} ${units[index]}';
  }
}
