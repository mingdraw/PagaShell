part of 'project_center.dart';

/// Shared workspace layout. Forms scroll independently of the action bar.
class const _ProjectPage({
  required final String title,
  required final Widget content,
  final VoidCallback? onBack,
  final String? backLabel,
  final List<Widget> toolbar = const [],
  final List<Widget> actions = const [],
  final double maxWidth = 960,
  final ScrollController? controller,
  super.key,
}) extends StatelessWidget {
  @override
  Widget build(BuildContext context) => ColoredBox(
    color: AppTheme.shellBackground(context),
    child: Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: maxWidth),
        child: LayoutBuilder(
          builder: (context, bounds) {
            final padding = bounds.maxWidth < 560 ? 14.0 : 24.0;
            final stackToolbar =
                toolbar.isNotEmpty &&
                (bounds.maxWidth < 390 ||
                    (toolbar.length >= 4 && bounds.maxWidth < 790));
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: EdgeInsets.fromLTRB(padding, 16, padding, 12),
                  child: Row(
                    children: [
                      if (onBack == null)
                        const AppIcon(AppIcons.code, size: 21)
                      else
                        AppIconButton(
                          key: const ValueKey('project-back'),
                          icon: const AppIcon(AppIcons.arrowLeft, size: 17),
                          semanticLabel: backLabel ?? '返回项目列表'.tr,
                          tooltip: backLabel ?? '返回项目列表'.tr,
                          onPressed: onBack,
                        ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: AppTheme.workbenchPageTitleStyle,
                        ),
                      ),
                      if (!stackToolbar)
                        for (final action in toolbar) ...[
                          const SizedBox(width: 6),
                          action,
                        ],
                    ],
                  ),
                ),
                if (stackToolbar)
                  Padding(
                    padding: EdgeInsets.fromLTRB(padding, 0, padding, 10),
                    child: Wrap(
                      spacing: 5,
                      runSpacing: 6,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: toolbar,
                    ),
                  ),
                Expanded(
                  child: SingleChildScrollView(
                    key: PageStorageKey(title),
                    controller: controller,
                    padding: EdgeInsets.fromLTRB(padding, 6, padding, 22),
                    child: content,
                  ),
                ),
                if (actions.isNotEmpty)
                  Container(
                    decoration: BoxDecoration(
                      border: Border(
                        top: BorderSide(color: AppTheme.border(context)),
                      ),
                    ),
                    padding: EdgeInsets.symmetric(
                      horizontal: padding,
                      vertical: 12,
                    ),
                    child: Wrap(
                      alignment: WrapAlignment.end,
                      spacing: 8,
                      runSpacing: 6,
                      children: actions,
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    ),
  );
}

enum _RemotePlatform {
  windows('Windows', r'C:\src\demo'),
  linux('Linux', '/srv/code/demo'),
  mac('macOS', '/Users/dev/src/demo');

  const _RemotePlatform(this.label, this.directory);
  final String label;
  final String directory;
}

enum _GuideMode { direct, page, ssh }

class _SetupGuide extends StatefulWidget {
  const _SetupGuide();
  @override
  State<_SetupGuide> createState() => _SetupGuideState();
}

class _SetupGuideState extends State<_SetupGuide> {
  _RemotePlatform _platform = _RemotePlatform.windows;
  _GuideMode _mode = _GuideMode.direct;

  @override
  Widget build(BuildContext context) {
    final windows = _platform == _RemotePlatform.windows;
    final bin = windows ? 'pagacode.exe' : 'pagacode';
    final ssh = _mode == _GuideMode.ssh;
    final relay = _mode == _GuideMode.page;
    final commands = [
      if (ssh && windows) 'pagacode.exe ssh enable',
      if (ssh) '$bin --version',
      '$bin register demo "${_platform.directory}"',
      if (relay)
        '$bin daemon init --relay relay.example.com:7443 --relay-fingerprint SHA256:SERVER_SHA256 --client-id win-office'
      else if (!ssh)
        '$bin daemon init',
      if (!ssh) '$bin daemon start',
    ].join('\n');
    return Container(
      key: const ValueKey('project-guide'),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        gradient: AppTheme.glassHighlight(context, panel: true),
        border: Border.all(color: AppTheme.border(context)),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 12,
        children: [
          Text(
            '接入远端主机'.tr,
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final mode in _GuideMode.values)
                _choice(
                  'project-mode-${mode.name}',
                  switch (mode) {
                    _GuideMode.direct => '直连模式'.tr,
                    _GuideMode.page => 'PagaGateway 中转'.tr,
                    _GuideMode.ssh => 'SSH 通道'.tr,
                  },
                  mode == _mode,
                  () => setState(() => _mode = mode),
                ),
            ],
          ),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final platform in _RemotePlatform.values)
                _choice(
                  'project-platform-${platform.name}',
                  platform.label,
                  platform == _platform,
                  () => setState(() => _platform = platform),
                ),
            ],
          ),
          Text(
            !ssh
                ? (relay
                      ? '单机反连无需开放端口。替换目录、网关地址、服务端指纹和 Client ID，在提示时输入 client_token。'
                            .tr
                      : '在开发机上将 PagaCode 加入 PATH，替换示例目录后执行。无需安装 SSH 服务，默认监听 TCP 9443，请只向可信网络开放。'
                            .tr)
                : windows
                ? '将 pagacode.exe 加入 SSH 用户的 PATH。在 Windows 主机上双击 Enable-SSH.cmd 或运行下方启用命令，按提示确认管理员授权。'
                      .tr
                : '在远端安装 pagacode，确认 SSH 用户的 PATH 能找到它，再登记目录。'.tr,
            style: const TextStyle(fontSize: 13, height: 1.5),
          ),
          Container(
            decoration: BoxDecoration(
              color: AppTheme.isGlass(context)
                  ? AppTheme.insetSurface(context)
                  : AppTheme.surface(context),
              borderRadius: BorderRadius.circular(7),
            ),
            padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: AppSelectableRegion(
                    child: Text(
                      commands,
                      style: const TextStyle(
                        fontFamily: 'Cascadia Mono',
                        fontSize: 12,
                        height: 1.6,
                      ),
                    ),
                  ),
                ),
                AppCopyButton(text: commands),
              ],
            ),
          ),
          if (ssh)
            _Hint(
              '替换示例目录后执行。登记时自动建立远端索引，默认仅返回状态。添加项目时选择同一账号的 SSH 服务并填写登记 ID。'.tr,
            )
          else ...[
            _Hint('在「添加节点」中粘贴 init 输出，保存后添加项目并填写 demo。首次连接时核对开发机上的证书指纹。'.tr),
            if (relay)
              _Hint('已有内网跳板时，开发机按直连模式启动，在跳板放行目标端口，添加节点时选择「经内网跳板转发」。'.tr),
          ],
          _Hint('按需添加 --view 查看目录和符号，或 --code 允许代码片段。额外添加 --write 才可写入。'.tr),
        ],
      ),
    );
  }
}
