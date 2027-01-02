import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../domain/ssh/host_key.dart';
import '../components/app_icon.dart';
import '../components/host_key_details.dart';

/// 会话内确认界面，多个待确认连接可通过标签分别处理。
class const HostKeyConfirmation({
  required final HostKeyReview review,
  required final ValueChanged<bool> onDecision,
  super.key,
}) extends StatelessWidget {
  @override
  Widget build(BuildContext context) {
    final key = review.presented;
    if (key.isRdp) {
      return Center(child: Text('请在证书提示框中确认是否继续连接。'.tr));
    }
    final changed = review.hasChanged;
    final colors = shadcn.Theme.of(context).colorScheme;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 620),
          child: shadcn.Card(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                AppIcon(
                  changed ? AppIcons.triangleAlert : AppIcons.shieldCheck,
                  color: changed ? colors.destructive : colors.primary,
                  size: 40,
                ),
                const SizedBox(height: 16),
                Text(
                  (key.isPagaCode
                          ? (changed
                                ? 'PagaCode 证书已变更，连接已阻止'
                                : '核对 PagaCode 证书指纹')
                          : (changed ? '主机指纹已变更，连接已阻止' : '首次连接：确认主机指纹'))
                      .tr,
                  style: shadcn.Theme.of(context).typography.large
                      .copyWith(fontWeight: FontWeight.w600),
                ),
                const SizedBox(height: 12),
                ...hostKeyDetails(context, review, rdp: false),
                const SizedBox(height: 24),
                Wrap(
                  spacing: 12,
                  runSpacing: 8,
                  children: [
                    shadcn.OutlineButton(
                      onPressed: () => onDecision(false),
                      child: Text(changed ? '拒绝连接'.tr : '取消连接'.tr),
                    ),
                    if (!changed)
                      shadcn.PrimaryButton(
                        onPressed: () => onDecision(true),
                        child: Text('信任并连接'.tr),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
