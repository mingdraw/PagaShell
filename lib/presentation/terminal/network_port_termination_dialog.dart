import 'package:collection/collection.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';

import '../../domain/ssh/network_ports.dart';
import '../../domain/ssh/operation_format.dart';
import '../../domain/ssh/process_manager.dart';
import '../theme/app_theme.dart';
import 'src/termination.dart';

class const NetworkPortTerminationDialog({
  required final ListeningNetworkPort port,
  required final List<RemoteProcess> processes,
  super.key,
}) extends StatefulWidget {
  @override
  State<NetworkPortTerminationDialog> createState() =>
      _NetworkPortTerminationDialogState();
}

class _NetworkPortTerminationDialogState
    extends State<NetworkPortTerminationDialog> {
  late final _groups = widget.processes
      .groupListsBy((process) => processDisplayName(process.name))
      .map(
        (name, group) => MapEntry(name, (
          pids: group.map((p) => p.pid).toList(),
          input: TextEditingController(),
        )),
      );

  @override
  void dispose() {
    for (final group in _groups.values) {
      group.input.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => terminationDialog(
    title: '高危操作：结束全部进程',
    danger: StatusColors.failed,
    details: [
      Text(
        '将结束 @protocol 端口 @port 对应的全部 @count 个进程。'.trParams({
          'protocol': widget.port.protocol.name.toUpperCase(),
          'port': '${widget.port.port}',
          'count': '${widget.processes.length}',
        }),
      ),
      const SizedBox(height: 12),
    ],
    action: '结束全部进程',
    confirmKey: const ValueKey('network-port-confirm-terminate-all'),
    groups: _groups,
    bulk: true,
  );
}
