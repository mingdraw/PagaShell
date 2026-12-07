import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/configuration/ssh_config_import.dart';
import '../../application/configuration/ssh_tool_import_service.dart';
import '../../application/folders/folder_controller.dart';
import '../../application/gateways/gateway_controller.dart';
import '../../application/hosts/host_controller.dart';
import '../../application/identities/identity_controller.dart';
import '../../domain/entities/folder.dart';
import '../../domain/entities/host.dart';
import '../../domain/import/parsers/ssh_tool_import_dispatcher.dart';
import '../../domain/import/ssh_tool_import.dart';
import '../../domain/repositories/local_file_repository.dart';
import '../components/app_select_field.dart';
import '../components/app_text_form_field.dart';
import '../configuration/configuration_transfer_dialog.dart';
import '../navigation/app_notice.dart';
import 'settings_page_layout.dart';

class DataMigrationSettingsSection extends StatefulWidget {
  const DataMigrationSettingsSection({
    super.key,
    this.pickSshConfig,
    this.pickImportFiles,
    this.pickImportDirectory,
  });

  final Future<XFile?> Function()? pickSshConfig;
  final Future<List<XFile>> Function(SshImportSource source)? pickImportFiles;
  final Future<String?> Function(SshImportSource source)? pickImportDirectory;

  @override
  State<DataMigrationSettingsSection> createState() => _MigrationState();
}

class _MigrationState extends State<DataMigrationSettingsSection> {
  final _folders = Get.find<FolderController>();
  final _hosts = Get.find<HostController>();
  late final _import = SshToolImportService(
    hosts: _hosts,
    folders: _folders,
    gateways: Get.find<GatewayController>(),
    identities: Get.find<IdentityController>(),
    home: Get.find<LocalFileRepository>().homeDirectory,
  );
  final _searchController = TextEditingController();
  final _selected = <ImportedServiceEntry>{};
  final _keyPaths = <ImportedEndpoint, String>{};

  SshImportSource _source = SshImportSource.auto;
  SshToolImportPreview? _preview;
  List<Host> _existingHosts = const [];
  List<Folder> _existingFolders = const [];
  String _previewLabel = '';
  String _folderId = '';
  String _searchQuery = '';
  bool _busy = false;
  bool _preserveFolders = true;
  bool _importKeys = false;
  bool _importPasswords = false;
  SshImportConflict _conflict = SshImportConflict.skip;

  String? get _targetFolder =>
      (_folderId.isEmpty || _folders.byId(_folderId) == null)
      ? null
      : _folderId;

  void _syncOptIns() {
    if (!_selected.any(_entryHasKeyMaterial)) {
      _importKeys = false;
    }
    if (!_selected.any(
      (entry) =>
          entry.plaintextPassword != null &&
          entry.plaintextPassword!.isNotEmpty,
    )) {
      _importPasswords = false;
    }
  }

  @override
  void initState() {
    super.initState();
    _searchController.addListener(_onSearchChanged);
  }

  @override
  void dispose() {
    _searchController.removeListener(_onSearchChanged);
    _searchController.dispose();
    super.dispose();
  }

  void _onSearchChanged() {
    final next = _searchController.text.trim().toLowerCase();
    if (next == _searchQuery) return;
    setState(() => _searchQuery = next);
  }

  bool _hasConflict(ImportedServiceEntry entry) => _import.hasConflict(
    entry,
    existingHosts: _existingHosts,
    existingFolders: _existingFolders,
    baseFolderId: _targetFolder,
    preserveFolders: _preserveFolders,
  );

  Future<List<XFile>> _pickFiles() async {
    if (widget.pickImportFiles case final pick?) return pick(_source);
    if (widget.pickSshConfig case final legacyPick?) {
      final file = await legacyPick();
      return file == null ? const [] : [file];
    }
    final initialDirectory = await _import.initialDirectoryFor(_source);
    if (_source.supportsMultipleFiles) {
      return openFiles(initialDirectory: initialDirectory);
    }
    final single = await openFile(initialDirectory: initialDirectory);
    return single == null ? const [] : [single];
  }

  Future<String?> _pickDirectory() async {
    if (widget.pickImportDirectory case final pick?) return pick(_source);
    final initialDirectory = await _import.initialDirectoryFor(_source);
    return getDirectoryPath(initialDirectory: initialDirectory);
  }

