import 'dart:async';
import 'dart:io';

import 'package:file_drop/file_drop.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:pagashell/terminal/paga_terminal.dart';
import 'package:pagashell/terminal/src/ui/painter.dart';
import 'package:path/path.dart' as p;
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;
import 'package:url_launcher/url_launcher.dart';

import '../../application/session/recording_library.dart';
import '../../application/session/session.dart';
import '../../application/session/session_controller.dart';
import '../../domain/terminal/terminal_recording.dart';
import '../components/app_dialog.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_menu.dart';
import '../navigation/app_navigation.dart';
import '../navigation/app_notice.dart';
import '../shell/workspace_visibility.dart';
import '../theme/app_theme.dart';

const _cast = XTypeGroup(label: 'asciicast v2', extensions: ['cast']);

Future<void> toggleRecording(SessionController sessions, Session target) async {
  final stop = sessions.isRecording(target.id);
  try {
    if (stop) {
      await sessions.stopRecording(target.id);
      AppNotice.success('录制已保存'.tr);
      return;
    }
    final library = Get.find<RecordingLibrary>();
    await library.load();
    if (sessions.boundSession(target) == null) return;
    final accepted = await AppNavigation.dialog<bool>(
      AppDialog(
        title: Text('录制当前窗格'.tr),
        scrollable: true,
        content: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 10,
          children: [
            Text('仅录制开始后的终端输出和尺寸变化。文件为明文，屏幕上显示的命令、密码和令牌也会被保存，请谨慎分享。'.tr),
            Text(
              '会话录制保存目录'.tr,
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            Text(library.directory.value),
          ],
        ),
        actions: [
          shadcn.OutlineButton(
            onPressed: () => AppNavigation.closeDialog<bool>(),
            child: Text('取消'.tr),
          ),
          shadcn.PrimaryButton(
            onPressed: () => AppNavigation.closeDialog(result: true),
            child: Text('开始录制'.tr),
          ),
        ],
      ),
    );
    if (accepted != true || sessions.boundSession(target) == null) return;
    if (!await sessions.startRecording(target, await library.newPath())) {
      AppNotice.error('会话已变化，请重新开始录制'.tr);
    } else if (library.cacheError.value) {
      AppNotice.error('无法更新回放列表，请从保存目录打开文件'.tr);
    }
  } on Object {
    AppNotice.error(
      (stop ? '录制未完整保存，请检查磁盘空间和写入权限' : '无法新建录制文件，请检查终端设置中的保存目录和写入权限').tr,
    );
  }
}

class RecordingPage extends StatefulWidget {
  const RecordingPage({required this.library, required this.active, super.key});
  final RecordingLibrary library;
  final bool active;

  @override
  State<RecordingPage> createState() => _RecordingPageState();
}

class _RecordingPageState extends State<RecordingPage> {
  TerminalPlayback? _player;
  String _name = '';
  bool _busy = false;

  @override
  void dispose() {
    _player?.dispose();
    super.dispose();
  }

  void _back() {
    _player?.dispose();
    setState(() => _player = null);
  }

