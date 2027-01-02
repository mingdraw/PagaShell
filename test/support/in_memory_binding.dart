import 'dart:async';

import 'package:get/get.dart';
import 'package:pagashell/application/ai/agent_controller.dart';
import 'package:pagashell/application/ai/ai_settings_controller.dart';
import 'package:pagashell/application/ai/remote_code_tools.dart';
import 'package:pagashell/application/call_statistics.dart';
import 'package:pagashell/application/configuration/configuration_transfer.dart';
import 'package:pagashell/application/daemon/daemon_sync_service.dart';
import 'package:pagashell/application/folders/folder_controller.dart';
import 'package:pagashell/application/forward/global_port_forward_controller.dart';
import 'package:pagashell/application/forward/x11_forwarding_controller.dart';
import 'package:pagashell/application/gateways/gateway_controller.dart';
import 'package:pagashell/application/hosts/host_controller.dart';
import 'package:pagashell/application/hosts/host_tree_controller.dart';
import 'package:pagashell/application/identities/identity_controller.dart';
import 'package:pagashell/application/identities/identity_folder_controller.dart';
import 'package:pagashell/application/identities/identity_tree_controller.dart';
import 'package:pagashell/application/identities/public_key_deploy_controller.dart';
import 'package:pagashell/application/mcp/mcp_server_controller.dart';
import 'package:pagashell/application/network/app_connect.dart';
import 'package:pagashell/application/projects/code_projects_controller.dart';
import 'package:pagashell/application/projects/project_connector.dart';
import 'package:pagashell/application/proxy/global_dynamic_proxy_controller.dart';
import 'package:pagashell/application/rdp/desktop_tools.dart';
import 'package:pagashell/application/session/recording_library.dart';
import 'package:pagashell/application/session/session_controller.dart';
import 'package:pagashell/application/settings/settings_controller.dart';
import 'package:pagashell/application/transfer/transfer_controller.dart';
import 'package:pagashell/application/tray/system_tray_controller.dart';
import 'package:pagashell/domain/daemon/daemon_client.dart';
import 'package:pagashell/domain/entities/global_dynamic_proxy_config.dart';
import 'package:pagashell/domain/entities/host.dart';
import 'package:pagashell/domain/entities/sidebar_state.dart';
import 'package:pagashell/domain/proxy/dynamic_proxy_engine.dart';
import 'package:pagashell/domain/proxy/proxy_tun.dart';
import 'package:pagashell/domain/proxy/system_proxy.dart';
import 'package:pagashell/domain/rdp/rdp_engine.dart';
import 'package:pagashell/domain/repositories/folder_repository.dart';
import 'package:pagashell/domain/repositories/host_repository.dart';
import 'package:pagashell/domain/repositories/host_tree_repository.dart';
import 'package:pagashell/domain/repositories/identity_folder_repository.dart';
import 'package:pagashell/domain/repositories/identity_repository.dart';
import 'package:pagashell/domain/repositories/identity_tree_repository.dart';
import 'package:pagashell/domain/repositories/known_host_repository.dart';
import 'package:pagashell/domain/repositories/local_file_repository.dart';
import 'package:pagashell/domain/repositories/settings_repository.dart';
import 'package:pagashell/domain/ssh/host_key.dart';
import 'package:pagashell/domain/ssh/ssh_engine.dart';
import 'package:pagashell/domain/ssh/ssh_public_key.dart';
import 'package:pagashell/domain/terminal/local_terminal.dart';
import 'package:pagashell/domain/tray/system_tray.dart';
import 'package:pagashell/domain/vault/secret_store.dart';
import 'package:pagashell/domain/vnc/vnc_engine.dart';
import 'package:pagashell/domain/window/app_window.dart';
import 'package:pagashell/infrastructure/daemon/daemon_system_tray.dart';
import 'package:pagashell/infrastructure/db/in_memory_folder_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_host_tree_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_identity_folder_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_identity_repository.dart';
import 'package:pagashell/infrastructure/db/in_memory_identity_tree_repository.dart';
import 'package:pagashell/infrastructure/vault/in_memory_secret_store.dart';

import 'code_project_fixture.dart' show MemoryNodes, MemoryProjects;
import 'fake_app_window.dart';
import 'fake_system_tray.dart';
import 'in_memory_agent_conversation_repository.dart';
import 'in_memory_ai_settings_repository.dart';
import 'in_memory_configuration_repository.dart';
import 'in_memory_local_file_repository.dart';
import 'in_memory_settings_repository.dart';

