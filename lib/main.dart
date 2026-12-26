import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';
import 'package:path_provider/path_provider.dart';
import 'package:window_manager/window_manager.dart';

import 'app.dart';
import 'application/app_binding.dart';
import 'domain/daemon/daemon_client.dart';
import 'infrastructure/daemon/rust_daemon_client.dart';
import 'infrastructure/storage/application_directories.dart';
import 'presentation/settings/app_password.dart';
import 'presentation/theme/app_theme.dart';
import 'src/rust/frb_generated.dart';

Future<void> main() async {
  final widgets = WidgetsFlutterBinding.ensureInitialized();
  if (Platform.isWindows) {
    widgets.deferFirstFrame();
  }

  final window = WindowManager.instance.getCurrent();
  if (window != null) {
    window.titleBarStyle = TitleBarStyle.hidden;
    if (!Platform.isWindows) window.isWindowControlButtonsVisible = true;
    if (window.isFullScreen) window.isFullScreen = false;
    if (window.isMaximized) window.unmaximize();
    if (window.isMinimized) window.restore();
    window.setSize(const Size(1200, 760).toNative(), false);
    window.center();
    window.minimumSize = const Size(860, 540).toNative();
    window.title = 'PagaShell';
  }

  final passwordController = Get.put(
    AppBinding.createAppPasswordController(),
    permanent: true,
  );
  bool? resolvedRequiresUnlock;
  var unlockCheckFailed = false;
  final unlockCheck = passwordController.requiresUnlock();
  unawaited(
    unlockCheck.then<void>(
      (requiresUnlock) => resolvedRequiresUnlock = requiresUnlock,
      onError: (Object _) => unlockCheckFailed = true,
    ),
  );

  final isDesktop = Platform.isMacOS || Platform.isWindows || Platform.isLinux;
  // 启动初始化互不依赖，并行执行以缩短首帧前的等待。
  Future<DaemonClient?> startDaemonAfterRustInit() async {
    await RustLib.init();
    if (!isDesktop) return null;
    final client = RustDaemonClient();
    try {
      // 重复启动只唤醒原窗口，所有业务请求都留在本进程。
      if (!await client.connectForLaunch()) {
        await client.dispose();
        exit(0);
      }
      return client;
    } on DaemonException {
      // 本机通信目录不可用时仍可使用直接接入引擎的桌面功能。
      await client.dispose();
      return null;
    }
  }

  final (
    daemonClient,
    homeDirectory,
    documentsDirectory,
    supportDirectory,
    _,
  ) = await (
    // 加载 Rust 引擎动态库并初始化 FFI 桥与进程内本地服务。
    startDaemonAfterRustInit(),
    // 沙盒内 HOME 是容器目录；由系统账号记录取得真实用户目录。
    Platform.isMacOS
        ? const MethodChannel('pagashell/files')
              .invokeMethod<String>('getUserHomeDirectory')
        : Future<String?>.value(),
    isDesktop
        ? getApplicationDocumentsDirectory().then<Directory?>(
            (dir) => dir,
            onError: (Object _) => null,
          )
        : Future<Directory?>.value(),
    Platform.isMacOS || Platform.isWindows
        ? getApplicationSupportDirectory().then<Directory?>(
            (dir) => dir,
            onError: (Object _) => null,
          )
        : Future<Directory?>.value(),
    Platform.isMacOS
        ? const MethodChannel('pagashell/window')
              .invokeMethod<void>('setTitleBarHeight', {
                'height': AppTheme.windowHeaderHeight,
                'buttonCenterFromTop': AppTheme.windowHeaderHeight / 2,
              })
        : Future<void>.value(),
  ).wait;

  ApplicationDirectories.seedStartupDirectories(
    userHomeDirectory: homeDirectory,
    documentsDirectory: documentsDirectory,
    supportDirectory: supportDirectory,
  );

  if (!Platform.isWindows) {
    window?.show();
    window?.focus();
  }

  final binding = AppBinding(
    localHomeDirectory: homeDirectory,
    daemonClient: daemonClient,
  );
  var deferred = Platform.isWindows;
  void showWindow() {
    if (!deferred) return;
    deferred = false;
    widgets.allowFirstFrame();
  }

  runApp(
    AppPasswordGate(
      controller: passwordController,
      showWindow: showWindow,
      initialRequiresUnlock: unlockCheck,
      preResolvedUnlocked:
          resolvedRequiresUnlock == false && !unlockCheckFailed,
      child: PagaShellApp(
        binding: binding,
        onWindowsWindowReady: Platform.isWindows ? showWindow : null,
      ),
    ),
  );
}
