import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/session/session_controller.dart'
    show TunInstallationAction;
import '../../domain/proxy/proxy_tun.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';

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
    ProxyTunInstallation.installed => ('卸载虚拟网卡'.tr, AppIcons.trash2),
    ProxyTunInstallation.updateRequired => ('更新虚拟网卡'.tr, AppIcons.rotateCw),
    _ => ('安装虚拟网卡'.tr, AppIcons.download),
  };
  final status = (switch (installationAction) {
    TunInstallationAction.install => '正在安装虚拟网卡',
    TunInstallationAction.update => '正在更新虚拟网卡',
    TunInstallationAction.uninstall => '正在卸载虚拟网卡',
    null => switch (installation) {
      null => '正在检查虚拟网卡',
      ProxyTunInstallation.unavailable => '当前构建缺少虚拟网卡组件',
      ProxyTunInstallation.notInstalled => '虚拟网卡未安装',
      ProxyTunInstallation.updateRequired => '虚拟网卡组件待更新',
      ProxyTunInstallation.installed => '虚拟网卡已安装',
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
  final hint = '虚拟网卡模式将接替系统全部流量'.tr;
  final iconSize = global ? 14.0 : 16.0;
  Widget progress([double size = 13]) => SizedBox.square(
    dimension: size,
    child: const shadcn.CircularProgressIndicator(strokeWidth: 1.8),
  );
  final systemToggle = proxyCheckbox(
    system,
    Text('系统代理'.tr, style: label),
    systemBusy ? null : onSystem,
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
          systemBusy ? null : onChain,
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
          proxyCheckbox(
            tun,
            Text('虚拟网卡模式'.tr, style: label),
            canToggle ? onTun : null,
            key: ValueKey(global ? 'global-proxy-tun-toggle' : 'proxy-tun'),
          ),
          if (tunBusy) progress(),
          shadcn.Tooltip(
            key: global ? null : const ValueKey('proxy-tun-help'),
            tooltip: (_) => shadcn.TooltipContainer(child: Text(hint)),
            child: AppIcon(
              AppIcons.circleHelp,
              size: 14,
              semanticLabel: global ? null : hint,
            ),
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
