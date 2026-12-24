part of 'project_center.dart';

/// Shared workspace layout. Forms scroll independently of the action bar.
class _ProjectPage extends StatelessWidget {
  const _ProjectPage({
    required this.title,
    required this.content,
    this.onBack,
    this.backLabel,
    this.toolbar = const [],
    this.actions = const [],
    this.maxWidth = 960,
    this.controller,
    super.key,
  });

  final String title;
  final Widget content;
  final VoidCallback? onBack;
  final String? backLabel;
  final List<Widget> toolbar;
  final List<Widget> actions;
  final double maxWidth;
  final ScrollController? controller;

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
                          style: const TextStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      for (final action in toolbar) ...[
                        const SizedBox(width: 6),
                        action,
                      ],
                    ],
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

class _SetupGuide extends StatefulWidget {
  const _SetupGuide();
  @override
  State<_SetupGuide> createState() => _SetupGuideState();
}

class _SetupGuideState extends State<_SetupGuide> {
  _RemotePlatform _platform = _RemotePlatform.windows;

  @override
  Widget build(BuildContext context) {
    final windows = _platform == _RemotePlatform.windows;
    final bin = windows ? 'pagacode.exe' : 'pagacode';
    final commands = [
      if (windows) 'pagacode.exe ssh enable',
      '$bin --version',
      '$bin register demo "${_platform.directory}"',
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
              for (final platform in _RemotePlatform.values)
                shadcn.Button(
                  key: ValueKey('project-platform-${platform.name}'),
                  style: platform == _platform
                      ? const shadcn.ButtonStyle.primary(
                          size: shadcn.ButtonSize.small,
                        )
                      : const shadcn.ButtonStyle.outline(
                          size: shadcn.ButtonSize.small,
                        ),
                  onPressed: () => setState(() => _platform = platform),
                  child: Text(platform.label),
                ),
            ],
          ),
          Text(
            windows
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
          _Hint(
            '替换示例目录后执行。登记时自动建立远端索引，默认仅返回状态。添加项目时选择同一账号的 SSH 服务并填写登记 ID。'.tr,
          ),
          _Hint('按需添加 --view 查看目录和符号，或 --code 允许代码片段。额外添加 --write 才可写入。'.tr),
        ],
      ),
    );
  }
}
