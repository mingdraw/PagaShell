import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:path/path.dart' as p;
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/configuration/ssh_config_import.dart';
import '../../application/folders/folder_controller.dart';
import '../../application/gateways/gateway_controller.dart';
import '../../application/hosts/host_controller.dart';
import '../../application/identities/identity_controller.dart';
import '../../domain/entities/host.dart';
import '../../domain/import/ssh_config_parser.dart';
import '../../domain/repositories/local_file_repository.dart';
import '../components/app_select_field.dart';
import '../configuration/configuration_transfer_dialog.dart';
import '../navigation/app_notice.dart';
import 'settings_page_layout.dart';

class DataMigrationSettingsSection extends StatefulWidget {
  const DataMigrationSettingsSection({super.key, this.pickSshConfig});

  final Future<XFile?> Function()? pickSshConfig;

  @override
  State<DataMigrationSettingsSection> createState() => _MigrationState();
}

class _MigrationState extends State<DataMigrationSettingsSection> {
  final _folders = Get.find<FolderController>();
  final _hosts = Get.find<HostController>();
  late final _import = SshConfigImport(
    hosts: _hosts,
    gateways: Get.find<GatewayController>(),
    identities: Get.find<IdentityController>(),
    home: Get.find<LocalFileRepository>().homeDirectory,
  );
  final _selected = <SshConfigEntry>{};
  final _keyPaths = <SshConfigEndpoint, String>{};
  SshConfigPreview? _preview;
  List<Host> _existing = const [];
  String _fileName = '';
  String _folderId = '';
  bool _busy = false;
  bool _importKeys = false;
  SshImportConflict _conflict = SshImportConflict.skip;

  bool _hasConflict(SshConfigEntry entry) => _existing.any(
    (host) =>
        host.folderId == _targetFolder &&
        host.name.toLowerCase() == entry.alias.toLowerCase(),
  );

  String? get _targetFolder => _folderId.isEmpty ? null : _folderId;

  Future<XFile?> _pick() async {
    if (widget.pickSshConfig case final pick?) return pick();
    final home = _import.home;
    final directory = home == null ? null : p.join(home, '.ssh');
    // The home directory can live on a network volume.
    // ignore: avoid_slow_async_io
    final hasSshDirectory =
        directory != null &&
        // ignore: avoid_slow_async_io
        await Directory(directory).exists();
    return openFile(initialDirectory: hasSshDirectory ? directory : home);
  }

