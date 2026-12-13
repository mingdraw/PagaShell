import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/identities/identity_controller.dart';
import '../../domain/entities/host.dart';
import '../../domain/entities/identity.dart';
import '../components/app_icon.dart';
import '../components/app_select_field.dart';
import '../components/connection_tree_select_popup.dart';
import '../theme/app_theme.dart';

/// 表单只保存凭证 ID；弹层的展开状态与侧栏独立。
class IdentitySelectField extends StatelessWidget {
  const IdentitySelectField({
    required this.value,
    required this.onChanged,
    this.passwordOnly = false,
    this.serviceType = ServiceType.ssh,
    super.key,
  });

  final String? value;
  final ValueChanged<String?>? onChanged;
  final bool passwordOnly;
  final ServiceType serviceType;

  bool _supported(Identity identity) =>
      identity.supports(serviceType) &&
      (!passwordOnly || identity.authType == AuthType.password);

  @override
  Widget build(BuildContext context) => Obx(() {
    final controller = Get.find<IdentityController>();
    final current = controller.byId(value);
    final selected = current != null && _supported(current) ? current : null;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        AppSelectField<String>(
          key: ValueKey(selected?.id),
          initialValue: selected?.id,
          label: '凭证'.tr,
          items: [
            if (selected != null)
              AppSelectOption(
                value: selected.id,
                child: _IdentityLabel(identity: selected),
              ),
          ],
          popupBuilder: (_) => ConnectionTreeSelectPopup.identities(
            keyPrefix: 'identity',
            serviceType: serviceType,
            authTypes: passwordOnly ? const {AuthType.password} : null,
            showEmptyFolders: true,
            selectedId: selected?.id,
            itemBuilder: (identity) => _IdentityLabel(identity: identity),
          ),
          onChanged: onChanged,
          validator: (id) {
            final identity = controller.byId(id);
            return identity != null && _supported(identity) ? null : '请选择凭证'.tr;
          },
        ),
        if (selected == null && !controller.identities.any(_supported))
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              '还没有凭证，可在侧边栏「凭证」组新建'.tr,
              style: TextStyle(
                fontSize: 12,
                color: shadcn.Theme.of(context).colorScheme.mutedForeground,
              ),
            ),
          ),
      ],
    );
  });
}

class _IdentityLabel extends StatelessWidget {
  const _IdentityLabel({required this.identity});
  final Identity identity;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      const AppIcon(AppIcons.fileKey, size: AppTheme.sidebarIconSize),
      const SizedBox(width: 6),
      Expanded(
        child: Text(
          identity.serviceType == ServiceType.vnc && identity.username.isEmpty
              ? identity.name
              : '@name（@username）'.trParams({
                  'name': identity.name,
                  'username': identity.username,
                }),
          overflow: TextOverflow.ellipsis,
        ),
      ),
    ],
  );
}
