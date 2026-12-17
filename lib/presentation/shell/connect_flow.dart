import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:shadcn_flutter/shadcn_flutter.dart' as shadcn;

import '../../application/forward/x11_forwarding_controller.dart';
import '../../application/gateways/gateway_controller.dart';
import '../../application/hosts/host_controller.dart';
import '../../application/identities/identity_controller.dart';
import '../../application/session/session.dart';
import '../../application/session/session_controller.dart';
import '../../application/session/session_layout.dart';
import '../../application/settings/settings_controller.dart';
import '../../domain/entities/host.dart';
import '../../domain/entities/identity.dart';
import '../../domain/gateways/gateway_chain.dart';
import '../../domain/ssh/host_key.dart';
import '../../domain/ssh/ssh_engine.dart';
import '../../domain/vault/secret_store.dart';
import '../components/app_dialog.dart';
import '../components/app_icon.dart';
import '../components/app_icon_button.dart';
import '../components/app_select_field.dart';
import '../components/app_text_form_field.dart';
import '../localization/app_translations.dart';
import '../navigation/app_navigation.dart';
import '../navigation/app_notice.dart';
import '../ssh/host_key_confirmation.dart';
import '../ssh/private_key_fields.dart';
import '../ssh/ssh_agent_key_field.dart';
import '../theme/app_theme.dart';

/// 统一的连接入口。
///
/// - 标签策略：默认每台服务一个标签。已有会话时聚焦已有标签；
///   [forceNew] 为 true（右键「新建会话」）时总是新开标签；
/// - 服务已绑定凭证：读取对应密码或私钥连接；
/// - 服务自有密码（编辑对话框「账号密码」方式保存）：同样直连；
/// - 都没有：选择已有凭证或即时提供密码/私钥，可保存为凭证复用。
Future<void> connectToHost(
  BuildContext context,
  Host host, {
  bool forceNew = false,
  bool temporary = false,
  SessionKind kind = SessionKind.terminal,
  String? forwardSessionId,
  ({String sessionId, SessionSplitEdge edge})? splitTarget,
}) => _runConnectionFlow(
  context,
  () => _connectToHost(
    context,
    host,
    forceNew: forceNew,
    temporary: temporary,
    kind: kind,
    forwardSessionId: forwardSessionId,
    splitTarget: splitTarget,
  ),
);

HostController? savedHostControllerForSession(
  Session session, {
  bool allowContainer = false,
}) {
  if (session.kind.isToolPage ||
      session.kind == SessionKind.localTerminal ||
      (!allowContainer && session.kind == SessionKind.containerTerminal) ||
      Get.find<SessionController>().isTemporarySession(session.id)) {
    return null;
  }
  if (session.kind.usesGatewayEndpoint) {
    return Get.isRegistered<GatewayController>()
        ? Get.find<GatewayController>()
        : null;
  }
  return Get.isRegistered<HostController>() ? Get.find<HostController>() : null;
}

Future<void> duplicateSessionConnection(
  BuildContext context,
  Session session,
) => _runConnectionFlow(context, () async {
  final controller = Get.find<SessionController>();
  if (await controller.duplicateSession(session.id) != null ||
      !context.mounted) {
    return;
  }
  final hosts = savedHostControllerForSession(session);
  final host = await hosts?.findSaved(session.host.id);
  if (!context.mounted) return;
  await connectToHost(
    context,
    host ?? session.host,
    forceNew: true,
    temporary: host == null,
  );
});

Future<void> retryFailedSession(BuildContext context, Session session) =>
    _runConnectionFlow(context, () async {
      final controller = Get.find<SessionController>();
      bool isCurrent() =>
          identical(controller.sessionById(session.id), session);
      if (!isCurrent() || !controller.canRetry(session.id)) return;
      final hosts = savedHostControllerForSession(session);
      final host = await hosts?.findSaved(session.host.id);
      if (!context.mounted || !isCurrent()) return;
      if (host == null) {
        await controller.retry(session.id);
        return;
      }
      if (session.kind == SessionKind.fileTransfer &&
          !host.supportsSshChannels) {
        throw SshEngineException.unsupportedChannels(host);
      }
      if (host.serviceType.usesTerminalLogin) {
        await controller.retryTerminalService(session.id, host);
        return;
      }
      final login = await _prepareHostConnection(context, host, hosts);
      if (login == null || !context.mounted || !isCurrent()) return;
      await controller.retryWithLogin(
        session.id,
        login.host,
        login.credentials,
        gateway: login.gateway,
      );
    });

