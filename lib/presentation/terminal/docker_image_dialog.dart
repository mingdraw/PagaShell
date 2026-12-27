import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../domain/ssh/docker_manager.dart';
import 'operation_dialog.dart';

class const DockerImageDialog({
  required final DockerImageAction action,
  required final Future<void> Function(DockerImageAction action) onConfirm,
  final DockerResource? image,
  super.key,
}) extends StatefulWidget {
  @override
  State<DockerImageDialog> createState() => _DockerImageDialogState();
}

class _DockerImageDialogState extends OperationDialogState<DockerImageDialog> {
  late bool _allUnused = widget.action == DockerImageAction.pruneUnused;

  bool get _prune => widget.action != DockerImageAction.delete;
  DockerImageAction get _selectedAction => !_prune
      ? DockerImageAction.delete
      : _allUnused
      ? DockerImageAction.pruneUnused
      : DockerImageAction.pruneUntagged;

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    return operationDialog(
      title: _prune ? '清理镜像' : '删除镜像',
      progress: '正在处理 Docker 镜像…',
      confirmKey: ValueKey('docker-confirm-image-${widget.action.name}'),
      confirmLabel: _prune ? '清理' : '删除镜像',
      onConfirm: () => runOperation(
        () => widget.onConfirm(_selectedAction),
        'Docker 镜像操作失败，请刷新列表检查',
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_prune) ...[
            Text(
              (_allUnused ? '将清理所有未被容器使用的镜像，包括有标签的镜像。' : '默认清理没有标签且未被容器使用的镜像。')
                  .tr,
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 16),
            shadcn.Checkbox(
              key: const ValueKey('docker-prune-all-unused'),
              state: _allUnused
                  ? shadcn.CheckboxState.checked
                  : shadcn.CheckboxState.unchecked,
              onChanged: busy
                  ? null
                  : (state) => setState(
                      () => _allUnused = state == shadcn.CheckboxState.checked,
                    ),
              trailing: Text('清理所有未使用的镜像'.tr),
            ),
            const SizedBox(height: 12),
            Text(
              '清理范围为当前 Docker 服务，不受搜索条件影响。'.tr,
              style: TextStyle(fontSize: 12, color: colors.mutedForeground),
            ),
          ] else ...[
            Text(
              widget.image!.name,
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 8),
            Text(
              widget.image!.id,
              style: TextStyle(fontSize: 11, color: colors.mutedForeground),
            ),
            const SizedBox(height: 16),
            Text('删除镜像后，再次使用时需要重新拉取或构建。'.tr),
          ],
        ],
      ),
    );
  }
}
