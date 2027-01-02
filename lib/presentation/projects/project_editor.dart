part of 'project_center.dart';

class _ProjectEditor extends StatefulWidget {
  const _ProjectEditor(this.workspace, {this.project});
  final CodeProjectsController workspace;
  final CodeProject? project;
  @override
  State<_ProjectEditor> createState() => _ProjectEditorState();
}

class _ProjectEditorState extends State<_ProjectEditor> {
  final _form = GlobalKey<FormState>();
  late final _id = widget.project?.id ?? CodeProject.randomId();
  late final _name = TextEditingController(text: widget.project?.name);
  late final _selector = TextEditingController(text: widget.project?.selector);
  late CodeProjectBackend _backend =
      widget.project?.backend ??
      (widget.workspace.nodes.isEmpty && widget.workspace.services.isNotEmpty
          ? CodeProjectBackend.ssh
          : CodeProjectBackend.node);
  late String? _nodeId = widget.project?.usesNode == true
      ? widget.project!.nodeId
      : widget.workspace.nodes.length == 1
      ? widget.workspace.nodes.single.id
      : null;
  bool get _useNode => _backend == CodeProjectBackend.node;
  CodeNode? get _node => widget.workspace.nodeById(_nodeId ?? '');

  Future<void> _addNode() async {
    final node = await AppNavigation.dialog<CodeNode>(
      _NodeEditor(widget.workspace),
    );
    if (mounted && node != null) setState(() => _nodeId = node.id);
  }

  late (String, String)? _selected = _initialService();
  (String, String)? _initialService() {
    final p = widget.project;
    if (p != null && !p.usesNode) return (p.hostId, p.address);
    final saved = widget.workspace.services;
    return saved.length == 1 ? (saved.single.id, saved.single.address) : null;
  }

  Host? _service() => widget.workspace.services
      .where((s) => (s.id, s.address) == _selected)
      .firstOrNull;

  Future<void> _addService() async {
    final before = widget.workspace.services.map((s) => s.id).toSet();
    // Use the standard service editor, but do not open a terminal on return.
    final saved = await AppNavigation.dialog<Host>(const HostEditDialog());
    if (!mounted) return;
    final created =
        saved ??
        widget.workspace.services
            .where((s) => !before.contains(s.id))
            .firstOrNull;
    if (created == null || !created.isSsh) return;
    final effective =
        widget.workspace.services
            .where((s) => s.id == created.id)
            .firstOrNull ??
        created;
    setState(() => _selected = (effective.id, effective.address));
  }

  late ProjectAccess _access = widget.project?.access ?? ProjectAccess.status;
  late bool _write = widget.project?.writable ?? false;
  late bool _run = widget.project?.run ?? false;
  bool _saving = false;
  String? _failure;

