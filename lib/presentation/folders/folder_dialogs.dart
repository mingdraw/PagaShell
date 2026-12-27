import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/folders/folder_controller.dart';
import '../../application/folders/tree_folder_controller.dart';
import '../../application/gateways/gateway_controller.dart';
import '../../application/hosts/host_controller.dart';
import '../../application/identities/identity_controller.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../../domain/vault/secret_store.dart';
import '../components/app_dialog.dart';
import '../components/src/name_dialog.dart';
import '../navigation/app_navigation.dart';
import '../navigation/app_notice.dart';

/// 新建 / 重命名文件夹对话框。
///
/// [folderId] 非空表示重命名该文件夹；为空表示在 [parentId] 下新建。
Future<void> showFolderDialog(
  BuildContext context, {
  String? folderId,
  String? parentId,
  TreeFolderController? folderController,
}) async {
  final controller = folderController ?? Get.find<FolderController>();
  final isRename = folderId != null;
  final initial = isRename ? controller.byId(folderId)?.name ?? '' : '';
  // 同级唯一性校验范围：重命名时是自身所在父级，新建时是目标父级。
  final scopeParentId = isRename
      ? controller.byId(folderId)?.parentId
      : parentId;

  final name = await promptPathName(
    title: isRename ? '重命名文件夹' : '新建文件夹',
    initial: initial,
    smartPunctuation: true,
    validator: (name) =>
        controller.isNameTaken(
          name,
          parentId: scopeParentId,
          excludeId: folderId,
        )
        ? '同级下已存在同名文件夹'.tr
        : null,
  );

  if (name == null || name.isEmpty) return;
  if (isRename) {
    await controller.rename(folderId, name);
  } else {
    await controller.create(name: name, parentId: parentId);
  }
}

/// 确认删除文件夹，默认将内容上移，也可勾选递归删除全部内容。
Future<void> confirmDeleteFolder(
  BuildContext context,
  String folderId, {
  TreeFolderController? folderController,
  bool containsIdentities = false,
  bool containsGateways = false,
}) async {
  final controller = folderController ?? Get.find<FolderController>();
  final folder = controller.byId(folderId);
  if (folder == null) return;

  final deleteContents = await AppNavigation.dialog<bool>(
    _DeleteFolderDialog(
      name: folder.name,
      keepMessage: containsIdentities
          ? '其中的子文件夹与凭证会移动到上一级，不会被删除。'
          : containsGateways
          ? '其中的子文件夹与网关会移动到上一级，不会被删除。'
          : '其中的子文件夹与服务会移动到上一级，不会被删除。',
      deleteMessage: containsIdentities
          ? '其中的全部子文件夹与凭证都会被删除，此操作无法撤销。'
          : containsGateways
          ? '其中的全部子文件夹与网关都会被删除，此操作无法撤销。'
          : '其中的全部子文件夹与服务都会被删除，此操作无法撤销。',
    ),
  );
  if (deleteContents == null) return;
  try {
    if (!deleteContents) {
      await controller.remove(folderId);
      return;
    }
    final removeItems = containsIdentities
        ? Get.find<IdentityController>().removeInFolders
        : containsGateways
        ? Get.find<GatewayController>().removeInFolders
        : Get.find<HostController>().removeInFolders;
    await controller.removeWithContents(folderId, removeItems: removeItems);
  } on Object catch (error) {
    if (!context.mounted) return;
    AppNotice.error(switch (error) {
      SecretStoreException(:final message) ||
      SshEngineException(:final message) ||
      StateError(:final message) => message,
      _ => '无法删除文件夹，请重试',
    });
  }
}

class const _DeleteFolderDialog({
  required final String name,
  required final String keepMessage,
  required final String deleteMessage,
}) extends StatefulWidget {
  @override
  State<_DeleteFolderDialog> createState() => _DeleteFolderDialogState();
}

class _DeleteFolderDialogState extends State<_DeleteFolderDialog> {
  bool _deleteContents = false;

  @override
  Widget build(BuildContext context) => AppDialog(
    title: Text('删除文件夹「@name」？'.trParams({'name': widget.name})),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text((_deleteContents ? widget.deleteMessage : widget.keepMessage).tr),
        const SizedBox(height: 16),
        shadcn.Checkbox(
          key: const ValueKey('delete-folder-contents'),
          state: _deleteContents
              ? shadcn.CheckboxState.checked
              : shadcn.CheckboxState.unchecked,
          onChanged: (state) => setState(
            () => _deleteContents = state == shadcn.CheckboxState.checked,
          ),
          trailing: Text('同时删除文件夹下的全部内容'.tr),
        ),
      ],
    ),
    actions: [
      shadcn.OutlineButton(
        onPressed: () => AppNavigation.closeDialog<bool>(),
        child: Text('取消'.tr),
      ),
      shadcn.DestructiveButton(
        onPressed: () => AppNavigation.closeDialog(result: _deleteContents),
        child: Text('删除'.tr),
      ),
    ],
  );
}
