import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:get/get.dart';

import '../../domain/ssh/x11_forwarding.dart';
import '../theme/app_theme.dart';

extension X11StatusPresentation on X11Status {
  Color get color => switch (this) {
    X11Status.requesting => StatusColors.connecting,
    X11Status.ready => StatusColors.ready,
    _ => StatusColors.failed,
  };

  String get label => switch (this) {
    X11Status.ready => '转发中'.tr,
    X11Status.requesting => '连接中'.tr,
    X11Status.interrupted => '本机连接中断'.tr,
    X11Status.serverRejected => '服务器拒绝转发'.tr,
    X11Status.timeout => '请求超时'.tr,
    _ => '未能启动'.tr,
  };

  String get hint => switch (this) {
    X11Status.ready => '在此终端运行图形程序，窗口将显示在本机。'.tr,
    X11Status.requesting => '正在请求 X11 转发'.tr,
    X11Status.noDisplay ||
    X11Status.localUnavailable => switch (defaultTargetPlatform) {
      TargetPlatform.macOS => '请启动 XQuartz，再重新检测本机 DISPLAY。'.tr,
      TargetPlatform.windows => '请启动本机 X Server，并检查 DISPLAY 和 XAUTHORITY。'.tr,
      _ => '请启动 Xorg 或 Xwayland，并检查本机 DISPLAY。'.tr,
    },
    X11Status.invalidDisplay => '请将 DISPLAY 指向本机 X Server，仅支持本机套接字或回环地址。'.tr,
    X11Status.noAuthority => '未找到本机 X11 授权记录，请检查 XAUTHORITY 或 .Xauthority。'.tr,
    X11Status.authRejected => '本机 X Server 拒绝授权，请检查 XAUTHORITY 是否与当前显示匹配。'.tr,
    X11Status.serverRejected => '请确认 SSH 服务端已开启 X11Forwarding 并安装 xauth。'.tr,
    X11Status.timeout => '服务器未及时响应 X11 请求，请检查 SSH 服务端配置后重试。'.tr,
    X11Status.unavailable => '当前环境无法使用 X11 转发。'.tr,
    X11Status.interrupted => '无法连接本机 X Server，请检查本机环境后重新运行图形程序。'.tr,
  };
}