  Future<void> _open([String? path]) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      path ??= (await openFile(acceptedTypeGroups: [_cast]))?.path;
      if (!mounted || path == null) return;
      if (widget.library.isActive(path)) {
        AppNotice.error('请先停止录制'.tr);
        return;
      }
      final player = await widget.library.open(path);
      if (!mounted) {
        player.dispose();
        return;
      }
      _player = player;
      _name = p.basename(path);
      if (widget.library.cacheError.value) {
        AppNotice.error('无法更新回放列表，请从保存目录打开文件'.tr);
      }
    } on PathNotFoundException {
      if (mounted) AppNotice.error('录制文件已不存在'.tr);
    } on Object {
      if (mounted) {
        AppNotice.error('无法读取录制文件，请选择有效的 asciicast v2 文件（最大 128 MiB）'.tr);
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openFolder(RecordingEntry entry) async {
    if (_busy) return;
    try {
      final folder = await widget.library.containingFolder(entry.path);
      if (!mounted) return;
      if (folder != null &&
          await launchUrl(folder, mode: LaunchMode.externalApplication)) {
        return;
      }
    } on Object {
      // 系统文件管理器的错误可能包含本地路径，只展示通用提示。
    }
    if (mounted) AppNotice.error('无法打开文件所在目录，请检查目录是否存在及访问权限'.tr);
  }

  Future<void> _remove(RecordingEntry entry, {required bool deleteFile}) async {
    if (_busy) return;
    if (deleteFile) {
      final confirmed = await AppNavigation.dialog<bool>(
        AppDialog(
          title: Text('永久删除录制文件？'.tr),
          scrollable: true,
          content: Text(entry.path),
          actions: [
            shadcn.OutlineButton(
              onPressed: () => AppNavigation.closeDialog<bool>(),
              child: Text('取消'.tr),
            ),
            shadcn.DestructiveButton(
              onPressed: () => AppNavigation.closeDialog(result: true),
              child: Text('删除文件'.tr),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
    }
    setState(() => _busy = true);
    try {
      await widget.library.remove(entry, deleteFile: deleteFile);
    } on Object {
      if (mounted) AppNotice.error((deleteFile ? '删除文件失败' : '保存失败，请重试').tr);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final player = _player;
    return ColoredBox(
      color: AppTheme.shellBackground(context),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 12,
          children: [
            Row(
              spacing: 8,
              children: [
                if (player == null)
                  const AppIcon(AppIcons.playback, size: 18)
                else
                  AppIconButton(
                    semanticLabel: '返回列表'.tr,
                    tooltip: '返回列表'.tr,
                    icon: const AppIcon(AppIcons.arrowLeft, size: 18),
                    onPressed: _back,
                  ),
                Expanded(
                  child: Text(
                    player == null ? '会话回放'.tr : _name,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (player == null) ...[
                  AppIconButton(
                    semanticLabel: '刷新'.tr,
                    tooltip: '刷新'.tr,
                    icon: const AppIcon(AppIcons.refreshCw, size: 14),
                    onPressed: _busy ? null : () => setState(() {}),
                  ),
                  shadcn.OutlineButton(
                    key: const ValueKey('open-recording-file'),
                    size: shadcn.ButtonSize.small,
                    leading: const AppIcon(AppIcons.folderOpen, size: 14),
                    onPressed: _busy ? null : () => _open(),
                    child: Text('打开录制文件'.tr),
                  ),
                ],
              ],
            ),
            Expanded(
              child: player == null
                  ? _list(context)
                  : PlaybackView(player: player, active: widget.active),
            ),
          ],
        ),
      ),
    );
  }

  Widget _list(BuildContext context) => FutureBuilder<void>(
    future: widget.library.load(),
    builder: (context, snapshot) {
      if (snapshot.hasError) return Center(child: Text('无法读取录制设置'.tr));
      if (snapshot.connectionState != ConnectionState.done) {
        return const Center(child: shadcn.CircularProgressIndicator());
      }
      return Obx(() {
        final entries = widget.library.entries.toList();
        if (entries.isEmpty) {
          return Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              spacing: 10,
              children: [
                AppIcon(
                  AppIcons.playback,
                  size: 36,
                  color: shadcn.Theme.of(context).colorScheme.mutedForeground,
                ),
                Text('暂无录制'.tr),
                Text(
                  '录制终端会话，或打开已有的 asciicast v2 文件。'.tr,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    fontSize: 12,
                    color: shadcn.Theme.of(context).colorScheme.mutedForeground,
                  ),
                ),
              ],
            ),
          );
        }
        return ListView.separated(
          key: const PageStorageKey('recording-list'),
          itemCount: entries.length,
          separatorBuilder: (_, _) => const shadcn.Divider(),
          itemBuilder: (context, index) {
            final entry = entries[index];
            return Obx(() {
              final active = widget.library.isActive(entry.path);
              return FutureBuilder<bool>(
                key: ValueKey(entry.path),
                future: widget.library.exists(entry.path),
                builder: (context, result) => _row(
                  context,
                  entry,
                  active: active,
                  missing: result.data == false,
                ),
              );
            });
          },
        );
      });
    },
  );

  Widget _row(
    BuildContext context,
    RecordingEntry entry, {
    required bool active,
    required bool missing,
  }) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final muted = TextStyle(fontSize: 12, color: colors.mutedForeground);
    final source = entry.external ? '外部录制'.tr : 'PagaShell';
    final date = entry.added.toString().substring(0, 16);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 4),
      child: Row(
        spacing: 12,
        children: [
          AppIconButton(
            key: ValueKey('play-${entry.path}'),
            semanticLabel: '回放'.tr,
            tooltip: '回放'.tr,
            icon: AppIcon(active ? AppIcons.record : AppIcons.play, size: 18),
            onPressed: _busy || active || missing
                ? null
                : () => _open(entry.path),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 4,
              children: [
                Text(
                  p.basename(entry.path),
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w500),
                ),
                Text(
                  entry.path,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: muted,
                ),
                Wrap(
                  spacing: 10,
                  runSpacing: 4,
                  children: [
                    Text('$source · $date', style: muted),
                    if (active || missing)
                      Text(
                        (active ? '正在录制' : '录制文件已不存在').tr,
                        style: muted.copyWith(color: colors.destructive),
                      ),
                  ],
                ),
              ],
            ),
          ),
          AppMenuButton<String>(
            key: ValueKey('manage-${entry.path}'),
            tooltip: '更多操作'.tr,
            semanticLabel: '更多操作'.tr,
            enabled: !_busy,
            items: [
              ('open', '打开文件所在目录'.tr),
              if (!active) ('remove', '从列表移除'.tr),
              if (!active && !entry.external && !missing) ('delete', '删除文件'.tr),
            ],
            icons: const {'remove': AppIcons.listX},
            onSelected: (action) {
              switch (action) {
                case 'open':
                  unawaited(_openFolder(entry));
                case 'remove':
                case 'delete':
                  unawaited(_remove(entry, deleteFile: action == 'delete'));
              }
            },
          ),
        ],
      ),
    );
  }
}