Future<void> _runConnectionFlow(
  BuildContext context,
  Future<void> Function() action,
) async {
  try {
    await action();
  } on SecretStoreException catch (e) {
    if (context.mounted) {
      AppNotice.error(e.message);
    }
  } on SshEngineException catch (e) {
    if (context.mounted) {
      AppNotice.error(e.message);
    }
  } on Object {
    if (context.mounted) {
      AppNotice.error('无法准备连接，请重试'.tr);
    }
  }
}

Future<void> _connectToHost(
  BuildContext context,
  Host host, {
  required bool forceNew,
  required bool temporary,
  required SessionKind kind,
  String? forwardSessionId,
  ({String sessionId, SessionSplitEdge edge})? splitTarget,
}) async {
  final sessionController = Get.find<SessionController>();
  host = sessionController.connectionHost(host);
  if (host.moshEnabled && kind != SessionKind.terminal) {
    throw const SshEngineException(SshEngineException.moshChannelsMessage);
  }
  if (host.isDesktop) {
    if (kind == SessionKind.fileTransfer || kind == SessionKind.portForward) {
      throw SshEngineException.unsupportedChannels(host);
    }
    kind = SessionKind.remoteDesktop;
  }
  if (host.serviceType.usesTerminalLogin) {
    if (kind != SessionKind.terminal || splitTarget != null) return;
    if (!forceNew && sessionController.focusExisting(host.id)) return;
    if (await sessionController.openTerminalService(
          host,
          temporary: temporary,
        ) ==
        null) {
      throw const SshEngineException('无法准备连接，请重试');
    }
    if (!temporary) _recordRecentHost(host.id);
    return;
  }
  if (splitTarget != null &&
      (kind != SessionKind.terminal ||
          !sessionController.canSplitToHost(splitTarget.sessionId, host))) {
    return;
  }
  if (splitTarget != null &&
      sessionController.sessionById(splitTarget.sessionId)?.host.id ==
          host.id) {
    await sessionController.splitTerminal(
      splitTarget.sessionId,
      splitTarget.edge.axis,
      before: splitTarget.edge.before,
    );
    return;
  }

  if (kind.usesGatewayEndpoint) {
    if (forwardSessionId == null) return;
    final session = sessionController.sessionById(forwardSessionId);
    if (session == null ||
        session.host.id != host.id ||
        session.kind != kind ||
        session.phase.isAlive) {
      return;
    }
    final controller = Get.find<GatewayController>();
    final gateway = await _prepareGateway(context, host.id, controller);
    if (gateway != null && context.mounted) {
      await sessionController.startProxy(
        forwardSessionId,
        gateway.host,
        gateway: gateway,
      );
    }
    return;
  } else if (splitTarget == null &&
      !forceNew &&
      sessionController.focusExisting(
        host.id,
        kind: kind,
        moshEnabled: host.moshEnabled,
      )) {
    return;
  }
  final login = await _prepareHostConnection(
    context,
    host,
    temporary ? null : Get.find<HostController>(),
  );
  if (login == null || !context.mounted) return;
  // 准备凭据及网关期间可能已有同类标签打开，创建前再检查一次。
  if (splitTarget != null) {
    if (!sessionController.canSplitToHost(splitTarget.sessionId, login.host)) {
      return;
    }
  } else if (!forceNew &&
      sessionController.focusExisting(
        host.id,
        kind: kind,
        moshEnabled: login.host.moshEnabled,
      )) {
    return;
  }
  if (!temporary) _recordRecentHost(host.id);
  if (splitTarget != null) {
    await sessionController.splitToHost(
      splitTarget.sessionId,
      login.host,
      login.credentials,
      edge: splitTarget.edge,
      gateway: login.gateway,
      temporary: temporary,
    );
    return;
  }
  await sessionController.open(
    login.host,
    login.credentials,
    kind: kind,
    gateway: login.gateway,
    temporary: temporary,
  );
}

