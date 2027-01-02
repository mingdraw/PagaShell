import 'dart:io';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:get/get.dart';

import '../domain/daemon/daemon_client.dart';
import '../domain/entities/sidebar_state.dart';
import '../domain/rdp/rdp_clipboard.dart';
import '../domain/repositories/folder_repository.dart';
import '../domain/repositories/host_repository.dart';
import '../domain/repositories/host_tree_repository.dart';
import '../domain/repositories/identity_folder_repository.dart';
import '../domain/repositories/identity_repository.dart';
import '../domain/repositories/identity_tree_repository.dart';
import '../domain/repositories/known_host_repository.dart';
import '../domain/repositories/local_file_repository.dart';
import '../domain/repositories/settings_repository.dart';
import '../domain/ssh/ssh_agent.dart';
import '../domain/ssh/ssh_engine.dart';
import '../domain/tray/system_tray.dart';
import '../domain/vault/secret_store.dart';
import '../domain/window/app_window.dart';
import '../infrastructure/daemon/daemon_system_tray.dart';
import '../infrastructure/db/app_database.dart';
import '../infrastructure/db/drift_agent_conversation_repository.dart';
import '../infrastructure/db/drift_ai_settings_repository.dart';
import '../infrastructure/db/drift_code_node_repository.dart';
import '../infrastructure/db/drift_code_project_repository.dart';
import '../infrastructure/db/drift_configuration_repository.dart';
import '../infrastructure/db/drift_folder_repository.dart';
import '../infrastructure/db/drift_host_repository.dart';
import '../infrastructure/db/drift_host_tree_repository.dart';
import '../infrastructure/db/drift_identity_folder_repository.dart';
import '../infrastructure/db/drift_identity_repository.dart';
import '../infrastructure/db/drift_identity_tree_repository.dart';
import '../infrastructure/db/drift_known_host_repository.dart';
import '../infrastructure/db/drift_settings_repository.dart';
import '../infrastructure/files/io_local_file_repository.dart';
import '../infrastructure/files/system_clipboard.dart';
import '../infrastructure/proxy/desktop_proxy_tun.dart';
import '../infrastructure/proxy/desktop_system_proxy.dart';
import '../infrastructure/proxy/desktop_system_proxy_lookup.dart';
import '../infrastructure/rdp/local_desktop_text.dart';
import '../infrastructure/ssh/rdp_bitmap_cache.dart';
import '../infrastructure/ssh/rust_ssh_engine.dart';
import '../infrastructure/storage/application_directories.dart';
import '../infrastructure/storage/rust_agent_call_log.dart';
import '../infrastructure/terminal/native_system_font_provider.dart';
import '../infrastructure/terminal/rust_local_terminal_engine.dart';
import '../infrastructure/terminal/rust_terminal_recording.dart';
import '../infrastructure/tray/native_system_tray.dart';
import '../infrastructure/updates/desktop_update_installer.dart';
import '../infrastructure/vault/encrypted_secret_store.dart';
import '../infrastructure/vault/encrypted_vault_storage.dart';
import '../infrastructure/vault/secure_secret_store.dart';
import '../infrastructure/window/native_app_window.dart';
import '../src/rust/api/app_password.dart' as password;
import 'ai/agent_controller.dart';
import 'ai/ai_settings_controller.dart';
import 'ai/remote_code_tools.dart';
import 'call_statistics.dart';
import 'configuration/configuration_transfer.dart';
import 'daemon/daemon_sync_service.dart';
import 'folders/folder_controller.dart';
import 'forward/global_port_forward_controller.dart';
import 'forward/x11_forwarding_controller.dart';
import 'gateways/gateway_controller.dart';
import 'hosts/host_controller.dart';
import 'hosts/host_tree_controller.dart';
import 'identities/identity_controller.dart';
import 'identities/identity_folder_controller.dart';
import 'identities/identity_tree_controller.dart';
import 'identities/public_key_deploy_controller.dart';
import 'mcp/mcp_server_controller.dart';
import 'network/app_connect.dart';
import 'network/app_proxy_resolver.dart';
import 'projects/code_projects_controller.dart';
import 'projects/project_connector.dart';
import 'proxy/global_dynamic_proxy_controller.dart';
import 'rdp/desktop_tools.dart';
import 'session/recording_library.dart';
import 'session/session_controller.dart';
import 'settings/app_password_controller.dart';
import 'settings/settings_controller.dart';
import 'transfer/transfer_controller.dart';
import 'tray/system_tray_controller.dart';
import 'updates/app_update_controller.dart';

