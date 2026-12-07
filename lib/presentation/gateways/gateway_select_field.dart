import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/gateways/gateway_controller.dart';
import '../../domain/entities/host.dart';
import '../../domain/gateways/gateway_chain.dart';
import '../components/app_icon.dart';
import '../components/app_select_field.dart';
import '../components/app_tree_select_popup.dart';
import '../theme/app_theme.dart';

/// 只保存网关 ID；空值表示直接连接，弹层展开状态与侧栏独立。
class GatewaySelectField extends StatelessWidget {
  const GatewaySelectField({
    required this.value,
    required this.onChanged,
    this.label,
    this.excludedGatewayIds = const {},
    this.showChainInLabel = true,
    super.key,
  });

  final String? value;
  final ValueChanged<String?>? onChanged;
  final String? label;
  final Set<String> excludedGatewayIds;
  final bool showChainInLabel;

  @override
  Widget build(BuildContext context) => Obx(() {
    final gateways = Get.find<GatewayController>().hosts;
    final selected = value == null
        ? null
        : gateways.firstWhereOrNull((gateway) => gateway.id == value);
    final exists = value == null || selected != null;
    final selectedError = value == null
        ? null
        : describeGatewayChain(value!, gateways).error;
    final excludedSelected =
        value != null && selected != null && excludedGatewayIds.contains(value);
    final selectableGateways = [
      for (final gateway in gateways)
        if (!excludedGatewayIds.contains(gateway.id)) gateway,
    ];
    return AppSelectField<String>(
      key: ValueKey('gateway-select-$value'),
      initialValue: value,
      canUnselect: true,
      label: label ?? '网关'.tr,
      items: [
        for (final gateway in selectableGateways)
          AppSelectOption(
            value: gateway.id,
            child: _GatewayLabel(
              gateway: gateway,
              allGateways: gateways,
              showChain: showChainInLabel,
            ),
          ),
        if (!exists)
          AppSelectOption(value: value!, child: Text('所选网关已不存在'.tr))
        else if (excludedSelected)
          AppSelectOption(
            value: value!,
            child: _GatewayLabel(
              gateway: selected,
              allGateways: gateways,
              showChain: showChainInLabel,
            ),
          ),
      ],
      popupBuilder: (_) {
        final folders = Get.find<GatewayFolderController>();
        return AppTreeSelectPopup(
          keyPrefix: 'gateway',
          folderIcon: AppIcons.folder,
          initialExpanded: folders.expanded,
          selectedFolderId: Get.find<GatewayController>().hosts
              .where((gateway) => gateway.id == value)
              .firstOrNull
              ?.folderId,
          parentOfFolder: (id) => folders.byId(id)?.parentId,
          childrenOf: (parent) {
            final liveGateways = Get.find<GatewayController>().hosts;
            return [
              for (final node
                  in Get.find<GatewayTreeController>().snapshot.childrenOf(
                    parent,
                  ))
                if (node.isFolder)
                  AppTreeSelectNode(
                    id: node.folder!.id,
                    isFolder: true,
                    child: Text(
                      node.folder!.name,
                      overflow: TextOverflow.ellipsis,
                    ),
                  )
                else if (!excludedGatewayIds.contains(node.host!.id))
                  AppTreeSelectNode(
                    id: node.host!.id,
                    child: _GatewayLabel(
                      gateway: node.host!,
                      allGateways: liveGateways,
                      showChain: showChainInLabel,
                    ),
                  ),
            ];
          },
          leadingBuilder: () {
            final liveGateways = Get.find<GatewayController>().hosts;
            final unavailable =
                value != null &&
                (describeGatewayChain(value!, liveGateways).error != null ||
                    excludedGatewayIds.contains(value));
            return [
              if (unavailable)
                // 再次选择失效或不可用值，通过 canUnselect 清除绑定。
                shadcn.SelectItemButton<String>(
                  key: const ValueKey('gateway-clear-unavailable'),
                  value: value!,
                  child: Text('取消网关绑定（直接连接）'.tr),
                ),
            ];
          },
        );
      },
      onChanged: onChanged,
      validator: (_) {
        if (selectedError != null) return selectedError.tr;
        if (excludedSelected) return '所选网关不可用，请检查网关配置'.tr;
        return null;
      },
    );
  });
}

class _GatewayLabel extends StatelessWidget {
  const _GatewayLabel({
    required this.gateway,
    required this.allGateways,
    required this.showChain,
  });

  final Host gateway;
  final Iterable<Host> allGateways;
  final bool showChain;

  @override
  Widget build(BuildContext context) {
    final chain = describeGatewayChain(
      gateway.id,
      allGateways,
      upstreamOnly: true,
    );
    final details = [
      gateway.gatewayType.label,
      '${gateway.hostname}:${gateway.port}',
      if (chain.error case final message?)
        message.tr
      else if (showChain && chain.label.isNotEmpty)
        '经 @gateway'.trParams({'gateway': chain.label}),
    ].join(' · ');
    return Row(
      children: [
        const AppIcon(AppIcons.network, size: AppTheme.sidebarIconSize),
        const SizedBox(width: 6),
        Expanded(
          child: Text(
            '${gateway.name} ($details)',
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }
}