/// 测试用装配：全部内存实现，SSH 引擎为不可连接的桩，避免触碰原生依赖。
class InMemoryBinding extends Bindings {
  InMemoryBinding({
    SettingsRepository? settingsRepository,
    this.hostRepository,
    this.gatewayRepository,
    this.sshEngine = const _StubEngine(),
    this.sshKeyGenerator,
    this.localTerminalEngine,
    this.recordingsLibrary,
    this.globalProxyEngine,
    this.rdpEngine,
    this.vncEngine,
    this.knownHosts,
    this.systemProxy,
    this.proxyTun,
    AppWindow? appWindow,
    SystemTray? systemTray,
    LocalFileRepository? localFiles,
    SecretStore? secretStore,
    this.daemon,
    this.createAgentTurnTimer,
    this.agentHistory,
  }) : settingsRepository = settingsRepository ?? InMemorySettingsRepository(),
       appWindow = appWindow ?? FakeAppWindow(),
       systemTray =
           systemTray ??
           (daemon != null
               ? DaemonSystemTray(daemon, FakeSystemTray())
               : FakeSystemTray()),
       secretStore = secretStore ?? InMemorySecretStore(),
       localFiles = localFiles ?? InMemoryLocalFileRepository();

  final SettingsRepository settingsRepository;
  final HostRepository? hostRepository;
  final HostRepository? gatewayRepository;
  final DaemonClient? daemon;
  final SshEngine sshEngine;
  final SshKeyGenerator? sshKeyGenerator;
  final LocalTerminalEngine? localTerminalEngine;
  final RecordingLibrary? recordingsLibrary;
  final GlobalDynamicProxyEngine? globalProxyEngine;
  final RdpEngine? rdpEngine;
  final VncEngine? vncEngine;
  final KnownHostRepository? knownHosts;
  final SystemProxy? systemProxy;
  final ProxyTun? proxyTun;
  final AppWindow appWindow;
  final SystemTray systemTray;
  final SecretStore secretStore;
  final LocalFileRepository localFiles;
  final Stopwatch Function()? createAgentTurnTimer;
  final InMemoryAgentConversationRepository? agentHistory;