  Future<void> _load() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final file = await _pick();
      if (!mounted || file == null) return;
      final username =
          Platform.environment[Platform.isWindows ? 'USERNAME' : 'USER'];
      final preview = SshConfigParser(localUsername: username ?? 'root')
          .parse(await SshConfigImport.readLocalFile(file.path));
      final existing = await _hosts.loadAll();
      final keyPaths = <SshConfigEndpoint, String>{};
      for (final entry in preview.entries) {
        if (!mounted) return;
        if (entry.issue != null) continue;
        for (final endpoint in [entry.endpoint, entry.jump].nonNulls) {
          if (await _import.findKey(endpoint) case final path?) {
            keyPaths[endpoint] = path;
          }
        }
      }
      if (!mounted) return;
      setState(() {
        _fileName = file.name;
        _preview = preview;
        _existing = existing;
        _keyPaths
          ..clear()
          ..addAll(keyPaths);
        _selected
          ..clear()
          ..addAll(preview.entries.where((entry) => entry.issue == null));
        _importKeys = false;
      });
    } on Object {
      if (mounted) AppNotice.error('无法读取 OpenSSH 配置，请检查文件格式或权限（上限 256 KiB）');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _save() async {
    if (_busy || _selected.isEmpty) return;
    setState(() => _busy = true);
    try {
      final result = await _import.save(
        selected: _preview!.entries.where(_selected.contains),
        folderId: _targetFolder,
        conflict: _conflict,
        approvedKeys: _importKeys ? Map.of(_keyPaths) : const {},
      );
      if (!mounted) return;
      final summary = '已导入 @imported 项，跳过 @skipped 项，失败 @failed 项'.trParams({
        'imported': '${result.imported}',
        'skipped': '${result.skipped}',
        'failed': '${result.failed}',
      });
      if (result.failed == 0 && result.failedKeys == 0) {
        AppNotice.success(summary);
      } else {
        AppNotice.error(
          result.failedKeys == 0
              ? summary
              : '$summary\n${'有 @count 个私钥未能导入。带口令的私钥可在凭证中手动添加。'.trParams({'count': '${result.failedKeys}'})}',
        );
      }
      setState(() => _preview = null);
    } on Object {
      if (mounted) AppNotice.error('OpenSSH 导入失败，请重试');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: 16,
    children: [
      SettingsSectionCard(
        title: 'PagaShell 配置文件',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 10,
          children: [
            Text('使用 .pagashell 文件备份或迁移配置，导出时可选择使用密码加密。'.tr),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                shadcn.OutlineButton(
                  key: const ValueKey('migration-import-pagashell'),
                  onPressed: showConfigurationImportDialog,
                  child: Text('导入配置'.tr),
                ),
                shadcn.OutlineButton(
                  key: const ValueKey('migration-export-pagashell'),
                  onPressed: showConfigurationExportDialog,
                  child: Text('导出配置'.tr),
                ),
              ],
            ),
          ],
        ),
      ),
      SettingsSectionCard(
        title: '导入 OpenSSH 配置',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 12,
          children: [
            Text('选择 ~/.ssh/config 或其他 OpenSSH 配置文件，先预览和勾选服务，再导入。'.tr),
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: shadcn.OutlineButton(
                key: const ValueKey('migration-pick-openssh'),
                onPressed: _busy ? null : _load,
                child: Text('选择文件…'.tr),
              ),
            ),
            if (_preview case final preview?)
              ..._buildPreview(context, preview),
          ],
        ),
      ),
    ],
  );

  List<Widget> _buildPreview(BuildContext context, SshConfigPreview preview) {
    final muted = shadcn.Theme.of(context).colorScheme.mutedForeground;
    final selectedHasKeys = _selected.any(
      (entry) =>
          _keyPaths.containsKey(entry.endpoint) ||
          _keyPaths.containsKey(entry.jump),
    );
    return [
      Text('预览：@file'.trParams({'file': _fileName})),
      if (preview.hasUnsupportedSections)
        Text(
          '已忽略 Include 和 Match；请核对预览中的地址和连接方式。'.tr,
          style: TextStyle(color: muted),
        ),
      if (preview.entries.isEmpty)
        Text('没有找到明确的 Host 别名'.tr)
      else ...[
        Obx(
          () => AppSelectField<String>(
            label: '目标文件夹'.tr,
            initialValue: _folderId,
            items: [
              AppSelectOption(value: '', child: Text('未分组'.tr)),
              for (final folder in _folders.folders)
                AppSelectOption(
                  value: folder.id,
                  child: Text(_folders.pathOf(folder.id)),
                ),
            ],
            onChanged: _busy || _folders.folders.isEmpty
                ? null
                : (value) {
                    setState(() => _folderId = value ?? '');
                  },
          ),
        ),
        AppSelectField<SshImportConflict>(
          label: '同名服务处理'.tr,
          initialValue: _conflict,
          items: [
            AppSelectOption(
              value: SshImportConflict.skip,
              child: Text('跳过同名服务'.tr),
            ),
            AppSelectOption(
              value: SshImportConflict.rename,
              child: Text('自动改名并保留两项'.tr),
            ),
          ],
          onChanged: _busy
              ? null
              : (value) {
                  if (value != null) setState(() => _conflict = value);
                },
        ),
        Row(
          spacing: 8,
          children: [
            Semantics(
              label: '将勾选服务及其跳板机的本地私钥存入凭证库'.tr,
              child: shadcn.Checkbox(
                state: _importKeys && selectedHasKeys
                    ? shadcn.CheckboxState.checked
                    : shadcn.CheckboxState.unchecked,
                onChanged: _busy || !selectedHasKeys
                    ? null
                    : (state) => setState(
                        () =>
                            _importKeys = state == shadcn.CheckboxState.checked,
                      ),
              ),
            ),
            Expanded(child: Text('将勾选服务及其跳板机的本地私钥存入凭证库'.tr)),
          ],
        ),
        const shadcn.Divider(),
        for (final entry in preview.entries) _entry(entry, muted),
      ],
      Wrap(
        spacing: 8,
        runSpacing: 8,
        alignment: WrapAlignment.end,
        children: [
          shadcn.OutlineButton(
            onPressed: _busy ? null : () => setState(() => _preview = null),
            child: Text('取消'.tr),
          ),
          shadcn.PrimaryButton(
            key: const ValueKey('migration-confirm-openssh'),
            onPressed: _busy || _selected.isEmpty ? null : _save,
            child: Text(
              '导入所选（@count）'.trParams({'count': '${_selected.length}'}),
            ),
          ),
        ],
      ),
    ];
  }

  Widget _entry(SshConfigEntry entry, Color muted) {
    final issue = switch (entry.issue) {
      SshConfigIssue.invalidEndpoint => '地址、用户名或端口无效',
      SshConfigIssue.unsupportedProxy => '不支持多级跳板或 ProxyCommand，此项不会导入',
      null => null,
    };
    final endpoints = [entry.endpoint, entry.jump].nonNulls;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 10,
      children: [
        shadcn.Checkbox(
          key: ValueKey('migration-ssh-${entry.alias}'),
          state: _selected.contains(entry)
              ? shadcn.CheckboxState.checked
              : shadcn.CheckboxState.unchecked,
          onChanged: _busy || issue != null
              ? null
              : (state) => setState(() {
                  if (state == shadcn.CheckboxState.checked) {
                    _selected.add(entry);
                  } else {
                    _selected.remove(entry);
                  }
                }),
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 3,
            children: [
              Text(
                entry.alias,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              if (entry.endpoint case final endpoint?) Text(endpoint.address),
              if (entry.jump case final jump?)
                Text('跳板机：@address'.trParams({'address': jump.address})),
              if (issue != null) Text(issue.tr, style: TextStyle(color: muted)),
              if (_hasConflict(entry))
                Text('目标文件夹已有同名服务'.tr, style: TextStyle(color: muted)),
              for (final endpoint in endpoints)
                if (_keyPaths[endpoint] case final path?)
                  Text(
                    '本地私钥：@path'.trParams({'path': path}),
                    style: TextStyle(color: muted, fontSize: 12),
                  ),
            ],
          ),
        ),
      ],
    );
  }
}
