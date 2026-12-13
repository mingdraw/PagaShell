import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/gateways/gateway_controller.dart';
import '../../domain/entities/host.dart';
import '../../domain/gateways/gateway_chain.dart';
import '../components/app_icon.dart';
import '../components/app_select_field.dart';
import '../components/connection_tree_select_popup.dart';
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
    final gateways = Get.find<GatewayController>();
    final byId = gateways.entriesById;
    final selected = byId[value];
    final selectedError = value == null
        ? null
        : describeGatewayChainById(value!, byId).error;
    final excludedSelected =
        selected != null && excludedGatewayIds.contains(value);
    Widget labelFor(Host gateway) =>
        _GatewayLabel(gateway: gateway, showChain: showChainInLabel);
    return AppSelectField<String>(
      key: ValueKey('gateway-select-$value'),
      initialValue: value,
      canUnselect: true,
      label: label ?? '网关'.tr,
      items: [
        if (value != null)
          AppSelectOption(
            value: value!,
            child: selected == null ? Text('所选网关已不存在'.tr) : labelFor(selected),
          ),
      ],
      popupBuilder: (_) => ConnectionTreeSelectPopup.gateways(
        keyPrefix: 'gateway',
        selectedId: value,
        excludedIds: excludedGatewayIds,
        showEmptyFolders: true,
        itemBuilder: labelFor,
        leadingBuilder: () {
          final unavailable =
              value != null &&
              (describeGatewayChainById(value!, gateways.entriesById).error !=
                      null ||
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
      ),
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
  const _GatewayLabel({required this.gateway, required this.showChain});

  final Host gateway;
  final bool showChain;

  @override
  Widget build(BuildContext context) {
    final chain = describeGatewayChainById(
      gateway.id,
      Get.find<GatewayController>().entriesById,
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
