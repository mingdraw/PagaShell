import 'dart:async';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:path/path.dart' as p;
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/gateways/gateway_controller.dart';
import '../../application/hosts/host_controller.dart';
import '../../application/session/session.dart';
import '../../application/settings/settings_controller.dart';
import '../../domain/entities/host.dart';
import '../../domain/entities/host_label_catalog.dart';
import '../../domain/entities/proxy_config.dart';
import '../../domain/entities/rdp_drive_mapping.dart';
import '../../domain/gateways/gateway_chain.dart';
import '../../domain/ssh/ssh_endpoint.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../../domain/vault/secret_store.dart';
import '../components/app_dialog.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_radio_card_field.dart';
import '../components/app_select_field.dart';
import '../components/app_text_form_field.dart';
import '../components/copy_name.dart';
import '../gateways/gateway_select_field.dart';
import '../identities/identity_select_field.dart';
import '../navigation/app_navigation.dart';
import '../navigation/app_notice.dart';
import '../shell/connect_flow.dart';
import '../ssh/private_key_fields.dart';
import '../ssh/ssh_agent_key_field.dart';
import '../theme/app_theme.dart';
import 'host_color_swatch_picker.dart';
import 'host_tag_combobox.dart';

/// 打开新建/编辑服务对话框。[host] 为 null 时表示新建，[initialFolderId]
/// 用于在某个文件夹下新建服务时指定归属（对话框内不提供文件夹选择，
/// 归属由入口上下文决定：根组/文件夹右键「在此新建服务」）。
/// [copyFrom] 预填来源内容，自有密码或私钥使用独立的密文记录。
Future<void> showHostEditDialog(
  BuildContext context, {
  Host? host,
  Host? copyFrom,
  String? initialFolderId,
  bool gateway = false,
  Future<void> Function(Host)? onConnect,
}) async {
  final hostToConnect = await AppNavigation.dialog<Host>(
    HostEditDialog(
      host: host,
      copyFrom: copyFrom,
      initialFolderId: initialFolderId,
      gateway: gateway,
      allowConnectOnEdit: onConnect != null,
    ),
  );
  if (hostToConnect != null && context.mounted) {
    await (onConnect?.call(hostToConnect) ??
        connectToHost(context, hostToConnect));
  }
}

Future<void> showSessionHostEditDialog(
  BuildContext context,
  Session session, {
  bool retryOnSave = false,
}) async {
  final controller = savedHostControllerForSession(session);
  if (controller == null) return;
  final gateway = session.kind.usesGatewayEndpoint;
  try {
    final host = await controller.findSaved(session.host.id);
    if (!context.mounted) return;
    if (host == null) {
      AppNotice.error(gateway ? '所选网关已不存在' : '所选服务已不存在');
      return;
    }
    await showHostEditDialog(
      context,
      host: host,
      gateway: gateway,
      onConnect: retryOnSave
          ? (_) => retryFailedSession(context, session)
          : null,
    );
  } on Object {
    if (context.mounted) AppNotice.error('无法读取连接配置，请重试');
  }
}

/// 确认删除服务或网关及其已保存的凭据/配置。
Future<void> confirmDeleteHost(
  BuildContext context,
  Host host, {
  bool gateway = false,
}) async {
  final ok = await AppNavigation.dialog<bool>(
    AppDialog(
      title: Text(
        (gateway ? '删除网关「@name」？' : '删除服务「@name」？').trParams({
          'name': host.name,
        }),
      ),
      content: Text(
        gateway
            ? '将删除此网关及其端口转发、动态代理配置与保存的凭据，此操作无法撤销。'.tr
            : '将删除此服务（@address）及其保存的密码，此操作无法撤销。'.trParams({
                'address': host.address,
              }),
      ),
      actions: [
        shadcn.OutlineButton(
          onPressed: () => AppNavigation.closeDialog(result: false),
          child: Text('取消'.tr),
        ),
        shadcn.DestructiveButton(
          key: const ValueKey('host-confirm-delete'),
          onPressed: () => AppNavigation.closeDialog(result: true),
          child: Text('删除'.tr),
        ),
      ],
    ),
  );
  if (ok != true) return;
  try {
    final controller = gateway
        ? Get.find<GatewayController>()
        : Get.find<HostController>();
    await controller.remove(host.id);
  } on SecretStoreException catch (e) {
    if (context.mounted) AppNotice.error(e.message);
  } on SshEngineException catch (e) {
    if (context.mounted) AppNotice.error(e.message.tr);
  } on StateError catch (e) {
    if (context.mounted) AppNotice.error(e.message.toString().tr);
  }
}

enum _AuthMode {
  password,
  privateKey(SshServiceAuth.privateKey),
  agent(SshServiceAuth.agent),
  identity;

  const _AuthMode([this.sshAuth]);

  final SshServiceAuth? sshAuth;
}

class HostEditDialog extends StatefulWidget {
  const HostEditDialog({
    super.key,
    this.host,
    this.copyFrom,
    this.initialFolderId,
    this.gateway = false,
    this.allowConnectOnEdit = false,
    this.pickRdpDriveFolder = getDirectoryPath,
  }) : assert(host == null || copyFrom == null);

  final Host? host;
  final Host? copyFrom;
  final String? initialFolderId;
  final bool gateway;
  final bool allowConnectOnEdit;
  final Future<String?> Function() pickRdpDriveFolder;

  @override
  State<HostEditDialog> createState() => _HostEditDialogState();
}

