import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/gateways/gateway_controller.dart';
import '../../application/hosts/host_controller.dart';
import '../../application/hosts/host_tree_controller.dart';
import '../../application/identities/identity_controller.dart';
import '../../application/identities/identity_tree_controller.dart';
import '../../domain/entities/folder.dart';
import '../../domain/entities/host.dart';
import '../../domain/entities/identity.dart';
import 'app_icon.dart';
import 'app_tree_select_popup.dart';

/// Chooses a sidebar tree by item type and keeps only folders with eligible items.
class ConnectionTreeSelectPopup extends AppTreeSelectPopup {
  ConnectionTreeSelectPopup.identities({
    required super.keyPrefix,
    required Widget Function(Identity) itemBuilder,
    required ServiceType serviceType,
    Set<AuthType>? authTypes,
    bool showEmptyFolders = false,
    super.selectedId,
    super.key,
  }) : super(
         initialExpanded:
             _findTree<IdentityTreeController>()?.folders.expanded ?? const [],
         rootsBuilder: () => _buildTree(
           childrenOf: _findTree<IdentityTreeController>()?.snapshot.childrenOf,
           candidates: Get.find<IdentityController>().identities.where(
             (identity) =>
                 identity.supports(serviceType) &&
                 (authTypes?.contains(identity.authType) ?? true),
           ),
           folderOf: (node) => node.folder,
           leafIdOf: (node) => node.identity!.id,
           idOf: (identity) => identity.id,
           itemBuilder: itemBuilder,
           showEmptyFolders: showEmptyFolders,
         ),
       );

  ConnectionTreeSelectPopup.sshServices({
    required String keyPrefix,
    Widget Function(Host)? itemBuilder,
    Iterable<Host> Function()? candidates,
    String? selectedId,
    String? optionKeyPrefix,
    Key? key,
  }) : this._hosts(
         keyPrefix: keyPrefix,
         tree: _findTree<HostTreeController>(),
         candidates: () =>
             (candidates?.call() ?? Get.find<HostController>().hosts).where(
               (host) => host.supportsSshChannels,
             ),
         itemBuilder: itemBuilder ?? _serviceLabel,
         selectedId: selectedId,
         optionKeyPrefix: optionKeyPrefix,
         key: key,
       );

  ConnectionTreeSelectPopup.gateways({
    required String keyPrefix,
    Widget Function(Host)? itemBuilder,
    Iterable<Host> Function()? candidates,
    Set<String> excludedIds = const {},
    bool showEmptyFolders = false,
    String? selectedId,
    List<Widget> Function()? leadingBuilder,
    String? optionKeyPrefix,
    Key? key,
  }) : this._hosts(
         keyPrefix: keyPrefix,
         tree: _findTree<GatewayTreeController>(),
         candidates: () =>
             (candidates?.call() ?? Get.find<GatewayController>().hosts).where(
               (host) => !excludedIds.contains(host.id),
             ),
         itemBuilder: itemBuilder ?? _gatewayLabel,
         showEmptyFolders: showEmptyFolders,
         selectedId: selectedId,
         leadingBuilder: leadingBuilder,
         optionKeyPrefix: optionKeyPrefix,
         key: key,
       );

  ConnectionTreeSelectPopup._hosts({
    required super.keyPrefix,
    required HostTreeController? tree,
    required Iterable<Host> Function() candidates,
    required Widget Function(Host) itemBuilder,
    bool showEmptyFolders = false,
    super.selectedId,
    super.leadingBuilder,
    super.optionKeyPrefix,
    super.key,
  }) : super(
         initialExpanded: tree?.folders.expanded ?? const [],
         rootsBuilder: () => _buildTree(
           childrenOf: tree?.snapshot.childrenOf,
           candidates: candidates(),
           folderOf: (node) => node.folder,
           leafIdOf: (node) => node.host!.id,
           idOf: (host) => host.id,
           itemBuilder: itemBuilder,
           showEmptyFolders: showEmptyFolders,
         ),
       );

  static T? _findTree<T>() => Get.isRegistered<T>() ? Get.find<T>() : null;

  static Widget _serviceLabel(Host host) => _HostOptionLabel(
    icon: AppIcons.terminal,
    name: host.name,
    detail: host.hostname,
  );

  static Widget _gatewayLabel(Host host) => _HostOptionLabel(
    icon: AppIcons.network,
    name: host.name,
    detail: host.gatewayType.label,
  );
}

/// Opens the same selector as a compact action menu and returns the chosen ID.
Future<String?> toggleConnectionTreeMenu(
  BuildContext context, {
  required shadcn.OverlayController controller,
  required Key popupKey,
  required ConnectionTreeSelectPopup popup,
}) async {
  if (controller.hasOpenOverlay) {
    controller.close();
    return null;
  }
  return controller.show<String>(
    context,
    const shadcn.PopoverConfiguration(
      widthConstraint: shadcn.PopoverConstraint.flexible,
      anchorAlignment: Alignment.bottomLeft,
      alignment: Alignment.topLeft,
      offset: Offset(0, 4),
    ),
    adaptive: false,
    builder: (context) => popup.buildMenu(context, key: popupKey),
  );
}

class _HostOptionLabel extends StatelessWidget {
  const _HostOptionLabel({
    required this.icon,
    required this.name,
    required this.detail,
  });

  final AppIcons icon;
  final String name;
  final String detail;

  @override
  Widget build(BuildContext context) => Row(
    spacing: 6,
    children: [
      AppIcon(icon, size: 13),
      Expanded(
        flex: 2,
        child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
      Flexible(
        child: Text(
          detail,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            fontSize: 11,
            color: shadcn.Theme.of(context).colorScheme.mutedForeground,
          ),
        ),
      ),
    ],
  );
}

List<AppTreeSelectNode> _buildTree<TreeNode, Item extends Object>({
  required List<TreeNode> Function(String?)? childrenOf,
  required Iterable<Item> candidates,
  required Folder? Function(TreeNode) folderOf,
  required String Function(TreeNode) leafIdOf,
  required String Function(Item) idOf,
  required Widget Function(Item) itemBuilder,
  required bool showEmptyFolders,
}) {
  final remaining = {for (final item in candidates) idOf(item): item};
  AppTreeSelectNode leaf(String id, Item item) =>
      AppTreeSelectNode(id: id, child: itemBuilder(item));

  List<AppTreeSelectNode> visit(String? parent) {
    final result = <AppTreeSelectNode>[];
    for (final node in childrenOf!(parent)) {
      if (folderOf(node) case final folder?) {
        final children = visit(folder.id);
        if (showEmptyFolders || children.isNotEmpty) {
          result.add(
            AppTreeSelectNode.folder(
              id: folder.id,
              child: Text(
                folder.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              children: children,
            ),
          );
        }
      } else {
        final id = leafIdOf(node);
        if (remaining.remove(id) case final item?) result.add(leaf(id, item));
      }
    }
    return result;
  }

  return [
    if (childrenOf != null) ...visit(null),
    // Keep any item whose folder is still loading available at the root.
    for (final entry in remaining.entries) leaf(entry.key, entry.value),
  ];
}
