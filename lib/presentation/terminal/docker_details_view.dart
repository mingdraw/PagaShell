import 'package:flutter/widgets.dart';
import 'package:get/get.dart';

import '../../domain/ssh/docker_manager.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import 'docker_resource_labels.dart';
import 'operation_details_state.dart';
import 'operations_details_scaffold.dart';

class const DockerDetailsView({
  required final DockerResource resource,
  required final Future<DockerDetails> Function(DockerResource) readDetails,
  required final VoidCallback onBack,
  final ValueChanged<DockerResource>? onOpenTerminal,
  final ValueChanged<DockerResource>? onOpenLogs,
  super.key,
}) extends StatefulWidget {
  @override
  State<DockerDetailsView> createState() => _DockerDetailsViewState();
}

class _DockerDetailsViewState
    extends OperationDetailsState<DockerDetailsView, DockerDetails> {
  @override
  Future<DockerDetails> readDetails() => widget.readDetails(widget.resource);

  @override
  Widget build(BuildContext context) => buildDetails(
    id: 'docker-details',
    title: widget.resource.kind.detailsTitle,
    onBack: widget.onBack,
    loadingLabel: '正在获取 Docker 详情…'.tr,
    fallbackError: '无法读取 Docker 详情，请重试',
    content: (details) => _content(details.resource),
    actions: (details) {
      final resource = details?.resource ?? widget.resource;
      return [
        if (widget.onOpenTerminal case final open?)
          AppIconButton(
            semanticLabel: '终端'.tr,
            tooltip: '终端'.tr,
            onPressed: resource.fields[DockerField.state] == 'running'
                ? () => open(resource)
                : null,
            icon: const AppIcon(AppIcons.terminal, size: 15),
          ),
        if (widget.onOpenLogs case final open?)
          AppIconButton(
            semanticLabel: '查看实时日志'.tr,
            tooltip: '查看实时日志'.tr,
            onPressed: () => open(resource),
            icon: const AppIcon(AppIcons.fileText, size: 15),
          ),
      ];
    },
  );

  Widget _content(DockerResource resource) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    mainAxisSize: MainAxisSize.min,
    children: [
      _row('名称'.tr, resource.name, 'name', copyable: true),
      if (resource.kind != DockerResourceKind.compose)
        _row('ID', resource.id, 'id', copyable: true),
      for (final field in resource.fields.entries)
        _row(
          field.key.label,
          field.key.display(field.value),
          field.key.name,
          copyable: field.value.trim().isNotEmpty,
        ),
    ],
  );

  Widget _row(
    String label,
    String value,
    String name, {
    bool copyable = false,
  }) => OperationsDetailField(
    label: label,
    value: value,
    valueKey: ValueKey('docker-detail-$name'),
    copyKey: ValueKey('docker-detail-copy-$name'),
    copyable: copyable,
  );
}
