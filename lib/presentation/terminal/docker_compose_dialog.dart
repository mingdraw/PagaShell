import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';

import '../../domain/ssh/docker_manager.dart';
import '../components/app_text_form_field.dart';
import '../theme/app_theme.dart';
import 'operation_dialog.dart';

class const DockerComposeDialog({
  required final DockerResource project,
  required final DockerComposeAction action,
  required final Future<void> Function() onConfirm,
  super.key,
}) extends StatefulWidget {
  @override
  State<DockerComposeDialog> createState() => _DockerComposeDialogState();
}

class _DockerComposeDialogState
    extends OperationDialogState<DockerComposeDialog> {
  final _name = TextEditingController();

  bool get _delete => widget.action == DockerComposeAction.delete;
  String get _label => switch (widget.action) {
    DockerComposeAction.start => '启动编排',
    DockerComposeAction.stop => '停止编排',
    DockerComposeAction.rebuild => '重建编排',
    DockerComposeAction.delete => '删除编排',
  };

  Future<void> _submit() async {
    if (_delete && _name.text != widget.project.name) return;
    await runOperation(widget.onConfirm, 'Docker 编排操作失败，请刷新列表检查');
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return operationDialog(
      title: _label,
      progress: '正在执行编排操作…',
      errorColor: StatusColors.failed,
      confirmKey: ValueKey('docker-compose-confirm-${widget.action.name}'),
      confirmation: _delete
          ? (input: _name, expected: widget.project.name)
          : null,
      onConfirm: _submit,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            widget.project.name,
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 16),
          Text(
            (switch (widget.action) {
              DockerComposeAction.start => '将启动此编排中已创建的服务。',
              DockerComposeAction.stop => '停止编排会中断其中所有服务。',
              DockerComposeAction.rebuild => '将停止并移除编排容器，删除可移除的编排镜像，再按原配置重新构建并启动。有 build 配置的服务将无缓存构建，其余服务重新拉取镜像。',
              DockerComposeAction.delete => '将停止并删除此编排的容器和网络，保留镜像、数据卷与配置文件。',
            }).tr,
          ),
          if (widget.action == DockerComposeAction.rebuild) ...[
            const SizedBox(height: 12),
            Text(
              '重建期间服务不可用，容器可写层中的改动会丢失。数据卷与配置文件保留，匿名卷不会自动重新挂载；仍被其他容器引用的镜像会保留。'
                  .tr,
              style: const TextStyle(color: StatusColors.failed),
            ),
          ],
          if (_delete) ...[
            const SizedBox(height: 16),
            Text(
              '请输入编排名称「@name」以确认删除，必须完全一致。'.trParams({
                'name': widget.project.name,
              }),
            ),
            const SizedBox(height: 8),
            AppTextFormField(
              key: const ValueKey('docker-compose-delete-name'),
              controller: _name,
              enabled: !busy,
              autofocus: true,
              enableSuggestions: false,
              autocorrect: false,
              smartPunctuation: false,
              decoration: AppInputDecoration(hintText: '输入编排名称'.tr),
              onFieldSubmitted: (_) => unawaited(_submit()),
            ),
          ],
        ],
      ),
    );
  }
}
