# PagaShell 应用图标

当前主图为 [pagashell-icon-v9.svg](pagashell-icon-v9.svg)，[pagashell-icon-v9.png](pagashell-icon-v9.png) 是 1024 × 1024 的透明背景导出图。白色提示符连接上方的远程桌面和下方的 AI 助手。

## 更新平台资源

构建直接使用仓库中的平台资源。16、24、32 像素图标从 [小尺寸 SVG](pagashell-icon-v9-compact.svg) 导出，保留较粗的连线和更大的符号间距。48 像素及以上使用主图 SVG。各尺寸分别渲染并保留透明通道。

- Flutter 使用 `assets/branding/app_icon_256.png`，供启动页、初始设置、工作区、Agent 欢迎页和关于页共用。
- macOS 使用 `macos/Runner/Assets.xcassets/AppIcon.appiconset/` 里的 16、32、64、128、256、512、1024 像素 PNG，沿用 Xcode 的 AppIcon 配置。
- Windows 的 `windows/runner/resources/app_icon.ico` 包含 16、24、32、48、64、128、256 像素图层。EXE 和窗口均引用 `IDI_APP_ICON`。
- Linux 使用 `linux/runner/resources/app_icon_*.png`，尺寸为 16、24、32、48、64、128、256、512 像素。CMake 将窗口图标放入 bundle 的 `data/app_icon.png`，并将桌面入口和多尺寸图标放入 `share/applications/`、`share/icons/hicolor/`。

Linux 直接运行 bundle 时从可执行文件所在目录加载窗口图标。桌面应用列表和启动器使用应用 ID `io.github.zhongxuming.pagashell` 匹配图标。发行安装时需将 bundle 的 `share` 资源安装到对应 XDG 数据目录，并保证 `pagashell` 命令在 `PATH` 中。

## 托盘图标

[单色托盘 SVG](pagashell-tray-icon.svg) 使用 28 × 24 的视图框，保留提示符、分叉线、屏幕和四角星。右下角为端口转发、动态代理或 X11 转发的运行状态绿点留出空间。

修改母版时同步更新下列资源。文件名中的 `light` 表示白色前景，`dark` 表示黑色前景，`_active` 表示带绿点。

- macOS 在 `macos/Runner/Assets.xcassets/TrayIcon.imageset/` 中使用 22 × 18 点的矢量模板。系统负责着色，`TrayServiceBadge.imageset/` 单独提供彩色绿点。
- Windows 在 `windows/runner/resources/` 中使用四个 `tray_icon_*.ico`，每个文件包含 16、20、24、32、48、64 像素图层。
- Linux 在 `linux/runner/resources/` 中使用 24 和 48 像素的 `tray_icon_*.png`，另用 `pagashell-symbolic.svg` 适配桌面主题。
