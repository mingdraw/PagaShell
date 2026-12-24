import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../domain/rdp/rdp_engine.dart';
import '../../domain/vnc/vnc_engine.dart';
import '../components/app_dialog.dart';
import '../components/app_icon.dart';
import '../components/app_menu.dart';
import '../navigation/app_navigation.dart';
import '../navigation/app_notice.dart';

/// Operates on one connection. Only an RDP channel change needs a reconnect.
class RdpAudioMenu extends StatefulWidget {
  const RdpAudioMenu({
    super.key,
    required this.session,
    required this.enabled,
    required this.onMenuVisibilityChanged,
    this.onReconnect,
  });

  final RdpAudioSession session;
  final bool enabled;
  final ValueChanged<bool> onMenuVisibilityChanged;
  final Future<void> Function(bool enabled)? onReconnect;

  @override
  State<RdpAudioMenu> createState() => _RdpAudioMenuState();
}

class _RdpAudioMenuState extends State<RdpAudioMenu> {
  bool _busy = false;

  Future<void> _select(DesktopAudioMode next) async {
    if (!mounted || _busy || !widget.enabled) return;
    final session = widget.session;
    final current = session.audioMode;
    if (next == current) return;
    final play = next == DesktopAudioMode.playing;
    final reconnect =
        session is! VncEngineSession &&
        (current == DesktopAudioMode.disabled ||
            next == DesktopAudioMode.disabled);
    setState(() => _busy = true);
    try {
      if (reconnect) {
        final onReconnect = widget.onReconnect;
        if (onReconnect == null) return;
        final visibility = widget.onMenuVisibilityChanged;
        visibility(true);
        try {
          if (!await _confirmReconnect(play) ||
              !mounted ||
              !widget.enabled ||
              !identical(session, widget.session)) {
            return;
          }
        } finally {
          visibility(false);
        }
        await onReconnect(play);
      } else {
        await session.setAudioPlayback(play);
      }
    } on Object {
      if (mounted && widget.enabled && identical(session, widget.session)) {
        AppNotice.error('无法切换远端声音，请重试');
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<bool> _confirmReconnect(bool play) async =>
      await AppNavigation.dialog<bool>(
        AppDialog(
          key: const ValueKey('rdp-audio-reconnect-dialog'),
          title: Text(play ? '重新连接以接收远端声音？'.tr : '重新连接以停止接收远端声音？'.tr),
          scrollable: true,
          content: Text('当前 RDP 会话将短暂断开。此次更改仅对本次连接生效，不会修改全局设置。'.tr),
          actions: [
            shadcn.OutlineButton(
              onPressed: () => AppNavigation.closeDialog(result: false),
              child: Text('取消'.tr),
            ),
            shadcn.PrimaryButton(
              key: const ValueKey('rdp-audio-reconnect'),
              onPressed: () => AppNavigation.closeDialog(result: true),
              child: Text('重新连接'.tr),
            ),
          ],
        ),
      ) ==
      true;

  @override
  Widget build(BuildContext context) {
    final mode = widget.session.audioMode;
    final vnc = widget.session is VncEngineSession;
    final disabled = mode == DesktopAudioMode.disabled;
    final (label, icon) = switch (mode) {
      DesktopAudioMode.playing => (
        vnc ? '已允许接收声音。VNC 系统音频需要服务端支持 QEMU 音频扩展。'.tr : '远端声音已开启'.tr,
        AppIcons.volumeHigh,
      ),
      DesktopAudioMode.muted => ('已临时静音，仍在接收远端声音'.tr, AppIcons.volumeMute),
      DesktopAudioMode.disabled => ('已停止接收远端声音'.tr, AppIcons.volumeOff),
    };
    return AppMenuButton<DesktopAudioMode>(
      key: const ValueKey('rdp-audio-menu'),
      enabled:
          widget.enabled &&
          !_busy &&
          (vnc || !disabled || widget.onReconnect != null),
      semanticLabel: label,
      tooltip: label,
      selectedValue: mode,
      items: [
        (
          DesktopAudioMode.playing,
          !vnc && disabled ? '接收并播放（需重连）'.tr : '接收并播放'.tr,
        ),
        if (!vnc && !disabled) (DesktopAudioMode.muted, '临时静音（仍接收）'.tr),
        if (vnc || disabled)
          (DesktopAudioMode.disabled, '不接收'.tr)
        else if (widget.onReconnect != null)
          (DesktopAudioMode.disabled, '停止接收（需重连）'.tr),
      ],
      onSelected: (next) => unawaited(_select(next)),
      onMenuVisibilityChanged: widget.onMenuVisibilityChanged,
      icon: _busy
          ? const SizedBox.square(
              dimension: 16,
              child: shadcn.CircularProgressIndicator(),
            )
          : AppIcon(icon, size: 18),
    );
  }
}