class _HostEditDialogState extends State<HostEditDialog> {
  static final _clientIdPattern = RegExp(r'^[a-zA-Z0-9_-]{1,64}$');
  static final _fingerprintPattern = RegExp(r'^[a-fA-F0-9]{64}$');

  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _name;
  late final TextEditingController _hostname;
  late final TextEditingController _port;
  late final TextEditingController _moshUdpPorts;
  late final TextEditingController _username;
  late final TextEditingController _password;
  final _privateKey = TextEditingController();
  final _passphrase = TextEditingController();
  final _agentFingerprint = TextEditingController();
  late final TextEditingController _note;
  late final shadcn.ChipEditingController<String> _tags;
  int? _colorValue;
  late final TextEditingController _rdpDomain;
  final _rdpDriveMappings = <RdpDriveMapping>[];
  bool _pickingRdpDrive = false;
  late final TextEditingController _pageClientId;
  late final TextEditingController _pageFingerprint;
  late GatewayType _gatewayType;
  bool get _isPage => widget.gateway && _gatewayType == GatewayType.page;
  bool get _canKeepSecret =>
      _hasSavedPassword && widget.host?.gatewayType == _gatewayType;
  late ServiceType _serviceType;
  bool get _isRdp => !widget.gateway && _serviceType == ServiceType.rdp;
  bool get _isVnc => !widget.gateway && _serviceType == ServiceType.vnc;
  bool _moshEnabled = false;
  Worker? _moshWorker;
  bool get _offersMosh => _offersSshKeyAuth && _controller.moshAllowed;
  bool get _isMosh => _offersMosh && _moshEnabled;
  bool get _terminalLogin => _serviceType.usesTerminalLogin;
  bool get _offersSshKeyAuth =>
      !widget.gateway && _serviceType == ServiceType.ssh;
  bool get _supportsGateway => !_terminalLogin && !_isMosh && !_isPage;
  bool get _canKeepServiceSecret =>
      _hasSavedPassword && widget.host?.serviceType == _serviceType;
  late _AuthMode _mode;
  String? _identityId;
  late final String? _folderId;
  String? _gatewayId;
  bool _advancedExpanded = false;
  HostController get _controller => widget.gateway
      ? Get.find<GatewayController>()
      : Get.find<HostController>();
  bool _obscure = true;
  bool _saving = false;
  bool _loadingCopy = false;
  bool _copyReady = true;
  String? _error;
  bool _passwordOperationFailed = false;
  late final String _hostId =
      widget.host?.id ??
      '${widget.gateway ? 'gateway' : 'host'}-${DateTime.now().microsecondsSinceEpoch}';

  /// 编辑时该服务是否已有保存的自有密码（异步探测，仅影响提示文案）。
  bool _hasSavedPassword = false;

  bool get _isEdit => widget.host != null;

  @override
  void initState() {
    super.initState();
    if (!widget.gateway && Get.isRegistered<SettingsController>()) {
      _moshWorker = ever(Get.find<SettingsController>().experimentalMosh, (_) {
        if (mounted && _offersSshKeyAuth) setState(() {});
      });
    }
    final h = widget.host ?? widget.copyFrom;
    _gatewayType = h?.gatewayType ?? GatewayType.ssh;
    _pageClientId = TextEditingController(text: h?.pageClientId ?? '');
    _pageFingerprint = TextEditingController(
      text: h?.pageServerFingerprint ?? '',
    );
    _serviceType = widget.gateway
        ? ServiceType.ssh
        : h?.serviceType ?? ServiceType.ssh;
    _rdpDomain = TextEditingController(text: h?.rdpDomain ?? '');
    if (widget.host case final host? when _isRdp) {
      _rdpDriveMappings.addAll(host.rdpDriveMappings);
    }
    _name = TextEditingController(
      text: widget.copyFrom == null
          ? h?.name ?? ''
          : copyName(
              h!.name,
              isTaken: (name) =>
                  _controller.isNameTaken(name, folderId: h.folderId),
            ),
    );
    _hostname = TextEditingController(text: h?.hostname ?? '');
    _port = TextEditingController(text: '${h?.port ?? 22}');
    _moshEnabled = h?.moshEnabled ?? false;
    _moshUdpPorts = TextEditingController(text: h?.moshUdpPorts);
    _username = TextEditingController(
      text: h?.username ?? _serviceType.defaultUsername,
    );
    _password = TextEditingController();
    _note = TextEditingController(text: h?.note ?? '');
    _tags = shadcn.ChipEditingController<String>()
      ..chips = (h?.tags ?? const <String>[])
          .map((tag) => tag.trim())
          .where((tag) => tag.isNotEmpty)
          .toSet()
          .toList(growable: false);
    _colorValue = h?.colorValue;
    _identityId = h?.identityId;
    _folderId = h?.folderId ?? widget.initialFolderId;
    _gatewayId = _isPage ? null : h?.gatewayId;
    _mode = h?.identityId != null
        ? _AuthMode.identity
        : switch (_offersSshKeyAuth ? h?.sshAuth : null) {
            SshServiceAuth.privateKey => _AuthMode.privateKey,
            SshServiceAuth.agent => _AuthMode.agent,
            null => _AuthMode.password,
          };
    if (_terminalLogin) return;
    if (_mode == _AuthMode.agent) {
      _agentFingerprint.text = h?.sshAgentFingerprint ?? '';
    } else if (widget.copyFrom != null && _mode != _AuthMode.identity) {
      unawaited(_loadCopySecrets());
    } else if (_isEdit && (_isPage || _mode == _AuthMode.password)) {
      _controller
          .passwordOf(h!.id)
          .then((p) {
            if (mounted && p != null) setState(() => _hasSavedPassword = true);
          })
          .catchError((Object _) {
            if (mounted) setState(() => _error = '无法读取系统钥匙串，请解锁后重试');
          });
    }
  }

