import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../domain/ssh/host_key.dart';
import '../theme/app_theme.dart';
import 'app_copy_button.dart';

/// 两种确认界面只共享可复制的主机信息和指纹，信任决策由各自的对话框处理。
List<Widget> hostKeyDetails(
  BuildContext context,
  HostKeyReview review, {
  required bool rdp,
}) {
  final key = review.presented;
  final changed = review.hasChanged;
  final hostname = key.hostname.contains(':')
      ? '[${key.hostname}]'
      : key.hostname;
  final prefix = rdp ? 'rdp-cert' : 'host-key';
  final gap = SizedBox(height: rdp ? 12 : 16);
  Widget codeBox(String text, String copyLabel, String name) => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
    decoration: BoxDecoration(
      color: AppTheme.surface(context),
      border: Border.all(color: AppTheme.border(context)),
      borderRadius: BorderRadius.circular(6),
    ),
    child: Row(
      children: [
        Expanded(
          child: shadcn.SelectableText(
            text,
            style: const TextStyle(fontFamily: 'Cascadia Mono', fontSize: 12),
          ),
        ),
        const SizedBox(width: 8),
        AppCopyButton(
          key: ValueKey('$prefix-copy-$name'),
          text: text,
          size: 12,
          semanticLabel: copyLabel,
        ),
      ],
    ),
  );
  return [
    codeBox('$hostname:${key.port} · ${key.keyType}', '复制主机信息'.tr, 'host'),
    if (!rdp) ...[
      const SizedBox(height: 12),
      Text(
        key.isPagaCode
            ? (changed
                  ? '节点证书与已保存的指纹不同，未发送访问令牌。请先在开发机上核实变更，再到「设置 → 可信主机」移除旧记录。'.tr
                  : '请与开发机上 pagacode daemon status 显示的指纹逐字核对。信任后才会发送访问令牌。'.tr)
            : changed
            ? '服务器密钥与已保存记录不一致，可能存在中间人攻击或服务器重装。请联系管理员，通过可信渠道核验；本次连接不会发送密码。'.tr
            : '请通过可信渠道与服务器管理员核对下方 SHA-256 指纹。确认后保存可信记录，后续连接自动校验。'.tr,
      ),
    ],
    if (changed) ...[
      gap,
      Text('已保存指纹'.tr),
      const SizedBox(height: 6),
      codeBox(review.trusted!.fingerprint, '复制已保存指纹'.tr, 'trusted'),
    ],
    gap,
    Text(!rdp && changed ? '本次服务器指纹'.tr : '服务器指纹'.tr),
    const SizedBox(height: 6),
    codeBox(key.fingerprint, '复制服务器指纹'.tr, 'fingerprint'),
  ];
}
