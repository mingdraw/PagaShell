import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../domain/proxy/proxy_tun.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../theme/app_theme.dart';

Widget proxyCheckbox(
  bool checked,
  Widget label,
  ValueChanged<bool>? onChanged, {
  Key? key,
}) => shadcn.Checkbox(
  key: key,
  state: checked
      ? shadcn.CheckboxState.checked
      : shadcn.CheckboxState.unchecked,
  onChanged: onChanged == null
      ? null
      : (state) => onChanged(state == shadcn.CheckboxState.checked),
  trailing: label,
);

Widget proxyOptions(
  BuildContext context, {
  required bool system,
  required bool chain,
  required bool tun,
  required bool http,
  required ProxyTunInstallation? installation,
  required TunInstallationAction? installationAction,
  required bool inUse,
  required ValueChanged<bool>? onSystem,
  required ValueChanged<bool>? onChain,
  required ValueChanged<bool>? onTun,
  required ValueChanged<bool>? onInstall,
  bool global = false,
  bool systemBusy = false,
  bool tunBusy = false,
  bool hasTunSupport = true,
  bool sharedHelper = false,
  String? upstream,
}) {
  final changing = installationAction != null;
  final installed = installation == ProxyTunInstallation.installed;
  final canToggle =
      hasTunSupport && !tunBusy && !changing && (tun || installed && http);
  final showAction =
      changing ||
      (onInstall != null &&
          installation != null &&
          installation != ProxyTunInstallation.unavailable);
  final uninstall = changing && !global
      ? installationAction == TunInstallationAction.uninstall
      : installed;
  final (action, icon) = switch (installation) {
    ProxyTunInstallation.installed => (
      sharedHelper ? '卸载网络助手'.tr : '卸载虚拟网卡'.tr,
      AppIcons.trash2,
    ),
    ProxyTunInstallation.updateRequired => (
      sharedHelper ? '更新网络助手'.tr : '更新虚拟网卡'.tr,
      AppIcons.rotateCw,
    ),
    _ => (sharedHelper ? '安装网络助手'.tr : '安装虚拟网卡'.tr, AppIcons.download),
  };
  final status = (switch (installationAction) {
    TunInstallationAction.install => sharedHelper ? '正在安装网络助手' : '正在安装虚拟网卡',
    TunInstallationAction.update => sharedHelper ? '正在更新网络助手' : '正在更新虚拟网卡',
    TunInstallationAction.uninstall => sharedHelper ? '正在卸载网络助手' : '正在卸载虚拟网卡',
    null => switch (installation) {
      null => sharedHelper ? '正在检查网络助手' : '正在检查虚拟网卡',
      ProxyTunInstallation.unavailable =>
        sharedHelper ? '当前构建缺少网络助手' : '当前构建缺少虚拟网卡组件',
      ProxyTunInstallation.notInstalled => sharedHelper ? '网络助手未安装' : '虚拟网卡未安装',
      ProxyTunInstallation.updateRequired =>
        sharedHelper ? '网络助手待更新' : '虚拟网卡组件待更新',
      ProxyTunInstallation.installed => sharedHelper ? '网络助手已安装' : '虚拟网卡已安装',
    },
  }).tr;
  final label = global
      ? const TextStyle(fontSize: 13, fontWeight: FontWeight.w500)
      : null;
  final muted = global
      ? TextStyle(
          fontSize: 12,
          color: shadcn.Theme.of(context).colorScheme.mutedForeground,
        )
      : null;
  final hint = '规则分流只接管命中规则的流量，全局出口接管默认流量。无需开启系统代理'.tr;
  final iconSize = global ? 14.0 : 16.0;
  Widget progress([double size = 13]) => SizedBox.square(
    dimension: size,
    child: const shadcn.CircularProgressIndicator(strokeWidth: 1.8),
  );
  final systemToggle = proxyCheckbox(
    system,
    Text('系统代理'.tr, style: label),
    systemBusy || (sharedHelper && changing) ? null : onSystem,
    key: ValueKey(global ? 'global-proxy-system-toggle' : 'proxy-auto-system'),
  );
  return Wrap(
    spacing: 16,
    runSpacing: global ? 8 : 6,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      if (global)
        Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 6,
          children: [systemToggle, if (systemBusy) progress()],
        )
      else
        systemToggle,
      if (system)
        proxyCheckbox(
          chain,
          Text('串联已有系统代理'.tr, style: label),
          systemBusy || (sharedHelper && changing) ? null : onChain,
          key: ValueKey(
            global ? 'global-proxy-chain-toggle' : 'proxy-chain-system',
          ),
        ),
      if (upstream != null)
        Text('已串联 @upstream'.trParams({'upstream': upstream}), style: muted),
      Row(
        mainAxisSize: MainAxisSize.min,
        spacing: 6,
        children: [
          Flexible(
            child: proxyCheckbox(
              tun,
              Flexible(child: Text('虚拟网卡模式'.tr, style: label)),
              canToggle ? onTun : null,
              key: ValueKey(global ? 'global-proxy-tun-toggle' : 'proxy-tun'),
            ),
          ),
          if (tunBusy) progress(),
          shadcn.Tooltip(
            key: ValueKey(global ? 'global-proxy-tun-help' : 'proxy-tun-help'),
            tooltip: (context) => AppTheme.tooltip(context, child: Text(hint)),
            child: AppIcon(AppIcons.circleHelp, size: 14, semanticLabel: hint),
          ),
        ],
      ),
      if (hasTunSupport)
        Row(
          mainAxisSize: MainAxisSize.min,
          spacing: global ? 4 : 0,
          children: [
            if (showAction)
              AppIconButton(
                key: ValueKey(
                  "${global ? 'global-' : ''}proxy-tun-${uninstall ? 'uninstall' : 'install'}",
                ),
                density: global
                    ? shadcn.ButtonDensity.compact
                    : shadcn.ButtonDensity.icon,
                icon: changing
                    ? progress(iconSize)
                    : AppIcon(icon, size: iconSize),
                semanticLabel: changing ? status : action,
                tooltip: changing ? null : action,
                onPressed: changing || inUse || onInstall == null
                    ? null
                    : () => onInstall(!installed),
              ),
            Flexible(child: Text(status, style: muted)),
          ],
        ),
    ],
  );
}