void _recordRecentHost(String id) {
  if (Get.isRegistered<SettingsController>()) {
    unawaited(
      Get.find<SettingsController>()
          .recordRecentHost(id)
          .catchError((Object _) {}),
    );
  }
}

Future<({Host host, SshCredentials credentials, SshGateway? gateway})?>
_prepareHostConnection(
  BuildContext context,
  Host host,
  HostController? hostController,
) async {
  if (host.serviceType.usesTerminalLogin) return null;
  final login = await _prepareLogin(context, host, hostController);
  if (login == null || !context.mounted) return null;
  SshGateway? gateway;
  if (login.$1.gatewayId case final gatewayId?) {
    if (!Get.isRegistered<GatewayController>()) {
      throw const SshEngineException('所选网关不可用，请检查服务的网关配置');
    }
    final controller = Get.find<GatewayController>();
    gateway = await _prepareGateway(context, gatewayId, controller);
    if (gateway == null) return null;
  }
  return (host: login.$1, credentials: login.$2, gateway: gateway);
}

Future<void> connectX11Terminal(
  BuildContext context,
  String id, {
  bool checkDisplayFirst = false,
}) => _runConnectionFlow(
  context,
  () => Get.find<X11ForwardingController>().start(
    id,
    (host) => context.mounted
        ? _prepareHostConnection(context, host, Get.find<HostController>())
        : Future.value(null),
    checkDisplayFirst: checkDisplayFirst,
  ),
);

/// 为全局端口转发中心准备单个 SSH 服务的登录凭据与可选跳板网关（优先从凭据库读取，缺失时弹窗）。
Future<({Host host, SshCredentials credentials, SshGateway? gateway})?>
prepareHostConnection(
  BuildContext context,
  Host host,
  HostController hostController,
) => _prepareHostConnection(context, host, hostController);

/// 为全局动态代理准备单个网关的登录凭据（优先从凭据库读取，缺失时弹窗）。
Future<SshGateway?> prepareGatewayCredentials(
  BuildContext context,
  Host endpoint,
  GatewayController controller,
) => _prepareGateway(context, endpoint.id, controller);

/// 为全局动态代理弹窗核验 SSH 网关主机指纹。
Future<bool> showGatewayHostKeyReviewDialog(
  BuildContext context,
  Host gateway,
  HostKeyReview review,
) async =>
    await AppNavigation.dialog<bool>(
      AppDialog(
        key: const ValueKey('gateway-host-key-dialog'),
        title: Text(gateway.name),
        maxWidth: 660,
        scrollable: true,
        content: HostKeyConfirmation(
          review: review,
          onDecision: (accepted) =>
              AppNavigation.closeDialog<bool>(result: accepted),
        ),
        actions: const [],
      ),
    ) ==
    true;

Future<SshGateway?> _prepareGateway(
  BuildContext context,
  String gatewayId,
  GatewayController controller,
) async {
  final nodes = await controller.loadChainNodes(gatewayId);
  if (!context.mounted) return null;
  final chain = resolveGatewayChainById(gatewayId, nodes);
  SshGateway? current;
  for (var i = 0; i < chain.length; i++) {
    final hop = chain[i];
    if (hop.gatewayType == GatewayType.page) {
      final token = await controller.passwordOf(hop.id);
      if (!context.mounted) return null;
      if (token == null || token.isEmpty) {
        throw const SshEngineException('Page 访问令牌未保存，请编辑网关');
      }
      current = SshGateway.page(host: hop, token: token);
    } else {
      final titleOverride = chain.length > 1
          ? '跳板网关 @step/@total：@name'.trParams({
              'step': '${i + 1}',
              'total': '${chain.length}',
              'name': hop.name,
            })
          : null;
      final login = await _prepareLogin(
        context,
        hop,
        controller,
        titleOverride: titleOverride,
      );
      if (login == null || !context.mounted) return null;
      current = SshGateway(
        host: login.$1,
        credentials: login.$2,
        gateway: current,
      );
    }
  }
  return current;
}