/// 全局依赖装配：唯一允许把 infrastructure 实现绑定到 domain 接口的地方。
///
/// 持久化：drift(SQLite) 存文件夹/主机/凭证元数据（连接惰性打开），
/// macOS 凭据存加密保险库、主密钥存钥匙串；其他平台使用系统安全存储。
/// 控制器一律构造函数注入，不在内部调用 Get.find，保证可脱离容器单测。
class AppBinding({
  final String? localHomeDirectory,
  final DaemonClient? daemonClient,
}) extends Bindings {
  // Traditional login keychain also works for ad hoc signed macOS builds.
  static const _keychain = SecureSecretStore(
    FlutterSecureStorage(
      mOptions: MacOsOptions(usesDataProtectionKeychain: false),
    ),
  );

  static AppPasswordController createAppPasswordController() =>
      AppPasswordController(
        store: _keychain,
        derive: password.createAppPassword,
        verify: password.verifyAppPassword,
      );

  AppDatabase createDatabase() => AppDatabase();

  SecretStore createSecretStore() => (Platform.isMacOS || Platform.isWindows)
      ? EncryptedSecretStore(
          keychain: _keychain,
          storage: FileEncryptedVaultStorage(),
        )
      : _keychain;

  @override
  void dependencies() {
    final db = createDatabase();
    final HostRepository hostRepository = DriftHostRepository(db);
    final IdentityRepository identityRepository = DriftIdentityRepository(db);
    final FolderRepository folderRepository = DriftFolderRepository(db);
    final HostTreeRepository treeRepository = DriftHostTreeRepository(db);
    final IdentityFolderRepository identityFolders =
        DriftIdentityFolderRepository(db);
    final IdentityTreeRepository identityTree = DriftIdentityTreeRepository(db);
    final KnownHostRepository knownHosts = DriftKnownHostRepository(db);
    final settingsRepository = DriftSettingsRepository(db);
    final recordings = Get.put(
      RecordingLibrary(
        settingsRepository,
        const RustTerminalPlaybackEngine(),
        () => ApplicationDirectories.recordings(
          userHomeDirectory: localHomeDirectory,
        ),
      ),
      permanent: true,
    );
    // macOS 上默认的 Data Protection Keychain 需要 keychain-access-groups
    // 授权 + 开发者证书签名，否则写入报 -34018（A required entitlement isn't
    // present）。改用传统 login keychain：无需特殊授权，密文仍由系统钥匙串加密。
    final vault = createSecretStore();
    final daemon = daemonClient;
    final gatewayRepository = DriftHostRepository(db, gateways: true);
    final nodeRepository = DriftCodeNodeRepository(db);
    final secretSync = daemon == null
        ? null
        : DaemonSecretSync(
            daemon: daemon,
            hostRepository: hostRepository,
            gatewayRepository: gatewayRepository,
            identityRepository: identityRepository,
            secretStore: vault,
            nodeRepository: nodeRepository,
          );
    final secretStore = secretSync?.observedStore ?? vault;
    // Register SettingsController before IdentityController so its initial
    // snapshot query enters Drift's SQLite executor first.
    final settings = Get.put<SettingsController>(
      SettingsController(
        repository: settingsRepository,
        secretStore: secretStore,
        systemFontProvider: const NativeSystemFontProvider(),
        rdpDefaults: RustRdpEngine.startupPreferences,
      ),
      permanent: true,
    );
    final sshEngine = RustSshEngine(
      readAgentEndpoint: settingsRepository.readSshAgentEndpoint,
    );
    Get.put<SshAgentKeyProvider>(sshEngine, permanent: true);
    final identities = Get.put<IdentityController>(
      IdentityController(
        repository: identityRepository,
        secretStore: secretStore,
        privateKeyValidator: sshEngine,
        keyGenerator: sshEngine,
        treeRepository: identityTree,
      ),
      permanent: true,
    );
    final transfers = Get.put<TransferController>(
      TransferController(),
      permanent: true,
    );
    final proxyTun = DesktopProxyTun.forCurrentPlatform(
      macPrompt: (uninstall) => uninstall
          ? 'PagaShell 需要卸载网络助手。'.tr
          : 'PagaShell 需要安装或更新网络助手，之后开启系统代理和虚拟网卡无需重复授权。'.tr,
    );
    // Custom builds without the optional helper retain the native proxy API.
    final macHelper = proxyTun is MacNetworkHelper && proxyTun.bundled
        ? proxyTun
        : null;
    final systemProxy = DesktopSystemProxy(macHelper: macHelper);
    final sessions = Get.put<SessionController>(
      SessionController(
        engine: sshEngine,
        localTerminalEngine: const RustLocalTerminalEngine(),
        recordingsLibrary: recordings,
        rdpEngine: RustRdpEngine(
          preferences: settings.readRdpPreferences,
          bitmapCache: RdpBitmapCache(secretStore),
          readAgentEndpoint: settingsRepository.readSshAgentEndpoint,
        ),
        savedServices: hostRepository,
        moshAllowed: settings.experimentalMosh,
        vncEngine: RustVncEngine(
          preferences: settings.readRdpPreferences,
          readAgentEndpoint: settingsRepository.readSshAgentEndpoint,
        ),
        knownHosts: knownHosts,
        transfers: transfers,
        systemProxy: systemProxy,
        proxyTun: proxyTun,
        shouldCloseTerminalOnDisconnect: () =>
            settings.closeTerminalOnDisconnect.value,
      ),
      permanent: true,
    );

    if (daemon != null) {
      Get.put<DaemonClient>(daemon, permanent: true);
    }
    final gatewayFolders = DriftFolderRepository(db, gateways: true);
    final gatewayTree = DriftHostTreeRepository(db, gateways: true);
    Get.put<ConfigurationTransfer>(
      ConfigurationTransfer(
        repository: DriftConfigurationRepository(db, secretStore),
      ),
      permanent: true,
    );
    final gateways = Get.put<GatewayController>(
      GatewayController(
        repository: gatewayRepository,
        secretStore: secretStore,
        treeRepository: gatewayTree,
        services: hostRepository,
        sessions: sessions,
      ),
      permanent: true,
    );
    final globalProxy = Get.put<GlobalDynamicProxyController>(
      GlobalDynamicProxyController(
        engine: sshEngine,
        settingsRepository: settingsRepository,
        gateways: gateways,
        identities: identities,
        knownHosts: knownHosts,
        systemProxy: systemProxy,
        proxyTun: proxyTun,
        daemon: daemon,
        syncGatewaySecrets: secretSync?.syncGatewaySecrets,
      ),
      permanent: true,
    );
    macHelper?.onInstallationChanged = (state) {
      sessions.networkHelperChanged(state);
      if (daemon == null) globalProxy.tunInstallation.value = state;
    };
    macHelper?.onActionChanged = (action) {
      sessions.networkHelperActionChanged(action);
      if (daemon == null) globalProxy.tunInstallationAction.value = action;
    };
    macHelper?.inUse = () =>
        sessions.networkHelperInUse || globalProxy.networkHelperInUse;
    gateways.onGatewayRemoving = globalProxy.handleGatewayRemoving;
    final gatewayFolderController = Get.put<GatewayFolderController>(
      GatewayFolderController(
        folderRepository: gatewayFolders,
        hostRepository: gatewayRepository,
        treeRepository: gatewayTree,
      ),
      permanent: true,
    );
    Get.put<GatewayTreeController>(
      GatewayTreeController(
        repository: gatewayTree,
        folders: gatewayFolderController,
        hosts: gateways,
      ),
      permanent: true,
    );

    Get.put<AppDatabase>(db, permanent: true);
    Get.put<HostRepository>(hostRepository, permanent: true);
    Get.put<IdentityRepository>(identityRepository, permanent: true);
    Get.put<FolderRepository>(folderRepository, permanent: true);
    Get.put<HostTreeRepository>(treeRepository, permanent: true);
    Get.put<IdentityFolderRepository>(identityFolders, permanent: true);
    Get.put<IdentityTreeRepository>(identityTree, permanent: true);
    Get.put<SecretStore>(secretStore, permanent: true);
    Get.put<KnownHostRepository>(knownHosts, permanent: true);
    Get.put<SettingsRepository>(settingsRepository, permanent: true);
    Get.put<SshEngine>(sshEngine, permanent: true);
    Get.put<AppWindow>(NativeAppWindow(), permanent: true);
    Get.put<LocalClipboard>(SystemClipboard(), permanent: true);
    Get.put<LocalFileRepository>(
      IoLocalFileRepository(userHomeDirectory: localHomeDirectory),
      permanent: true,
    );
    final proxyResolver = AppProxyResolver(
      settings: settings,
      systemLookup: DesktopSystemProxyLookup(),
    );
    // 仅注册工厂，不创建连接或发起后台请求；首次显式使用时才初始化。
    Get.lazyPut<GetConnect>(
      () => AppConnect(proxyResolver: proxyResolver),
      fenix: true,
    );
    Get.put<AppUpdateController>(
      AppUpdateController(
        connect: Get.find<GetConnect>(),
        createDownloadConnect: () => AppConnect(
          followRedirects: true,
          timeout: const Duration(seconds: 30),
          proxyResolver: proxyResolver,
        ),
        settings: settings,
        installer: DesktopUpdateInstaller(),
      ),
      permanent: true,
    );
    final aiSettings = Get.put<AiSettingsController>(
      AiSettingsController(
        repository: DriftAiSettingsRepository(db),
        secretStore: secretStore,
      ),
      permanent: true,
    );
    Get.lazyPut<GetConnect>(
      () => AppConnect(
        timeout: const Duration(seconds: 90),
        proxyResolver: proxyResolver,
      ),
      tag: 'ai',
      fenix: true,
    );
    final desktop = Get.put(
      DesktopTools(
        settings.experimentalDesktopControl,
        sessions,
        textRecognizer: const LocalDesktopText(),
      ),
      permanent: true,
    );
    final remoteCode = Get.put(
      RemoteCodeTools(settings.experimentalRemoteCode, sessions),
      permanent: true,
    );
    final hosts = Get.put<HostController>(
      HostController(
        repository: hostRepository,
        secretStore: secretStore,
        treeRepository: treeRepository,
        privateKeyValidator: sshEngine,
        moshAllowed: settings.experimentalMosh,
        sessions: sessions,
      ),
      permanent: true,
    );
    final globalForward = Get.put<GlobalPortForwardController>(
      GlobalPortForwardController(
        engine: sshEngine,
        settingsRepository: settingsRepository,
        hosts: hosts,
        knownHosts: knownHosts,
        daemon: daemon,
        syncHostSecrets: secretSync?.syncHostSecrets,
        handleResolveHostSecrets: false,
      ),
      permanent: true,
    );
    final x11 = Get.put<X11ForwardingController>(
      X11ForwardingController(
        engine: sshEngine,
        settingsRepository: settingsRepository,
        sessions: sessions,
        hosts: hosts,
        daemon: daemon,
        knownHosts: knownHosts,
        syncHostSecrets: secretSync?.syncHostSecrets,
        handleResolveHostSecrets: false,
      ),
      permanent: true,
    );
    sessions.savedMoshEnabled = (id) => hosts.byId(id)?.moshEnabled == true;
    hosts.hasActiveForwarding = (id) =>
        globalForward.isServiceAlive(id) ||
        x11.isPreparing(id) ||
        x11.terminals[id]?.x11Active == true;
    hosts.checkRemoval = (id) {
      globalForward.checkServiceRemoval(id);
      x11.checkServiceRemoval(id);
    };
    hosts.addHostRemovingHandler(globalForward.handleServiceRemoving);
    hosts.addHostRemovingHandler(x11.removeService);
    final folders = Get.put<FolderController>(
      FolderController(
        folderRepository: folderRepository,
        hostRepository: hostRepository,
        treeRepository: treeRepository,
      ),
      permanent: true,
    );
    final publicKeyDeploy = Get.put<PublicKeyDeployController>(
      PublicKeyDeployController(
        engine: sshEngine,
        hosts: hosts,
        gateways: gateways,
        identities: identities,
        knownHosts: knownHosts,
        sessions: sessions,
      ),
      permanent: true,
    );
    hosts.addHostRemovingHandler(publicKeyDeploy.handleHostRemoved);
    final credentialFolders = Get.put<IdentityFolderController>(
      IdentityFolderController(
        repository: identityFolders,
        treeRepository: identityTree,
      ),
      permanent: true,
    );
    settings.trackSidebarFolders(SidebarSection.services, folders.expanded);
    settings.trackSidebarFolders(
      SidebarSection.identities,
      credentialFolders.expanded,
    );
    settings.trackSidebarFolders(
      SidebarSection.gateways,
      gatewayFolderController.expanded,
    );
    Get.put<IdentityTreeController>(
      IdentityTreeController(
        repository: identityTree,
        folders: credentialFolders,
        identities: identities,
      ),
      permanent: true,
    );
    Get.put<HostTreeController>(
      HostTreeController(
        repository: treeRepository,
        folders: folders,
        hosts: hosts,
      ),
      permanent: true,
    );
    final mcp = Get.put<McpServerController>(
      McpServerController(
        aiSettings: aiSettings,
        remoteCode: remoteCode,
        desktop: desktop,
        sessions: sessions,
        hosts: hosts,
        gateways: gateways,
        identities: identities,
        knownHosts: knownHosts,
        daemon: daemon,
      ),
      permanent: true,
    );
    final calls = Get.put(
      CallStatistics(
        mcp,
        agentLog: const RustAgentCallLog(),
        deferRestore: true,
      ),
      permanent: true,
    );
    final codeProjects = Get.put(
      CodeProjectsController(
        enabled: settings.experimentalRemoteCode,
        connector: SavedProjectConnector(
          engine: sshEngine,
          hosts: hosts,
          identities: identities,
          gateways: gateways,
          knownHosts: knownHosts,
        ),
        sessions: sessions,
        repository: DriftCodeProjectRepository(db),
        nodeRepository: nodeRepository,
        secretStore: secretStore,
        gateways: gateways,
        saveTransaction: (action) => db.transaction(action),
        daemon: daemon,
        knownHosts: knownHosts,
        syncHostSecrets: secretSync?.syncHostSecrets,
        syncCodeNodeSecrets: secretSync?.syncCodeNodeSecrets,
      ),
      permanent: true,
    );
    gateways.checkRemoval = (id) {
      globalProxy.checkGatewayRemoval(id);
      if (codeProjects.nodes.any((node) => node.gatewayId == id)) {
        throw const SshEngineException('网关正在被 PagaCode 节点使用，请先修改节点配置');
      }
    };
    Get.lazyPut<AgentController>(
      () => AgentController(
        shouldNameConversations: () => settings.isAiMode,
        onModelCall: calls.recordAgent,
        flushModelCalls: calls.flush,
        projects: codeProjects,
        remoteCode: remoteCode,
        desktop: desktop,
        connect: Get.find<GetConnect>(tag: 'ai'),
        settings: aiSettings,
        secretStore: secretStore,
        sessions: sessions,
        hosts: hosts,
        gateways: gateways,
        identities: identities,
        knownHosts: knownHosts,
        conversations: DriftAgentConversationRepository(db, secretStore),
      ),
      fenix: true,
    );
    final nativeTray = NativeSystemTray();
    final SystemTray systemTray = daemon != null
        ? DaemonSystemTray(daemon, nativeTray)
        : nativeTray;
    Get.put<SystemTray>(systemTray, permanent: true);
    Get.put<SystemTrayController>(
      SystemTrayController(
        tray: systemTray,
        settings: settings,
        sessions: sessions,
        globalProxy: globalProxy,
        globalForward: globalForward,
        x11: x11,
      ),
      permanent: true,
    );
    if (daemon != null && secretSync != null) {
      final daemonSync = Get.put<DaemonSyncService>(
        DaemonSyncService(
          daemon: daemon,
          hostRepository: hostRepository,
          gatewayRepository: gatewayRepository,
          identityRepository: identityRepository,
          knownHosts: knownHosts,
          settingsRepository: settingsRepository,
          secretSync: secretSync,
          hosts: hosts,
          gateways: gateways,
          identities: identities,
          settings: settings,
          aiSettings: aiSettings,
          sessions: sessions,
          globalForward: globalForward,
          globalProxy: globalProxy,
          x11: x11,
          codeProjects: codeProjects,
        ),
        permanent: true,
      );
      mcp.syncUiSessions = daemonSync.syncUiSessionsNow;
    }
  }
}