  @override
  void dispose() {
    _name.dispose();
    _selector.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving || !_form.currentState!.validate()) return;
    final service = _useNode ? null : _service();
    final node = _useNode ? _node : null;
    if (service == null && node == null) return;
    final project = CodeProject(
      id: _id,
      backend: _backend,
      hostId: service?.id ?? '',
      nodeId: node?.id ?? '',
      address: node == null
          ? service!.address
          : node.address(widget.workspace.gatewayOf(node)),
      name: _name.text.trim(),
      selector: _selector.text.trim(),
      access: _access,
      writable: _write,
      run: _run,
    );
    setState(() {
      _saving = true;
      _failure = null;
    });
    try {
      await widget.workspace.save(project);
      if (mounted) AppNavigation.closeDialog<void>();
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _saving = false;
          _failure = _error(e);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final existing = widget.project;
    return AppDialog(
      key: const ValueKey('project-editor-dialog'),
      title: Text((existing == null ? '添加远端项目' : '编辑远端项目').tr),
      maxWidth: 540,
      scrollable: true,
      content: Form(
        key: _form,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 14,
          children: [
            AppTextFormField(
              key: const ValueKey('project-name'),
              controller: _name,
              autofocus: true,
              decoration: AppInputDecoration(
                labelText: '项目名称'.tr,
                hintText: 'PagaCode',
              ),
              validator: (s) =>
                  CodeProject.validText(s ?? '', 80) ? null : '请输入有效的项目名称'.tr,
            ),
            AppSelectField<CodeProjectBackend>(
              key: const ValueKey('project-backend'),
              label: '接入类型'.tr,
              initialValue: _backend,
              items: [
                AppSelectOption(
                  value: CodeProjectBackend.node,
                  child: Text('PagaCode 节点（推荐，三端免 SSH）'.tr),
                ),
                AppSelectOption(
                  value: CodeProjectBackend.ssh,
                  child: Text('SSH 服务（无需常驻进程）'.tr),
                ),
              ],
              onChanged: _saving
                  ? null
                  : (value) {
                      if (value != null) setState(() => _backend = value);
                    },
            ),
            if (_useNode)
              Obx(() {
                final nodes = widget.workspace.nodes;
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 6,
                  children: [
                    AppSelectField<String>(
                      key: const ValueKey('project-node'),
                      label: 'PagaCode 节点'.tr,
                      initialValue: _node?.id,
                      items: [
                        for (final n in nodes)
                          AppSelectOption(
                            value: n.id,
                            child: Text(
                              n.address(widget.workspace.gatewayOf(n)),
                            ),
                          ),
                      ],
                      onChanged: _saving || nodes.isEmpty
                          ? null
                          : (id) => setState(() => _nodeId = id),
                      validator: (_) =>
                          _node == null ? '请选择已保存的 PagaCode 节点'.tr : null,
                    ),
                    Row(
                      children: [
                        Expanded(child: _Hint('同一开发机上的多个项目可以共用一个节点。'.tr)),
                        shadcn.GhostButton(
                          key: const ValueKey('project-new-node'),
                          size: shadcn.ButtonSize.small,
                          onPressed: _saving ? null : _addNode,
                          child: Text('新建节点'.tr),
                        ),
                      ],
                    ),
                  ],
                );
              })
            else
              Obx(() {
                final saved = widget.workspace.services;
                final current = _service();
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: 6,
                  children: [
                    AppSelectField<(String, String)>(
                      key: const ValueKey('project-ssh'),
                      label: 'SSH 服务'.tr,
                      initialValue: current == null
                          ? null
                          : (current.id, current.address),
                      items: [
                        for (final s in saved)
                          AppSelectOption(
                            value: (s.id, s.address),
                            child: Text('${s.name}  ·  ${s.address}'),
                          ),
                      ],
                      onChanged: saved.isEmpty
                          ? null
                          : (s) => setState(() => _selected = s),
                      validator: (_) =>
                          _service() == null ? '请选择已保存的 SSH 服务'.tr : null,
                    ),
                    Row(
                      children: [
                        Expanded(child: _Hint('使用时独立连接，无需打开 SSH 终端。'.tr)),
                        shadcn.GhostButton(
                          size: shadcn.ButtonSize.small,
                          onPressed: _saving ? null : _addService,
                          child: Text('新建服务'.tr),
                        ),
                      ],
                    ),
                  ],
                );
              }),
            AppTextFormField(
              key: const ValueKey('project-selector'),
              controller: _selector,
              smartPunctuation: false,
              decoration: AppInputDecoration(
                labelText: '远端项目 ID 或绝对目录'.tr,
                hintText: r'demo   /srv/code/demo   C:\src\demo',
                helperText: '使用远端已登记的项目，优先填写项目 ID。'.tr,
              ),
              validator: (text) => CodeProject.validSelector(text?.trim() ?? '')
                  ? null
                  : '请填写项目 ID 或绝对目录'.tr,
            ),
            AppSelectField<ProjectAccess>(
              label: '允许返回的内容'.tr,
              initialValue: _access,
              items: [
                for (final access in ProjectAccess.values)
                  AppSelectOption(value: access, child: Text(access.label.tr)),
              ],
              onChanged: (value) => setState(() {
                _access = value ?? ProjectAccess.status;
                if (_access != ProjectAccess.code) _write = false;
              }),
            ),
            _Hint(switch (_access) {
              ProjectAccess.status => '只返回能力、任务状态和统计信息。'.tr,
              ProjectAccess.view => '可返回文件路径、符号名称与行号，不返回源码正文。'.tr,
              ProjectAccess.code =>
                '源码、搜索片段与差异可返回本机、外部工具或所选模型。请先确认远端允许这些内容离开主机。'.tr,
            }),
            if (_access == ProjectAccess.code)
              SettingsSwitch(
                id: 'project-write',
                label: '允许补丁写入'.tr,
                description: '每次应用或回滚都需在本机核对差异。'.tr,
                value: _write,
                onChanged: (v) async => setState(() => _write = v),
              ),
            SettingsSwitch(
              id: 'project-run',
              label: '允许预设任务和语言服务器'.tr,
              description: '仅可请求远端已配置的程序，执行前需在本机批准。'.tr,
              value: _run,
              onChanged: (v) async => setState(() => _run = v),
            ),
            if (existing != null) _Hint('保存后将断开项目，外部客户端需要重新连接。'.tr),
          ],
        ),
      ),
      feedback: _failure == null
          ? null
          : Text(
              _failure!,
              style: TextStyle(
                color: shadcn.Theme.of(context).colorScheme.destructive,
              ),
            ),
      actions: [
        shadcn.GhostButton(
          onPressed: _saving ? null : () => AppNavigation.closeDialog<void>(),
          child: Text('取消'.tr),
        ),
        shadcn.PrimaryButton(
          key: const ValueKey('project-save'),
          onPressed: _saving ? null : _save,
          child: Text('保存'.tr),
        ),
      ],
    );
  }
}
