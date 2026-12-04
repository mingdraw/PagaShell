import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../domain/repositories/known_host_repository.dart';
import '../../domain/ssh/host_key.dart';
import '../components/app_copy_button.dart';
import '../components/app_dialog.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_select_field.dart';
import '../components/app_text_form_field.dart';
import '../navigation/app_navigation.dart';
import '../navigation/app_notice.dart';
import 'settings_page_layout.dart';

class TrustedHostsSettingsSection extends StatefulWidget {
  const TrustedHostsSettingsSection({super.key});

  @override
  State<TrustedHostsSettingsSection> createState() => _TrustedHostsState();
}

class _TrustedHostsState extends State<TrustedHostsSettingsSection> {
  final _repository = Get.find<KnownHostRepository>();
  final _search = TextEditingController();
  final _expanded = <SshHostKey>{};
  late Future<List<SshHostKey>> _records = _repository.listAll();
  ServerIdentityProtocol? _protocol;
  bool _removing = false;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _refresh() => setState(() {
    _expanded.clear();
    _records = _repository.listAll();
  });

  String _address(SshHostKey key) => key.hostname.contains(':')
      ? '[${key.hostname}]:${key.port}'
      : '${key.hostname}:${key.port}';

  Future<void> _remove(SshHostKey key) async {
    if (_removing) return;
    setState(() => _removing = true);
    try {
      final confirmed = await AppNavigation.dialog<bool>(
        AppDialog(
          title: Text('移除信任'.tr),
          content: Text(
            '移除 @protocol @address 的信任记录？下次连接时将重新核验。'.trParams({
              'protocol': key.protocol.name.toUpperCase(),
              'address': _address(key),
            }),
          ),
          actions: [
            shadcn.OutlineButton(
              onPressed: () => AppNavigation.closeDialog(result: false),
              child: Text('取消'.tr),
            ),
            shadcn.DestructiveButton(
              key: const ValueKey('trusted-host-confirm-remove'),
              onPressed: () => AppNavigation.closeDialog(result: true),
              child: Text('移除信任'.tr),
            ),
          ],
        ),
      );
      if (!mounted || confirmed != true) return;
      final removed = await _repository.removeIfMatches(key);
      if (!mounted) return;
      if (removed) {
        AppNotice.success('已移除信任记录');
      } else {
        AppNotice.error('信任记录已变化，请重新核对');
      }
      _refresh();
    } on Object {
      if (mounted) AppNotice.error('无法移除信任记录，请重试');
    } finally {
      if (mounted) setState(() => _removing = false);
    }
  }

  @override
  Widget build(BuildContext context) => SettingsSectionCard(
    title: '可信主机',
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 12,
      children: [
        Text('这里记录已确认的 SSH 主机密钥和 RDP 证书。移除后，下次连接将重新核验。'.tr),
        LayoutBuilder(
          builder: (context, constraints) {
            final search = AppTextFormField(
              key: const ValueKey('trusted-host-search'),
              controller: _search,
              decoration: AppInputDecoration(hintText: '搜索主机、端口或指纹'.tr),
              onChanged: (_) => setState(() {}),
            );
            final filter = AppSelectField<String>(
              key: const ValueKey('trusted-host-protocol'),
              label: '协议'.tr,
              initialValue: _protocol?.name ?? 'all',
              showLabel: false,
              items: [
                AppSelectOption(value: 'all', child: Text('全部'.tr)),
                for (final protocol in ServerIdentityProtocol.values)
                  AppSelectOption(
                    value: protocol.name,
                    child: Text(protocol.name.toUpperCase()),
                  ),
              ],
              onChanged: (value) => setState(() {
                _protocol = value == null || value == 'all'
                    ? null
                    : ServerIdentityProtocol.values.byName(value);
              }),
            );
            return constraints.maxWidth < 300
                ? Column(spacing: 8, children: [search, filter])
                : Row(
                    spacing: 8,
                    children: [
                      Expanded(child: search),
                      SizedBox(width: 110, child: filter),
                    ],
                  );
          },
        ),
        FutureBuilder<List<SshHostKey>>(
          future: _records,
          builder: (context, snapshot) {
            if (snapshot.connectionState != ConnectionState.done) {
              return const Center(child: shadcn.CircularProgressIndicator());
            }
            if (snapshot.hasError) {
              return Wrap(
                spacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text('无法读取信任记录'.tr),
                  shadcn.OutlineButton(
                    onPressed: _refresh,
                    child: Text('重试'.tr),
                  ),
                ],
              );
            }
            final keys = snapshot.requireData;
            final query = _search.text.trim().toLowerCase();
            final filtered = keys.where(
              (key) =>
                  (_protocol == null || key.protocol == _protocol) &&
                  (key.hostname.toLowerCase().contains(query) ||
                      _address(key).toLowerCase().contains(query) ||
                      key.fingerprint.toLowerCase().contains(query)),
            );
            return filtered.isEmpty
                ? Text((keys.isEmpty ? '暂无信任记录' : '无匹配信任记录').tr)
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 6,
                    children: [for (final key in filtered) _row(context, key)],
                  );
          },
        ),
      ],
    ),
  );

  Widget _row(BuildContext context, SshHostKey key) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final expanded = _expanded.contains(key);
    return DecoratedBox(
      key: ValueKey('trusted-host-${key.protocol.name}-${_address(key)}'),
      decoration: BoxDecoration(
        border: Border.all(color: colors.border),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: 4,
          children: [
            Row(
              spacing: 8,
              children: [
                shadcn.SecondaryBadge(
                  child: Text(key.protocol.name.toUpperCase()),
                ),
                Expanded(
                  child: Text(
                    _address(key),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w600),
                  ),
                ),
                AppCopyButton(text: key.fingerprint, semanticLabel: '复制指纹'.tr),
                AppIconButton(
                  semanticLabel: '移除信任'.tr,
                  tooltip: '移除信任'.tr,
                  onPressed: _removing ? null : () => _remove(key),
                  icon: AppIcon(
                    AppIcons.trash2,
                    size: 14,
                    color: colors.destructive,
                  ),
                ),
              ],
            ),
            Text(key.keyType, style: TextStyle(color: colors.mutedForeground)),
            shadcn.GhostButton(
              size: shadcn.ButtonSize.small,
              onPressed: () => setState(() {
                if (expanded) {
                  _expanded.remove(key);
                } else {
                  _expanded.add(key);
                }
              }),
              child: Text((expanded ? '收起指纹' : '展开指纹').tr),
            ),
            shadcn.SelectableText(
              !expanded && key.fingerprint.length > 26
                  ? '${key.fingerprint.substring(0, 26)}…'
                  : key.fingerprint,
            ),
          ],
        ),
      ),
    );
  }
}
