import 'package:flutter/widgets.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../domain/ssh/process_manager.dart';
import 'src/termination.dart';

class const ProcessTerminationDialog({
  required final RemoteProcess process,
  required final String name,
  super.key,
}) extends StatefulWidget {
  @override
  State<ProcessTerminationDialog> createState() =>
      _ProcessTerminationDialogState();
}

class _ProcessTerminationDialogState extends State<ProcessTerminationDialog> {
  final _confirmation = TextEditingController();

  @override
  void dispose() {
    _confirmation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => terminationDialog(
    title: '高危操作：结束进程',
    danger: shadcn.Theme.of(context).colorScheme.destructive,
    details: [
      Text(widget.name, style: const TextStyle(fontWeight: FontWeight.w600)),
      const SizedBox(height: 8),
      Text('PID ${widget.process.pid} · ${widget.process.user}'),
      const SizedBox(height: 16),
    ],
    action: '结束进程',
    confirmKey: const ValueKey('process-confirm-terminate'),
    groups: {widget.name: (input: _confirmation, pids: const <int>[])},
  );
}
