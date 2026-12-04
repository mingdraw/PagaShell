import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../domain/ssh/docker_manager.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../localization/app_translations.dart';
import 'docker_resource_labels.dart';
import 'operations_details_scaffold.dart';

class DockerDetailsView extends StatefulWidget {
  const DockerDetailsView({
    required this.resource,
    required this.readDetails,
    required this.onBack,
    this.onOpenTerminal,
    this.onOpenLogs,
    super.key,
  });

  final DockerResource resource;
  final Future<DockerDetails> Function(DockerResource) readDetails;
  final VoidCallback onBack;
  final ValueChanged<DockerResource>? onOpenTerminal;
  final ValueChanged<DockerResource>? onOpenLogs;

  @override
  State<DockerDetailsView> createState() => _DockerDetailsViewState();
}

class _DockerDetailsViewState extends State<DockerDetailsView> {
  late Future<DockerDetails> _details;

  @override
  void initState() {
    super.initState();
    _details = widget.readDetails(widget.resource);
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<DockerDetails>(
    future: _details,
    builder: (context, snapshot) {
      final loading = snapshot.connectionState != ConnectionState.done;
      final resource = loading || !snapshot.hasData
          ? widget.resource
          : snapshot.requireData.resource;
      return OperationsDetailsScaffold(
        title: widget.resource.kind.detailsTitle,
        onBack: widget.onBack,
        backKey: const ValueKey('docker-details-close'),
        refreshKey: const ValueKey('docker-details-refresh'),
        hasError: snapshot.hasError,
        onRefresh: loading
            ? null
            : () => setState(() {
                _details = widget.readDetails(widget.resource);
              }),
        actions: [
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
        ],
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
                    Flexible(child: Text('正在获取 Docker 详情…'.tr)),
                  ],
                ),
              )
            : snapshot.hasError
            ? Text(
                AppTranslations.error(
                  snapshot.error is SshEngineException
                      ? (snapshot.error! as SshEngineException).message
                      : '无法读取 Docker 详情，请重试',
                ),
                key: const ValueKey('docker-details-error'),
                style: TextStyle(
                  color: shadcn.Theme.of(context).colorScheme.destructive,
                ),
              )
            : _content(resource),
      );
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
