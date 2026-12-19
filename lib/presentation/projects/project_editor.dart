part of 'project_center.dart';

class _ProjectEditor extends StatefulWidget {
  const _ProjectEditor(this.workspace, {this.project, required this.onBack});
  final CodeProjectsController workspace;
  final CodeProject? project;
  final VoidCallback onBack;
  @override
  State<_ProjectEditor> createState() => _ProjectEditorState();
}

class _ProjectEditorState extends State<_ProjectEditor> {
  final _form = GlobalKey<FormState>();
  late final _name = TextEditingController(text: widget.project?.name);
  late final _selector = TextEditingController(text: widget.project?.selector);
  late Session? _selected = widget.project == null
      ? widget.workspace.terminals.firstOrNull
      : null;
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
    final previous = widget.project;
    final session = widget.workspace.boundTerminal(_selected);
    if (previous == null && session == null) return;
    final project = CodeProject(
      id: previous?.id ?? CodeProject.randomId(),
      hostId: session?.host.id ?? previous!.hostId,
      address: session?.address ?? previous!.address,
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
      if (mounted) widget.onBack();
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
    return _ProjectPage(
      title: (existing == null ? '添加远端项目' : '编辑远端项目').tr,
      maxWidth: 720,
      onBack: widget.onBack,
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
            if (existing == null)
              Obx(() {
                // A terminal can close while this tab is in the background.
                // Never silently move a draft to another host.
                final terminals = widget.workspace.terminals;
                return AppSelectField<Session>(
                  key: const ValueKey('project-ssh'),
                  label: '已连接的 SSH 终端'.tr,
                  initialValue: widget.workspace.boundTerminal(_selected),
                  items: [
                    for (final (i, s) in terminals.indexed)
                      AppSelectOption(
                        value: s,
                        child: Text('${i + 1}  ·  ${s.title}  ·  ${s.address}'),
                      ),
                  ],
                  onChanged: terminals.isEmpty
                      ? null
                      : (s) => setState(() => _selected = s),
                  validator: (s) => widget.workspace.boundTerminal(s) == null
                      ? '请先连接 SSH'.tr
                      : null,
                );
              })
            else
              Text(existing.address),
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
            if (existing != null) _Hint('保存后将断开项目并作废原 MCP 令牌。'.tr),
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
          onPressed: _saving ? null : widget.onBack,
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