  Future<void> _loadCopySecrets() async {
    setState(() {
      _loadingCopy = true;
      _copyReady = false;
      _error = null;
    });
    try {
      final credentials = await _controller.credentialsOf(widget.copyFrom!);
      if (!mounted) return;
      setState(() {
        _password.text = credentials?.password ?? '';
        _privateKey.text = credentials?.privateKey ?? '';
        _passphrase.text = credentials?.passphrase ?? '';
        _copyReady = true;
      });
    } on Object {
      if (mounted) {
        setState(() => _error = '无法读取系统钥匙串，请解锁后重试');
      }
    } finally {
      if (mounted) setState(() => _loadingCopy = false);
    }
  }

  @override
  void dispose() {
    _moshWorker?.dispose();
    _name.dispose();
    _hostname.dispose();
    _port.dispose();
    _moshUdpPorts.dispose();
    _username.dispose();
    _password.dispose();
    _privateKey.dispose();
    _passphrase.dispose();
    _agentFingerprint.dispose();
    _note.dispose();
    _tags.dispose();
    _rdpDomain.dispose();
    _pageClientId.dispose();
    _pageFingerprint.dispose();
    super.dispose();
  }

  Future<void> _save({bool connect = false}) async {
    if (_saving || !_copyReady || _pickingRdpDrive) return;
    setState(() {
      _saving = true;
      _error = null;
      _passwordOperationFailed = false;
    });
    final controller = _controller;
    final id = _hostId;
    try {
      final latest = _isEdit ? await controller.findSaved(id) : widget.copyFrom;
      if (!mounted) return;
      if (_isEdit && latest == null) {
        throw StateError(widget.gateway ? '所选网关已不存在' : '所选服务已不存在');
      }
      _applyTypedAddress();
      // A collapsed section has no mounted form fields to validate.
      if (_isMosh &&
          !_advancedExpanded &&
          _validMoshPorts(_moshUdpPorts.text) != null) {
        setState(() => _advancedExpanded = true);
        throw StateError('请输入 1–65535 的端口或递增范围，如 60000:61000');
      }
      if (_gatewayId case final gatewayId? when _supportsGateway) {
        final gateways = Get.isRegistered<GatewayController>()
            ? await Get.find<GatewayController>().loadChainNodes(gatewayId)
            : const <String, Host>{};
        if (!mounted) return;
        if (describeGatewayChainById(gatewayId, gateways).error
            case final message?) {
          if (!widget.gateway) setState(() => _advancedExpanded = true);
          throw StateError(message);
        }
      }
      if (!_formKey.currentState!.validate()) return;
      final name = _name.text.trim();
      final username = _serviceType == ServiceType.telnet
          ? ''
          : _username.text.trim();
      final password = _terminalLogin ? '' : _password.text;
      if (_terminalLogin &&
          !_serviceType.validTerminalLogin(_hostname.text.trim(), username)) {
        throw StateError('终端连接参数无效');
      }
      final mode = _mode;
      final fingerprint = _agentFingerprint.text.trim();
      final host = Host(
        id: id,
        name: name.isEmpty ? _hostname.text.trim() : name,
        hostname: _hostname.text.trim(),
        port: int.parse(_port.text.trim()),
        moshEnabled: _isMosh,
        moshUdpPorts: _isMosh && _moshUdpPorts.text.trim().isNotEmpty
            ? _moshUdpPorts.text.trim()
            : null,
        username: _isVnc
            ? username
            : username.isEmpty
            ? _serviceType.defaultUsername
            : username,
        note: _note.text.trim(),
        tags: widget.gateway ? latest?.tags ?? const [] : _confirmedTags,
        folderId: _folderId,
        identityId: !_isPage && !_terminalLogin && mode == _AuthMode.identity
            ? _identityId
            : null,
        sshAuth: _offersSshKeyAuth ? mode.sshAuth : null,
        sshAgentFingerprint:
            _offersSshKeyAuth &&
                mode == _AuthMode.agent &&
                fingerprint.isNotEmpty
            ? fingerprint
            : null,
        gatewayId: _supportsGateway ? _gatewayId : null,
        gatewayType: _gatewayType,
        serviceType: _serviceType,
        rdpDomain: _isRdp ? _rdpDomain.text.trim() : '',
        rdpDriveMappings: _isRdp
            ? List.unmodifiable(_rdpDriveMappings)
            : const [],
        pageClientId: _isPage ? _pageClientId.text.trim() : '',
        pageServerFingerprint: _isPage ? _pageFingerprint.text.trim() : '',
        colorValue: _colorValue,
        sortOrder: widget.host?.sortOrder ?? 0,
        proxyConfig: latest?.proxyConfig ?? const ProxyConfig(),
      );
      final previous = _isEdit ? latest : null;
      if (_terminalLogin || host.sshAuth != null || previous?.sshAuth != null) {
        await controller.saveWithServiceAuth(
          host,
          previous: previous,
          privateKey: _privateKey.text,
          passphrase: _passphrase.text,
          password: password,
        );
      } else {
        await controller.save(host);
        if (mounted) _passwordOperationFailed = true;
        if (_isPage || mode == _AuthMode.password) {
          // 留空：编辑时保持已存密码不变；新建时不保存（连接时询问）。
          if (password.isNotEmpty) {
            await controller.savePassword(id, password);
          } else if (widget.host != null &&
              (widget.gateway
                  ? widget.host!.gatewayType != _gatewayType
                  : widget.host!.serviceType != _serviceType)) {
            await controller.clearPassword(id);
          }
        } else {
          await controller.clearPassword(id);
        }
      }
      if (!widget.gateway &&
          host.tags.isNotEmpty &&
          Get.isRegistered<SettingsController>()) {
        await Get.find<SettingsController>()
            .ensureHostTagsRegistered(host.tags)
            .catchError((Object _) {});
      }
      if (mounted) {
        AppNavigation.closeDialog<Host>(result: connect ? host : null);
      }
    } on SecretStoreException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } on SshEngineException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } on StateError catch (e) {
      if (mounted) setState(() => _error = e.message.toString());
    } on Object {
      if (mounted) setState(() => _error = '保存失败，请重试');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  // 按界面顺序读取 Chip，跳过仍在编辑的文字。
  List<String> get _confirmedTags => _tags
      .getSelectionSpans(
        TextSelection(baseOffset: 0, extentOffset: _tags.text.length),
      )
      .whereType<shadcn.ChipSpan<String>>()
      .map((span) => span.value)
      .toList(growable: false);

  String? _required(String? v) =>
      (v == null || v.trim().isEmpty) ? '必填'.tr : null;

  /// 同级（同文件夹）下服务名唯一；名称留空时以服务地址为实际名称参与校验。
  String? _validName(String? v) {
    final name = (v ?? '').trim();
    final effective = name.isEmpty ? _hostname.text.trim() : name;
    if (effective.isEmpty) return null; // 地址为空由「服务地址」字段报必填。
    final taken = _controller.isNameTaken(
      effective,
      folderId: _folderId,
      excludeId: _hostId,
    );
    return taken ? (widget.gateway ? '同级下已存在同名网关' : '同级下已存在同名服务').tr : null;
  }

  String? _validPort(String? v) {
    final port = int.tryParse(v?.trim() ?? '');
    if (port == null || port < 1 || port > 65535) return '1-65535';
    return null;
  }

  String? _validMoshPorts(String? value) {
    final ports = value?.trim() ?? '';
    return ports.isEmpty || validMoshUdpPorts(ports)
        ? null
        : '请输入 1–65535 的端口或递增范围，如 60000:61000'.tr;
  }

  SshEndpoint? _splitAddress(String text) {
    if (_isPage || _serviceType != ServiceType.ssh) return null;
    final endpoint = parseSshEndpoint(text);
    if (endpoint == null) return null;
    if (endpoint.port case final port?) _port.text = '$port';
    if (endpoint.username case final username?) _username.text = username;
    return endpoint;
  }

  void _applyTypedAddress() {
    if (_terminalLogin) {
      final text = _hostname.text.trim();
      if (text.startsWith('[') && text.endsWith(']') && text.contains(':')) {
        _hostname.text = text.substring(1, text.length - 1);
      }
      return;
    }
    if (_splitAddress(_hostname.text) case final endpoint?) {
      _hostname.text = endpoint.hostname;
    }
  }

  String? _validAddress(String? value) {
    final requiredError = _required(value);
    if (requiredError != null) return requiredError;
    final address = value!.trim();
    if (!_isPage &&
        _serviceType == ServiceType.ssh &&
        RegExp(r'[\s@:\[\]]').hasMatch(address) &&
        !isSshIpv6Literal(address) &&
        parseSshEndpoint(address) == null) {
      return '请输入主机地址或有效的 SSH 连接地址'.tr;
    }
    return null;
  }

  TextEditingValue _formatAddressPaste(
    TextEditingValue previous,
    TextEditingValue next,
  ) {
    if (!next.composing.isCollapsed) return next;
    final replaced = previous.selection.isValid
        ? previous.selection.end - previous.selection.start
        : 0;
    if (next.text.length - previous.text.length + replaced <= 1) return next;
    final endpoint = _splitAddress(next.text);
    if (endpoint == null) return next;
    return TextEditingValue(
      text: endpoint.hostname,
      selection: TextSelection.collapsed(offset: endpoint.hostname.length),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    return PopScope<Host>(
      canPop: !_saving,
      child: AppDialog(
        scrollable: true,
        title: Text(
          (widget.gateway
                  ? (_isEdit ? '编辑网关' : '新建网关')
                  : (_isEdit ? '编辑服务' : '新建服务'))
              .tr,
        ),
        content: SizedBox(
          width: 420,
          child: Form(
            key: _formKey,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                AppTextFormField(
                  controller: _name,
                  autofocus: true,
                  decoration: AppInputDecoration(
                    labelText: '名称'.tr,
                    hintText: (widget.gateway ? '留空则使用网关地址' : '留空则使用服务地址').tr,
                  ),
                  validator: _validName,
                ),
                const SizedBox(height: 12),
                if (widget.gateway)
                  AppRadioCardField<GatewayType>(
                    key: const ValueKey('gateway-type'),
                    initialValue: _gatewayType,
                    label: '网关类型'.tr,
                    items: const [
                      AppRadioCardOption(
                        value: GatewayType.ssh,
                        icon: AppIcons.terminal,
                        child: Text('SSH'),
                      ),
                      AppRadioCardOption(
                        value: GatewayType.page,
                        icon: AppIcons.network,
                        child: Text('Page'),
                      ),
                    ],
                    onChanged: _saving
                        ? null
                        : (type) {
                            if (type == _gatewayType) return;
                            setState(() {
                              if (_port.text == (_isPage ? '7443' : '22')) {
                                _port.text = type == GatewayType.page
                                    ? '7443'
                                    : '22';
                              }
                              _gatewayType = type;
                              if (type == GatewayType.page) {
                                _gatewayId = null;
                              }
                              _password.clear();
                              _mode = _AuthMode.password;
                            });
                          },
                  )
                else
                  AppRadioCardField<ServiceType>(
                    key: const ValueKey('service-type'),
                    initialValue: _serviceType,
                    label: '服务类型'.tr,
                    compact: true,
                    items: [
                      for (final type in ServiceType.values)
                        AppRadioCardOption(
                          value: type,
                          icon: AppIcons.forServiceType(type),
                          child: Text(type.label),
                        ),
                    ],
                    onChanged: _saving
                        ? null
                        : (type) {
                            if (type == _serviceType) return;
                            setState(() {
                              final oldDefault = '${_serviceType.defaultPort}';
                              if (_port.text == oldDefault) {
                                _port.text = '${type.defaultPort}';
                              }
                              if (_username.text.trim().isEmpty ||
                                  _username.text ==
                                      _serviceType.defaultUsername) {
                                _username.text = type.defaultUsername;
                              }
                              _serviceType = type;
                              _moshEnabled = false;
                              _identityId = null;
                              if (_terminalLogin) {
                                _gatewayId = null;
                                _mode = _AuthMode.password;
                              }
                              if (type != ServiceType.ssh &&
                                  _mode.sshAuth != null) {
                                _mode = _AuthMode.password;
                              }
                              _password.clear();
                              _privateKey.clear();
                              _passphrase.clear();
                              _agentFingerprint.clear();
                            });
                          },
                  ),
                const SizedBox(height: 12),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      flex: 3,
                      child: AppTextFormField(
                        key: const ValueKey('host-address'),
                        controller: _hostname,
                        smartPunctuation: false,
                        inputFormatters: [
                          TextInputFormatter.withFunction(_formatAddressPaste),
                        ],
                        onFieldSubmitted: (_) => _applyTypedAddress(),
                        decoration: AppInputDecoration(
                          labelText:
                              (_isPage
                                      ? '中转 Server 地址'
                                      : (widget.gateway ? '网关地址' : '服务地址'))
                                  .tr,
                        ),
                        validator: _validAddress,
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: AppTextFormField(
                        controller: _port,
                        decoration: AppInputDecoration(
                          labelText: (_isMosh ? 'SSH 端口' : '端口').tr,
                        ),
                        validator: _validPort,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                if (_terminalLogin) ...[
                  Text(
                    'Telnet 不加密传输内容，包括登录密码。请仅在可信网络中使用。'.tr,
                    style: TextStyle(fontSize: 12, color: colors.destructive),
                  ),
                ] else ...[
                  if (_isPage) ...[
                    AppTextFormField(
                      key: const ValueKey('page-client-id'),
                      controller: _pageClientId,
                      smartPunctuation: false,
                      decoration: AppInputDecoration(labelText: 'Client ID'.tr),
                      validator: (v) =>
                          _clientIdPattern.hasMatch(v?.trim() ?? '')
                          ? null
                          : 'Client ID 使用 1-64 位字母、数字、下划线或短横线'.tr,
                    ),
                    const SizedBox(height: 12),
                    AppTextFormField(
                      key: const ValueKey('page-fingerprint'),
                      controller: _pageFingerprint,
                      smartPunctuation: false,
                      decoration: AppInputDecoration(
                        labelText: 'Server 证书 SHA-256 指纹（可选）'.tr,
                        helperText: '留空使用无证书 TCP；填写指纹使用 TLS'.tr,
                      ),
                      validator: (v) {
                        final value = v?.trim() ?? '';
                        if (value.isEmpty) return null;
                        return _fingerprintPattern.hasMatch(
                              value
                                  .replaceFirst('SHA256:', '')
                                  .replaceAll(':', ''),
                            )
                            ? null
                            : '请输入 Server 提供的 SHA-256 证书指纹'.tr;
                      },
                    ),
                    const SizedBox(height: 12),
                  ] else
                    AppSelectField<_AuthMode>(
                      key: ValueKey('host-auth-$_serviceType-$_mode'),
                      initialValue: _mode,
                      label: '认证方式'.tr,
                      items: [
                        AppSelectOption(
                          value: _AuthMode.password,
                          child: Text('账号密码'.tr),
                        ),
                        if (_offersSshKeyAuth) ...[
                          AppSelectOption(
                            value: _AuthMode.privateKey,
                            child: Text('私钥'.tr),
                          ),
                          const AppSelectOption(
                            value: _AuthMode.agent,
                            child: Text('SSH Agent'),
                          ),
                        ],
                        AppSelectOption(
                          value: _AuthMode.identity,
                          child: Text('已有凭证'.tr),
                        ),
                      ],
                      onChanged: _saving || _loadingCopy
                          ? null
                          : (mode) {
                              if (mode != null) setState(() => _mode = mode);
                            },
                    ),
                  const SizedBox(height: 12),
                  if (_isPage || _mode != _AuthMode.identity) ...[
                    if (!_isPage) ...[
                      AppTextFormField(
                        key: const ValueKey('host-username'),
                        controller: _username,
                        decoration: AppInputDecoration(
                          labelText: (_isVnc ? '用户名（可选）' : '用户名').tr,
                          hintText: _isVnc
                              ? 'macOS 屏幕共享填写系统用户名；标准 VNC 留空'.tr
                              : null,
                        ),
                        validator: _isVnc ? null : _required,
                      ),
                      const SizedBox(height: 12),
                    ],
                    if (_mode == _AuthMode.privateKey)
                      PrivateKeyFields(
                        privateKey: _privateKey,
                        passphrase: _passphrase,
                        enabled: !_saving && !_loadingCopy,
                        preserveExisting:
                            widget.host?.sshAuth == SshServiceAuth.privateKey,
                        allowExport: false,
                      )
                    else if (_mode == _AuthMode.agent)
                      SshAgentKeyField(
                        controller: _agentFingerprint,
                        enabled: !_saving && !_loadingCopy,
                      )
                    else
                      AppTextFormField(
                        key: const ValueKey('host-password'),
                        controller: _password,
                        enabled: !_loadingCopy,
                        obscureText: _obscure,
                        decoration: AppInputDecoration(
                          labelText: (_isPage ? '访问令牌' : '密码').tr,
                          hintText:
                              (widget.gateway
                                  ? _canKeepSecret
                                  : _canKeepServiceSecret)
                              ? '已保存；留空保持不变'.tr
                              : (_isPage
                                    ? '与 Server 的 access_token 对应'.tr
                                    : '留空则连接时询问'.tr),
                          suffixIcon: AppIconButton(
                            density: shadcn.ButtonDensity.compact,
                            icon: AppIcon(
                              _obscure ? AppIcons.eyeOff : AppIcons.eye,
                              size: AppTheme.inputIconSize,
                            ),
                            onPressed: () =>
                                setState(() => _obscure = !_obscure),
                          ),
                        ),
                        validator: !_isPage
                            ? null
                            : (v) {
                                if ((v ?? '').isEmpty && _canKeepSecret) {
                                  return null;
                                }
                                return (v ?? '').isEmpty ? '必填'.tr : null;
                              },
                      ),
                  ] else
                    IdentitySelectField(
                      value: _identityId,
                      serviceType: widget.gateway
                          ? ServiceType.ssh
                          : _serviceType,
                      onChanged: _saving
                          ? null
                          : (v) => setState(() => _identityId = v),
                    ),
                ],
                const SizedBox(height: 12),
                if (widget.gateway) ...[
                  _noteField(),
                  const SizedBox(height: 12),
                  if (_isPage)
                    Align(
                      key: const ValueKey('page-gateway-first-hop-hint'),
                      alignment: Alignment.centerLeft,
                      child: Text(
                        'Page 网关仅可作为首跳使用，不支持配置上级网关'.tr,
                        style: TextStyle(
                          fontSize: 12,
                          color: colors.mutedForeground,
                        ),
                      ),
                    )
                  else
                    _parentGatewayField(),
                ] else ...[
                  shadcn.GhostButton(
                    key: const ValueKey('host-advanced-toggle'),
                    onPressed: () =>
                        setState(() => _advancedExpanded = !_advancedExpanded),
                    leading: AppIcon(
                      _advancedExpanded
                          ? AppIcons.chevronDown
                          : AppIcons.chevronRight,
                      size: 16,
                    ),
                    child: Text('高级选项'.tr),
                  ),
                  if (_advancedExpanded) ...[
                    if (_offersMosh) ...[
                      _moshOptions(),
                      const SizedBox(height: 12),
                    ],
                    if (_isRdp) ...[
                      AppTextFormField(
                        key: const ValueKey('rdp-domain'),
                        controller: _rdpDomain,
                        smartPunctuation: false,
                        decoration: AppInputDecoration(
                          labelText: 'Windows 域（可选）'.tr,
                        ),
                      ),
                      const SizedBox(height: 12),
                      _rdpDriveField(),
                      const SizedBox(height: 12),
                    ],
                    _tagsField(),
                    const SizedBox(height: 12),
                    _colorField(),
                    const SizedBox(height: 12),
                    _noteField(),
                    if (_supportsGateway) ...[
                      const SizedBox(height: 12),
                      _gatewayField(),
                    ],
                  ],
                ],
                const SizedBox(height: 8),
                if (_error != null)
                  Text(
                    _passwordOperationFailed
                        ? (widget.gateway
                                  ? '@error。网关信息已保存，密码操作未完成'
                                  : '@error。服务信息已保存，密码操作未完成')
                              .trParams({'error': _error!.tr})
                        : _error!.tr,
                    style: TextStyle(color: colors.destructive),
                  ),
                if (!_copyReady && !_loadingCopy)
                  shadcn.OutlineButton(
                    onPressed: _loadCopySecrets,
                    child: Text('重试'.tr),
                  ),
                if (widget.gateway)
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      _isPage
                          ? 'Page 通过 PagaGateway Server 中转至内网 Client；令牌加密保存在本机'
                                .tr
                          : _mode == _AuthMode.password
                          ? '密码加密保存在本机，仅用于本网关'.tr
                          : '使用所选凭证的用户名与密码或私钥登录，凭证可在多个服务复用'.tr,
                      style: TextStyle(
                        fontSize: 12,
                        color: colors.mutedForeground,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
        actions: [
          shadcn.OutlineButton(
            onPressed: _saving ? null : () => AppNavigation.closeDialog<void>(),
            child: Text('取消'.tr),
          ),
          if (!widget.gateway && (!_isEdit || widget.allowConnectOnEdit))
            shadcn.OutlineButton(
              key: const ValueKey('host-save-connect'),
              onPressed: _saving || !_copyReady || _pickingRdpDrive
                  ? null
                  : () => _save(connect: true),
              child: Text('保存并连接'.tr),
            ),
          shadcn.PrimaryButton(
            onPressed: _saving || !_copyReady || _pickingRdpDrive
                ? null
                : _save,
            child: Text(
              _loadingCopy ? '读取中…'.tr : (_saving ? '保存中…'.tr : '保存'.tr),
            ),
          ),
        ],
      ),
    );
  }

  Widget _noteField() => AppTextFormField(
    key: const ValueKey('host-note'),
    controller: _note,
    decoration: AppInputDecoration(labelText: '备注'.tr),
  );

  Widget _moshOptions() {
    final colors = shadcn.Theme.of(context).colorScheme;
    final label = '启用 Mosh'.tr;
    final hint = TextStyle(fontSize: 12, color: colors.mutedForeground);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Expanded(
              child: Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(label),
                  shadcn.OutlineBadge(
                    child: Text('实验性'.tr, style: const TextStyle(fontSize: 11)),
                  ),
                ],
              ),
            ),
            Semantics(
              label: label,
              child: shadcn.Switch(
                key: const ValueKey('host-mosh-enabled'),
                value: _isMosh,
                onChanged: _saving || _gatewayId != null
                    ? null
                    : (enabled) => setState(() {
                        _moshEnabled = enabled;
                        _error = null;
                      }),
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          (_gatewayId != null
                  ? 'Mosh 仅支持直连，请先取消网关。'
                  : _isMosh
                  ? '支持 IPv4 和 IPv6 直连。远端需安装 mosh-server 并开放 UDP 端口。'
                  : '切换网络或短暂断网后自动恢复终端会话。')
              .tr,
          style: hint,
        ),
        if (_isMosh) ...[
          Text(SshEngineException.moshChannelsMessage.tr, style: hint),
          const SizedBox(height: 10),
          AppTextFormField(
            key: const ValueKey('mosh-udp-ports'),
            controller: _moshUdpPorts,
            smartPunctuation: false,
            decoration: AppInputDecoration(
              labelText: 'UDP 端口（可选）'.tr,
              hintText: '自动分配，或填写 60001、60000:61000'.tr,
            ),
            validator: _validMoshPorts,
          ),
        ],
      ],
    );
  }

  Widget _tagsField() {
    final label = '标签'.tr;
    final hasSettings = Get.isRegistered<SettingsController>();
    final hasHosts = Get.isRegistered<HostController>();

    Widget buildCombobox(HostLabelCatalog catalog) {
      final hosts = hasHosts ? Get.find<HostController>() : null;
      final availableTags = hosts == null
          ? [for (final entry in catalog.tags) entry.name]
          : hosts.knownTags(catalog);
      final counts = hosts?.tagUsageCounts() ?? const <String, int>{};
      return HostTagCombobox(
        inputKey: const ValueKey('host-tags'),
        label: label,
        controller: _tags,
        enabled: !_saving,
        availableTags: availableTags,
        tagCounts: counts,
        colorOfTag: catalog.tagColorOf,
      );
    }

    if (!hasSettings) {
      return buildCombobox(const HostLabelCatalog.empty());
    }
    return Obx(
      () =>
          buildCombobox(Get.find<SettingsController>().hostLabelCatalog.value),
    );
  }

  Future<void> _pickRdpDriveFolder({RdpDriveMapping? replacing}) async {
    setState(() => _pickingRdpDrive = true);
    try {
      final path = await widget.pickRdpDriveFolder();
      if (!mounted || !_isRdp || path == null || path.isEmpty) return;
      if (replacing != null && p.equals(replacing.localPath, path)) return;
      final otherMappings = _rdpDriveMappings.where(
        (mapping) => !identical(mapping, replacing),
      );
      if (otherMappings.any((mapping) => p.equals(mapping.localPath, path))) {
        AppNotice.error('该文件夹已添加到磁盘映射');
        return;
      }
      final mapping = RdpDriveMapping.forFolder(path, otherMappings);
      setState(() {
        if (replacing == null) {
          _rdpDriveMappings.add(mapping);
        } else {
          _rdpDriveMappings[_rdpDriveMappings.indexOf(replacing)] = mapping;
        }
      });
    } on Object {
      if (mounted) AppNotice.error('无法选择本地文件夹，请重试');
    } finally {
      if (mounted) setState(() => _pickingRdpDrive = false);
    }
  }

  Widget _rdpDriveField() {
    final disabled = _saving || _pickingRdpDrive;
    final atLimit = _rdpDriveMappings.length >= RdpDriveMapping.maxCount;
    final colors = shadcn.Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '磁盘映射'.tr,
          style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
        ),
        const SizedBox(height: 6),
        for (final mapping in _rdpDriveMappings) ...[
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      mapping.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    Text(
                      mapping.localPath,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 12,
                        color: colors.mutedForeground,
                      ),
                    ),
                  ],
                ),
              ),
              AppIconButton.ghost(
                tooltip: '更换文件夹'.tr,
                semanticLabel: '更换文件夹'.tr,
                onPressed: disabled
                    ? null
                    : () => _pickRdpDriveFolder(replacing: mapping),
                icon: const AppIcon(AppIcons.folderOpen, size: 16),
              ),
              AppIconButton.ghost(
                key: ValueKey('rdp-drive-remove-${mapping.name}'),
                tooltip: '移除映射'.tr,
                semanticLabel: '移除映射'.tr,
                onPressed: disabled
                    ? null
                    : () => setState(() => _rdpDriveMappings.remove(mapping)),
                icon: const AppIcon(AppIcons.x, size: 16),
              ),
            ],
          ),
          const SizedBox(height: 6),
        ],
        Align(
          alignment: Alignment.centerLeft,
          child: shadcn.OutlineButton(
            key: const ValueKey('rdp-drive-pick'),
            onPressed: disabled || atLimit ? null : _pickRdpDriveFolder,
            leading: const AppIcon(AppIcons.folderOpen, size: 16),
            child: Text('添加文件夹'.tr),
          ),
        ),
        const SizedBox(height: 6),
        Text(
          atLimit
              ? '每个服务最多映射 @count 个文件夹'.trParams({
                  'count': '${RdpDriveMapping.maxCount}',
                })
              : '重新连接后，可在远程 Windows 的「此电脑」中读写所选文件夹。'.tr,
          style: TextStyle(fontSize: 12, color: colors.mutedForeground),
        ),
      ],
    );
  }

  Widget _colorField() {
    final hasSettings = Get.isRegistered<SettingsController>();
    Widget buildPicker(HostLabelCatalog catalog) => HostColorSwatchPicker(
      key: const ValueKey('host-color'),
      label: '色标'.tr,
      selectedColor: _colorValue,
      paletteColors: catalog.allColors,
      enabled: !_saving,
      allowCustomPicker: true,
      onSaveCustomColor: hasSettings
          ? (color) => Get.find<SettingsController>().addCustomHostColor(color)
          : null,
      onSelected: (value) => setState(() => _colorValue = value),
    );

    if (!hasSettings) return buildPicker(const HostLabelCatalog.empty());
    return Obx(
      () => buildPicker(Get.find<SettingsController>().hostLabelCatalog.value),
    );
  }

  Widget _parentGatewayField() {
    if (!Get.isRegistered<GatewayTreeController>() ||
        !Get.isRegistered<GatewayController>()) {
      return const SizedBox.shrink();
    }
    final colors = shadcn.Theme.of(context).colorScheme;
    return Obx(() {
      final gateways = Get.find<GatewayController>().hosts;
      final excluded = disallowedParentGatewayIds(
        editingGatewayId: widget.host?.id,
        allGateways: gateways,
      );
      final parentId = _gatewayId;
      final parentChain = parentId == null
          ? null
          : describeGatewayChain(parentId, gateways);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          GatewaySelectField(
            key: const ValueKey('gateway-parent-field'),
            label: '上级网关'.tr,
            value: parentId,
            excludedGatewayIds: excluded,
            onChanged: _saving ? null : (id) => setState(() => _gatewayId = id),
          ),
          if (parentChain?.error case final message?)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                message.tr,
                style: TextStyle(fontSize: 12, color: colors.destructive),
              ),
            )
          else if (parentChain case final chain?) ...[
            const SizedBox(height: 6),
            ListenableBuilder(
              listenable: Listenable.merge([_name, _hostname]),
              builder: (context, _) {
                final typedName = _name.text.trim();
                final typedHost = _hostname.text.trim();
                final currentName = typedName.isNotEmpty
                    ? typedName
                    : (typedHost.isNotEmpty ? typedHost : '当前网关'.tr);
                return Text(
                  '跳板链路：@chain'.trParams({
                    'chain': '${chain.label} → $currentName',
                  }),
                  key: const ValueKey('gateway-chain-preview'),
                  style: TextStyle(fontSize: 12, color: colors.mutedForeground),
                );
              },
            ),
          ],
        ],
      );
    });
  }

  Widget _gatewayField() {
    if (!Get.isRegistered<GatewayTreeController>()) {
      return Text('还没有网关，可在侧边栏「网关」组新建'.tr);
    }
    final colors = shadcn.Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        GatewaySelectField(
          value: _gatewayId,
          onChanged: _saving ? null : (id) => setState(() => _gatewayId = id),
        ),
        if (_gatewayId case final gatewayId?
            when Get.isRegistered<GatewayController>())
          Obx(() {
            final gateways = Get.find<GatewayController>().hosts;
            final selected = gateways.firstWhereOrNull(
              (gateway) => gateway.id == gatewayId,
            );
            if (selected == null || selected.gatewayId == null) {
              return const SizedBox.shrink();
            }
            final chain = describeGatewayChain(gatewayId, gateways);
            final error = chain.error;
            return Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                error?.tr ?? '跳板链路：@chain'.trParams({'chain': chain.label}),
                key: const ValueKey('host-gateway-chain-preview'),
                style: TextStyle(
                  fontSize: 12,
                  color: error == null
                      ? colors.mutedForeground
                      : colors.destructive,
                ),
              ),
            );
          }),
      ],
    );
  }
}
