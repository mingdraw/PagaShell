part of 'project_center.dart';

class const _NodeEditor(
  final CodeProjectsController workspace, {
  final CodeNode? node,
}) extends StatefulWidget {
  @override
  State<_NodeEditor> createState() => _NodeEditorState();
}

class _NodeEditorState extends State<_NodeEditor> {
  final _form = GlobalKey<FormState>();
  // The local transaction may have committed before a daemon sync fails.
  // Retrying this dialog must address the same row and vault entry.
  late final _id = widget.node?.id ?? CodeProject.randomId();
  late final _name = TextEditingController(text: widget.node?.name);
  late final _host = TextEditingController(text: widget.node?.hostname);
  late final _port = TextEditingController(
    text: (widget.node?.port ?? 9443).toString(),
  );
  final _token = TextEditingController();
  late bool _page = widget.node?.viaPage ?? false;
  late bool _reverse = widget.node?.reverse ?? true;
  late String? _sshId = widget.node?.viaPage == false
      ? widget.node?.gatewayId
      : null;
  late String? _pageId = widget.node?.viaPage == true
      ? widget.node?.gatewayId
      : null;
  PageEndpoint? _relay;
  bool _saving = false;
  bool _wildcard = false;
  String? _errorText;
  bool get _editing => widget.node != null;
  bool get _needsTarget => !_page || !_reverse;
  String? get _gatewayId => _page ? _pageId : _sshId;
  CodeNodeMode get _mode => !_page
      ? CodeNodeMode.direct
      : _reverse
      ? CodeNodeMode.pageReverse
      : CodeNodeMode.pageForward;
  List<Host> _gateways(bool page) => [
    for (final gateway in widget.workspace.gateways?.sorted ?? const <Host>[])
      if (page
          ? gateway.gatewayType == GatewayType.page
          : gateway.gatewayType == GatewayType.ssh &&
                gateway.supportsSshChannels)
        gateway,
  ];

  @override
  void dispose() {
    _name.dispose();
    _host.dispose();
    _port.dispose();
    _token.dispose();
    super.dispose();
  }

  Future<void> _paste() async {
    CodeNodeInit? parsed;
    try {
      final clipboard = await Clipboard.getData(Clipboard.kTextPlain);
      parsed = CodeNodeInit.parse(clipboard?.text ?? '');
    } on Object {
      // Never include clipboard text or platform errors in feedback.
    }
    if (!mounted) return;
    final draft = parsed;
    if (draft == null) {
      setState(
        () => _errorText = '未识别初始化输出，请复制 pagacode daemon init 的完整输出。'.tr,
      );
      return;
    }
    final relay = draft.relay;
    final matches = relay == null
        ? <Host>[]
        : _gateways(true)
              .where(
                (g) =>
                    g.hostname.toLowerCase() == relay.hostname.toLowerCase() &&
                    g.port == relay.port &&
                    g.pageClientId == relay.clientId,
              )
              .toList();
    setState(() {
      _errorText = null;
      _relay = relay;
      _page = relay != null;
      _reverse = true;
      _pageId = matches.length == 1 ? matches.single.id : null;
      _sshId = null;
      _wildcard = relay == null && draft.hostname.isEmpty;
      _host.text = draft.hostname;
      _port.text = draft.port.toString();
      _token.text = draft.token;
      if (_name.text.trim().isEmpty) {
        _name.text = relay?.clientId ?? draft.hostname;
      }
    });
  }

  Future<void> _createGateway() async {
    final gateway = await AppNavigation.dialog<Host>(
      HostEditDialog(
        gateway: true,
        initialPage: _relay ?? (hostname: '', port: 7443, clientId: ''),
      ),
    );
    if (!mounted ||
        gateway == null ||
        gateway.gatewayType != GatewayType.page) {
      return;
    }
    setState(() => _pageId = gateway.id);
  }