  @override
  void dependencies() {
    if (knownHosts case final repository?) {
      Get.put<KnownHostRepository>(repository);
    }
    final HostRepository hostRepository =
        this.hostRepository ?? InMemoryHostRepository();
    final FolderRepository folderRepository = InMemoryFolderRepository();
    final HostTreeRepository treeRepository = InMemoryHostTreeRepository(
      folders: folderRepository,
      hosts: hostRepository,
    );
    final gatewayRepository =
        this.gatewayRepository ?? InMemoryHostRepository();
    final IdentityRepository identityRepository = InMemoryIdentityRepository(
      services: hostRepository,
      gateways: gatewayRepository,
    );
    final daemonClient = daemon;
    if (daemonClient != null) {
      Get.put<DaemonClient>(daemonClient);
    }
    final nodeRepo = MemoryNodes();
    final secretSync = daemonClient == null
        ? null
        : DaemonSecretSync(
            daemon: daemonClient,
            hostRepository: hostRepository,
            gatewayRepository: gatewayRepository,
            identityRepository: identityRepository,
            secretStore: this.secretStore,
            nodeRepository: nodeRepo,
          );
    final secretStore = secretSync?.observedStore ?? this.secretStore;
    final gatewayFolders = InMemoryFolderRepository();
    final gatewayTree = InMemoryHostTreeRepository(
      folders: gatewayFolders,
      hosts: gatewayRepository,
    );
    final transfers = Get.put(TransferController());
    final settings = Get.put(
      SettingsController(
        repository: settingsRepository,
        secretStore: secretStore,
      ),
    );
    if (recordingsLibrary case final library?) Get.put(library);
    final sessions = Get.put(
      SessionController(
        engine: sshEngine,
        localTerminalEngine: localTerminalEngine,
        recordingsLibrary: recordingsLibrary,
        transfers: transfers,
        rdpEngine: rdpEngine,
        savedServices: hostRepository,
        moshAllowed: settings.experimentalMosh,
        vncEngine: vncEngine,
        knownHosts: knownHosts,
        systemProxy: systemProxy,
        proxyTun: proxyTun,
        shouldCloseTerminalOnDisconnect: () =>
            settings.closeTerminalOnDisconnect.value,
      ),
    );
    final gateways = Get.put(
      GatewayController(
        repository: gatewayRepository,
        secretStore: secretStore,
        treeRepository: gatewayTree,
        services: hostRepository,
        sessions: sessions,
      ),
    );
    final proxyEngine =
        globalProxyEngine ??
        (sshEngine is GlobalDynamicProxyEngine
            ? sshEngine as GlobalDynamicProxyEngine
            : const _StubEngine());
    final globalProxy = Get.put(
      GlobalDynamicProxyController(
        engine: proxyEngine,
        settingsRepository: settingsRepository,
        gateways: gateways,
        knownHosts: knownHosts,
        systemProxy: systemProxy,
        proxyTun: proxyTun,
        daemon: daemonClient,
        syncGatewaySecrets: secretSync?.syncGatewaySecrets,
      ),
    );
    gateways.onGatewayRemoving = globalProxy.handleGatewayRemoving;
    final gatewayFolderController = Get.put(
      GatewayFolderController(
        folderRepository: gatewayFolders,
        hostRepository: gatewayRepository,
        treeRepository: gatewayTree,
      ),
    );
    Get.put(
      GatewayTreeController(
        repository: gatewayTree,
        folders: gatewayFolderController,
        hosts: gateways,
      ),
    );
    final IdentityFolderRepository identityFolders =
        InMemoryIdentityFolderRepository();
    final IdentityTreeRepository identityTree = InMemoryIdentityTreeRepository(
      folders: identityFolders,
      identities: identityRepository,
    );
    Get.put(
      ConfigurationTransfer(
        repository: InMemoryConfigurationRepository(
          serviceFolders: folderRepository,
          services: hostRepository,
          gatewayFolders: gatewayFolders,
          gateways: gatewayRepository,
          identityFolders: identityFolders,
          identities: identityRepository,
          secretStore: secretStore,
        ),
      ),
    );

    Get.put<HostRepository>(hostRepository);
    Get.put<IdentityRepository>(identityRepository);
    Get.put<FolderRepository>(folderRepository);
    Get.put<HostTreeRepository>(treeRepository);
    Get.put<SecretStore>(secretStore);
    Get.put<IdentityFolderRepository>(identityFolders);
    Get.put<IdentityTreeRepository>(identityTree);
    Get.put<SshEngine>(sshEngine);
    Get.put<AppWindow>(appWindow);
    Get.put<LocalFileRepository>(localFiles);
    Get.put<SettingsRepository>(settingsRepository);
    final aiSettings = Get.put(
      AiSettingsController(
        repository: InMemoryAiSettingsRepository(),
        secretStore: secretStore,
      ),
    );
    Get.lazyPut<GetConnect>(AppConnect.new, tag: 'ai');
    final desktop = Get.put(
      DesktopTools(settings.experimentalDesktopControl, sessions),
    );
    final remoteCode = Get.put(
      RemoteCodeTools(settings.experimentalRemoteCode, sessions),
    );
    Get.lazyPut<AgentController>(
      () => AgentController(
        shouldNameConversations: () => settings.isAiMode,
        onModelCall: Get.find<CallStatistics>().recordAgent,
        remoteCode: remoteCode,
        desktop: desktop,
        projects: Get.find<CodeProjectsController>(),
        connect: Get.find<GetConnect>(tag: 'ai'),
        settings: aiSettings,
        secretStore: secretStore,
        sessions: sessions,
        hosts: Get.find<HostController>(),
        gateways: Get.find<GatewayController>(),
        identities: Get.find<IdentityController>(),
        knownHosts: knownHosts,
        createTurnTimer: createAgentTurnTimer,
        conversations: agentHistory ?? InMemoryAgentConversationRepository(),
      ),
    );
    final hosts = Get.put(
      HostController(
        repository: hostRepository,
        secretStore: secretStore,
        treeRepository: treeRepository,
        moshAllowed: settings.experimentalMosh,
        sessions: sessions,
      ),
    );
    final globalForward = Get.put(
      GlobalPortForwardController(
        engine: sshEngine,
        settingsRepository: settingsRepository,
        hosts: hosts,
        knownHosts: knownHosts,
        daemon: daemonClient,
        syncHostSecrets: secretSync?.syncHostSecrets,
        handleResolveHostSecrets: secretSync == null,
      ),
    );
    final x11 = Get.put(
      X11ForwardingController(
        engine: sshEngine,
        settingsRepository: settingsRepository,
        sessions: sessions,
        hosts: hosts,
        daemon: daemonClient,
        knownHosts: knownHosts,
        syncHostSecrets: secretSync?.syncHostSecrets,
        handleResolveHostSecrets: secretSync == null,
      ),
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
    final folders = Get.put(
      FolderController(
        folderRepository: folderRepository,
        hostRepository: hostRepository,
        treeRepository: treeRepository,
      ),
    );
    final identities = Get.put(
      IdentityController(
        repository: identityRepository,
        secretStore: secretStore,
        treeRepository: identityTree,
        privateKeyValidator: sshEngine is PrivateKeyValidator
            ? sshEngine as PrivateKeyValidator
            : null,
        keyGenerator:
            sshKeyGenerator ??
            (sshEngine is SshKeyGenerator
                ? sshEngine as SshKeyGenerator
                : null),
      ),
    );
    final publicKeyDeploy = Get.put(
      PublicKeyDeployController(
        engine: sshEngine,
        hosts: hosts,
        gateways: gateways,
        identities: identities,
        knownHosts: knownHosts,
        sessions: sessions,
      ),
    );
    hosts.addHostRemovingHandler(publicKeyDeploy.handleHostRemoved);
    final credentialFolders = Get.put(
      IdentityFolderController(
        repository: identityFolders,
        treeRepository: identityTree,
      ),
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
    Get.put(
      IdentityTreeController(
        repository: identityTree,
        folders: credentialFolders,
        identities: identities,
      ),
    );
    Get.put(
      HostTreeController(
        repository: treeRepository,
        folders: folders,
        hosts: hosts,
      ),
    );
    final mcp = Get.put(
      McpServerController(
        aiSettings: aiSettings,
        remoteCode: remoteCode,
        desktop: desktop,
        sessions: sessions,
        hosts: hosts,
        gateways: gateways,
        identities: identities,
        knownHosts: knownHosts,
        daemon: daemonClient,
      ),
    );
    Get.put(CallStatistics(mcp));
    final projects = Get.put(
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
        repository: MemoryProjects(),
        nodeRepository: nodeRepo,
        secretStore: secretStore,
        gateways: gateways,
        daemon: daemonClient,
        knownHosts: knownHosts,
        syncHostSecrets: secretSync?.syncHostSecrets,
        syncCodeNodeSecrets: secretSync?.syncCodeNodeSecrets,
      ),
    );
    Get.put<SystemTray>(systemTray);
    Get.put(
      SystemTrayController(
        tray: systemTray,
        settings: settings,
        sessions: sessions,
        globalProxy: globalProxy,
        globalForward: globalForward,
        x11: x11,
      ),
    );
    if (daemonClient != null && secretSync != null) {
      final daemonSync = Get.put<DaemonSyncService>(
        DaemonSyncService(
          daemon: daemonClient,
          hostRepository: hostRepository,
          gatewayRepository: gatewayRepository,
          identityRepository: identityRepository,
          knownHosts: knownHosts ?? _EmptyKnownHostRepository(),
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
          codeProjects: projects,
        ),
      );
      mcp.syncUiSessions = daemonSync.syncUiSessionsNow;
    }
  }
}

class _StubEngine implements SshEngine, GlobalDynamicProxyEngine {
  const _StubEngine();

