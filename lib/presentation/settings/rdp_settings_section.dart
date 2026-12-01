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
          Text(
            '设置将在下次连接 RDP 时生效。'.tr,
            style: TextStyle(fontSize: 12, color: muted),
          ),
          const SizedBox(height: 20),
          _RdpSwitch(
            id: 'rdp-performance-mode',
            label: 'RDP 性能模式'.tr,
            description: '请求远端关闭壁纸、主题特效和光标阴影。'.tr,
            value: settings.rdpPerformanceMode.value,
            onChanged: loading || settings.savingRdpPerformanceMode.value
                ? null
                : settings.setRdpPerformanceMode,
          ),
          const SizedBox(height: 20),
          _RdpSwitch(
            id: 'rdp-gpu-acceleration',
            label: 'GPU 加速'.tr,
            description: '尝试使用本机 GPU 合成或显示远程桌面。不可用时沿用常规渲染。'.tr,
            value: settings.rdpGpuAcceleration.value,
            onChanged: loading || settings.savingRdpGpuAcceleration.value
                ? null
                : settings.setRdpGpuAcceleration,
          ),
          const SizedBox(height: 20),
          _RdpSwitch(
            id: 'rdp-h264-hardware-decoding',
            label: 'H.264 硬件解码'.tr,
            description: '远端使用 H.264 时尝试硬件解码。不可用时切回软件解码。'.tr,
            value: settings.rdpH264HardwareDecoding.value,
            onChanged: loading || settings.savingRdpH264HardwareDecoding.value
                ? null
                : settings.setRdpH264HardwareDecoding,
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