  Future<void> _save() async {
    if (_saving || !_form.currentState!.validate()) return;
    final node = CodeNode(
      id: _id,
      name: _name.text.trim(),
      mode: _mode,
      hostname: _needsTarget ? _host.text.trim() : '',
      port: _needsTarget ? int.parse(_port.text.trim()) : 9443,
      gatewayId: _gatewayId,
    );
    setState(() {
      _saving = true;
      _errorText = null;
    });
    try {
      await widget.workspace.saveNode(node, newToken: _token.text);
      if (mounted) AppNavigation.closeDialog<CodeNode>(result: node);
    } on Object catch (error) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _errorText = _error(error);
      });
    }
  }

  Widget _gatewaySelector() {
    final saved = _gateways(_page);
    final selected = saved.where((g) => g.id == _gatewayId).firstOrNull;
    final missing = _gatewayId != null && selected == null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 6,
      children: [
        AppSelectField<String>(
          key: ValueKey(_page ? 'node-page-gateway' : 'node-ssh-gateway'),
          label: _page ? 'Page 网关'.tr : 'SSH 跳板网关（可选）'.tr,
          initialValue: selected?.id ?? (_page || missing ? null : ''),
          items: [
            if (!_page) AppSelectOption(value: '', child: Text('无（直接连接）'.tr)),
            for (final gw in saved)
              AppSelectOption(
                value: gw.id,
                child: Text(
                  [
                    gw.name,
                    if (_page) gw.pageClientId,
                    gw.hostname,
                  ].join('  ·  '),
                ),
              ),
          ],
          onChanged: _saving || (_page && saved.isEmpty)
              ? null
              : (id) => setState(() {
                  if (_page) {
                    _pageId = id;
                  } else {
                    _sshId = id == '' ? null : id;
                  }
                }),
          validator: (_) => missing
              ? '关联网关不可用，请编辑节点。'.tr
              : _page && selected == null
              ? '请选择 Page 网关'.tr
              : null,
        ),
        if (_page) ...[
          Row(
            children: [
              Expanded(
                child: _Hint(
                  _relay == null
                      ? '网关使用 Server 的 access_token。'.tr
                      : '${_relay!.clientId} @ ${_relay!.hostname}:${_relay!.port}',
                ),
              ),
              shadcn.GhostButton(
                key: const ValueKey('node-new-gateway'),
                size: shadcn.ButtonSize.small,
                onPressed: _saving || widget.workspace.gateways == null
                    ? null
                    : _createGateway,
                child: Text('新建 Page 网关'.tr),
              ),
            ],
          ),
          if (selected != null && selected.pageServerFingerprint.isEmpty)
            _Hint('此网关未启用外层 TLS。节点流量仍加密，但网关令牌以明文传输，仅限可信网络。'.tr),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) => AppDialog(
    key: const ValueKey('node-editor-dialog'),
    title: Text(_editing ? '编辑 PagaCode 节点'.tr : '添加 PagaCode 节点'.tr),
    maxWidth: 540,
    scrollable: true,
    content: Form(
      key: _form,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 14,
        children: [
          Align(
            alignment: Alignment.centerLeft,
            child: shadcn.OutlineButton(
              key: const ValueKey('node-paste-init'),
              size: shadcn.ButtonSize.small,
              leading: const AppIcon(AppIcons.clipboardPaste, size: 14),
              onPressed: _saving ? null : _paste,
              child: Text('粘贴 init 输出填充'.tr),
            ),
          ),
          AppTextFormField(
            key: const ValueKey('node-name'),
            controller: _name,
            autofocus: true,
            enabled: !_saving,
            decoration: AppInputDecoration(
              labelText: '节点名称'.tr,
              hintText: '办公室 Windows 工作站'.tr,
            ),
            validator: (s) => CodeProject.validText(s?.trim() ?? '', 80)
                ? null
                : '请输入有效的节点名称'.tr,
          ),
          AppSelectField<bool>(
            key: const ValueKey('node-mode'),
            initialValue: _page,
            label: '连接方式'.tr,
            items: [
              AppSelectOption(
                value: false,
                child: Text('直连模式（无需 PagaGateway）'.tr),
              ),
              AppSelectOption(
                value: true,
                child: Text('PagaGateway 中转（穿透内网 / NAT）'.tr),
              ),
            ],
            onChanged: _saving
                ? null
                : (v) => setState(() => _page = v ?? false),
          ),
          if (_page) ...[
            if (widget.workspace.gateways == null)
              _gatewaySelector()
            else
              Obx(_gatewaySelector),
            AppSelectField<bool>(
              key: const ValueKey('node-topology'),
              initialValue: _reverse,
              label: '中转拓扑'.tr,
              items: [
                AppSelectOption(
                  value: true,
                  child: Text('单机反连节点（推荐，远端免开放端口）'.tr),
                ),
                AppSelectOption(value: false, child: Text('经内网跳板转发'.tr)),
              ],
              onChanged: _saving
                  ? null
                  : (v) => setState(() => _reverse = v ?? true),
            ),
            _Hint(
              _reverse
                  ? '开发机使用 pagacode daemon init --relay 初始化并启动，Client ID 必须与所选网关一致。'
                        .tr
                  : '填写从 PagaGateway Client 所在主机能访问的地址，并在 allowed_targets 放行该端口。'
                        .tr,
            ),
          ],
          if (_needsTarget)
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 12,
              children: [
                Expanded(
                  flex: 3,
                  child: AppTextFormField(
                    key: const ValueKey('node-hostname'),
                    controller: _host,
                    enabled: !_saving,
                    smartPunctuation: false,
                    autocorrect: false,
                    decoration: AppInputDecoration(
                      labelText: _page ? '内网目标地址'.tr : '主机地址'.tr,
                      hintText: _page ? '10.0.0.50' : '192.168.1.50',
                    ),
                    validator: (s) {
                      final host = s?.trim() ?? '';
                      return CodeNode.validHostname(host) &&
                              host != '0.0.0.0' &&
                              host != '::'
                          ? null
                          : '请输入可达的主机地址'.tr;
                    },
                  ),
                ),
                Expanded(
                  child: AppTextFormField(
                    key: const ValueKey('node-port'),
                    controller: _port,
                    enabled: !_saving,
                    decoration: AppInputDecoration(
                      labelText: '端口'.tr,
                      hintText: '9443',
                    ),
                    validator: (s) =>
                        switch (int.tryParse(s?.trim() ?? '') ?? 0) {
                          >= 1 && <= 65535 => null,
                          _ => '1–65535',
                        },
                  ),
                ),
              ],
            ),
          if (_needsTarget && _wildcard)
            ValueListenableBuilder(
              valueListenable: _host,
              builder: (_, value, _) => value.text.trim().isEmpty
                  ? _Hint('监听地址不能用作连接地址，请填写开发机的局域网或 VPN 地址。'.tr)
                  : const SizedBox.shrink(),
            ),
          if (!_page)
            if (widget.workspace.gateways == null)
              _gatewaySelector()
            else
              Obx(_gatewaySelector),
          AppTextFormField(
            key: const ValueKey('node-token'),
            controller: _token,
            enabled: !_saving,
            obscureText: true,
            enableSuggestions: false,
            autocorrect: false,
            smartPunctuation: false,
            decoration: AppInputDecoration(
              labelText: 'PagaCode 访问令牌'.tr,
              hintText: _editing ? '留空保留已保存的令牌'.tr : 'pc_…',
              helperText: '令牌由开发机生成，仅保存在本机凭据保险库。首次连接需要核验节点指纹。'.tr,
            ),
            validator: (s) =>
                (_editing && (s ?? '').isEmpty) || CodeNode.validToken(s ?? '')
                ? null
                : '请填写不含空白字符的节点访问令牌'.tr,
          ),
          if (_editing) _Hint('保存后将断开此节点下的项目，外部客户端需要重新连接。'.tr),
        ],
      ),
    ),
    feedback: _errorText == null
        ? null
        : Text(
            _errorText!,
            style: TextStyle(
              color: shadcn.Theme.of(context).colorScheme.destructive,
            ),
          ),
    actions: [
      shadcn.GhostButton(
        onPressed: _saving ? null : () => AppNavigation.closeDialog<CodeNode>(),
        child: Text('取消'.tr),
      ),
      shadcn.PrimaryButton(
        key: const ValueKey('node-save'),
        onPressed: _saving ? null : _save,
        child: Text('保存'.tr),
      ),
    ],
  );
}