  @override
  Future<SshEngineSession> connect(
    Host host,
    SshCredentials credentials, {
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
    SshGateway? gateway,
  }) => throw const SshEngineException('测试桩不建立真实连接');

  @override
  Future<ProxyGatewaySession> connectSshGateway(
    SshGateway gateway, {
    List<String> directAddresses = const [],
    HostKeyVerifier? verifyHostKey,
    Future<void>? cancelled,
  }) => throw const SshEngineException('测试桩不建立真实连接');

  @override
  Future<GlobalDynamicProxySession> startGlobalProxy(
    GlobalDynamicProxyConfig config, {
    required List<ProxyGatewayRoute> gateways,
    UpstreamProxyConfig? upstream,
    bool tunActive = false,
    Map<String, List<String>> tunControlAddresses = const {},
  }) => throw const SshEngineException('测试桩不建立真实连接');
}

class _EmptyKnownHostRepository implements KnownHostRepository {
  @override
  Future<List<SshHostKey>> listAll() async => const [];

  @override
  Future<SshHostKey?> find(
    String hostname,
    int port, {
    ServerIdentityProtocol protocol = ServerIdentityProtocol.ssh,
  }) async => null;

  @override
  Future<bool> trustIfAbsent(SshHostKey key) async => false;

  @override
  Future<bool> removeIfMatches(SshHostKey key) async => false;
}