Future<(Host, SshCredentials)?> _prepareLogin(
  BuildContext context,
  Host host,
  HostController? hostController, {
  String? titleOverride,
}) async {
  final identityController = Get.find<IdentityController>();

  // 已绑定凭证 → 直连。凭证被删或密文缺失则回退到弹窗。
  final bound = identityController.byId(host.identityId);
  if (bound != null) {
    if (!bound.supports(host.serviceType)) {
      throw const SshEngineException('凭证类型与服务不匹配，请修改所选凭证');
    }
    final credentials = await identityController.credentialsOf(bound);
    if (credentials != null) {
      return (host, credentials);
    }
  }

  final ownCredentials = await hostController?.credentialsOf(host);
  if (ownCredentials != null) return (host, ownCredentials);

  if (!context.mounted) return null;
  return AppNavigation.dialog<(Host, SshCredentials)>(
    _ConnectDialog(
      host: host,
      title: titleOverride,
      canRemember: hostController != null,
      resolve: (choice) => _resolveConnectChoice(
        host,
        hostController,
        identityController,
        choice,
      ),
    ),
  );
}

Future<(Host, SshCredentials)> _resolveConnectChoice(
  Host host,
  HostController? hostController,
  IdentityController identityController,
  _ConnectChoice choice,
) async {
  if (choice.identity != null) {
    final identity = choice.identity!;
    final credentials = await identityController.credentialsOf(identity);
    if (credentials == null) {
      throw const SecretStoreException('所选凭证的密文不存在，请重新编辑凭证');
    }
    // 记住绑定，下次直连。
    final connectHost =
        await hostController?.bindIdentity(host, identity.id) ??
        host.copyWith(
          identityId: identity.id,
          sshAuth: null,
          sshAgentFingerprint: null,
        );
    return (connectHost, credentials);
  }

  var connectHost = host;
  final credentials = choice.credentials!;
  if (choice.saveAsIdentity && hostController != null) {
    final identity = await switch (credentials.authType) {
      AuthType.privateKey => identityController.saveWithPrivateKey(
        name: choice.identityName,
        username: host.username,
        privateKey: credentials.privateKey!,
        passphrase: credentials.passphrase,
      ),
      AuthType.agent => identityController.saveWithAgent(
        name: choice.identityName,
        username: credentials.username ?? host.username,
        agentFingerprint: credentials.agentFingerprint,
      ),
      AuthType.password => identityController.saveWithPassword(
        name: choice.identityName,
        username: credentials.username ?? host.username,
        password: credentials.password!,
        serviceType: host.serviceType,
        rdpDomain: host.isRdp ? host.rdpDomain : null,
      ),
      _ => throw const SshEngineException('暂不支持此认证方式'),
    };
    connectHost = await hostController.bindIdentity(host, identity.id);
  }
  return (connectHost, credentials);
}

class _ConnectChoice {
  const _ConnectChoice.identity(Identity this.identity)
    : credentials = null,
      saveAsIdentity = false,
      identityName = '';

  const _ConnectChoice.manual({
    required this.credentials,
    required this.saveAsIdentity,
    required this.identityName,
  }) : identity = null;

  final Identity? identity;
  final SshCredentials? credentials;
  final bool saveAsIdentity;
  final String identityName;
}

class _ConnectDialog extends StatefulWidget {
  const _ConnectDialog({
    required this.host,
    required this.canRemember,
    required this.resolve,
    this.title,
  });

  final Host host;
  final String? title;
  final bool canRemember;
  final Future<(Host, SshCredentials)> Function(_ConnectChoice) resolve;

  @override
  State<_ConnectDialog> createState() => _ConnectDialogState();
}

class _ConnectDialogState extends State<_ConnectDialog> {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _username;
  final _password = TextEditingController();
  final _privateKey = TextEditingController();
  final _passphrase = TextEditingController();
  final _agentFingerprint = TextEditingController();
  late final TextEditingController _identityName;

  /// null 表示即时提供凭据。
  Identity? _selectedIdentity;
  bool _obscure = true;
  bool _save = false;
  bool _submitting = false;
  String? _error;
  String? _duplicateName;
  AuthType _authType = AuthType.password;

  @override
  void initState() {
    super.initState();
    _username = TextEditingController(text: widget.host.username);
    _identityName = TextEditingController(
      text: widget.host.isVnc && widget.host.username.isEmpty
          ? widget.host.name
          : '${widget.host.username}@${widget.host.name}',
    );
  }

