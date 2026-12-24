import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/settings/settings_controller.dart';
import 'settings_switch.dart';

class RdpSettingsSection extends StatelessWidget {
  const RdpSettingsSection({super.key});

  @override
  Widget build(BuildContext context) {
    final settings = Get.find<SettingsController>();
    final muted = shadcn.Theme.of(context).colorScheme.mutedForeground;
    return Obx(() {
      final loading = !settings.isLoaded.value;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('设置将在下次连接时生效。'.tr, style: TextStyle(fontSize: 12, color: muted)),
          const SizedBox(height: 20),
          SettingsSwitch(
            error: 'RDP 设置保存失败，请重试',
            id: 'rdp-start-fullscreen',
            label: '连接默认全屏'.tr,
            description: 'RDP 和 VNC 连接成功后自动进入全屏。'.tr,
            value: settings.rdpStartFullscreen.value,
            onChanged: loading || settings.savingRdpStartFullscreen.value
                ? null
                : settings.setRdpStartFullscreen,
          ),
          const SizedBox(height: 20),
          SettingsSwitch(
            error: 'RDP 设置保存失败，请重试',
            id: 'rdp-audio-playback',
            label: '接收远端声音'.tr,
            description: '在本机播放 RDP 和支持音频扩展的 VNC 会话声音。关闭可节省带宽和处理开销。'.tr,
            value: settings.rdpAudioPlayback.value,
            onChanged: loading || settings.savingRdpAudioPlayback.value
                ? null
                : settings.setRdpAudioPlayback,
          ),
          const SizedBox(height: 20),
          SettingsSwitch(
            error: 'RDP 设置保存失败，请重试',
            id: 'rdp-performance-mode',
            label: 'RDP 性能模式'.tr,
            description: '请求远端关闭壁纸、主题特效、光标阴影和菜单动画，并在拖动时仅显示窗口轮廓。'.tr,
            value: settings.rdpPerformanceMode.value,
            onChanged: loading || settings.savingRdpPerformanceMode.value
                ? null
                : settings.setRdpPerformanceMode,
          ),
          const SizedBox(height: 20),
          SettingsSwitch(
            error: 'RDP 设置保存失败，请重试',
            id: 'rdp-hardware-acceleration',
            label: '硬件加速'.tr,
            description: '尝试使用本机 GPU 渲染和 H.264 硬件解码。不可用时自动切回常规渲染。'.tr,
            value: settings.rdpHardwareAcceleration.value,
            onChanged: loading || settings.savingRdpHardwareAcceleration.value
                ? null
                : settings.setRdpHardwareAcceleration,
          ),
        ],
      );
    });
  }
}