class PlaybackView extends StatefulWidget {
  const PlaybackView({required this.player, required this.active, super.key});
  final TerminalPlayback player;
  final bool active;

  @override
  State<PlaybackView> createState() => _PlaybackViewState();
}

class _PlaybackViewState extends State<PlaybackView>
    with WorkspaceVisibilityObserver<PlaybackView> {
  final _display = Terminal(inputHandler: null, mouseHandler: null);
  final _watch = Stopwatch();
  Timer? _timer;
  double _time = 0;
  final _timeNotifier = ValueNotifier<double>(0);
  double _base = 0;
  double _rendered = -1;
  double _speed = 1;
  bool _busy = false;
  bool _failed = false;
  static const _style = TerminalStyle(
    fontFamily: 'Cascadia Mono',
    fontSize: 15,
  );
  final _metrics = TerminalPainter(
    theme: TerminalThemes.pagaDark,
    textStyle: _style,
    textScaler: TextScaler.noScaling,
  );

  double get _duration => widget.player.duration;

  @override
  void initState() {
    super.initState();
    if (widget.active) {
      _play();
    } else {
      unawaited(_render());
    }
  }

  @override
  void onWorkspaceVisibilityChanged() {
    if (!workspaceVisible && _watch.isRunning) setState(_pause);
  }

  @override
  void didUpdateWidget(PlaybackView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.active) _pause();
  }

  void _play() {
    if (_time >= _duration) _time = 0;
    _base = _time;
    _watch
      ..reset()
      ..start();
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(milliseconds: 32), (_) {
      _time = (_base + _speed * _watch.elapsedMicroseconds / 1e6).clamp(
        0.0,
        _duration,
      );
      _timeNotifier.value = _time;
      if (_time >= _duration) setState(_pause);
      unawaited(_render());
    });
    unawaited(_render());
  }

  void _pause() {
    _timer?.cancel();
    _watch.stop();
  }

  Future<void> _render() async {
    if (_busy || !mounted || _failed) return;
    _busy = true;
    try {
      // Coalesce slider moves and timer ticks. Never apply deltas out of order.
      while (mounted && _rendered != _time) {
        final target = _time;
        final frame = await widget.player.render(
          target,
          restart: target < _rendered,
        );
        if (!mounted) return;
        _rendered = target;
        if (frame != null) _display.applyFrame(frame);
      }
    } on Object {
      _pause();
      if (mounted) setState(() => _failed = true);
    } finally {
      _busy = false;
    }
  }

  @override
  void dispose() {
    _pause();
    _timeNotifier.dispose();
    _display.dispose();
    _metrics.dispose();
    super.dispose();
  }

  String _timestamp(double time) {
    final seconds = time.floor();
    return '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) => Column(
    spacing: 12,
    children: [
      Expanded(
        child: ColoredBox(
          color: TerminalThemes.pagaDark.background,
          child: Center(
            child: FittedBox(
              fit: BoxFit.contain,
              child: SizedBox(
                width: _display.viewWidth * _metrics.cellSize.width + 1,
                height: _display.viewHeight * _metrics.cellSize.height + 1,
                child: TerminalView(
                  _display,
                  readOnly: true,
                  hardwareKeyboardOnly: true,
                  autoResize: false,
                  handleClipboard: false,
                  textStyle: _style,
                  textScaler: TextScaler.noScaling,
                  theme: TerminalThemes.pagaDark,
                ),
              ),
            ),
          ),
        ),
      ),
      _failed
          ? Text('回放失败，请检查录制文件'.tr)
          : Row(
              spacing: 12,
              children: [
                shadcn.OutlineButton(
                  onPressed: () => setState(_watch.isRunning ? _pause : _play),
                  child: Text(
                    (_watch.isRunning
                            ? '暂停回放'
                            : _time >= _duration
                            ? '重新播放'
                            : '继续播放')
                        .tr,
                  ),
                ),
                ValueListenableBuilder<double>(
                  valueListenable: _timeNotifier,
                  builder: (_, time, _) =>
                      Text('${_timestamp(time)} / ${_timestamp(_duration)}'),
                ),
                Expanded(
                  child: ValueListenableBuilder<double>(
                    valueListenable: _timeNotifier,
                    builder: (_, time, _) => shadcn.Slider(
                      value: shadcn.SliderValue.single(
                        _duration > 0 ? time / _duration : 0,
                      ),
                      onChanged: (value) {
                        final wasRunning = _watch.isRunning;
                        _pause();
                        _time = value.value * _duration;
                        _timeNotifier.value = _time;
                        if (wasRunning) setState(() {});
                        unawaited(_render());
                      },
                    ),
                  ),
                ),
                AppMenuButton<double>(
                  selectedValue: _speed,
                  items: const [
                    (0.5, '0.5×'),
                    (1.0, '1×'),
                    (2.0, '2×'),
                    (4.0, '4×'),
                  ],
                  tooltip: '播放速度'.tr,
                  semanticLabel: '播放速度'.tr,
                  onSelected: (speed) {
                    setState(() => _speed = speed);
                    if (_watch.isRunning) _play();
                  },
                  icon: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text('$_speed×'),
                      const AppIcon(AppIcons.chevronDown, size: 14),
                    ],
                  ),
                ),
              ],
            ),
    ],
  );
}
