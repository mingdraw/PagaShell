# PagaShell 应用图标

原图：`pagashell-icon-v1.png`。macOS、Windows、Linux 使用同一份图案，导出时只缩放尺寸并保留透明通道。

## 更新平台资源

构建直接使用下列仓库资源。更换原图时，从至少 1024px 的正方形 PNG 导出各平台所需尺寸，并保留透明通道。

- Flutter 界面：`assets/branding/app_icon_256.png`，供工作区页头和关于页使用。
- macOS：`macos/Runner/Assets.xcassets/AppIcon.appiconset/`，16–1024px；沿用 Xcode 的 AppIcon 配置。
- Windows：`windows/runner/resources/app_icon.ico`，含 16、24、32、48、64、128、256px；沿用 EXE 和窗口的 `IDI_APP_ICON` 资源引用。
- Linux：`linux/runner/resources/app_icon_*.png`，16–512px。CMake 将窗口图标放入 bundle 的 `data/app_icon.png`，并将桌面入口和多尺寸图标放入 `share/applications/`、`share/icons/hicolor/`。

Linux 直接运行 bundle 时从可执行文件所在目录加载窗口图标。桌面应用列表和启动器使用应用 ID `io.github.zhongxuming.pagashell` 匹配图标；发行安装时需将 bundle 的 `share` 资源安装到对应 XDG 数据目录，并保证 `pagashell` 命令在 `PATH` 中。

## 托盘图标

`pagashell-tray-icon.svg` 沿用应用图标的终端箭头、分叉线和服务器轮廓，为托盘尺寸调整了线宽。任一端口转发、动态代理或本地 MCP 服务运行时，图标右下角会显示绿点。

修改托盘图标时，同步更新各平台资源：

- macOS 在 `macos/Runner/Assets.xcassets/TrayIcon.imageset/` 维护单色矢量模板，在 `TrayServiceBadge.imageset/` 维护彩色绿点。
- Windows 在 `windows/runner/resources/` 维护 `tray_icon_*.ico`，包含浅色、深色及各自的运行状态图标。
- Linux 在 `linux/runner/resources/` 维护 `tray_icon_*.png` 和 `pagashell-symbolic.svg`。PNG 包含两种尺寸及各主题的运行状态图标。
