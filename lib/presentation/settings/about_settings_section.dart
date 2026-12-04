import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;
import 'package:url_launcher/url_launcher.dart';

import '../../application/updates/app_update_controller.dart';
import '../../core/app_info.dart';
import '../components/app_brand_icon.dart';
import '../components/app_icon.dart';
import '../navigation/app_notice.dart';
import '../theme/app_theme.dart';
import 'app_update_section.dart';
import 'settings_page_layout.dart';

class AboutSettingsSection extends StatelessWidget {
  const AboutSettingsSection({super.key});

  Future<void> _openRepository() async {
    try {
      if (await launchUrl(
        Uri.parse(AppInfo.repository),
        mode: LaunchMode.externalApplication,
      )) {
        return;
      }
    } on Object {
      // 地址仍可在页面中选中复制。
    }
    AppNotice.error('无法打开项目主页，请复制地址后在浏览器中打开');
  }

  Widget _buildHeader(Color muted) {
    final appInfo = Row(
      children: [
        const AppBrandIcon(size: 48),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                AppInfo.name,
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 4),
              Text(
                '本地优先的远程服务管理工具'.tr,
                style: TextStyle(fontSize: 12, color: muted),
              ),
            ],
          ),
        ),
      ],
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final stacked =
            constraints.maxWidth < AppTheme.settingsAboutHeaderMinWidth;
        final repository = Column(
          crossAxisAlignment: stacked
              ? CrossAxisAlignment.start
              : CrossAxisAlignment.end,
          children: [
            shadcn.OutlineButton(
              key: const ValueKey('about-github-link'),
              leading: const AppIcon(AppIcons.github, size: 16),
              trailing: const AppIcon(AppIcons.externalLink, size: 14),
              onPressed: _openRepository,
              child: Text('GitHub 项目主页'.tr),
            ),
            const SizedBox(height: 8),
            shadcn.SelectableText(
              AppInfo.repository,
              textAlign: stacked ? TextAlign.start : TextAlign.end,
              style: TextStyle(fontSize: 12, color: muted),
            ),
          ],
        );
        if (stacked) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [appInfo, const SizedBox(height: 12), repository],
          );
        }
        return Row(
          children: [
            Expanded(child: appInfo),
            const SizedBox(width: 24),
            Expanded(child: repository),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final muted = shadcn.Theme.of(context).colorScheme.mutedForeground;
    return Column(
      key: const ValueKey('about-settings'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 16,
      children: [
        SettingsSectionCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildHeader(muted),
              const SizedBox(height: 20),
              Text(
                '管理 SSH、SFTP、RDP 和 VNC 连接，集中维护服务、凭证与网关。'.tr,
                style: const TextStyle(fontSize: 13, height: 1.6),
              ),
              const SizedBox(height: 8),
              Text(
                '配置与凭证保存在本机，可选 AI Agent 协助日常运维。'.tr,
                style: TextStyle(fontSize: 13, height: 1.6, color: muted),
              ),
            ],
          ),
        ),
        if (Get.isRegistered<AppUpdateController>())
          const SettingsSectionCard(child: AppUpdateSection()),
      ],
    );
  }
}
