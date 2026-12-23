part of 'project_center.dart';

class _ProjectInspector extends StatefulWidget {
  const _ProjectInspector(this.client, {required this.onBack, super.key});
  final ProjectClient client;
  final VoidCallback onBack;
  @override
  State<_ProjectInspector> createState() => _ProjectInspectorState();
}

class _ProjectInspectorState extends State<_ProjectInspector> {
  final _input = TextEditingController();
  late final _caps = widget.client.capabilities;
  late String _kind = _caps.view ? 'file' : 'status';
  bool _busy = false;
  String? _errorText;
  ProjectJson? _page;
  ProjectJson _query = {};
  ProjectTool? _tool;
  ({String title, ProjectTool tool, ProjectJson args, ProjectJson data})?
  _selected;
  static const _mono = TextStyle(
    fontFamily: 'Cascadia Mono',
    fontSize: 12,
    height: 1.5,
  );

  @override
  void initState() {
    super.initState();
    unawaited(_load(ProjectTool.status));
  }

  @override
  void dispose() {
    _input.dispose();
    super.dispose();
  }

  Future<void> _load(ProjectTool tool, [ProjectJson args = const {}]) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _errorText = null;
    });
    try {
      final result = await widget.client.call(
        tool.toolName,
        args,
        caller: ProjectCaller.desktop,
      );
      if (!mounted) return;
      if (tool == ProjectTool.taskStart || tool == ProjectTool.taskCancel) {
        _page = await widget.client.call(
          ProjectTool.taskList.toolName,
          {},
          caller: ProjectCaller.desktop,
        );
        _tool = ProjectTool.taskList;
      } else {
        _query = args;
        _page = result;
        _tool = tool;
      }
    } on Object catch (e) {
      _errorText = _error(e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _detail(String title, ProjectTool tool, ProjectJson args) async {
    if (_busy) return;
    final previous = _selected;
    setState(() {
      _busy = true;
      _errorText = null;
    });
    try {
      final data = await widget.client.call(
        tool.toolName,
        args,
        caller: ProjectCaller.desktop,
      );
      if (!mounted || !widget.client.connected || _selected != previous) return;
      _selected = (title: title, tool: tool, args: args, data: data);
    } on Object catch (e) {
      if (!mounted || _selected != previous) return;
      _selected = null;
      _errorText = _error(e);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Widget _detailBody(ProjectTool tool, ProjectJson data) {
    if (tool == ProjectTool.graph) return _relations(data);
    if (tool == ProjectTool.taskStatus) return _taskResult(data);
    if (tool == ProjectTool.gitDiff && data['diff'] is String) {
      final diff = data['diff'] as String;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (diff.isEmpty)
            Text('没有差异'.tr)
          else
            UnifiedDiffView(diffText: diff, code: true),
          if (data['truncated'] == true) _Hint('结果已截断，请缩小查询范围'.tr),
        ],
      );
    }
    if (data['files'] case [final ProjectJson item]) {
      if (item['content'] case final String content) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 8,
          children: [
            _Hint('SHA-256  ${item["sha256"]}'),
            AppSelectableRegion(child: Text(content, style: _mono)),
            if (item['next_start_line'] != null) _Hint('当前仅显示选定片段'.tr),
          ],
        );
      }
    }
    return _Hint('PagaCode 协议不兼容，请核对助手版本'.tr);
  }

  String _stateLabel(Object? state) => switch (state) {
    'queued' => '排队中'.tr,
    'running' => '运行中'.tr,
    'succeeded' => '已完成'.tr,
    'failed' => '失败'.tr,
    'cancelled' => '已取消'.tr,
    'timed_out' => '已超时'.tr,
    'policy_changed' => '远端策略已更改'.tr,
    _ => '已中断'.tr,
  };

  Widget _taskResult(ProjectJson task) {
    final tests = task['tests'];
    final diagnostics = task['diagnostics'];
    final rows = diagnostics is List<dynamic>
        ? diagnostics.whereType<ProjectJson>()
        : const <ProjectJson>[];
    return AppSelectableRegion(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 8,
        children: [
          Text('${task["name"]}  ·  ${_stateLabel(task["state"])}'),
          _Hint('${task["task_id"]}'),
          if (task['exit_code'] case final int code) Text('${'退出码'.tr}  $code'),
          if (task['errors'] != null)
            Text(
              '错误 @errors · 警告 @warnings'.trParams({
                'errors': '${task["errors"]}',
                'warnings': '${task["warnings"]}',
              }),
            ),
          if (tests is ProjectJson)
            Text(
              '测试通过 @passed · 失败 @failed · 跳过 @skipped'.trParams({
                'passed': '${tests["passed"]}',
                'failed': '${tests["failed"]}',
                'skipped': '${tests["skipped"]}',
              }),
            ),
          if (task['truncated'] == true) _Hint('诊断摘要已截断'.tr),
          for (final row in rows)
            Text(
              [
                row['severity'],
                [
                  row['path'],
                  row['line'],
                  row['column'],
                ].whereType<Object>().join(':'),
                row['message'],
              ].whereType<String>().join('  '),
              style: _mono,
            ),
        ],
      ),
    );
  }

  void _search() {
    if (_kind == 'graph') {
      final name = _input.text.trim();
      if (name.isEmpty) {
        setState(() => _errorText = '请输入完整符号名'.tr);
        return;
      }
      unawaited(_load(ProjectTool.graph, {'symbol': name, 'limit': 24}));
      return;
    }
    if (_kind == 'text' && _input.text.isEmpty) {
      setState(() => _errorText = '输入搜索文本'.tr);
      return;
    }
    unawaited(
      _load(ProjectTool.search, {
        'kind': _kind,
        'query': _input.text,
        'limit': 24,
      }),
    );
  }

  Widget _relations(ProjectJson data) {
    final nodes = (data['nodes'] as List<dynamic>).cast<ProjectJson>();
    final edges = (data['edges'] as List<dynamic>).cast<ProjectJson>();
    String relation(Object? kind) => switch (kind) {
      'calls' => '调用'.tr,
      'imports' => '导入'.tr,
      'inherits' => '继承'.tr,
      'contains' => '包含'.tr,
      _ => '引用'.tr,
    };
    return AppSelectableRegion(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10,
        children: [
          _Hint('按语法分析关联，同名符号可能有多个候选。'.tr),
          if (data['incomplete'] == true || data['truncated'] == true)
            _Hint('结果已截断，请缩小查询范围'.tr),
          if (nodes.isEmpty) Text('暂无结果'.tr),
          for (final index in (data['roots'] as List<dynamic>).cast<int>())
            Text(
              '${nodes[index]["name"]}  ·  ${nodes[index]["lang"]}  ·  ${nodes[index]["path"]}:${nodes[index]["line"]}',
              style: _mono,
            ),
          for (final edge in edges)
            Builder(
              builder: (context) {
                final from = nodes[edge['from'] as int];
                final to = nodes[edge['to'] as int];
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      [
                        from['name'],
                        relation(edge['kind']),
                        to['name'],
                        if (edge['ambiguous'] == true) '（候选）'.tr,
                      ].join('  '),
                    ),
                    _Hint(
                      '${from["path"]}:${edge["line"]}  →  ${to["path"]}:${to["line"]}',
                    ),
                  ],
                );
              },
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Obx(() {
    final connected = widget.client.connected;
    final tools = _caps.tools;
    final detail = _selected;
    if (connected && detail != null) {
      return _ProjectPage(
        title: detail.title,
        onBack: () => setState(() => _selected = null),
        backLabel: '返回项目'.tr,
        toolbar: [
          AppIconButton(
            key: const ValueKey('project-refresh-detail'),
            icon: AppIcon.refresh(loading: _busy, size: 16),
            semanticLabel: '刷新'.tr,
            tooltip: '刷新'.tr,
            onPressed: _busy
                ? null
                : () => _detail(detail.title, detail.tool, detail.args),
          ),
        ],
        content: _detailBody(detail.tool, detail.data),
      );
    }
    return _ProjectPage(
      key: const ValueKey('project-inspector'),
      title: widget.client.target.name,
      onBack: widget.onBack,
      content: !connected
          ? Text('项目连接已断开'.tr)
          : Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 12,
              children: [
                _Hint(_helperSummary(_caps, includeId: true)),
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final (tool, label) in [
                      (ProjectTool.status, '项目状态'),
                      (ProjectTool.refresh, '重建索引'),
                      (ProjectTool.gitStatus, 'Git 状态'),
                      (ProjectTool.taskList, '后台任务'),
                    ])
                      if (tools.contains(tool))
                        shadcn.OutlineButton(
                          onPressed: _busy ? null : () => _load(tool),
                          child: Text(label.tr),
                        ),
                    for (final name in _caps.tasks)
                      shadcn.OutlineButton(
                        onPressed: _busy
                            ? null
                            : () =>
                                  _load(ProjectTool.taskStart, {'name': name}),
                        child: Text('运行 @task'.trParams({'task': name})),
                      ),
                  ],
                ),
                if (_caps.view) ...[
                  Wrap(
                    crossAxisAlignment: WrapCrossAlignment.center,
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      SizedBox(
                        width: 126,
                        child: AppSelectField<String>(
                          compact: true,
                          showLabel: false,
                          label: '搜索类型'.tr,
                          initialValue: _kind,
                          items: [
                            AppSelectOption(
                              value: 'file',
                              child: Text('文件'.tr),
                            ),
                            AppSelectOption(
                              value: 'symbol',
                              child: Text('符号'.tr),
                            ),
                            if (_caps.graph)
                              AppSelectOption(
                                value: 'graph',
                                child: Text('代码关联'.tr),
                              ),
                            if (_caps.code)
                              AppSelectOption(
                                value: 'text',
                                child: Text('正文'.tr),
                              ),
                          ],
                          onChanged: (v) => setState(() => _kind = v ?? 'file'),
                        ),
                      ),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 370),
                        child: AppTextFormField(
                          key: const ValueKey('project-query'),
                          controller: _input,
                          compact: true,
                          smartPunctuation: false,
                          decoration: AppInputDecoration(
                            hintText: switch (_kind) {
                              'text' => '输入搜索文本'.tr,
                              'graph' => '请输入完整符号名'.tr,
                              _ => '留空列出全部'.tr,
                            },
                          ),
                          onFieldSubmitted: (_) => _search(),
                        ),
                      ),
                      shadcn.PrimaryButton(
                        key: const ValueKey('project-search'),
                        onPressed: _busy ? null : _search,
                        child: Text('搜索'.tr),
                      ),
                    ],
                  ),
                ],
                if (_busy) _Hint('正在加载…'.tr),
                if (_errorText case final message?)
                  Text(
                    message,
                    key: const ValueKey('project-inspector-error'),
                    style: TextStyle(
                      color: shadcn.Theme.of(context).colorScheme.destructive,
                    ),
                  ),
                if (_page case final data?) ..._results(data),
              ],
            ),
      actions: [
        if (connected &&
            _tool == ProjectTool.search &&
            _page?['next_offset'] != null)
          shadcn.OutlineButton(
            onPressed: _busy
                ? null
                : () => _load(ProjectTool.search, {
                    ..._query,
                    'revision': _page!['revision'],
                    'offset': _page!['next_offset'],
                    if (_page!['next_path'] case final String path)
                      'start_path': path,
                  }),
            child: Text('下一页'.tr),
          ),
      ],
    );
  });

  Iterable<Widget> _results(ProjectJson data) sync* {
    if (_tool == ProjectTool.graph) {
      yield _relations(data);
      return;
    }
    if (_tool == ProjectTool.status || _tool == ProjectTool.refresh) {
      final cache = _tool == ProjectTool.status ? data['cache'] : data;
      yield Text(widget.client.target.access.label.tr);
      if (cache is ProjectJson) {
        yield _Hint(
          '文件 @count · 已跳过 @skip · @watch'.trParams({
            'count': '${cache["files"]}',
            'skip': '${cache["skipped"]}',
            'watch': (cache['watching'] == true ? '监听中' : '按需扫描').tr,
          }),
        );
        if (cache['graph'] case final ProjectJson graph) {
          final languages = graph['languages'] as ProjectJson;
          yield _Hint(
            '符号 @count · 引用 @refs · 语言 @langs'.trParams({
              'count': '${graph["symbols"]}',
              'refs': '${graph["references"]}',
              'langs': languages.isEmpty ? '-' : languages.keys.join(', '),
            }),
          );
        }
        if (cache['incomplete'] == true) yield _Hint('结果已截断，请缩小查询范围'.tr);
      } else if (_caps.view) {
        yield _Hint(_caps.graph ? '首次查询时加载远端索引。'.tr : '第一次搜索时自动建立索引。'.tr);
      }
      if (_caps.languages.isNotEmpty) {
        yield Text('LSP  ·  ${_caps.languages.join(", ")}');
      }
      if (_caps.tasks.isEmpty) yield _Hint('未启用远端预设任务'.tr);
      return;
    }
    final rows = data['rows'] ?? data['files'] ?? data['tasks'];
    if (rows is! List<dynamic>) {
      yield _Hint('PagaCode 协议不兼容，请核对助手版本'.tr);
      return;
    }
    if (rows.isEmpty) yield _Hint('暂无结果'.tr);
    if (data['incomplete'] == true ||
        data['omitted'] != null && data['omitted'] != 0) {
      yield _Hint('结果已截断，请缩小查询范围'.tr);
    }
    if (data['skipped'] != null && data['skipped'] != 0) {
      yield _Hint('已跳过 @count 项'.trParams({'count': '${data["skipped"]}'}));
    }
    for (final row in rows.whereType<ProjectJson>()) {
      final path = row['path'];
      final id = row['task_id'];
      final xy = row['xy'];
      final state = row['state'];
      final isTask = id is String;
      final canRead = _caps.code && path is String;
      final title = isTask
          ? '${row["name"]}  ·  ${_stateLabel(state)}  ·  $id'
          : [
              row['xy'],
              path,
              row['line'],
              row['name'],
            ].whereType<Object>().join('  ');
      yield Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: _mono),
                if (row['text'] case final String excerpt) _Hint(excerpt),
              ],
            ),
          ),
          if (_caps.graph &&
              _tool == ProjectTool.search &&
              path is String &&
              _query['kind'] != 'text')
            shadcn.GhostButton(
              onPressed: _busy
                  ? null
                  : () => _detail(title, ProjectTool.graph, {
                      'path': path,
                      if (row['name'] != null) ...{
                        'symbol': row['name'],
                        'line': row['line'],
                      },
                    }),
              child: Text('关联'.tr),
            ),
          if (isTask) ...[
            if (state == 'running' || state == 'queued')
              shadcn.GhostButton(
                onPressed: _busy
                    ? null
                    : () => _load(ProjectTool.taskCancel, {'task_id': id}),
                child: Text('取消'.tr),
              ),
            shadcn.GhostButton(
              onPressed: _busy
                  ? null
                  : () => _detail('后台任务'.tr, ProjectTool.taskStatus, {
                      'task_id': id,
                    }),
              child: Text('详情'.tr),
            ),
          ] else if (canRead &&
              _tool == ProjectTool.gitStatus &&
              xy is String) ...[
            if (xy.startsWith(RegExp(r'[^ ?]')))
              shadcn.GhostButton(
                onPressed: _busy
                    ? null
                    : () => _detail(title, ProjectTool.gitDiff, {
                        'path': path,
                        'staged': true,
                      }),
                child: Text('暂存区'.tr),
              ),
            if (!xy.endsWith(' '))
              shadcn.GhostButton(
                onPressed: _busy
                    ? null
                    : () => _detail(title, ProjectTool.gitDiff, {'path': path}),
                child: Text('Git 工作区'.tr),
              ),
          ] else if (canRead)
            shadcn.GhostButton(
              onPressed: _busy
                  ? null
                  : () => _detail(title, ProjectTool.read, {
                      'files': [
                        {
                          'path': path,
                          'start_line': row['line'] ?? 1,
                          'max_lines': 60,
                        },
                      ],
                    }),
              child: Text('片段'.tr),
            ),
        ],
      );
    }
  }
}
