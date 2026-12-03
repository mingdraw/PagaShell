# VNC 远程桌面

[返回使用指南](user-guide.md#远程桌面) · [RDP 远程桌面](rdp-service.md)

## 配置与连接

1. 新建服务，类型选择 **VNC**，填写地址与端口（默认 `5900`）。
2. 填写密码，或绑定 VNC 类型凭证：
   - **连接 macOS 屏幕共享 / 远程管理**：在目标 Mac 打开「系统设置 → 通用 → 共享 → 屏幕共享」，填写可选的 **macOS 系统用户名**与密码（无需开启旧版 VNC 密码）；若留空用户名且目标 Mac 仅启用 macOS 账号认证，连接时会自动弹出登录框要求输入系统用户名与密码。
   - **连接标准 VNC（Linux / Windows / 旧版 macOS VNC 密码）**：用户名留空，仅填写 VNC 密码即可（密码留空时可在连接时输入）。
3. 可在高级选项中绑定 SSH / Page 网关；网关使用其自身凭据，目标 VNC 账号/密码单独认证。
4. 点击「保存并连接」，或双击已保存的服务。支持键盘、鼠标、滚轮、双向文本剪贴板同步、本机输入法/远端键盘切换、动态分辨率（服务端支持 `ExtendedDesktopSize` 时生效；macOS 屏幕共享等不支持动态调整的服务端自动静默保留原分辨率）、信号/延迟状态与自适应画质切换，以及工具栏的 Ctrl+Alt+Del；点击全屏按钮或按 `Ctrl+Alt+Enter` 切换全屏。连接 macOS 时自动将 `Option/Alt` 与 `Command/Win` 分别映射到远端 macOS 的 `Option (⌥)` 和 `Command (⌘)`，并保留原生 `Cmd+C/V` 快捷键。

显示默认按窗口缩放并保留宽高比（支持最高 5K/6K Retina 及 2400 万像素画面）。可在顶部工具栏或展开后的全屏固定栏在线切换「自动 / 高画质 / 均衡 / 流畅」。手动选择流畅档会请求 16 位 RGB565；使用逐次请求更新的服务端会降低刷新请求频率。自动模式同时考虑网络状况和画面更新速度。VNC 不提供 SFTP 或 SSH 端口转发入口。

macOS、Windows、Linux 默认使用原生纹理显示 VNC 画面。纹理不可用时会自动切回 Flutter 渲染，也可用 `PAGASHELL_RDP_TEXTURE=0` 启动 PagaShell 以手动切回。切换标签页或将窗口切到后台时，VNC 暂停请求或订阅新画面；返回时继续显示期间合并的变更。

全屏时将鼠标移到顶部中央可唤出工具栏。「退出全屏」保留连接；点击「关闭当前标签」会退出全屏并关闭当前 VNC 标签。

支持 [Extended Clipboard](https://github.com/rfbproto/rfbproto/blob/master/rfbproto.rst#extended-clipboard-pseudo-encoding) 的服务端在复制时只通告有新文本，读取时才传输文本。对仅支持旧版剪贴板的服务端，请在远程画面内使用粘贴快捷键发送本机文本；对端仍可能在复制时主动推送文本。VNC 剪贴板只支持文字。

## 支持范围

- 支持 [RFB 3.3 / 3.7 / 3.8](https://www.rfc-editor.org/rfc/rfc6143) 与 macOS 屏幕共享（`RFB 3.889`）。
- 支持 **Apple Remote Desktop（ARD，安全类型 30）** Diffie-Hellman + AES-128 账号密码认证、标准 VNC 密码认证（安全类型 2）和无认证模式（安全类型 1）。
- 支持 RFB `ExtendedDesktopSize (-308)` 动态分辨率协商、Extended Clipboard 和旧版 `ServerCutText` / `ClientCutText` 双向文本剪贴板（含 UTF-8 / Latin-1 兼容与回环抑制）、实时网络信号/延迟监测与自适应画质（动态 `SetPixelFormat` RGB565 和刷新节奏调节）。
- 标准 VNC 与 ARD 会话画面及输入本身不经 TLS 加密；公网或跨网段访问建议搭配 SSH 网关（核验主机密钥）或[Page 网关](page-gateway.md)（支持 TLS）。
- 支持 Tight（含 JPEG）、ZRLE、RFB Zlib、Hextile、CopyRect 和 Raw。使用何种编码由服务端根据协商列表选择。
- 暂不支持 VNC TLS / VeNCrypt 或文件剪贴板/文件传输。请确认服务端启用了兼容的 RFB 或 macOS 屏幕共享方式。

<details>
<summary>协议实现、配置迁移和开发验证</summary>

### 协议实现

- Rust 引擎基于本地补丁版 `vnc-rs 0.6.0`（见 `rust/vendor/vnc-rs`），经 flutter_rust_bridge 接入。
- 兼容 `RFB 003.889` 握手并协商 `RFB 003.008`，实现 Apple ARD 安全类型 `30`（DH + MD5 + AES-128-ECB）、原生 32 位像素格式直通（含 LE BGRA / BE xRGB）、16 位 RGB565 动态切换（含光标解码）、`SetColorMapEntries` 忽略及 macOS `Option` / `Command` 键位映射。切换像素格式时会等待当前更新结束，再请求全量刷新。
- VNC 与 RDP 共享持久帧流。VNC 逐次请求时最多预取两次未交付的有效更新；支持 [ContinuousUpdates](https://github.com/rfbproto/rfbproto/blob/master/rfbproto.rst#enablecontinuousupdates) 的服务端确认能力后可主动推送。后台、前端消费不及时或要切换像素格式时暂停推送，已在途的更新仍合并进帧缓冲。切换像素格式前等待推送停止的确认，并响应服务端的 [Fence](https://github.com/rfbproto/rfbproto/blob/master/rfbproto.rst#serverfence) 请求。
- ZRLE 使用 32 KiB 缓冲流解压，直接把 tile 写入可复用的矩形缓冲。RFB Zlib 使用独立的持续压缩流；Tight JPEG 回传的图像在 Rust 解码并按会话像素格式写入。
- macOS / Linux 原生纹理借用完整帧缓冲并按脏区上传；macOS 使用 BGRA 和可轮换的 IOSurface 补写脏区。Windows 子进程和 Flutter 回退路径继续使用紧凑的 RGBA 图集。
- 键盘与鼠标输入采用无锁通道 + 批量 FFI（`vnc_input_batch`）+ socket 写缓冲合并，支持「远端键盘」与「本机输入法」切换，失焦与关闭时释放已按键及鼠标按钮。
- 实时采集内核 TCP RTT / 丢包、接收吞吐和交付帧率。VNC 自动模式也会在连续观测到有画面变化的慢更新且交付帧率不超过 10 FPS 时降级，低 RTT 时同样有效。已收到 Tight JPEG 的会话在降级时优先请求较低的 JPEG 质量。
- 识别到 Apple 屏幕共享时，自动档保留原生 32 位像素格式，按画质档依次在 ZRLE、Zlib、Hextile 等编码之间调整优先级；已收到 Tight JPEG 时也可优先选择它。当前排序是默认策略，最合适的顺序仍需在目标 Mac 上比较。
- 支持直连、SSH `direct-tcpip` 和 Page TCP 通道；每个桌面独立建立、取消和释放连接。
- Windows 上直连、SSH 网关与 Page 网关 VNC 会话均运行在独立子进程中（SSH 隧道通过本机单实例匿名命名管道桥接，不暴露本地 TCP 端口），子进程崩溃或无响应可限时关闭并在当前页签重连，回归见 `integration_test/rdp_worker_windows_test.dart`。

### 凭证与升级

凭证区分 SSH / RDP / VNC，创建后协议固定，服务列表只显示匹配协议的凭证。SSH 可使用密码或私钥；RDP 使用用户名和密码；VNC 只保存密码。敏感内容仍通过 SecretStore 存储。

数据库升级至 schema 11 时，原凭证按服务及网关实际绑定分类；未使用项默认 SSH，同时用于 SSH/RDP 的项目拆分为两份并保留绑定。拆分项目初始共用密文引用，编辑时写入独立引用，删除一份时保留其他项目仍使用的密文。支持的导入版本见[配置迁移](configuration-transfer.md)。

### 验证边界

Rust 本机 RFB 测试覆盖握手、可选编码、连续更新的背压与可见性暂停、Fence 应答、在途帧与像素格式切换的顺序，以及键鼠和断开。Flutter 测试覆盖表单、凭证筛选、旧数据迁移、配置往返、桌面页签、重连与取消。原生桥接回路可执行：

```bash
flutter test integration_test/vnc_connection_test.dart -d macos
flutter test integration_test/vnc_connection_test.dart -d macos --dart-define=PAGASHELL_RDP_TEXTURE=0
```

该回路使用一次性的本机 RFB 服务，不读取用户保存的服务或凭据。真实 VNC 服务端、实际 SSH / Page 网关、跨平台运行与长时间连接仍需分别验收。

### 性能诊断

用 `PAGASHELL_RDP_TRACE_FRAMES=1` 从终端启动 Profile 或 Release 构建，查看 stderr 中的 `PagaShell VNC` 数值日志。日志不含图像、地址或凭据。

- `vnc_server_wait_ms`：从发出刷新请求到处理完对应更新，包含远端等待、网络接收和客户端解码；推送的更新没有对应的刷新请求。静止画面可长时间不返回增量更新。
- `vnc_frame_rects`、`vnc_rx_bytes`：每次更新的矩形和 RFB 字节数，按 Raw、ZRLE、CopyRect、Tight、Zlib 和 Hextile 统计，并单独列出 Tight JPEG 矩形数。
- `vnc_blit_ms`、`vnc_snapshot_ms`、`upload_ms`：分别反映画面写入、帧快照或纹理元数据准备、原生纹理提交耗时。
- `present_interval_p95_ms`：Dart 收到画面的间隔 P95。暂停期间不计入统计。

在同一被控 Mac、分辨率、HiDPI 状态和网络下，各采集 10 秒的窗口拖拽、快速滚屏、静态光标移动和前后台切换。对比优化前后的帧间隔、传输字节、客户端 CPU 和内存峰值。

</details>
