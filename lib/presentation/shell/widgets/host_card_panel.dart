import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../../application/gateways/gateway_controller.dart';
import '../../../domain/entities/host.dart';
import '../../../domain/gateways/gateway_chain.dart';
import '../../components/app_icon.dart';
import '../../components/app_icon_button.dart';
import '../../components/connection_tree_select_popup.dart';
import '../../theme/app_theme.dart';
import 'reorderable_host_card.dart';

typedef HostCardDrag = ({
  GlobalKey key,
  bool dragging,
  VoidCallback start,
  VoidCallback end,
  HostCardDrop reorder,
  HostCardDrop sidebarDrop,
});

/// 三个转发面板共用的列表交互。每个面板负责自己的筛选、展开和保存策略。
abstract class HostCardPanelState<W extends StatefulWidget>(
  final HostCardGroup group,
) extends State<W> {
  final _scroll = ScrollController();
  final _menu = shadcn.OverlayController();
  final cardKeys = <String, GlobalKey>{};
  String? _dragging;
  Worker? _focus;

  List<Host> get availableHosts;
  void addHost(String id, {int? insertAt});

  @override
  void dispose() {
    _focus?.dispose();
    _menu.close();
    _scroll.dispose();
    super.dispose();
  }

  void listenForFocus(RxnString focus, ValueChanged<String> reveal) {
    _focus = ever(focus, (id) {
      if (mounted && id != null) reveal(id);
    });
  }

  void scrollToHost(String id) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final target = cardKeys[id]?.currentContext;
      if (target == null) return;
      unawaited(
        Scrollable.ensureVisible(
          target,
          alignment: 0.1,
          duration: Duration(
            milliseconds: group == HostCardGroup.x11 ? 180 : 220,
          ),
          curve: group == HostCardGroup.proxy ? Curves.ease : Curves.easeOut,
        ),
      );
    });
  }

  HostCardDrag dragFor(
    String id,
    int index, {
    required List<Host> Function() order,
    required ValueChanged<List<String>> save,
  }) => (
    key: cardKeys.putIfAbsent(id, GlobalKey.new),
    dragging: _dragging == id,
    start: () => setState(() => _dragging = id),
    end: () {
      if (mounted && _dragging == id) setState(() => _dragging = null);
    },
    reorder: (dragged, {required after}) {
      final next = reorderedHostIds(order(), dragged, id, after: after);
      if (next != null) save(next);
    },
    sidebarDrop: (hostId, {required after}) =>
        addHost(hostId, insertAt: after ? index + 1 : index),
  );

  Widget addHostButton() {
    final gateway = group == HostCardGroup.proxy;
    final prefix = 'global-${group.name}';
    final key = gateway ? '$prefix-add-gateway' : '$prefix-add-service';
    Future<void> pick(BuildContext anchor) async {
      final id = await toggleConnectionTreeMenu(
        anchor,
        controller: _menu,
        popupKey: ValueKey('$key-popover'),
        popup: gateway
            ? ConnectionTreeSelectPopup.gateways(
                keyPrefix: key,
                optionKeyPrefix: '$prefix-pick-gw',
                candidates: () => availableHosts,
              )
            : ConnectionTreeSelectPopup.sshServices(
                keyPrefix: key,
                optionKeyPrefix: '$prefix-pick-svc',
                candidates: () => availableHosts,
              ),
      );
      if (mounted && id != null) addHost(id);
    }

    return Builder(
      builder: (anchor) => shadcn.OutlineButton(
        key: ValueKey(key),
        size: shadcn.ButtonSize.small,
        leading: const AppIcon(AppIcons.plus, size: 13),
        onPressed: () => unawaited(pick(anchor)),
        child: Text(gateway ? '添加网关'.tr : '添加服务'.tr),
      ),
    );
  }

  Widget panel({
    required List<Widget> header,
    required List<Widget> cards,
    bool Function(String)? canAcceptService,
    bool filteredEmpty = false,
  }) => Padding(
    padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ...header,
        const SizedBox(height: 8),
        Expanded(
          child: HostCardList(
            controller: _scroll,
            group: group,
            canAcceptService: canAcceptService,
            onDrop: addHost,
            filteredEmpty: filteredEmpty,
            cards: cards,
          ),
        ),
      ],
    ),
  );

  Widget serviceSearch(TextEditingController controller, String hint) =>
      SizedBox(
        width: 224,
        height: AppTheme.inputCompactMinHeight,
        child: shadcn.TextField(
          key: ValueKey('global-${group.name}-search'),
          controller: controller,
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
          placeholder: Text(
            hint,
            style: const TextStyle(fontSize: AppTheme.inputCompactFontSize),
          ),
          style: const TextStyle(fontSize: AppTheme.inputCompactFontSize),
          features: [
            const shadcn.InputFeature.leading(
              AppIcon(AppIcons.search, size: 13),
            ),
            if (controller.text.trim().isNotEmpty)
              shadcn.InputFeature.trailing(
                AppIconButton(
                  icon: const AppIcon(AppIcons.x, size: 12),
                  semanticLabel: '清空搜索'.tr,
                  density: shadcn.ButtonDensity.compact,
                  onPressed: controller.clear,
                ),
              ),
          ],
        ),
      );
}

String? serviceGatewayLabel(Host host) {
  final gatewayId = host.gatewayId;
  if (gatewayId == null || !Get.isRegistered<GatewayController>()) {
    return null;
  }
  final chain = describeGatewayChainById(
    gatewayId,
    Get.find<GatewayController>().entriesById,
  );
  return chain.error?.tr ?? '经 @gateway'.trParams({'gateway': chain.label});
}

Widget hostConflictBadge(String label, {Key? key}) => Container(
  key: key,
  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
  decoration: BoxDecoration(
    color: StatusColors.connecting.withValues(alpha: 0.16),
    borderRadius: BorderRadius.circular(999),
  ),
  child: Text(
    label,
    style: const TextStyle(
      fontSize: 12,
      color: StatusColors.connecting,
      fontWeight: FontWeight.w500,
    ),
  ),
);
