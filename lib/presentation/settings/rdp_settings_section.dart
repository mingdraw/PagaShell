import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/settings/settings_controller.dart';
import '../navigation/app_notice.dart';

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
          _RdpSwitch(
            id: 'rdp-start-fullscreen',
            label: '连接默认全屏'.tr,
            description: 'RDP 和 VNC 连接成功后自动进入全屏。'.tr,
            value: settings.rdpStartFullscreen.value,
            onChanged: loading || settings.savingRdpStartFullscreen.value
                ? null
                : settings.setRdpStartFullscreen,
          ),
          const SizedBox(height: 20),
          _RdpSwitch(
            id: 'rdp-performance-mode',
            label: 'RDP 性能模式'.tr,
            description: '请求远端关闭壁纸、主题特效、光标阴影和菜单动画，并在拖动时仅显示窗口轮廓。'.tr,
            value: settings.rdpPerformanceMode.value,
            onChanged: loading || settings.savingRdpPerformanceMode.value
                ? null
                : settings.setRdpPerformanceMode,
          ),
          const SizedBox(height: 20),
          _RdpSwitch(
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

class _RdpSwitch extends StatelessWidget {
  const _RdpSwitch({
    required this.id,
    required this.label,
    required this.description,
    required this.value,
    required this.onChanged,
  });

  final String id;
  final String label;
  final String description;
  final bool value;
  final Future<void> Function(bool)? onChanged;

  @override
  Widget build(BuildContext context) {
    final save = onChanged;
    final muted = shadcn.Theme.of(context).colorScheme.mutedForeground;
    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                label,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w500,
                ),
              ),
              const SizedBox(height: 4),
              Text(description, style: TextStyle(fontSize: 12, color: muted)),
            ],
          ),
        ),
        const SizedBox(width: 16),
        Semantics(
          label: label,
          child: shadcn.Switch(
            key: ValueKey(id),
            value: value,
            onChanged: save == null
                ? null
                : (value) async {
                    try {
                      await save(value);
                    } on Object {
                      AppNotice.error('RDP 设置保存失败，请重试');
                    }
                  },
          ),
        ),
      ],
    );
  }
}