  Future<void> _loadFiles() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final picked = await _pickFiles();
      if (!mounted || picked.isEmpty) return;
      final files = await SshToolImportService.readFiles(
        picked.map((file) => file.path),
      );
      if (files.isEmpty) return;
      final label = picked.length == 1
          ? picked.first.name
          : '@count 个文件'.trParams({'count': '${picked.length}'});
      await _applyLoadedFiles(files, label: label);
    } on Object {
      if (mounted) {
        AppNotice.error('无法读取所选配置文件，请检查文件格式、编码或文件大小上限');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _loadDirectory() async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final dirPath = await _pickDirectory();
      if (!mounted || dirPath == null || dirPath.trim().isEmpty) return;
      final files = await SshToolImportService.readDirectory(
        dirPath,
        source: _source,
      );
      if (!mounted) return;
      if (files.isEmpty) {
        AppNotice.error('所选目录中未找到匹配的配置文件');
        return;
      }
      final label = dirPath
          .split(RegExp(r'[/\\]+'))
          .lastWhere((s) => s.isNotEmpty, orElse: () => dirPath);
      await _applyLoadedFiles(files, label: label);
    } on Object {
      if (mounted) {
        AppNotice.error('无法读取所选目录中的配置文件，请检查权限或文件格式');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _applyLoadedFiles(
    List<ImportedConfigFile> files, {
    required String label,
  }) async {
    final username =
        Platform.environment[Platform.isWindows ? 'USERNAME' : 'USER'];
    final preview = parseSshToolImport(
      source: _source,
      files: files,
      localUsername: username ?? 'root',
    );
    final existingHosts = await _hosts.loadAll();
    final existingFolders = await _folders.folderRepository.getAll();
    final keyPaths = <ImportedEndpoint, String>{};
    for (final entry in preview.entries) {
      if (!mounted) return;
      if (entry.issue != null) continue;
      for (final endpoint in [?entry.endpoint, ...entry.jumps]) {
        if (await _import.findKey(endpoint, source: entry.source)
            case final path?) {
          keyPaths[endpoint] = path;
        }
      }
    }
    if (!mounted) return;
    _searchController.clear();
    setState(() {
      _previewLabel = label;
      _preview = preview;
      _existingHosts = existingHosts;
      _existingFolders = existingFolders;
      _keyPaths
        ..clear()
        ..addAll(keyPaths);
      _selected
        ..clear()
        ..addAll(preview.entries.where((entry) => entry.issue == null));
      _searchQuery = '';
      _preserveFolders = true;
      _importKeys = false;
      _importPasswords = false;
    });
  }

  Future<void> _save() async {
    if (_busy || _selected.isEmpty || _preview == null) return;
    setState(() => _busy = true);
    try {
      final result = await _import.save(
        selected: _preview!.entries.where(_selected.contains),
        baseFolderId: _targetFolder,
        preserveFolders: _preserveFolders,
        conflict: _conflict,
        approvedKeyPaths: _importKeys ? Map.of(_keyPaths) : const {},
        importInlineKeys: _importKeys,
        importPasswords: _importPasswords,
      );
      if (!mounted) return;
      final baseSummary = '已导入 @imported 项，跳过 @skipped 项，失败 @failed 项'.trParams(
        {
          'imported': '${result.imported}',
          'skipped': '${result.skipped}',
          'failed': '${result.failed}',
        },
      );
      final summary = result.createdFolders > 0
          ? '$baseSummary\n${'新建了 @count 个文件夹分组'.trParams({'count': '${result.createdFolders}'})}'
          : baseSummary;
      final warnings = <String>[];
      if (result.failedKeys > 0) {
        warnings.add(
          '有 @count 个私钥未能导入。带口令的私钥可在凭证中手动添加。'.trParams({
            'count': '${result.failedKeys}',
          }),
        );
      }
      if (result.failedPasswords > 0) {
        warnings.add(
          '有 @count 个密码未能存入钥匙串。'.trParams({
            'count': '${result.failedPasswords}',
          }),
        );
      }
      if (result.failed == 0 && warnings.isEmpty) {
        AppNotice.success(summary);
      } else {
        AppNotice.error(
          warnings.isEmpty ? summary : '$summary\n${warnings.join('\n')}',
        );
      }
      setState(() => _preview = null);
    } on Object {
      if (mounted) AppNotice.error('服务配置导入失败，请重试');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final muted = shadcn.Theme.of(context).colorScheme.mutedForeground;
    return Column(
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
          title: '导入外部 SSH 服务配置',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 12,
            children: [
              AppSelectField<SshImportSource>(
                key: const ValueKey('migration-import-source'),
                label: '来源工具'.tr,
                initialValue: _source,
                items: [
                  for (final source in SshImportSource.values)
                    AppSelectOption(
                      value: source,
                      child: Text(source.label.tr),
                    ),
                ],
                onChanged: _busy
                    ? null
                    : (value) {
                        if (value == null || value == _source) return;
                        setState(() {
                          _source = value;
                          _preview = null;
                        });
                      },
              ),
              Text(
                '${_source.hint.tr}（${_source.formatSummary}）',
                style: TextStyle(fontSize: 12, color: muted),
              ),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  shadcn.OutlineButton(
                    key: const ValueKey('migration-pick-openssh'),
                    onPressed: _busy ? null : _loadFiles,
                    child: Text('选择文件…'.tr),
                  ),
                  if (_source.supportsDirectory)
                    shadcn.OutlineButton(
                      key: const ValueKey('migration-pick-directory'),
                      onPressed: _busy ? null : _loadDirectory,
                      child: Text('选择目录…'.tr),
                    ),
                ],
              ),
              if (_preview case final preview?)
                ..._buildPreview(context, preview),
            ],
          ),
        ),
      ],
    );
  }

  List<Widget> _buildPreview(
    BuildContext context,
    SshToolImportPreview preview,
  ) {
    final muted = shadcn.Theme.of(context).colorScheme.mutedForeground;
    final selectableEntries = preview.entries
        .where((entry) => entry.issue == null)
        .toList();
    final allSelected =
        selectableEntries.isNotEmpty &&
        selectableEntries.every(_selected.contains);
    final selectedHasKeys = _selected.any(_entryHasKeyMaterial);
    final selectedHasPasswords = _selected.any(
      (entry) =>
          entry.plaintextPassword != null &&
          entry.plaintextPassword!.isNotEmpty,
    );
    final visibleEntries = _filterEntries(preview.entries);

    return [
      Row(
        spacing: 8,
        children: [
          Expanded(
            child: Text(
              '预览：@file（@source）'.trParams({
                'file': _previewLabel,
                'source': preview.detectedSource.label.tr,
              }),
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
          ),
          if (selectableEntries.isNotEmpty)
            shadcn.OutlineButton(
              key: const ValueKey('migration-toggle-all'),
              onPressed: _busy
                  ? null
                  : () => setState(() {
                      if (allSelected) {
                        _selected.clear();
                      } else {
                        _selected
                          ..clear()
                          ..addAll(selectableEntries);
                      }
                      _syncOptIns();
                    }),
              child: Text((allSelected ? '取消全选' : '全选').tr),
            ),
        ],
      ),
      if (preview.hasIgnoredOpenSshSections)
        Text(
          '已忽略 Include 和 Match；请核对预览中的地址和连接方式。'.tr,
          style: TextStyle(fontSize: 12, color: muted),
        ),
      if (preview.hasEncryptedFiles)
        Text(
          '文件或压缩包已加密，无法直接解析；请先在原工具中关闭加密后重新导出。'.tr,
          style: TextStyle(fontSize: 12, color: muted),
        ),
      if (preview.skippedNonSshCount > 0)
        Text(
          '已自动忽略 @count 项非 SSH 协议连接（如 RDP、VNC、Telnet 等）。'.trParams({
            'count': '${preview.skippedNonSshCount}',
          }),
          style: TextStyle(fontSize: 12, color: muted),
        ),
      if (preview.hasEncryptedCredentials)
        Text(
          '部分连接包含原工具加密保存的密码或密钥，导入后需重新填写或绑定凭证。'.tr,
          style: TextStyle(fontSize: 12, color: muted),
        ),
      if (preview.entries.isEmpty)
        Text('未检测到可导入的 SSH 服务'.tr)
      else ...[
        if (preview.entries.length > 8)
          AppTextFormField(
            key: const ValueKey('migration-preview-search'),
            controller: _searchController,
            enabled: !_busy,
            decoration: AppInputDecoration(
              labelText: '筛选服务'.tr,
              hintText: '搜索名称、地址、用户名或分组'.tr,
            ),
          ),
        Obx(
          () => AppSelectField<String>(
            label: '目标文件夹'.tr,
            initialValue: _targetFolder ?? '',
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
        if (preview.hasFolderStructure)
          Row(
            spacing: 8,
            children: [
              Semantics(
                label: '保留原工具的文件夹分组结构'.tr,
                child: shadcn.Checkbox(
                  key: const ValueKey('migration-preserve-folders'),
                  state: _preserveFolders
                      ? shadcn.CheckboxState.checked
                      : shadcn.CheckboxState.unchecked,
                  onChanged: _busy
                      ? null
                      : (state) => setState(
                          () => _preserveFolders =
                              state == shadcn.CheckboxState.checked,
                        ),
                ),
              ),
              Expanded(child: Text('保留原工具的文件夹分组结构'.tr)),
            ],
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
                key: const ValueKey('migration-import-keys'),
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
        if (preview.hasPlaintextPasswords)
          Row(
            spacing: 8,
            children: [
              Semantics(
                label: '将包含的明文密码安全存入本机钥匙串'.tr,
                child: shadcn.Checkbox(
                  key: const ValueKey('migration-import-passwords'),
                  state: _importPasswords && selectedHasPasswords
                      ? shadcn.CheckboxState.checked
                      : shadcn.CheckboxState.unchecked,
                  onChanged: _busy || !selectedHasPasswords
                      ? null
                      : (state) => setState(
                          () => _importPasswords =
                              state == shadcn.CheckboxState.checked,
                        ),
                ),
              ),
              Expanded(child: Text('将包含的明文密码安全存入本机钥匙串'.tr)),
            ],
          ),
        const shadcn.Divider(),
        if (visibleEntries.isEmpty)
          Text('没有匹配的服务'.tr, style: TextStyle(color: muted))
        else if (visibleEntries.length > 6)
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 360),
            child: ListView.separated(
              primary: false,
              shrinkWrap: true,
              itemCount: visibleEntries.length,
              separatorBuilder: (_, _) => const SizedBox(height: 10),
              itemBuilder: (_, index) =>
                  _entry(visibleEntries[index], index, muted),
            ),
          )
        else
          for (var i = 0; i < visibleEntries.length; i++)
            _entry(visibleEntries[i], i, muted),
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

  bool _entryHasKeyMaterial(ImportedServiceEntry entry) =>
      _hasKeyMaterial(entry.endpoint) || entry.jumps.any(_hasKeyMaterial);

  bool _hasKeyMaterial(ImportedEndpoint? endpoint) =>
      endpoint != null &&
      (_keyPaths.containsKey(endpoint) || endpoint.inlinePrivateKey != null);

  List<ImportedServiceEntry> _filterEntries(
    List<ImportedServiceEntry> entries,
  ) {
    if (_searchQuery.isEmpty) return entries;
    return entries.where((entry) {
      final haystack = [
        entry.name,
        entry.endpoint?.address ?? '',
        for (final hop in entry.jumps) hop.address,
        entry.folderPath.join('/'),
        entry.note,
        ...entry.tags,
      ].join(' ').toLowerCase();
      return haystack.contains(_searchQuery);
    }).toList();
  }

  Widget _entry(ImportedServiceEntry entry, int index, Color muted) {
    final issue = switch (entry.issue) {
      ImportedServiceIssue.invalidEndpoint => '地址、用户名或端口无效',
      ImportedServiceIssue.unsupportedProxy =>
        '不支持的代理配置（ProxyCommand、循环引用或超过 5 级跳板），此项不会导入',
      null => null,
    };
    final endpoints = [?entry.endpoint, ...entry.jumps];
    final displayedKeyPaths = {
      for (final endpoint in endpoints) ?_keyPaths[endpoint],
    };
    final hasInlineKey = endpoints.any((e) => e.inlinePrivateKey != null);
    final hasPassword =
        entry.plaintextPassword != null && entry.plaintextPassword!.isNotEmpty;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: 10,
      children: [
        shadcn.Checkbox(
          key: ValueKey('migration-entry-$index'),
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
                  _syncOptIns();
                }),
        ),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: 3,
            children: [
              Text(
                entry.name,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              if (entry.folderPath.isNotEmpty)
                Text(
                  '分组：@path'.trParams({'path': entry.folderPath.join(' / ')}),
                  style: TextStyle(color: muted, fontSize: 12),
                ),
              if (entry.endpoint case final endpoint?) Text(endpoint.address),
              if (entry.jumps.isNotEmpty)
                Text(
                  '跳板机：@address'.trParams({
                    'address': entry.jumps
                        .map((hop) => hop.address)
                        .join(' → '),
                  }),
                ),
              if (entry.note.isNotEmpty)
                Text(
                  entry.note,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: muted, fontSize: 12),
                ),
              if (entry.tags.isNotEmpty)
                Text(
                  '标签：@tags'.trParams({'tags': entry.tags.join(', ')}),
                  style: TextStyle(color: muted, fontSize: 12),
                ),
              if (issue != null) Text(issue.tr, style: TextStyle(color: muted)),
              if (issue == null && _hasConflict(entry))
                Text('目标文件夹已有同名服务'.tr, style: TextStyle(color: muted)),
              for (final path in displayedKeyPaths)
                Text(
                  '本地私钥：@path'.trParams({'path': path}),
                  style: TextStyle(color: muted, fontSize: 12),
                ),
              if (hasInlineKey)
                Text(
                  '包含内联私钥，可勾选存入凭证库'.tr,
                  style: TextStyle(color: muted, fontSize: 12),
                ),
              if (hasPassword)
                Text(
                  '包含明文密码，可勾选存入钥匙串'.tr,
                  style: TextStyle(color: muted, fontSize: 12),
                ),
            ],
          ),
        ),
      ],
    );
  }
}