  @override
  void dispose() {
    _username.dispose();
    _password.dispose();
    _privateKey.dispose();
    _passphrase.dispose();
    _agentFingerprint.dispose();
    _identityName.dispose();
    super.dispose();
  }

  String? _validateIdentityName(String? value) {
    final name = value?.trim() ?? '';
    if (name.isEmpty) return '必填'.tr;
    if (_duplicateName == name ||
        Get.find<IdentityController>().isNameTaken(name)) {
      return '同级下已存在同名凭证'.tr;
    }
    return null;
  }

  Future<void> _submit() async {
    if (_submitting) return;
    final identity = _selectedIdentity;
    if (identity == null && !_formKey.currentState!.validate()) return;
    final fingerprint = _agentFingerprint.text.trim();
    final choice = identity == null
        ? _ConnectChoice.manual(
            credentials: switch (_authType) {
              AuthType.privateKey => SshCredentials.privateKey(
                _privateKey.text.trim(),
                passphrase: _passphrase.text,
              ),
              AuthType.agent => SshCredentials.agent(
                agentFingerprint: fingerprint.isEmpty ? null : fingerprint,
              ),
              _ => SshCredentials.password(
                _password.text,
                username: widget.host.isVnc ? _username.text.trim() : null,
              ),
            },
            saveAsIdentity: _save,
            identityName: _identityName.text.trim(),
          )
        : _ConnectChoice.identity(identity);
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      final result = await widget.resolve(choice);
      if (mounted) AppNavigation.closeDialog(result: result);
    } on ArgumentError catch (error) {
      if (mounted && choice.saveAsIdentity && error.message == '同级下已存在同名凭证') {
        _duplicateName = choice.identityName;
        _formKey.currentState?.validate();
      } else if (mounted) {
        setState(() => _error = '无法准备连接，请重试');
      }
    } on SecretStoreException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } on SshEngineException catch (error) {
      if (mounted) setState(() => _error = error.message);
    } on Object {
      if (mounted) setState(() => _error = '无法准备连接，请重试');
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  bool _eligible(Identity identity) =>
      identity.supports(widget.host.serviceType) &&
      (widget.canRemember || identity.username == widget.host.username);

  AppSelectOption<String> _option(Identity? identity) {
    final label = switch (identity) {
      null => (widget.host.isDesktop ? '即时提供密码' : '即时提供 SSH 凭据').tr,
      _ when widget.host.isVnc =>
        identity.username.isEmpty
            ? identity.name
            : '@name（@username）'.trParams({
                'name': identity.name,
                'username': identity.username,
              }),
      _ => '@name（@username · @auth）'.trParams({
        'name': identity.name,
        'username': identity.username,
        'auth': switch (identity.authType) {
          AuthType.agent => 'SSH Agent',
          AuthType.privateKey => '私钥'.tr,
          _ => '密码'.tr,
        },
      }),
    };
    return AppSelectOption(value: identity?.id ?? '', child: Text(label));
  }

  @override
  Widget build(BuildContext context) {
    final colors = shadcn.Theme.of(context).colorScheme;
    final identityController = Get.find<IdentityController>();

    return PopScope(
      canPop: !_submitting,
      child: AppDialog(
        scrollable: true,
        title: Text(
          widget.title ?? '连接到 @name'.trParams({'name': widget.host.name}),
        ),
        feedback: _error == null
            ? null
            : Text(
                AppTranslations.error(_error!),
                style: TextStyle(color: colors.destructive),
              ),
        content: AbsorbPointer(
          absorbing: _submitting,
          child: SizedBox(
            width: 420,
            child: Form(
              key: _formKey,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    widget.host.address,
                    style: TextStyle(
                      fontSize: 12,
                      color: colors.mutedForeground,
                    ),
                  ),
                  const SizedBox(height: 16),
                  if (identityController.identities.any(_eligible)) ...[
                    AppSelectField<String>(
                      initialValue: _selectedIdentity?.id ?? '',
                      label: '凭证'.tr,
                      items: [_option(_selectedIdentity)],
                      popupBuilder: (_) {
                        final choices = <Identity?>[
                          null,
                          ...identityController.sorted.where(_eligible),
                        ];
                        return AppSelectField.buildPopup(
                          choices.length,
                          (i) => _option(choices[i]),
                        );
                      },
                      onChanged: (id) => setState(() {
                        final current = id == ''
                            ? null
                            : identityController.byId(id);
                        _selectedIdentity =
                            current != null && _eligible(current)
                            ? current
                            : null;
                      }),
                    ),
                    const SizedBox(height: 12),
                  ],
                  if (_selectedIdentity == null) ...[
                    if (!widget.host.isDesktop) ...[
                      AppSelectField<AuthType>(
                        initialValue: _authType,
                        label: '认证方式'.tr,
                        items: [
                          AppSelectOption(
                            value: AuthType.password,
                            child: Text('密码'.tr),
                          ),
                          AppSelectOption(
                            value: AuthType.privateKey,
                            child: Text('私钥'.tr),
                          ),
                          const AppSelectOption(
                            value: AuthType.agent,
                            child: Text('SSH Agent'),
                          ),
                        ],
                        onChanged: (type) {
                          if (type != null) setState(() => _authType = type);
                        },
                      ),
                      const SizedBox(height: 12),
                    ],
                    if (_authType == AuthType.privateKey)
                      PrivateKeyFields(
                        privateKey: _privateKey,
                        passphrase: _passphrase,
                      )
                    else if (_authType == AuthType.agent)
                      SshAgentKeyField(
                        controller: _agentFingerprint,
                        enabled: !_submitting,
                      )
                    else ...[
                      if (widget.host.isVnc) ...[
                        AppTextFormField(
                          key: const ValueKey('connect-username'),
                          controller: _username,
                          enableSuggestions: false,
                          autocorrect: false,
                          smartPunctuation: false,
                          decoration: AppInputDecoration(
                            labelText: '用户名（可选）'.tr,
                            hintText: 'macOS 屏幕共享填写系统用户名；标准 VNC 留空'.tr,
                          ),
                        ),
                        const SizedBox(height: 12),
                      ],
                      AppTextFormField(
                        controller: _password,
                        autofocus: true,
                        obscureText: _obscure,
                        validator: (value) =>
                            !widget.host.isVnc &&
                                (value == null || value.isEmpty)
                            ? '请输入密码'.tr
                            : null,
                        onFieldSubmitted: (_) => _submit(),
                        decoration: AppInputDecoration(
                          labelText: '密码'.tr,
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
                      ),
                    ],
                    if (widget.canRemember) ...[
                      const SizedBox(height: 4),
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 12),
                        child: shadcn.Checkbox(
                          state: _save
                              ? shadcn.CheckboxState.checked
                              : shadcn.CheckboxState.unchecked,
                          onChanged: (state) => setState(
                            () => _save = state == shadcn.CheckboxState.checked,
                          ),
                          trailing: Text(
                            '保存为凭证，供其他服务复用'.tr,
                            style: TextStyle(fontSize: 13),
                          ),
                        ),
                      ),
                    ],
                    if (_save) ...[
                      AppTextFormField(
                        controller: _identityName,
                        key: const ValueKey('connect-identity-name'),
                        decoration: AppInputDecoration(labelText: '凭证名称'.tr),
                        validator: _validateIdentityName,
                        onFieldSubmitted: (_) => _submit(),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        '密码或私钥及口令加密保存在本机，服务和凭证信息仅保存在本机'.tr,
                        style: TextStyle(
                          fontSize: 11,
                          color: colors.mutedForeground,
                        ),
                      ),
                    ],
                  ] else
                    Text(
                      !widget.canRemember
                          ? '将使用所选凭证连接'.tr
                          : widget.host.isVnc &&
                                _selectedIdentity!.username.isEmpty
                          ? '将使用所选凭证连接，并记住此绑定'.tr
                          : '将以 @username 连接，并记住此绑定'.trParams({
                              'username': _selectedIdentity!.username,
                            }),
                      style: TextStyle(
                        fontSize: 12,
                        color: colors.mutedForeground,
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
        actions: [
          shadcn.OutlineButton(
            onPressed: _submitting
                ? null
                : () => AppNavigation.closeDialog<void>(),
            child: Text('取消'.tr),
          ),
          shadcn.PrimaryButton(
            onPressed: _submitting ? null : _submit,
            child: Text((_submitting ? '正在处理…' : '连接').tr),
          ),
        ],
      ),
    );
  }
}
